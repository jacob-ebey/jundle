// Determinism proof through the public build() API: the same
// project built repeatedly, and with 1 vs 8 threads, must emit
// byte-identical files and an identical manifest. The graph
// exercises CSS + CSS modules, client/server entries, namespace
// imports (emit-time claims), and enough modules that parallel
// scheduling actually varies. Minification is on by default,
// so mangled names and minified CSS are covered too.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

import { build } from "../packages/jundle/dist/node/mod.js";
import { cjsToEsm } from "../packages/jundle/dist/node/plugins/cjs-to-esm.js";
import { react } from "../packages/jundle/dist/node/plugins/react.js";

function makeProject(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-determinism-test-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const files = {
    "package.json": '{"type":"module"}',
    "src/server.js":
      'import "./browser.js";\n' +
      'import "./global.css";\n' +
      'import { Page } from "./page.js";\n' +
      "export { Page };\n",
    "src/browser.js":
      '"use client-entry";\nimport { Counter } from "./counter.js";\nexport { Counter };\n',
    "src/global.css": "html { color: darkblue; }\n",
    "src/page.js":
      '"use server-entry";\n' +
      'import "./page.css";\n' +
      'import { Counter } from "./counter.js";\n' +
      'import * as shared from "./shared.js";\n' +
      "export function Page() { return [Counter, shared]; }\n",
    "src/page.css": ".page { color: black; }\n",
    "src/counter.js":
      '"use client";\n' +
      'import * as styles from "./counter.module.css";\n' +
      'import * as shared from "./shared.js";\n' +
      "export function Counter() { return [styles.box, shared]; }\n",
    "src/counter.module.css": ".box { color: red; }\n.button { color: blue; }\n",
    "src/shared.js": 'export const shared = "shared";\n',
    "node_modules/react/package.json":
      '{"name":"react","type":"module","exports":{".":"./index.js","./jsx-runtime":"./jsx-runtime.js"}}',
    "node_modules/react/index.js":
      "export const createElement = (type, props, ...children) => ({ type, props, children });\n",
    "node_modules/react/jsx-runtime.js":
      "export function jsx(type, props) { return { type, props }; }\n" +
      "export const jsxs = jsx;\n" +
      'export const Fragment = "fragment";\n',
    "node_modules/react-dom/package.json":
      '{"name":"react-dom","type":"module","exports":{".":"./index.js"}}',
    "node_modules/react-dom/index.js":
      "export function preinit() {}\n" +
      "export function preload() {}\n" +
      "export function preinitModule() {}\n" +
      "export function preloadModule() {}\n",
    "node_modules/react-server-dom-jundle/package.json":
      '{"name":"react-server-dom-jundle","type":"module","exports":{".":"./index.js","./server":"./server.js","./client":"./client.js"}}',
    "node_modules/react-server-dom-jundle/index.js": "export {};\n",
    "node_modules/react-server-dom-jundle/server.js":
      "export function registerClientReference(ref, id, name) { ref.$$id = id + '#' + name; return ref; }\n" +
      "export function createClientModuleProxy(id) { return { $$proxy: id }; }\n" +
      "export function registerServerReference(fn, id, name) { fn.$$id = id + '#' + name; return fn; }\n" +
      'export function getNonceRef() { return { nonce: "test-nonce" }; }\n',
    "node_modules/react-server-dom-jundle/client.js":
      "export function createServerReference(id) { const f = async () => id; f.$$id = id; return f; }\n" +
      'export function useNonce() { return "test-nonce"; }\n' +
      "export function setCallServer() {}\n",
  };
  // A wide fan of modules with colliding local names and
  // namespace imports, so naming/claim order is exercised.
  for (let i = 0; i < 120; i++) {
    files[`src/mod${i}.js`] =
      `import * as ns from "./shared.js";\n` +
      `import "./mod${i}.css";\n` +
      `const value = ${i};\n` +
      `export function use${i}() { return [value, ns]; }\n`;
    files[`src/mod${i}.css`] = `.mod${i} { z-index: ${i}; }\n`;
  }
  files["src/page.js"] += Array.from(
    { length: 120 },
    (_, i) => `import { use${i} } from "./mod${i}.js";\n`,
  ).join("");
  files["src/page.js"] +=
    `export const uses = [${Array.from({ length: 120 }, (_, i) => `use${i}`).join(", ")}];\n`;
  for (const [file, contents] of Object.entries(files)) {
    const dest = path.join(root, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  }
  return root;
}

function snapshot(root, result) {
  const files = {};
  for (const bundle of Object.values(result.manifest.bundles)) {
    const outDir = path.join(root, bundle.outDir);
    const walk = (dir) => {
      for (const entry of fs
        .readdirSync(dir, { withFileTypes: true })
        .sort((a, b) => a.name.localeCompare(b.name))) {
        const full = path.join(dir, entry.name);
        if (entry.isDirectory()) walk(full);
        else files[path.relative(root, full)] = fs.readFileSync(full);
      }
    };
    walk(outDir);
  }
  return { manifest: JSON.stringify(result.manifest), files };
}

async function buildWithThreads(root, threads) {
  const previous = process.env.JUNDLE_THREADS;
  process.env.JUNDLE_THREADS = String(threads);
  try {
    return await build({
      root,
      clientBundle: "browser",
      serverBundle: "node",
      bundles: {
        browser: { graph: { resolution: { context: "react-client" } } },
        node: {
          entries: ["./src/server.js"],
          graph: {
            resolution: { conditions: ["react-server", "..."], context: "react-server" },
            environments: { "react-client": { context: "react-client" } },
          },
        },
      },
      plugins: [cjsToEsm(), react()],
    });
  } finally {
    if (previous === undefined) delete process.env.JUNDLE_THREADS;
    else process.env.JUNDLE_THREADS = previous;
  }
}

test("repeated builds and 1 vs 8 threads emit byte-identical output", async (t) => {
  // Arrange
  const root = makeProject(t);

  // Act
  const first = snapshot(root, await buildWithThreads(root, 8));
  const second = snapshot(root, await buildWithThreads(root, 8));
  const single = snapshot(root, await buildWithThreads(root, 1));
  const singleAgain = snapshot(root, await buildWithThreads(root, 1));

  // Assert
  assert.deepEqual(second, first);
  assert.deepEqual(single, first);
  assert.deepEqual(singleAgain, first);
});
