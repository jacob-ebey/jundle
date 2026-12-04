// Public build() API, matching jundle-js's shape. The bundler core
// is Zig (wasm) over yuku as a library; this host provides
// loadFile/writeFile/runPluginHooks/createResolver/resolve.
import fs from "node:fs";
import path from "node:path";
import { ResolverFactory } from "oxc-resolver";

import type { BuildManifest, JundleConfig } from "./types.ts";

export type * from "./types.ts";

const wasmPath = new URL("../../zig-out/bin/jundle.wasm", import.meta.url);

export async function build(config: JundleConfig): Promise<{ manifest: BuildManifest }> {
  const root = config.root ?? process.cwd();
  const bytes = fs.readFileSync(wasmPath);
  const encoder = new TextEncoder();
  const decoder = new TextDecoder();
  let memory: WebAssembly.Memory;
  let allocFn: (len: number) => number;
  const readStr = (ptr: number, len: number) => decoder.decode(new Uint8Array(memory.buffer, ptr, len));
  const writeResult = (str: string, outLenPtr: number) => {
    const data = encoder.encode(str);
    const ptr = allocFn(data.length);
    new Uint8Array(memory.buffer).set(data, ptr);
    new DataView(memory.buffer).setUint32(outLenPtr, data.length, true);
    return ptr;
  };
  const resolvers = new Map<number, ResolverFactory>();
  let nextResolverId = 1;
  const plugins = (config.plugins ?? []).filter(Boolean);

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
      runPluginHooks(ptr: number, len: number, payloadPtr: number, payloadLen: number, outLen: number) {
        const hook = readStr(ptr, len);
        const payload = readStr(payloadPtr, payloadLen);
        if (hook === "transform") {
          const nl = payload.indexOf("\n");
          let source = payload.slice(nl + 1);
          let changed = false;
          for (const plugin of plugins) {
            const result = (plugin as { transformSource?: (path: string, source: string) => string | null }).transformSource?.(payload.slice(0, nl), source);
            if (result != null && result !== source) {
              source = result;
              changed = true;
            }
          }
          return changed ? writeResult(source, outLen) : 0;
        }
        return 0;
      },
      createResolver(ptr: number, len: number) {
        const options = JSON.parse(readStr(ptr, len));
        const id = nextResolverId++;
        resolvers.set(id, new ResolverFactory(options));
        return id;
      },
      resolve(id: number, specPtr: number, specLen: number, importerPtr: number, importerLen: number, outLen: number) {
        const spec = readStr(specPtr, specLen);
        const importer = readStr(importerPtr, importerLen);
        const dir = path.dirname(path.resolve(root, importer));
        const result = resolvers.get(id)!.sync(dir, spec);
        if (!result.path) {
          if (process.env.JUNDLE_DEBUG) console.error("resolve miss:", spec, "from", importer, result.error ?? "");
          return 0;
        }
        return writeResult(path.relative(root, result.path), outLen);
      },
    },
  });
  memory = instance.exports.memory as WebAssembly.Memory;
  allocFn = instance.exports.alloc as (len: number) => number;

  const manifest: BuildManifest = { bundles: {} };
  for (const [bundleName, bundle] of Object.entries(config.bundles ?? {})) {
    const outDir = bundle.outDir ?? `dist/${bundleName}`;
    manifest.bundles[bundleName] = { outDir, chunks: [], clientChunksByServerEntry: {} };
    for (const entry of bundle.entries ?? []) {
      const request = typeof entry === "string" ? entry : entry.request;
      const entryPath = path.relative(root, path.resolve(root, request));
      const outName = path.basename(request).replace(/\.[^.]+$/, ".js");
      const outPath = path.join(outDir, outName);
      const entryBytes = encoder.encode(entryPath);
      const outBytes = encoder.encode(outPath);
      const entryPtr = allocFn(entryBytes.length);
      new Uint8Array(memory.buffer).set(entryBytes, entryPtr);
      const outPtr = allocFn(outBytes.length);
      new Uint8Array(memory.buffer).set(outBytes, outPtr);
      const count = (instance.exports.build as (...args: number[]) => number)(entryPtr, entryBytes.length, outPtr, outBytes.length);
      if (count < 0) {
        throw new Error(`jundle-zig build failed for bundle "${bundleName}" entry "${request}" (code ${count})`);
      }
      manifest.bundles[bundleName].chunks.push({
        id: outName,
        name: outName,
        file: outName,
        mapFile: null,
        modules: [],
        staticDeps: [],
        dynamicDeps: [],
        isEntry: true,
        isSplitPoint: false,
        clientEntryPoints: [],
      });
    }
  }
  return { manifest };
}
