// Public build() API, matching jundle-js's shape. The bundler core
// is Zig (wasm) over yuku as a library; this host provides
// loadFile/writeFile/runPluginHooks/createResolver/resolve.
//
// Config crosses to Zig once as JSON (serializeConfig below):
// bundles as an insertion-ordered array, environments likewise,
// plugins by name + JSON options. Manifest JSON crosses back.
// Everything else is short strings: paths, specifiers, sources.
import fs from "node:fs";
import path from "node:path";
import { ResolverFactory } from "oxc-resolver";

import type { BuildManifest, JundleConfig, JundlePlugin } from "./types.ts";

export type * from "./types.ts";

const wasmPath = new URL("../../zig-out/bin/jundle.wasm", import.meta.url);

type SerializedResolution = {
  conditions?: string[];
  externals?: (string | { regex: string; flags: string })[];
  context?: string;
};

function serializeResolution(
  resolution: { conditions?: string[]; externals?: (string | RegExp)[]; context?: string } | undefined,
): SerializedResolution | undefined {
  if (!resolution) return undefined;
  return {
    conditions: resolution.conditions,
    externals: resolution.externals?.map((external) =>
      typeof external === "string" ? external : { regex: external.source, flags: external.flags },
    ),
    context: resolution.context,
  };
}

/**
 * Serialize the user config for the Zig core. Plugin config hooks
 * run here first (they may replace the config); built-in plugins
 * cross by name/options and run in Zig. Function-valued options
 * (chunkFileNames, moduleSideEffects) cannot cross and are
 * rejected loudly rather than silently dropped.
 */
async function serializeConfig(config: JundleConfig): Promise<string> {
  let resolved = config;
  const plugins = (resolved.plugins ?? []).filter(
    (plugin): plugin is JundlePlugin => typeof plugin === "object" && plugin !== null,
  );
  for (const plugin of plugins) {
    resolved = (await plugin.config?.(resolved)) || resolved;
  }
  if (resolved.output?.chunkFileNames) {
    throw new Error("output.chunkFileNames is not supported by the Zig core yet.");
  }
  if (typeof resolved.treeshake === "object" && typeof resolved.treeshake.moduleSideEffects === "function") {
    throw new Error("treeshake.moduleSideEffects function is not supported by the Zig core yet.");
  }
  return JSON.stringify({
    clientBundle: resolved.clientBundle,
    serverBundle: resolved.serverBundle,
    treeshake: resolved.treeshake !== false,
    moduleSideEffects:
      typeof resolved.treeshake === "object" &&
      typeof resolved.treeshake.moduleSideEffects === "boolean"
        ? resolved.treeshake.moduleSideEffects
        : undefined,
    output: {
      dir: resolved.output?.dir,
      sourceMaps: resolved.output?.sourceMaps,
    },
    bundles: Object.entries(resolved.bundles ?? {}).map(([name, bundle]) => ({
      name,
      platform: bundle.platform,
      entries: (bundle.entries ?? []).map((entry) =>
        typeof entry === "string" ? { request: entry } : entry,
      ),
      graph: {
        resolution: serializeResolution(bundle.graph?.resolution),
        environments: Object.entries(bundle.graph?.environments ?? {}).map(
          ([envName, resolution]) => ({ name: envName, ...serializeResolution(resolution) }),
        ),
      },
      define: bundle.define,
      outDir: bundle.outDir,
      sourceMaps: bundle.sourceMaps,
    })),
    plugins: plugins.map((plugin) => ({
      name: plugin.name,
      options: (plugin as { options?: unknown }).options ?? {},
    })),
  });
}

function detectModuleType(file: string): string {
  if (file.endsWith(".cjs") || file.endsWith(".cts")) return "commonjs";
  if (file.endsWith(".mjs") || file.endsWith(".mts")) return "module";
  if (file.endsWith(".json")) return "json";
  if (file.endsWith(".wasm")) return "wasm";
  if (file.endsWith(".node")) return "addon";
  if (file.endsWith(".js") || file.endsWith(".jsx")) {
    let dir = path.dirname(file);
    for (;;) {
      try {
        const pkg = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8")) as {
          type?: string;
        };
        return pkg.type === "module" ? "module" : "commonjs";
      } catch {
        const parent = path.dirname(dir);
        if (parent === dir) return "commonjs";
        dir = parent;
      }
    }
  }
  return "module";
}

