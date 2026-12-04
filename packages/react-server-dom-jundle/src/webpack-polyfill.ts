type WebpackPromise = Promise<unknown> & {
  status?: "fulfilled" | "rejected";
  reason?: unknown;
  value?: unknown;
};
const importCache = new Map<string, WebpackPromise>();
function loadAndCache(identifier: string) {
  if (importCache.has(identifier)) {
    return importCache.get(identifier)!;
  }
  const promise: WebpackPromise = import(identifier)
    .then((r) => {
      promise.status = "fulfilled";
      promise.value = r;
      return r;
    })
    .catch((r) => {
      promise.status = "rejected";
      promise.reason = r;
      // Rethrow: swallowing the rejection resolves the promise with
      // undefined, and react-server-dom-webpack then marks it
      // fulfilled with value undefined.
      throw r;
    });
  importCache.set(identifier, promise);
  return promise;
}

(globalThis as any).__webpack_require__ = loadAndCache;

(globalThis as any).__webpack_require__.u = (id: string) => id;
(globalThis as any).__webpack_chunk_load__ = loadAndCache;
