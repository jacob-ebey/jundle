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

test("global/local wrappers are stripped, nested pseudos inherit mode", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import * as styles from "./styles.module.css";\nexport const out = styles;\n',
    "src/styles.module.css":
      ".local { color: red; }\n" +
      ":global(.reset) { margin: 0; }\n" +
      ":local(.mine) { color: blue; }\n" +
      ":GLOBAL(.upper) { color: green; }\n" +
      ":LoCaL(.mixed) { color: pink; }\n" +
      ".parent:not(:global(.ext)) { color: black; }\n" +
      ":global(:not(.also-global)) { color: gray; }\n" +
      ":global(:local(.back-to-local)) { color: white; }\n" +
      ":local(:not(.inner-local)) { color: yellow; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert
  assert.deepEqual(Object.keys(entry.out).sort(), [
    "back-to-local",
    "inner-local",
    "local",
    "mine",
    "mixed",
    "parent",
  ]);
  assert.ok(!/:global|:local/i.test(css), css);
  assert.ok(css.includes(".reset { margin: 0; }"), css);
  assert.ok(css.includes(".upper { color: green; }"), css);
  assert.ok(css.includes(".ext)"), css);
  assert.ok(css.includes(".also-global)"), css);
  for (const [name, scoped] of Object.entries(entry.out)) {
    assert.ok(css.includes(`.${scoped}`), `${name}: ${css}`);
  }
});

test("bare and block global/local switches scope by complex selector", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import * as styles from "./styles.module.css";\nexport const out = styles;\n',
    "src/styles.module.css":
      ":global .a .b { color: red; }\n" +
      ".c { color: blue; }\n" +
      ".e :global .f, .g { color: green; }\n" +
      ":global {\n" +
      "  .h { color: black; }\n" +
      "  :local { .i { color: white; } }\n" +
      "  .j { color: gray; }\n" +
      "}\n" +
      ":GLOBAL { .upper-block { color: pink; } }\n" +
      ".parent {\n" +
      "  :global .child { color: yellow; }\n" +
      "  .nested { color: purple; }\n" +
      "}\n" +
      ":global .wrap { .inner { color: orange; } }\n" +
      ".k { color: brown; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert: .g is local again after the comma; .inner
  // inherits the global switch of its parent selector.
  assert.deepEqual(Object.keys(entry.out).sort(), [
    "c",
    "e",
    "g",
    "i",
    "k",
    "nested",
    "parent",
  ]);
  assert.ok(!/:global|:local/i.test(css), css);
  for (const globalClass of ["a", "b", "f", "h", "j", "upper-block", "child", "wrap", "inner"]) {
    assert.ok(css.includes(`.${globalClass}`), `${globalClass}: ${css}`);
    assert.ok(!css.includes(`.${globalClass}_`), `${globalClass} scoped: ${css}`);
  }
  for (const [name, scoped] of Object.entries(entry.out)) {
    assert.ok(css.includes(`.${scoped}`), `${name}: ${css}`);
  }
});

test("class-like text in strings, comments, and attributes is not a class", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import * as styles from "./styles.module.css";\nexport const out = styles;\n',
    "src/styles.module.css":
      '[data-x=".phantom"] .real { color: red; }\n' +
      '[title=":global(.phantom2)"] .real2 { color: blue; }\n' +
      "/* :global(.phantom3) .phantom4 */ .real3 { color: green; }\n" +
      ".a[data-y=':local(.phantom5)'] { color: black; }\n" +
      '.b::after { content: ".phantom6 :global(.phantom7)"; }\n' +
      "[data-z='('] .real4 { color: gray; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert
  assert.deepEqual(Object.keys(entry.out).sort(), [
    "a",
    "b",
    "real",
    "real2",
    "real3",
    "real4",
  ]);
  assert.ok(css.includes('[data-x=".phantom"]'), css);
  assert.ok(css.includes('[title=":global(.phantom2)"]'), css);
  assert.ok(css.includes('content: ".phantom6 :global(.phantom7)"'), css);
});

