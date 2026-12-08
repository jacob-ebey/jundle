type ManifestLoader = () => Promise<Record<string, unknown>>;

declare global {
  var __webpack_registry: Map<string, ManifestLoader>;
  var __webpack_load: Map<string, Promise<Record<string, unknown>>>;
}

globalThis.__webpack_registry ??= new Map<string, ManifestLoader>();
globalThis.__webpack_load ??= new Map<string, Promise<Record<string, unknown>>>();

function load(id: string): Promise<Record<string, unknown>> {
  let promise = __webpack_load.get(id);
  if (!promise) {
    const loader = __webpack_registry.get(id);
    if (!loader) {
      throw new Error(`Unknown module "${id}" in jundle manifests.`);
    }
    promise = loader();
    __webpack_load.set(id, promise);
  }
  return promise;
}

/**
 * Register manifest loaders (client chunk ids from the ssr
 * manifest, server module ids from the server-functions manifest)
 * and serve react-server-dom-webpack's webpack runtime globals
 * from them: chunk loading and module requiring both resolve to
 * the chunk's exports.
 */
export function registerManifestLoaders(loaders: Record<string, ManifestLoader>): void {
  for (const [id, loader] of Object.entries(loaders)) {
    // A new generation re-registers loaders under the same
    // ids; drop the cached load so it does not serve the
    // previous generation's module namespace.
    if (__webpack_registry.get(id) !== loader) __webpack_load.delete(id);
    __webpack_registry.set(id, loader);
  }
  (globalThis as any).__webpack_chunk_load__ = (id: string) => load(id);
  (globalThis as any).__webpack_require__ = (id: string) => load(id);
  (globalThis as any).__webpack_require__.u = (id: string) => id;
}
