// Node runner worker: one per bundle, containing all its
// graphs. App code evaluates here, never in the bundler
// process. Modules load through the host module service
// (transform-on-request, no pre-bundling) and link with V8's
// module system, preserving cycles and live bindings.
import { createRequire } from "node:module";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { parentPort, workerData } from "node:worker_threads";
import vm from "node:vm";

const bundle = workerData.bundle as string;
const root = workerData.root as string;

type Pending = { resolve: (value: any) => void; reject: (error: Error) => void };
const pending = new Map<number, Pending>();
let nextRequestId = 1;

function rpc(message: Record<string, unknown>): Promise<any> {
  const requestId = nextRequestId++;
  return new Promise((resolve, reject) => {
    pending.set(requestId, { resolve, reject });
    parentPort!.postMessage({ ...message, requestId });
  });
}

const moduleCache = new Map<string, vm.Module>();
type HotContext = {
  data: Record<string, unknown>;
  dispose: ((data: any) => void)[];
  prune: ((data: any) => void)[];
};
const hotData = new Map<string, Record<string, unknown>>();
const hotContexts = new Map<string, HotContext>();

function moduleKey(id: string, version: number, generation: number): string {
  return `${generation}:${version}:${id}`;
}

function parseModuleKey(key: string): { generation: number; version: number; id: string } {
  const first = key.indexOf(":");
  const second = key.indexOf(":", first + 1);
  return {
    generation: Number(key.slice(0, first)),
    version: Number(key.slice(first + 1, second)),
    id: key.slice(second + 1),
  };
}

function hotContext(key: string) {
  const { id } = parseModuleKey(key);
  let context = hotContexts.get(key);
  if (!context) {
    let data = hotData.get(id);
    if (!data) {
      data = {};
      hotData.set(id, data);
    }
    context = { data, dispose: [], prune: [] };
    hotContexts.set(key, context);
  }
  const listeners = new Map<string, ((data: any) => void)[]>();
  return {
    get data() {
      return context!.data;
    },
    accept() {},
    dispose(cb: (data: any) => void) {
      context!.dispose.push(cb);
    },
    prune(cb: (data: any) => void) {
      context!.prune.push(cb);
    },
    decline() {},
    invalidate() {},
    on(event: string, cb: (data: any) => void) {
      const list = listeners.get(event) ?? [];
      list.push(cb);
      listeners.set(event, list);
    },
    send() {},
  };
}

const moduleLoading = new Map<string, Promise<vm.Module>>();

function loadModule(id: string, version: number, generation: number): Promise<vm.Module> {
  const key = moduleKey(id, version, generation);
  const cached = moduleCache.get(key);
  if (cached) return Promise.resolve(cached);
  // Concurrent linker calls for the same module must share
  // one instance: caching only after the host RPC would
  // create duplicates (e.g. two React copies) under parallel
  // linking.
  let loading = moduleLoading.get(key);
  if (!loading) {
    loading = loadModuleUncached(id, version, generation, key).finally(() => {
      moduleLoading.delete(key);
    });
    moduleLoading.set(key, loading);
  }
  return loading;
}

async function loadModuleUncached(
  id: string,
  version: number,
  generation: number,
  key: string,
): Promise<vm.Module> {
  const result = await rpc({ type: "fetchModule", bundle, id, generation });
  if (result.external) {
    // Externals resolve from the project root, not from this
    // worker file's location.
    let namespace: Record<string, any>;
    try {
      const resolved = createRequire(path.join(root, "package.json")).resolve(result.specifier);
      namespace = await import(pathToFileURL(resolved).href);
    } catch {
      namespace = await import(result.specifier);
    }
    const names = Object.keys(namespace);
    const synthetic = new vm.SyntheticModule(
      names,
      function () {
        for (const name of names) this.setExport(name, namespace[name]);
      },
      { identifier: key },
    );
    moduleCache.set(key, synthetic);
    return synthetic;
  }
  const mod = new vm.SourceTextModule(result.code, {
    identifier: key,
    initializeImportMeta(meta: any) {
      meta.hot = hotContext(key);
      meta.url = result.fileUrl ?? `jundle:${encodeURIComponent(id)}`;
    },
    importModuleDynamically: async (specifier: string) => {
      const resolved = await rpc({
        type: "resolveModule",
        bundle,
        specifier,
        referrer: id,
        generation,
      });
      const target = await loadModule(resolved.id, resolved.version, resolved.generation);
      await linkAndEvaluate(target);
      return target;
    },
  });
  moduleCache.set(key, mod);
  return mod;
}

async function linker(specifier: string, referencingModule: vm.Module) {
  const referrer = parseModuleKey(referencingModule.identifier);
  const resolved = await rpc({
    type: "resolveModule",
    bundle,
    specifier,
    referrer: referrer.id,
    generation: referrer.generation,
  });
  return loadModule(resolved.id, resolved.version, resolved.generation);
}

