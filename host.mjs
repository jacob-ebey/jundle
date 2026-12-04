import fs from "node:fs";
import path from "node:path";
import { ResolverFactory } from "oxc-resolver";

const root = new URL("./fixture/", import.meta.url).pathname;
const bytes = fs.readFileSync(new URL("./packages/jundle/zig-out/bin/jundle.wasm", import.meta.url));

let memory;
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const readStr = (ptr, len) => decoder.decode(new Uint8Array(memory.buffer, ptr, len));
let allocFn;
const writeResult = (str, outLenPtr) => {
  const data = encoder.encode(str);
  const ptr = allocFn(data.length);
  new Uint8Array(memory.buffer).set(data, ptr);
  new DataView(memory.buffer).setUint32(outLenPtr, data.length, true);
  return ptr;
};

const plugins = [
  {
    name: "banner-transform",
    transform(path_, source) {
      return source.replaceAll("__VERSION__", '"1.0.0"');
    },
  },
];

const resolvers = new Map();
let nextResolverId = 1;

const { instance } = await WebAssembly.instantiate(bytes, {
  host: {
    createResolver(ptr, len) {
      const options = JSON.parse(readStr(ptr, len));
      const id = nextResolverId++;
      resolvers.set(id, new ResolverFactory(options));
      return id;
    },
    resolve(id, specPtr, specLen, importerPtr, importerLen, outLen) {
      const spec = readStr(specPtr, specLen);
      const importer = readStr(importerPtr, importerLen);
      const dir = path.dirname(path.join(root, importer));
      const result = resolvers.get(id).sync(dir, spec);
      if (!result.path) return 0;
      return writeResult(path.relative(root, result.path), outLen);
    },
    loadFile(ptr, len, outLen) {
      const p = readStr(ptr, len);
      try {
        return writeResult(fs.readFileSync(path.join(root, p), "utf8"), outLen);
      } catch {
        return 0;
      }
    },
    writeFile(ptr, len, dataPtr, dataLen) {
      const p = readStr(ptr, len);
      const data = readStr(dataPtr, dataLen);
      fs.mkdirSync(path.dirname(path.join(root, p)), { recursive: true });
      fs.writeFileSync(path.join(root, p), data);
      console.log("wrote", p, data.length, "bytes");
    },
    runPluginHooks(ptr, len, payloadPtr, payloadLen, outLen) {
      const hook = readStr(ptr, len);
      const payload = readStr(payloadPtr, payloadLen);
      if (hook === "transform") {
        const nl = payload.indexOf("\n");
        let source = payload.slice(nl + 1);
        let changed = false;
        for (const plugin of plugins) {
          const result = plugin.transform?.(payload.slice(0, nl), source);
          if (result != null && result !== source) { source = result; changed = true; }
        }
        return changed ? writeResult(source, outLen) : 0;
      }
      return 0;
    },
  },
});
memory = instance.exports.memory;
allocFn = instance.exports.alloc;

const entry = encoder.encode("src/main.js");
const out = encoder.encode("dist/bundle.js");
const entryPtr = allocFn(entry.length);
new Uint8Array(memory.buffer).set(entry, entryPtr);
const outPtr = allocFn(out.length);
new Uint8Array(memory.buffer).set(out, outPtr);
const count = instance.exports.build(entryPtr, entry.length, outPtr, out.length);
console.log("modules:", count);