test("keyframes are scoped, exported, and animation references rewritten", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import * as styles from "./styles.module.css";\nexport const out = styles;\n',
    "src/styles.module.css":
      ".box { animation: spin 1s ease infinite, fade 2s linear; }\n" +
      ".other { animation-name: spin, none, external; ANIMATION: pulse 1s; }\n" +
      "@keyframes spin { from { opacity: 0; } to { opacity: 1; } }\n" +
      "@-webkit-keyframes fade { from { opacity: 1; } to { opacity: 0; } }\n" +
      "@KEYFRAMES pulse { 50% { opacity: 0.5; } }\n" +
      ":global { @keyframes global-spin { from { opacity: 0; } } }\n" +
      ".global-user { animation: global-spin 1s; }\n" +
      ":global(.ext) { animation: spin 1s; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert
  assert.deepEqual(Object.keys(entry.out).sort(), [
    "box",
    "fade",
    "global-user",
    "other",
    "pulse",
    "spin",
  ]);
  assert.ok(css.includes(`@keyframes ${entry.out.spin} {`), css);
  assert.ok(css.includes(`@-webkit-keyframes ${entry.out.fade} {`), css);
  assert.ok(css.includes(`@KEYFRAMES ${entry.out.pulse} {`), css);
  assert.ok(
    css.includes(
      `animation: ${entry.out.spin} 1s ease infinite, ${entry.out.fade} 2s linear;`,
    ),
    css,
  );
  assert.ok(
    css.includes(`animation-name: ${entry.out.spin}, none, external;`),
    css,
  );
  assert.ok(css.includes(`ANIMATION: ${entry.out.pulse} 1s;`), css);
  // Global keyframes and references to them stay global; a
  // global rule's animation reference is not rewritten.
  assert.ok(css.includes("@keyframes global-spin {"), css);
  assert.ok(css.includes("animation: global-spin 1s;"), css);
  assert.ok(css.includes(".ext { animation: spin 1s; }"), css);
});

test("kebab and reserved classes are string-named exports, default is not exported", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import * as styles from "./styles.module.css";\n' +
      'import { "foo-bar" as fooBar, "class" as className } from "./styles.module.css";\n' +
      "export const out = { styles, fooBar, className };\n",
    "src/styles.module.css":
      ".foo-bar { color: red; }\n" +
      ".class { color: blue; }\n" +
      ".default { color: green; }\n" +
      ".--custom { color: black; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert
  assert.deepEqual(Object.keys(entry.out.styles).sort(), [
    "--custom",
    "class",
    "foo-bar",
  ]);
  assert.equal(entry.out.fooBar, entry.out.styles["foo-bar"]);
  assert.equal(entry.out.className, entry.out.styles["class"]);
  assert.ok(css.includes(`.${entry.out.fooBar} { color: red; }`), css);
  assert.ok(css.includes(`.${entry.out.className} { color: blue; }`), css);
  // .default is scoped in the asset but has no export.
  assert.match(css, /\.default_[0-9a-f]+ \{ color: green; \}/);
  assert.equal(entry.out.styles.default, undefined);
});

test("default import from a CSS module with a .default class still fails", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import styles from "./styles.module.css";\nexport const out = styles;\n',
    "src/styles.module.css": ".default { color: green; }\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root), /CSS modules have no default export/);
});

test("CSS escapes decode in class names, @import, and url()", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import * as styles from "./styles.module.css";\nexport const out = styles;\n',
    "src/styles.module.css":
      '@import "./ba\\73 e.css";\n' +
      ".foo\\:bar { color: red; }\n" +
      ".\\31 23 { color: blue; }\n" +
      ".\\-lead { color: green; background: url(./spaced\\ name.png); }\n",
    "src/base.css": ".base { color: black; }\n",
    "src/spaced name.png": "PNGDATA",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const asset = bundleManifest(result).cssAssets.find((a) =>
    a.id.includes("styles.module.css"),
  );
  const css = readAsset(root, result, asset);

  // Assert
  assert.deepEqual(Object.keys(entry.out).sort(), ["-lead", "123", "foo:bar"]);
  assert.ok(css.includes(".base { color: black; }"), css);
  assert.ok(!css.includes("@import"), css);
  for (const scoped of Object.values(entry.out)) {
    assert.ok(css.includes(`.${scoped}`), css);
  }
  assert.match(css, /url\("\.\/spaced-name-[0-9a-f]+\.png"\)/);
});

