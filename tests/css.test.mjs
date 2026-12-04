// Behavior tests for CSS support through the public build() API:
// emitted assets and manifest entries are read back, and emitted
// bundles are executed. Run with `pnpm test` from the repo root.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

import { build } from "../packages/jundle/dist/node/mod.js";
import { cjsToEsm } from "../packages/jundle/dist/node/plugins/cjs-to-esm.js";
import { react } from "../packages/jundle/dist/node/plugins/react.js";

function makeProject(t, files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-css-test-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, "package.json"), '{"type":"module"}');
  for (const [file, contents] of Object.entries(files)) {
    const dest = path.join(root, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  }
  return root;
}

function buildMain(root, extra = {}) {
  return build({
    root,
    bundles: { main: { entries: ["./src/index.js"], platform: "node" } },
    ...extra,
  });
}

function bundleManifest(result, bundle = "main") {
  return result.manifest.bundles[bundle];
}

function readAsset(root, result, asset, bundle = "main") {
  return fs.readFileSync(path.join(root, bundleManifest(result, bundle).outDir, asset.file), "utf8");
}

function importEntry(root, result, bundle = "main") {
  const manifest = bundleManifest(result, bundle);
  const entry = manifest.chunks.find((chunk) => chunk.isEntry);
  return import(pathToFileURL(path.join(root, manifest.outDir, entry.file)).href);
}

test("bare CSS import emits a fingerprinted asset listed in the manifest", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./example.css";\nexport const out = "ran";\n',
    "src/example.css": ".example { color: red; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const assets = bundleManifest(result).cssAssets;

  // Assert
  assert.equal(entry.out, "ran");
  assert.equal(assets.length, 1);
  assert.match(assets[0].file, /^example-[0-9a-f]+\.css$/);
  assert.match(readAsset(root, result, assets[0]), /\.example \{ color: red; \}/);
});

test("bare package CSS import resolves through the package style field", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "css-pkg";\nexport const out = "ran";\n',
    "node_modules/css-pkg/package.json": '{"name":"css-pkg","style":"./index.css"}',
    "node_modules/css-pkg/index.css": ".pkg { color: green; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const assets = bundleManifest(result).cssAssets;

  // Assert
  assert.equal(entry.out, "ran");
  assert.equal(assets.length, 1);
  assert.match(readAsset(root, result, assets[0]), /\.pkg \{ color: green; \}/);
});

test("CSS module namespace import exposes scoped class names", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import * as styles from "./styles.module.css";\nexport const out = styles;\n',
    "src/styles.module.css": ".box { color: red; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert
  assert.deepEqual(Object.keys(entry.out), ["box"]);
  assert.match(entry.out.box, /^box_[0-9a-f]+$/);
  assert.ok(css.includes(`.${entry.out.box} { color: red; }`));
});

test("CSS module named import exposes the scoped class name", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { className } from "./styles.module.css";\nexport const out = className;\n',
    "src/styles.module.css": ".className { color: blue; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert
  assert.match(entry.out, /^className_[0-9a-f]+$/);
  assert.ok(css.includes(`.${entry.out} { color: blue; }`));
});

test("CSS modules have no default export", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import styles from "./styles.module.css";\nexport const out = styles;\n',
    "src/styles.module.css": ".box { color: red; }\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root), /default/);
});

test("plugin transform returning CSS continues to extraction and scoping", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { box, extra } from "./styles.module.css";\nexport const out = [box, extra];\n',
    "src/styles.module.css": ".box { color: red; }\n",
  });
  const seen = [];
  const plugin = {
    name: "css-recolor",
    transform(moduleType, content) {
      seen.push(moduleType);
      if (moduleType !== "css") return null;
      return {
        content: String(content).replace("red", "blue") + ".extra { color: green; }\n",
        moduleType: "css",
      };
    },
  };

  // Act
  const result = await buildMain(root, { plugins: [plugin] });
  const entry = await importEntry(root, result);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert
  assert.ok(seen.includes("css"));
  assert.ok(css.includes(`.${entry.out[0]} { color: blue; }`));
  assert.ok(css.includes(`.${entry.out[1]} { color: green; }`));
});

test("plugin transform returning a module takes over the CSS module", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "./styles.css";\nexport const out = value;\n',
    "src/styles.css": ".box { color: red; }\n",
  });
  const plugin = {
    name: "css-to-js",
    transform(moduleType) {
      if (moduleType !== "css") return null;
      return { content: 'export const value = "taken-over";\n', moduleType: "module" };
    },
  };

  // Act
  const result = await buildMain(root, { plugins: [plugin] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "taken-over");
  assert.deepEqual(bundleManifest(result).cssAssets, []);
});

