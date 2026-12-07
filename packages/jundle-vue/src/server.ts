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
 * Transform a render stream into a document stream, injecting
 * asset tags as they register: assets known by the first
 * content chunk go in the head; assets registered after the
 * head has been emitted are flushed above the next content
 * chunk, so they still arrive before the content that needs
 * them.
 */
export function createAssetsTransformStream(options: {
  head: (assets: VueAssets) => string;
  tail?: string;
  nonce?: string;
}): TransformStream<Uint8Array, Uint8Array> {
  const store = storage.getStore() ?? {
    scripts: new Set<string>(),
    preloads: new Set<string>(),
    styles: new Set<string>(),
  };
  const encoder = new TextEncoder();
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

  return new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      if (!headEmitted) {
        headEmitted = true;
        controller.enqueue(encoder.encode(options.head(takeAssets())));
      } else {
        const late = assetTags(takeAssets(), options.nonce);
        if (late) controller.enqueue(encoder.encode(late));
      }
      controller.enqueue(chunk);
    },
    flush(controller) {
      if (!headEmitted) {
        headEmitted = true;
        controller.enqueue(encoder.encode(options.head(takeAssets())));
      } else {
        const late = assetTags(takeAssets(), options.nonce);
        if (late) controller.enqueue(encoder.encode(late));
      }
      if (options.tail) controller.enqueue(encoder.encode(options.tail));
    },
  });
}