export async function build(config: JundleConfig): Promise<{ manifest: BuildManifest }> {
  const root = config.root ?? process.cwd();
  const bytes = fs.readFileSync(wasmPath);
  const encoder = new TextEncoder();
  const decoder = new TextDecoder();
  let memory: WebAssembly.Memory;
  let allocFn: (len: number) => number;
  const readStr = (ptr: number, len: number) =>
    decoder.decode(new Uint8Array(memory.buffer, ptr, len));
  const writeResult = (str: string, outLenPtr: number) => {
    const data = encoder.encode(str);
    const ptr = allocFn(data.length);
    new Uint8Array(memory.buffer).set(data, ptr);
    new DataView(memory.buffer).setUint32(outLenPtr, data.length, true);
    return ptr;
  };
  const resolvers = new Map<string, { id: number; factory: ResolverFactory }>();
  const resolversById = new Map<number, ResolverFactory>();
  let nextResolverId = 1;
  const plugins = (config.plugins ?? []).filter(
    (plugin): plugin is JundlePlugin => typeof plugin === "object" && plugin !== null,
  );
  const builtinNames = new Set(["jundle:cjs-to-esm", "jundle:react"]);

  const { instance } = await WebAssembly.instantiate(bytes, {
    host: {
      loadFile(ptr: number, len: number, outLen: number) {
        const p = readStr(ptr, len);
        try {
          return writeResult(fs.readFileSync(path.resolve(root, p), "utf8"), outLen);
        } catch {
          if (process.env.JUNDLE_DEBUG) console.error("loadFile miss:", p);
          return 0;
        }
      },
      writeFile(ptr: number, len: number, dataPtr: number, dataLen: number) {
        const p = readStr(ptr, len);
        const data = readStr(dataPtr, dataLen);
        const dest = path.resolve(root, p);
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        fs.writeFileSync(dest, data);
      },
      // Plugin hooks are synchronous from Zig's perspective; async
      // plugin hooks cannot cross this boundary yet.
      runPluginHooks(ptr: number, len: number, payloadPtr: number, payloadLen: number, outLen: number) {
        const hook = readStr(ptr, len);
        const payload = readStr(payloadPtr, payloadLen);
        const userPlugins = plugins.filter((plugin) => !builtinNames.has(plugin.name));
        if (hook === "resolve") {
          const args = JSON.parse(payload) as { request: string; importer?: string };
          for (const plugin of userPlugins) {
            const result = plugin.resolve?.(args.request, args.importer || undefined);
            if (result && !(result instanceof Promise)) {
              return writeResult(
                JSON.stringify({
                  ...result,
                  id: result.external ? result.id : path.relative(root, result.id),
                }),
                outLen,
              );
            }
          }
          return 0;
        }
        if (hook === "load") {
          const args = JSON.parse(payload) as { id: string; moduleType?: string };
          for (const plugin of userPlugins) {
            const result = plugin.load?.(
              path.resolve(root, args.id),
              args.moduleType as never,
            ) as unknown;
            if (result && !(result instanceof Promise)) {
              const load = result as { content: string | Uint8Array; moduleType: string };
              return writeResult(
                JSON.stringify({
                  content:
                    typeof load.content === "string"
                      ? load.content
                      : decoder.decode(load.content),
                  moduleType: load.moduleType,
                }),
                outLen,
              );
            }
          }
          return 0;
        }
        if (hook === "transform") {
          const nl = payload.indexOf("\n");
          const args = JSON.parse(payload.slice(0, nl)) as {
            id: string;
            moduleType: string;
            environment: string | null;
            bundleName: string;
          };
          let source = payload.slice(nl + 1);
          let changed = false;
          for (const plugin of userPlugins) {
            const transformSource = (
              plugin as {
                transformSource?: (path: string, source: string) => string | null;
              }
            ).transformSource;
            const result = transformSource?.(args.id, source);
            if (result != null && result !== source) {
              source = result;
              changed = true;
            }
          }
          return changed ? writeResult(source, outLen) : 0;
        }
        if (hook === "moduleSideEffects") {
          const args = JSON.parse(payload) as { id: string };
          for (const plugin of userPlugins) {
            const result = plugin.moduleSideEffects?.(path.resolve(root, args.id));
            if (result !== null && result !== undefined && !(result instanceof Promise)) {
              return writeResult(JSON.stringify(result), outLen);
            }
          }
          return 0;
        }
        return 0;
      },
      createResolver(ptr: number, len: number) {
        const optionsJson = readStr(ptr, len);
        const existing = resolvers.get(optionsJson);
        if (existing) return existing.id;
        const options = JSON.parse(optionsJson) as { conditionNames?: string[] };
        const factory = new ResolverFactory({
          conditionNames: options.conditionNames,
          moduleType: true,
          tsconfig: "auto",
        } as never);
        const id = nextResolverId++;
        resolvers.set(optionsJson, { id, factory });
        resolversById.set(id, factory);
        return id;
      },
      resolve(
        id: number,
        specPtr: number,
        specLen: number,
        importerPtr: number,
        importerLen: number,
        outLen: number,
      ) {
        const spec = readStr(specPtr, specLen);
        const importer = readStr(importerPtr, importerLen);
        const dir = importer ? path.dirname(path.resolve(root, importer)) : root;
        const result = resolversById.get(id)!.sync(dir, spec);
        if (!result.path) {
          if (process.env.JUNDLE_DEBUG) {
            console.error("resolve miss:", spec, "from", importer, result.error ?? "");
          }
          return 0;
        }
        const moduleType =
          (result as { moduleType?: string }).moduleType ?? detectModuleType(result.path);
        return writeResult(`${moduleType}\t${path.relative(root, result.path)}`, outLen);
      },
    },
  });
  memory = instance.exports.memory as WebAssembly.Memory;
  allocFn = instance.exports.alloc as (len: number) => number;

  const configJson = encoder.encode(await serializeConfig(config));
  const configPtr = allocFn(configJson.length);
  new Uint8Array(memory.buffer).set(configJson, configPtr);
  const outLenPtr = allocFn(4);
  const buildFn = instance.exports.build as (
    ptr: number,
    len: number,
    outLen: number,
  ) => number;
  const manifestPtr = buildFn(configPtr, configJson.length, outLenPtr);
  if (!manifestPtr) {
    const lastError = instance.exports.lastError as (outLen: number) => number;
    const errorPtr = lastError(outLenPtr);
    const errorLen = new DataView(memory.buffer).getUint32(outLenPtr, true);
    throw new Error(readStr(errorPtr, errorLen) || "jundle-zig build failed");
  }
  const manifestLen = new DataView(memory.buffer).getUint32(outLenPtr, true);
  const manifest = JSON.parse(readStr(manifestPtr, manifestLen)) as BuildManifest;
  return { manifest };
}