test("@import is resolved and inlined before the importing rules", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./main.css";\nexport const out = "ran";\n',
    "src/main.css": '@import "./base.css";\n.main { color: red; }\n',
    "src/base.css": ".base { color: blue; }\n",
  });

  // Act
  const result = await buildMain(root);
  const assets = bundleManifest(result).cssAssets;
  const main = assets.find((asset) => asset.id.includes("src/main.css"));
  const css = readAsset(root, result, main);

  // Assert
  assert.equal(main.modules.length, 2);
  assert.ok(css.indexOf(".base") < css.indexOf(".main"));
  assert.ok(!css.includes("@import"));
});

test("local url() references emit a fingerprinted asset and are rewritten", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./main.css";\nexport const out = "ran";\n',
    "src/main.css": '.box { background: url("./dot.png"); }\n',
    "src/dot.png": "PNGDATA",
  });

  // Act
  const result = await buildMain(root);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);
  const match = css.match(/url\("\.\/(dot-[0-9a-f]+\.png)"\)/);

  // Assert
  assert.ok(match, css);
  const emitted = fs.readFileSync(
    path.join(root, bundleManifest(result).outDir, match[1]),
    "utf8",
  );
  assert.equal(emitted, "PNGDATA");
});

test("external url() references are left untouched", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./main.css";\nexport const out = "ran";\n',
    "src/main.css":
      '.a { background: url("https://example.com/a.png"); }\n' +
      '.b { background: url(data:image/png;base64,AAAA); }\n' +
      '.c { background: url(//example.com/c.png); }\n',
  });

  // Act
  const result = await buildMain(root);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert
  assert.ok(css.includes('url("https://example.com/a.png")'));
  assert.ok(css.includes("url(data:image/png;base64,AAAA)"));
  assert.ok(css.includes("url(//example.com/c.png)"));
});

test("manifest lists CSS assets per entry in DFS import order", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./a.css";\nimport "./b.css";\nexport const out = "ran";\n',
    "src/a.css": ".a { color: red; }\n",
    "src/b.css": ".b { color: blue; }\n",
  });

  // Act
  const result = await buildMain(root);
  const manifest = bundleManifest(result);
  const entryKey = Object.keys(manifest.cssAssetsByEntry).find((key) =>
    key.includes("src/index.js"),
  );
  const byId = new Map(manifest.cssAssets.map((asset) => [asset.id, asset]));
  const ordered = manifest.cssAssetsByEntry[entryKey].map((id) =>
    readAsset(root, result, byId.get(id)),
  );

  // Assert
  assert.match(ordered[0], /\.a \{/);
  assert.match(ordered[1], /\.b \{/);
});

test("React style preinit runs on server-entry and client transforms", async (t) => {
  // Arrange: stub runtime packages recording style preinit calls.
  const root = makeProject(t, {
    "src/page.js":
      '"use server-entry";\n' +
      'import "./page.css";\n' +
      'import { Counter } from "./counter.js";\n' +
      "export function Page() { return Counter; }\n",
    "src/page.css": "html { color: darkblue; }\n",
    "src/counter.js":
      '"use client";\n' +
      'import { box } from "./counter.module.css";\n' +
      "export function Counter() { return box; }\n",
    "src/counter.module.css": ".box { color: red; }\n",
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
      "export function preinit(href, options) {\n" +
      "  if (options?.as === 'style') (globalThis.__jundleStyles ??= []).push([href, options.precedence, options.nonce]);\n" +
      "}\n" +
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
  });
  globalThis.__jundleStyles = [];
  t.after(() => delete globalThis.__jundleStyles);

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: { graph: { resolution: { context: "react-client" } } },
      node: {
        entries: ["./src/page.js"],
        graph: {
          resolution: { conditions: ["react-server", "..."], context: "react-server" },
          environments: { "react-client": { context: "react-client" } },
        },
      },
    },
    plugins: [cjsToEsm(), react()],
  });
  const server = await importEntry(root, result, "node");
  server.Page();
  const serverCalls = [...globalThis.__jundleStyles];

  globalThis.__jundleStyles = [];
  const browser = bundleManifest(result, "browser");
  const counterChunk = browser.chunks.find((chunk) =>
    chunk.modules.some((module) => module.includes("src/counter.js")),
  );
  const client = await import(
    pathToFileURL(path.join(root, browser.outDir, counterChunk.file)).href
  );
  const className = client.Counter();
  const clientCalls = [...globalThis.__jundleStyles];

  globalThis.__jundleStyles = [];
  const node = bundleManifest(result, "node");
  const ssrChunk = node.chunks.find((chunk) =>
    chunk.modules.some((module) => module.includes("src/counter.js")),
  );
  const ssr = await import(pathToFileURL(path.join(root, node.outDir, ssrChunk.file)).href);
  ssr.Counter();
  const ssrCalls = [...globalThis.__jundleStyles];

  // Assert: the server entry preinits every stylesheet the
  // page needs; the client component preinits its own, in
  // both its client-bundle and SSR copies. All at precedence
  // "default"; assets live in the client bundle.
  const assetFiles = browser.cssAssets.map((asset) => `/${asset.file}`).sort();
  assert.equal(assetFiles.length, 2);
  assert.deepEqual(serverCalls.map(([href]) => href).sort(), assetFiles);
  assert.ok(serverCalls.every(([, precedence]) => precedence === "default"));
  const counterAsset = `/${browser.cssAssets.find((asset) => asset.id.includes("counter.module.css")).file}`;
  assert.deepEqual(clientCalls.map(([href]) => href), [counterAsset]);
  assert.ok(clientCalls.every(([, precedence]) => precedence === "default"));
  assert.deepEqual(ssrCalls.map(([href]) => href), [counterAsset]);
  assert.ok(ssrCalls.every(([, precedence]) => precedence === "default"));
  const counterCss = readAsset(
    root,
    result,
    browser.cssAssets.find((asset) => asset.id.includes("counter.module.css")),
    "browser",
  );
  assert.ok(counterCss.includes(`.${className} { color: red; }`));
  const byServerEntry = bundleManifest(result, "node").cssAssetsByServerEntry;
  const serverEntryKey = Object.keys(byServerEntry).find((key) => key.includes("src/page.js"));
  assert.equal(byServerEntry[serverEntryKey].length, 2);
});

