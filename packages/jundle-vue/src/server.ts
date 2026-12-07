import { AsyncLocalStorage } from "node:async_hooks";

export type VueAssets = {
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
 * "use server-entry" modules when the Vue plugin is present.
 */
export function registerAssets(assets: Partial<VueAssets>): void {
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
): Promise<{ result: T; assets: VueAssets }> {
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
export function assetTags(assets: VueAssets, nonce?: string): string {
  const nonceAttr = nonce ? ` nonce="${nonce}"` : "";
  return [
    ...assets.styles.map(
      (href) => `<link rel="stylesheet" href="${href}"${nonceAttr}>`,
    ),
    ...assets.preloads.map(
      (href) => `<link rel="modulepreload" href="${href}"${nonceAttr}>`,
    ),
    ...assets.scripts.map(
      (src) => `<script type="module" src="${src}"${nonceAttr}></script>`,
    ),
  ].join("");
}

/**
 * Stream a document around a render stream, injecting asset
 * tags as they register: assets known by the first content
 * chunk go in the head; assets registered after the head has
 * been emitted are flushed above the next content chunk, so
 * they still arrive before the content that needs them.
 */
export function streamWithAssets(
  options: {
    head: (assets: VueAssets) => string;
    tail?: string;
    nonce?: string;
  },
  render: () => ReadableStream<Uint8Array>,
): ReadableStream<Uint8Array> {
  const store = storage.getStore() ?? {
    scripts: new Set<string>(),
    preloads: new Set<string>(),
    styles: new Set<string>(),
  };
  const encoder = new TextEncoder();
  let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
  let headEmitted = false;

  const takeAssets = (): VueAssets => {
    const assets = {
      scripts: [...store.scripts],
      preloads: [...store.preloads],
      styles: [...store.styles],
    };
    store.scripts.clear();
    store.preloads.clear();
    store.styles.clear();
    return assets;
  };

  return new ReadableStream<Uint8Array>({
    async pull(controller) {
      await storage.run(store, async () => {
        reader ??= render().getReader();
        const { done, value } = await reader.read();
        if (!headEmitted) {
          headEmitted = true;
          controller.enqueue(encoder.encode(options.head(takeAssets())));
        } else {
          const late = assetTags(takeAssets(), options.nonce);
          if (late) controller.enqueue(encoder.encode(late));
        }
        if (done) {
          if (options.tail) controller.enqueue(encoder.encode(options.tail));
          controller.close();
        } else if (value) {
          controller.enqueue(value);
        }
      });
    },
    async cancel(reason) {
      await reader?.cancel(reason);
    },
  });
}
