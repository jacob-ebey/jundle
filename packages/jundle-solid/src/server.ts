import { AsyncLocalStorage } from "node:async_hooks";

export type SolidAssets = {
  scripts: string[];
  preloads: string[];
  styles: string[];
};

const storage = new AsyncLocalStorage<{
  scripts: Set<string>;
  preloads: Set<string>;
  styles: Set<string>;
}>();

/**
 * Called by the asset helper jundle injects into
 * "use server-entry" modules when the Solid plugin is present.
 */
export function registerAssets(assets: Partial<SolidAssets>): void {
  let store = storage.getStore();
  if (!store) {
    // The injected helper runs at the top of the server-entry
    // function, before withAssets wraps the render.
    store = { scripts: new Set(), preloads: new Set(), styles: new Set() };
    storage.enterWith(store);
  }
  for (const script of assets.scripts ?? []) store.scripts.add(script);
  for (const preload of assets.preloads ?? []) store.preloads.add(preload);
  for (const style of assets.styles ?? []) store.styles.add(style);
}

/** Run a render, collecting the assets its server-entry registered. */
export async function withAssets<T>(
  render: () => Promise<T>,
): Promise<{ result: T; assets: SolidAssets }> {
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
export function assetTags(assets: SolidAssets, nonce?: string): string {
  const nonceAttr = nonce ? ` nonce="${nonce}"` : "";
  return [
    ...assets.styles.map((href) => `<link rel="stylesheet" href="${href}"${nonceAttr}>`),
    ...assets.preloads.map((href) => `<link rel="modulepreload" href="${href}"${nonceAttr}>`),
    ...assets.scripts.map((src) => `<script type="module" src="${src}"${nonceAttr}></script>`),
  ].join("");
}

/**
 * Asset manifest resolver for Solid's render options
 * (`manifest: lazyAssetManifest`): the Solid plugin injects
 * each server module's `$$moduleUrl` as its client chunk
 * URL (production) or dev module URL, so a lazy()
 * component's moduleUrl already is the asset to preload
 * for hydration. A moduleUrl that is not a URL (an explicit
 * source-path key passed to lazy()) resolves to no assets,
 * which Solid reports loudly instead of preloading a wrong
 * URL.
 */
export function lazyAssetManifest(moduleUrl: string): { js: string[]; css: string[] } {
  return /^(?:\/|https?:\/\/)/.test(moduleUrl) ? { js: [moduleUrl], css: [] } : { js: [], css: [] };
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