test("CSS directly imported beside a server entry belongs to that server entry", async (t) => {
  // Arrange: server.js directly imports a client entry, plain
  // CSS, a CSS module, and the server entry — like the fixture's
  // server.tsx. The CSS is a dependency of the server entry.
  // CSS reached only through another direct import (other.js)
  // is not: only server.js's direct imports count.
  const root = makeProject(t, {
    "src/server.js":
      'import "./browser.js";\n' +
      'import "./styles.css";\n' +
      'import { box } from "./theme.module.css";\n' +
      'import { other } from "./other.js";\n' +
      'import { Page } from "./page.js";\n' +
      "export { Page };\n" +
      "export const theme = box;\n" +
      "export const otherValue = other;\n",
    "src/browser.js": '"use client-entry";\nexport const browser = true;\n',
    "src/styles.css": "html { color: darkblue; }\n",
    "src/theme.module.css": ".box { color: purple; }\n",
    "src/other.js": 'import "./other.css";\nexport const other = "other";\n',
    "src/other.css": ".other { color: gray; }\n",
    "src/page.js":
      '"use server-entry";\n' +
      'import "./page.css";\n' +
      'import { Counter } from "./counter.js";\n' +
      "export function Page() { return Counter; }\n",
    "src/page.css": ".page { color: black; }\n",
    "src/counter.js":
      '"use client";\n' +
      'import { box } from "./counter.module.css";\n' +
      "export function Counter() { return box; }\n",
    "src/counter.module.css": ".box { color: red; }\n",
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
      "export function preinit(href, options) {\n" +
      "  if (options?.as === 'style') (globalThis.__jundleStyles ??= []).push([href, options.precedence, options.nonce]);\n" +
      "}\n" +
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
  });
  globalThis.__jundleStyles = [];
  t.after(() => delete globalThis.__jundleStyles);

  // Act
  const result = await build({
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
  const server = await importEntry(root, result, "node");
  server.Page();
  const serverCalls = [...globalThis.__jundleStyles];

  // Assert: manifest and style preinit for the server entry
  // include server.js's direct CSS imports (plain and module),
  // plus the page's own graph CSS, but not other.css.
  const browser = bundleManifest(result, "browser");
  const byServerEntry = bundleManifest(result, "node").cssAssetsByServerEntry;
  const serverEntryKey = Object.keys(byServerEntry).find((key) => key.includes("src/page.js"));
  const serverEntryAssetIds = byServerEntry[serverEntryKey].join("\n");
  assert.equal(byServerEntry[serverEntryKey].length, 4);
  assert.ok(serverEntryAssetIds.includes("src/styles.css"));
  assert.ok(serverEntryAssetIds.includes("src/theme.module.css"));
  assert.ok(serverEntryAssetIds.includes("src/page.css"));
  assert.ok(serverEntryAssetIds.includes("src/counter.module.css"));
  assert.ok(!serverEntryAssetIds.includes("src/other.css"));
  const expectedHrefs = browser.cssAssets
    .filter((asset) => !asset.id.includes("src/other.css"))
    .map((asset) => `/${asset.file}`)
    .sort();
  assert.deepEqual(serverCalls.map(([href]) => href).sort(), expectedHrefs);
  assert.ok(serverCalls.every(([, precedence]) => precedence === "default"));
  assert.match(server.theme, /^box_[0-9a-f]+$/);
});