// Concurrent link/evaluate of overlapping graphs (a static
// entry link racing a dynamic import of a shared module)
// must share one operation: vm throws "can not be resolved
// on module ... that is not linked" when a second link
// walks a graph whose modules are mid-link in the first.
const moduleLinking = new Map<string, Promise<void>>();
// Linking is serialized worker-wide: two roots sharing a
// dependency must not link concurrently, or vm walks a
// module that is mid-link in the other graph and throws.
// The lock covers only link(), never evaluate(), so a
// dynamic import during evaluation cannot deadlock on it.
let linkQueue: Promise<void> = Promise.resolve();

function linkSerialized(mod: vm.Module): Promise<void> {
  const run = linkQueue.then(async () => {
    if (mod.status === "unlinked") await mod.link(linker);
  });
  linkQueue = run.catch(() => {});
  return run;
}

function linkAndEvaluate(mod: vm.Module): Promise<void> {
  if (mod.status === "evaluated" || mod.status === "evaluating") {
    return Promise.resolve();
  }
  let linking = moduleLinking.get(mod.identifier);
  if (!linking) {
    linking = (async () => {
      await linkSerialized(mod);
      if (mod.status === "linked") await mod.evaluate();
    })().finally(() => {
      moduleLinking.delete(mod.identifier);
    });
    moduleLinking.set(mod.identifier, linking);
  }
  return linking;
}

async function evaluate(
  id: string,
  version: number,
  generation: number,
): Promise<Record<string, any>> {
  const mod = await loadModule(id, version, generation);
  try {
    await linkAndEvaluate(mod);
  } catch (error) {
    // A failed link/evaluation must not poison later imports
    // with a partially initialized namespace.
    for (const [key, cached] of moduleCache) {
      if (cached.status === "errored") moduleCache.delete(key);
    }
    throw error;
  }
  return mod.namespace as Record<string, any>;
}

const fetchControllers = new Map<
  number,
  { controller: AbortController; body: ReadableStreamDefaultController }
>();

parentPort!.on("message", async (message: any) => {
  if (message.type === "rpc-result") {
    const entry = pending.get(message.requestId);
    if (!entry) return;
    pending.delete(message.requestId);
    if (message.error) entry.reject(new Error(message.error));
    else entry.resolve(message.result);
    return;
  }
  if (message.type === "dispose-generation") {
    for (const [key, context] of hotContexts) {
      const parsed = parseModuleKey(key);
      if (parsed.generation !== message.generation) continue;
      for (const cb of context.dispose) {
        try {
          cb(context.data);
        } catch {
          // dispose errors do not block HMR
        }
      }
      hotContexts.delete(key);
    }
    for (const key of moduleCache.keys()) {
      if (parseModuleKey(key).generation === message.generation) {
        moduleCache.delete(key);
      }
    }
    return;
  }
  if (message.type === "fetch-chunk") {
    fetchControllers.get(message.requestId)?.body.enqueue(message.chunk);
    return;
  }
  if (message.type === "fetch-end") {
    try {
      fetchControllers.get(message.requestId)?.body.close();
    } catch {
      // already closed
    }
    return;
  }
  if (message.type === "fetch-abort") {
    fetchControllers.get(message.requestId)?.controller.abort();
    return;
  }
  if (message.type === "fetch") {
    const controller = new AbortController();
    let bodyController: ReadableStreamDefaultController | null = null;
    const hasBody = message.hasBody as boolean;
    const body = hasBody
      ? new ReadableStream({
          start(c) {
            bodyController = c;
          },
        })
      : undefined;
    fetchControllers.set(message.requestId, {
      controller,
      body: bodyController as unknown as ReadableStreamDefaultController,
    });
    try {
      const namespace = await evaluate(message.id, message.version, message.generation);
      const entry = namespace.default;
      const target = typeof entry === "function" ? entry : entry?.fetch?.bind(entry);
      if (typeof target !== "function") {
        throw new Error(
          `runner entry "${message.id}" must default-export a fetch handler or an object with fetch()`,
        );
      }
      const request = new Request(message.url, {
        method: message.method_ ?? "GET",
        headers: message.headers,
        body,
        signal: controller.signal,
        // @ts-expect-error duplex for streaming request bodies
        duplex: hasBody ? "half" : undefined,
      });
      const response: Response = await target(request);
      parentPort!.postMessage({
        type: "fetch-response",
        requestId: message.requestId,
        status: response.status,
        headers: [...response.headers.entries()],
      });
      if (response.body) {
        const reader = response.body.getReader();
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          parentPort!.postMessage({
            type: "fetch-response-chunk",
            requestId: message.requestId,
            chunk: value,
          });
        }
      }
      parentPort!.postMessage({ type: "fetch-response-end", requestId: message.requestId });
    } catch (error) {
      parentPort!.postMessage({
        type: "fetch-response-error",
        requestId: message.requestId,
        error: error instanceof Error ? error.stack : String(error),
      });
    } finally {
      fetchControllers.delete(message.requestId);
    }
  }
});
