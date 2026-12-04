// Public build() API, matching jundle-js's shape. The bundler core
// is Zig (wasm) over yuku as a library; this host provides
// loadFile/writeFile/runPluginHooks/createResolver/resolve.
import fs from "node:fs";
import path from "node:path";
import { ResolverFactory } from "oxc-resolver";

const wasmPath = new URL("../../../zig-out/bin/jundle.wasm", import.meta.url);

export async function build(config) {
  const root = config.root ?? process.cwd();
  const bytes = fs.readFileSync(wasmPath);
  const encoder = new TextEncoder();
  const decoder = new TextDecoder();
  let memory;
  let allocFn;
  const readStr = (ptr, len) => decoder.decode(new Uint8Array(memory.buffer, ptr, len));
  const writeResult = (str, outLenPtr) => {
    const data = encoder.encode(str);
    const ptr = allocFn(data.length);
    new Uint8Array(memory.buffer).set(data, ptr);
    new DataView(memory.buffer).setUint32(outLenPtr, data.length, true);
    return ptr;
  };
  const resolvers = new Map();
  let nextResolverId = 1;
  const plugins = (config.plugins ?? []).filter(Boolean);

  const { instance } = await WebAssembly.instantiate(bytes, {
    host: {
      loadFile(ptr, len, outLen) {
        const p = readStr(ptr, len);
        try {
          return writeResult(fs.readFileSync(path.resolve(root, p), "utf8"), outLen);
        } catch {
          if (process.env.JUNDLE_DEBUG) console.error("loadFile miss:", p);
          return 0;
        }
      },
      writeFile(ptr, len, dataPtr, dataLen) {
        const p = readStr(ptr, len);
        const data = readStr(dataPtr, dataLen);
        const dest = path.resolve(root, p);
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        fs.writeFileSync(dest, data);
      },
      runPluginHooks(ptr, len, payloadPtr, payloadLen, outLen) {
        const hook = readStr(ptr, len);
        const payload = readStr(payloadPtr, payloadLen);
        if (hook === "transform") {
          const nl = payload.indexOf("\n");
          let source = payload.slice(nl + 1);
          let changed = false;
          for (const plugin of plugins) {
            const result = plugin.transformSource?.(payload.slice(0, nl), source);
            if (result != null && result !== source) {
              source = result;
              changed = true;
            }
          }
          return changed ? writeResult(source, outLen) : 0;
        }
        return 0;
      },
      createResolver(ptr, len) {
        const options = JSON.parse(readStr(ptr, len));
        const id = nextResolverId++;
        resolvers.set(id, new ResolverFactory(options));
        return id;
      },
      resolve(id, specPtr, specLen, importerPtr, importerLen, outLen) {
        const spec = readStr(specPtr, specLen);
        const importer = readStr(importerPtr, importerLen);
        const dir = path.dirname(path.resolve(root, importer));
        const result = resolvers.get(id).sync(dir, spec);
        if (!result.path) {
          if (process.env.JUNDLE_DEBUG) console.error("resolve miss:", spec, "from", importer, result.error ?? "");
          return 0;
        }
        return writeResult(path.relative(root, result.path), outLen);
      },
    },
  });
  memory = instance.exports.memory;
  allocFn = instance.exports.alloc;

  const manifest = { bundles: {} };
  for (const [bundleName, bundle] of Object.entries(config.bundles ?? {})) {
    const outDir = bundle.outDir ?? `dist/${bundleName}`;
    manifest.bundles[bundleName] = { outDir, chunks: [] };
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
      const count = instance.exports.build(entryPtr, entryBytes.length, outPtr, outBytes.length);
      if (count < 0) {
        throw new Error(`jundle-zig build failed for bundle "${bundleName}" entry "${request}" (code ${count})`);
      }
      manifest.bundles[bundleName].chunks.push({ file: outName, modules: [], isEntry: true });
    }
  }
  return { manifest };
}
