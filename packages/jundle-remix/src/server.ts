import { AsyncLocalStorage } from "node:async_hooks";

export type RemixAssets = {
  scripts: string[];
  preloads: string[];
  styles: string[];
};

const storage = new AsyncLocalStorage<{
  scripts: Set<string>;
  preloads: Set<string>;
  styles: Set<string>;
}>();

// Assets registered outside a render's async context (the
// injected helper in a server-entry module runs at module
// evaluation, which in a dev runner worker does not share an
// async context with later requests). They are static per
// server entry, so keep them as a persistent fallback that
// assets() unions with any per-render store.
const registered = {
  scripts: new Set<string>(),
  preloads: new Set<string>(),
  styles: new Set<string>(),
};

/**
 * Called by the asset helper jundle injects into
 * "use server-entry" modules when the Remix plugin is present.
 */
export function registerAssets(assets: Partial<RemixAssets>): void {
  let store = storage.getStore();
  if (!store) {
    // The injected helper runs at the top of the server-entry
    // function, before withAssets wraps the render.
    store = { scripts: new Set(), preloads: new Set(), styles: new Set() };
    storage.enterWith(store);
  }
  for (const script of assets.scripts ?? []) {
    store.scripts.add(script);
    registered.scripts.add(script);
  }
  for (const preload of assets.preloads ?? []) {
    store.preloads.add(preload);
    registered.preloads.add(preload);
  }
  for (const style of assets.styles ?? []) {
    store.styles.add(style);
    registered.styles.add(style);
  }
}

export type ScriptEntry = {
  href: string;
  preloads: string[];
  importMap: { imports: Record<string, string> };
};

/**
 * Pass to the Remix render middleware: `render({ assets })`.
 * The plugin rewrites `clientEntry(import.meta.url, ...)` to a
 * `file:` entry ID naming the built client chunk, so the
 * renderer resolves it through `getScriptEntry` and emits
 * modulepreload tags for the chunk (and its deps) in the
 * document head — flattening the load waterfall instead of
 * discovering client chunks after the browser entry runs.
 *
 * Calling `assets()` returns the assets registered for this
 * render (browser entry scripts, preloads, styles) for the
 * document shell to emit.
 */
export const assets: {
  (): RemixAssets;
  getScriptEntry(filePath: string): Promise<ScriptEntry>;
} = Object.assign(
  (): RemixAssets => {
    const store = storage.getStore();
    return {
      scripts: [...new Set([...registered.scripts, ...(store?.scripts ?? [])])],
      preloads: [...new Set([...registered.preloads, ...(store?.preloads ?? [])])],
      styles: [...new Set([...registered.styles, ...(store?.styles ?? [])])],
    };
  },
  {
    async getScriptEntry(filePath: string): Promise<ScriptEntry> {
      const href = filePath.replace(/^file:/, "");
      const { preloads } = assets();
      // Dev module URLs (/@<bundle>/<path>): no preloads in
      // dev; the browser discovers the module graph by
      // importing.
      const isDevModule = /^\/@[^/]+\//.test(href);
      return {
        href,
        preloads: isDevModule ? [] : [href, ...preloads.filter((p) => p !== href)],
        importMap: { imports: {} },
      };
    },
  },
);

/** Run a render, collecting the assets its server-entry registered. */
export async function withAssets<T>(
  render: () => Promise<T>,
): Promise<{ result: T; assets: RemixAssets }> {
  const store = storage.getStore() ?? {
    scripts: new Set<string>(),
    preloads: new Set<string>(),
    styles: new Set<string>(),
  };
  const result = await storage.run(store, render);
  const assets = {
    scripts: [...store.scripts],
    preloads: [...store.preloads],
    styles: [...store.styles],
  };
  store.scripts.clear();
  store.preloads.clear();
  store.styles.clear();
  return { result, assets };
}

/** Render collected assets as document tags. */
export function assetTags(assets: RemixAssets, nonce?: string): string {
  const nonceAttr = nonce ? ` nonce="${nonce}"` : "";
  return [
    ...assets.styles.map((href) => `<link rel="stylesheet" href="${href}"${nonceAttr}>`),
    ...assets.preloads.map((href) => `<link rel="modulepreload" href="${href}"${nonceAttr}>`),
    ...assets.scripts.map((src) => `<script type="module" src="${src}"${nonceAttr}></script>`),
  ].join("");
}

/**
 * Transform a document render stream, injecting asset tags
 * as they register: assets known when the document head is
 * emitted go before `</head>`; assets registered after that
 * are flushed above the next content chunk, so they still
 * arrive before the content that needs them.
 */
export function createAssetsTransformStream(
  options: {
    nonce?: string;
  } = {},
): TransformStream<Uint8Array, Uint8Array> {
  const store = storage.getStore() ?? {
    scripts: new Set<string>(),
    preloads: new Set<string>(),
    styles: new Set<string>(),
  };
  const encoder = new TextEncoder();
  const decoder = new TextDecoder();
  let headEmitted = false;
  let started = false;
  let held = "";

  const takeTags = (): string => {
    const assets = {
      scripts: [...store.scripts],
      preloads: [...store.preloads],
      styles: [...store.styles],
    };
    store.scripts.clear();
    store.preloads.clear();
    store.styles.clear();
    return assetTags(assets, options.nonce);
  };

  return new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      let text = held + decoder.decode(chunk, { stream: true });
      held = "";
      if (!started) {
        started = true;
        if (text.startsWith("<html")) text = "<!doctype html>" + text;
      }
      if (!headEmitted) {
        const headEnd = text.indexOf("</head>");
        if (headEnd === -1) {
          // Hold a possible partial "</head>" for the next chunk.
          const partial = "</head>".length - 1;
          held = text.slice(-partial);
          text = text.slice(0, -partial);
          if (text) controller.enqueue(encoder.encode(text));
          return;
        }
        headEmitted = true;
        text = text.slice(0, headEnd) + takeTags() + text.slice(headEnd);
      } else {
        const late = takeTags();
        if (late) text = late + text;
      }
      if (text) controller.enqueue(encoder.encode(text));
    },
    flush(controller) {
      const late = takeTags();
      const text = late + held + decoder.decode();
      if (text) controller.enqueue(encoder.encode(text));
    },
  });
}