test("BOM before @import is handled and not emitted mid-asset", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import * as styles from "./styles.module.css";\nexport const out = styles;\n',
    "src/styles.module.css":
      "\uFEFF@import \"./base.css\";\n.box { color: red; }\n",
    "src/base.css": ".base { color: blue; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const asset = bundleManifest(result).cssAssets.find((a) =>
    a.id.includes("styles.module.css"),
  );
  const css = readAsset(root, result, asset);

  // Assert
  assert.deepEqual(Object.keys(entry.out), ["box"]);
  assert.ok(!css.includes("\uFEFF"), JSON.stringify(css));
  assert.ok(!css.includes("@import"), css);
  assert.ok(css.indexOf(".base") < css.indexOf(`.${entry.out.box}`), css);
});

test("@import layer, supports, and media conditions nest in order", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./main.css";\nexport const out = "ran";\n',
    "src/main.css":
      '@import "./a.css" layer(base) supports(display: grid) screen;\n' +
      '@import "./b.css" layer supports(display: flex);\n' +
      '@import "./c.css" supports(display: block) layer(utilities) print;\n' +
      ".main { color: red; }\n",
    "src/a.css": ".a { color: red; }\n",
    "src/b.css": ".b { color: blue; }\n",
    "src/c.css": ".c { color: green; }\n",
  });

  // Act
  const result = await buildMain(root);
  const asset = bundleManifest(result).cssAssets.find((a) =>
    a.id.includes("src/main.css"),
  );
  const css = readAsset(root, result, asset);

  // Assert
  assert.match(
    css,
    /@layer base \{\s*@supports \(display: grid\) \{\s*@media screen \{\s*\.a \{ color: red; \}/,
  );
  assert.match(
    css,
    /@layer \{\s*@supports \(display: flex\) \{\s*\.b \{ color: blue; \}/,
  );
  assert.match(
    css,
    /@layer utilities \{\s*@supports \(display: block\) \{\s*@media print \{\s*\.c \{ color: green; \}/,
  );
});

test("duplicate @import dedupes by condition, keeping cascade position", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./main.css";\nexport const out = "ran";\n',
    "src/main.css":
      '@import "./a.css";\n' +
      '@import "./b.css";\n' +
      '@import "./a.css";\n' +
      '@import "./a.css" layer(base);\n' +
      '@import "./a.css" layer base;\n' +
      ".main { color: black; }\n",
    "src/a.css": ".a { color: red; }\n",
    "src/b.css": ".b { color: blue; }\n",
  });

  // Act
  const result = await buildMain(root);
  const asset = bundleManifest(result).cssAssets.find((a) =>
    a.id.includes("src/main.css"),
  );
  const css = readAsset(root, result, asset);

  // Assert: the unconditional .a appears once, after .b
  // (its last import position); the layered .a appears once
  // under the layer, after that. Different conditions are
  // not deduped away.
  const occurrences = css.match(/\.a \{ color: red; \}/g) ?? [];
  assert.equal(occurrences.length, 2, css);
  assert.ok(css.indexOf(".b {") < css.indexOf(".a {"), css);
  assert.ok(css.indexOf(".a {") < css.indexOf("@layer base"), css);
  assert.ok(css.indexOf("@layer base") < css.indexOf(".main {"), css);
});

test("plain CSS strips global/local wrappers without scoping", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./plain.css";\nexport const out = "ran";\n',
    "src/plain.css":
      ":global(.a) { color: red; }\n" +
      ":local .b { color: blue; }\n" +
      "@keyframes spin { from { opacity: 0; } }\n" +
      ".c { animation: spin 1s; }\n",
  });

  // Act
  const result = await buildMain(root);
  const css = readAsset(root, result, bundleManifest(result).cssAssets[0]);

  // Assert
  assert.ok(!/:global|:local/i.test(css), css);
  assert.ok(css.includes(".a { color: red; }"), css);
  assert.ok(css.includes(".b { color: blue; }"), css);
  assert.ok(css.includes("@keyframes spin {"), css);
  assert.ok(css.includes("animation: spin 1s;"), css);
});
