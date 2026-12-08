import { AsyncLocalStorage } from "node:async_hooks";

declare global {
  var AsyncLocalStorage: typeof import("node:async_hooks").AsyncLocalStorage | undefined;
}

// React DOM's server renderer looks up the AsyncLocalStorage
// global to associate resource hints (preinitModule/preinit
// styles) with the in-flight request while the flight stream
// decodes asynchronously. Node provides the global; workerd
// only exposes it as a node:async_hooks import under
// nodejs_compat, so without this the hints dispatch to a
// no-op and script/style tags never reach the HTML. This
// module must evaluate before react-dom/server loads.
globalThis.AsyncLocalStorage ??= AsyncLocalStorage;
