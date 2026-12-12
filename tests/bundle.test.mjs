// Behavior tests for the public build() API. Each test arranges a
// fresh project in a temp dir, builds it, and asserts on the result
// by executing the emitted bundle (or on the manifest / error the
// build returns). Run with `pnpm test` from the repo root, which
// builds the native core and host first.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

import { build, createSondaReport, logBuildResult } from "../packages/jundle/dist/node/mod.js";
import { cjsToEsm } from "../packages/jundle/dist/node/plugins/cjs-to-esm.js";
import { react } from "../packages/jundle/dist/node/plugins/react.js";
import { solid } from "../packages/jundle-solid/dist/node/mod.js";
import { svelte } from "../packages/jundle-svelte/dist/node/mod.js";
import { vue } from "../packages/jundle-vue/dist/node/mod.js";

// Arrange helper: write a project to a fresh temp dir.
function makeProject(t, files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-test-"));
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

function entryChunk(result, bundle = "main") {
  return result.manifest.bundles[bundle].chunks.find((chunk) => chunk.isEntry);
}

function importEntry(root, result, bundle = "main") {
  const manifest = result.manifest.bundles[bundle];
  const file = path.join(root, manifest.outDir, entryChunk(result, bundle).file);
  return import(pathToFileURL(file).href);
}

function readChunk(root, result, chunk, bundle = "main") {
  const manifest = result.manifest.bundles[bundle];
  return fs.readFileSync(path.join(root, manifest.outDir, chunk.file), "utf8");
}

test("build bundles an entry and its imports into runnable output", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { msg } from "./msg.js";\nexport const out = msg + "!";\n',
    "src/msg.js": 'export const msg = "hello";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "hello!");
});

test("tree-shaking removes unused exports from the output", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { used } from "./lib.js";\nexport const out = used;\n',
    "src/lib.js": 'export const used = "kept";\nexport const unused = "UNUSED_MARKER";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const code = readChunk(root, result, entryChunk(result));

  // Assert
  assert.equal(entry.out, "kept");
  assert.equal(code.includes("UNUSED_MARKER"), false);
});

test("side-effect imports are retained and run", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./fx.js";\nexport const out = 1;\n',
    "src/fx.js": "globalThis.__jundleTestFx = (globalThis.__jundleTestFx || 0) + 1;\n",
  });

  // Act
  const result = await buildMain(root);
  await importEntry(root, result);

  // Assert
  assert.equal(globalThis.__jundleTestFx, 1);
  delete globalThis.__jundleTestFx;
});

test("modules shared by dynamic imports land in a shared chunk", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'export const loadA = () => import("./a.js");\nexport const loadB = () => import("./b.js");\n',
    "src/a.js": 'import { s } from "./shared.js";\nexport const value = s + "-a";\n',
    "src/b.js": 'import { s } from "./shared.js";\nexport const value = s + "-b";\n',
    "src/shared.js": 'export const s = "shared";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const a = await entry.loadA();
  const b = await entry.loadB();
  const chunks = result.manifest.bundles.main.chunks;
  const shared = chunks.find((chunk) => chunk.modules.includes("main::src/shared.js"));
  const chunkA = chunks.find((chunk) => chunk.modules.includes("main::src/a.js"));
  const chunkB = chunks.find((chunk) => chunk.modules.includes("main::src/b.js"));

  // Assert
  assert.equal(a.value, "shared-a");
  assert.equal(b.value, "shared-b");
  assert.deepEqual(shared.modules, ["main::src/shared.js"]);
  assert.deepEqual(chunkA.staticDeps, [shared.id]);
  assert.deepEqual(chunkB.staticDeps, [shared.id]);
});

test("CJS named exports convert to ESM", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { answer } from "./lib.cjs";\nexport const out = answer;\n',
    "src/lib.cjs": "exports.answer = 42;\n",
  });

  // Act
  const result = await buildMain(root, { plugins: [cjsToEsm()] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
});

test("CJS module.exports object converts to named ESM exports", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { answer } from "./lib.cjs";\nexport const out = answer;\n',
    "src/lib.cjs": "module.exports = { answer: 42 };\n",
  });

  // Act
  const result = await buildMain(root, { plugins: [cjsToEsm()] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
});

test("define replaces process.env.NODE_ENV with production by default", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": "export const mode = process.env.NODE_ENV;\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.mode, "production");
});

test("mode defines NODE_ENV and a bundle define overrides it", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": "export const mode = process.env.NODE_ENV;\n",
  });

  // Act
  const dev = await buildMain(root, { mode: "development" });
  const devEntry = await importEntry(root, dev);
  const overridden = await build({
    root,
    mode: "development",
    output: { dir: "dist-override" },
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "node",
        define: { "process.env.NODE_ENV": '"staging"' },
      },
    },
  });
  const overriddenEntry = await importEntry(root, overridden);

  // Assert
  assert.equal(devEntry.mode, "development");
  assert.equal(overriddenEntry.mode, "staging");
  await assert.rejects(buildMain(root, { mode: "staging" }), {
    message: /mode.*development.*production/,
  });
});

test("development mode prints pretty code", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      "export function greet(name) {\n" +
      '  const message = "hi " + name;\n' +
      "  return message;\n" +
      "}\n" +
      'export const out = greet("x");\n',
  });

  // Act
  const dev = await buildMain(root, { mode: "development" });
  const devCode = readChunk(root, dev, entryChunk(dev));
  const prod = await buildMain(root, {
    mode: "production",
    output: { dir: "dist-prod" },
  });
  const prodCode = readChunk(root, prod, entryChunk(prod));

  // Assert
  assert.ok(devCode.includes("\n  return message;"));
  assert.ok(!prodCode.includes("\n  return"));
});

test("development mode enables source maps by default on all platforms", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": "export const out = 1;\n",
  });
  const bundles = {
    browser: { entries: ["./src/index.js"], platform: "browser" },
    neutral: { entries: ["./src/index.js"], platform: "neutral" },
    node: { entries: ["./src/index.js"], platform: "node" },
  };

  // Act
  const dev = await build({ root, mode: "development", bundles });
  const prod = await build({
    root,
    mode: "production",
    output: { dir: "dist-prod" },
    bundles,
  });
  const devOff = await build({
    root,
    mode: "development",
    output: { dir: "dist-dev-off" },
    bundles: {
      browser: { ...bundles.browser, sourceMaps: false },
    },
  });

  // Assert
  for (const bundle of Object.keys(bundles)) {
    assert.notEqual(entryChunk(dev, bundle).mapFile, null, bundle);
  }
  assert.equal(entryChunk(prod, "browser").mapFile, null);
  assert.notEqual(entryChunk(prod, "node").mapFile, null);
  assert.equal(entryChunk(devOff, "browser").mapFile, null);
});

test("source maps point back to the source file", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": "export function boom() {\n" + '  throw new Error("oops");\n' + "}\n",
  });

  // Act
  const result = await build({
    root,
    mode: "development",
    bundles: {
      main: { entries: ["./src/index.js"], platform: "browser" },
    },
  });
  const manifest = result.manifest.bundles.main;
  const entry = path.join(root, manifest.outDir, entryChunk(result).file);
  const run = spawnSync(
    process.execPath,
    [
      "--enable-source-maps",
      "-e",
      `import(${JSON.stringify(pathToFileURL(entry).href)}).then((m) => {` +
        " try { m.boom(); } catch (error) { console.log(error.stack); } });",
    ],
    { encoding: "utf8" },
  );

  // Assert
  assert.equal(run.status, 0, run.stderr);
  assert.ok(run.stdout.includes("src/index.js:2:"), run.stdout);
  assert.ok(!run.stdout.includes("dist/main/src/index.js"), run.stdout);
});

test("createSondaReport groups bundles, sub-graphs, chunks, and modules", () => {
  // Arrange
  const result = {
    manifest: {
      bundles: {
        browser: {
          outDir: "dist/browser",
          chunks: [
            {
              id: "browser::src/browser.js",
              name: "browser.js",
              file: "browser.js",
              mapFile: null,
              modules: ["browser::src/browser.js"],
              moduleSizes: [120],
              staticDeps: [],
              dynamicDeps: [],
              isEntry: true,
              isSplitPoint: false,
              clientEntryPoints: [],
            },
          ],
          modules: [
            {
              key: "browser::src/browser.js",
              sourceSize: 200,
              imports: [],
            },
          ],
          cssAssets: [],
          assets: [{ file: "img-abc.png", source: "src/img.png", size: 12345 }],
          cssAssetsByEntry: {},
          cssAssetsByServerEntry: {},
          clientChunksByServerEntry: {},
        },
        node: {
          outDir: "dist/node",
          chunks: [
            {
              id: "shared:node::src/page.js,node:react-client::src/counter.js",
              name: "shared-abc.js",
              file: "shared-abc.js",
              mapFile: null,
              modules: [
                "node::src/page.js",
                "node:react-client::src/counter.js",
                "node::node_modules/react/index.js",
              ],
              moduleSizes: [300, 200, 1000],
              staticDeps: [],
              dynamicDeps: [],
              isEntry: false,
              isSplitPoint: true,
              clientEntryPoints: [],
            },
          ],
          modules: [
            {
              key: "node::src/page.js",
              sourceSize: 400,
              imports: [
                {
                  target: "node:react-client::src/counter.js",
                  kind: "static",
                  specifier: "./counter.js",
                },
                {
                  target: "node::node_modules/react/index.js",
                  kind: "dynamic",
                  specifier: "react",
                },
              ],
            },
            {
              key: "node:react-client::src/counter.js",
              sourceSize: 250,
              imports: [],
            },
            {
              key: "node::node_modules/react/index.js",
              sourceSize: 2000,
              imports: [],
            },
          ],
          cssAssets: [
            {
              id: "browser::src/styles.css",
              file: "styles-abc.css",
              size: 50,
              modules: ["browser::src/styles.css"],
            },
          ],
          cssAssetsByEntry: {},
          cssAssetsByServerEntry: {},
          clientChunksByServerEntry: {},
        },
      },
    },
  };

  // Act
  const report = createSondaReport(result);

  // Assert
  assert.deepEqual(Object.keys(report), [
    "metadata",
    "resources",
    "connections",
    "dependencies",
    "issues",
    "sourcemaps",
  ]);
  assert.equal(report.metadata.integration, "unknown");
  assert.deepEqual(
    report.resources.filter((r) => r.kind === "asset").map((r) => [r.name, r.uncompressed]),
    [
      ["browser/root/browser.js", 120],
      ["browser/root/img-abc.png", 12345],
      ["node/react-client/shared-abc.js", 200],
      ["node/root/shared-abc.js", 1300],
      ["node/root/styles-abc.css", 50],
    ],
  );
  assert.deepEqual(
    report.resources
      .filter((r) => r.kind === "chunk")
      .map((r) => [r.name, r.parent, r.uncompressed]),
    [
      ["node_modules/react/index.js", "node/root/shared-abc.js", 1000],
      ["src/browser.js", "browser/root/browser.js", 120],
      ["src/counter.js", "node/react-client/shared-abc.js", 200],
      ["src/page.js", "node/root/shared-abc.js", 300],
    ],
  );
  assert.deepEqual(
    report.resources.filter((r) => r.kind === "filesystem").map((r) => [r.name, r.uncompressed]),
    [
      ["node_modules/react/index.js", 2000],
      ["src/browser.js", 200],
      ["src/counter.js", 250],
      ["src/page.js", 400],
    ],
  );
  assert.deepEqual(report.connections, [
    {
      kind: "import",
      source: "src/page.js",
      target: "src/counter.js",
      original: "./counter.js",
    },
    {
      kind: "dynamic-import",
      source: "src/page.js",
      target: "node_modules/react/index.js",
      original: "react",
    },
    {
      kind: "entrypoint",
      source: "browser/root/browser.js",
      target: "src/browser.js",
      original: null,
    },
  ]);
  assert.deepEqual(report.dependencies, [{ name: "react", paths: ["node_modules/react"] }]);
});

test("analyze serves the Sonda app with the report injected", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "report.json": JSON.stringify({
      metadata: {},
      resources: [],
      connections: [],
      dependencies: [],
      issues: [],
      sourcemaps: [],
    }),
  });
  const { analyze } = await import("../packages/jundle/dist/node/analyze.js");

  // Act
  const server = await analyze(path.join(root, "report.json"), { open: false });
  t.after(() => server.close());
  const { port } = server.address();
  const response = await fetch(`http://127.0.0.1:${port}/`);
  const html = await response.text();

  // Assert
  assert.equal(response.status, 200);
  assert.ok(html.length > 100_000);
  assert.ok(!html.includes("__REPORT_DATA__"));
});

test("CLI --report writes a Sonda JSON report to the given filepath", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": "export const out = " + JSON.stringify("x".repeat(500)) + ";\n",
    "jundle.config.js":
      "export default {\n" +
      '  bundles: { main: { entries: ["./src/index.js"], platform: "browser" } },\n' +
      "};\n",
  });
  const cli = new URL("../packages/jundle/cli.js", import.meta.url).pathname;

  // Act
  const run = spawnSync(
    process.execPath,
    [cli, "-c", "jundle.config.js", "--report", "reports/sonda.json"],
    { cwd: root, encoding: "utf8" },
  );

  // Assert
  assert.equal(run.status, 0, run.stderr);
  const report = JSON.parse(fs.readFileSync(path.join(root, "reports/sonda.json"), "utf8"));
  assert.equal(report.metadata.gzip, true);
  assert.equal(report.metadata.brotli, true);
  const asset = report.resources.find((r) => r.kind === "asset" && r.name.startsWith("main/root/"));
  assert.ok(asset.gzip > 0 && asset.gzip < asset.uncompressed);
  assert.ok(asset.brotli > 0 && asset.brotli < asset.uncompressed);
  assert.ok(report.resources.some((r) => r.kind === "chunk" && r.name === "src/index.js"));
});

test("CLI --mode overrides the config mode", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      "const someLongVariableName = process.env.NODE_ENV;\n" +
      "export const mode = someLongVariableName;\n",
    "jundle.config.js":
      "export default {\n" +
      '  mode: "production",\n' +
      '  bundles: { main: { entries: ["./src/index.js"], platform: "node" } },\n' +
      "};\n",
  });
  const cli = new URL("../packages/jundle/cli.js", import.meta.url).pathname;
  const readOutput = () =>
    fs
      .readdirSync(path.join(root, "dist/main"))
      .filter((file) => file.endsWith(".js"))
      .map((file) => fs.readFileSync(path.join(root, "dist/main", file), "utf8"))
      .join("");

  // Act
  const dev = spawnSync(
    process.execPath,
    [cli, "-c", "jundle.config.js", "--mode", "development"],
    {
      cwd: root,
      encoding: "utf8",
    },
  );
  const devCode = readOutput();
  fs.rmSync(path.join(root, "dist"), { recursive: true, force: true });
  const prod = spawnSync(process.execPath, [cli, "-c", "jundle.config.js", "--mode=production"], {
    cwd: root,
    encoding: "utf8",
  });
  const prodCode = readOutput();

  // Assert
  assert.equal(dev.status, 0, dev.stderr);
  assert.ok(devCode.includes('"development"'));
  assert.ok(devCode.includes("someLongVariableName"));
  assert.equal(prod.status, 0, prod.stderr);
  assert.ok(prodCode.includes('"production"'));
  assert.ok(!prodCode.includes("someLongVariableName"));
});

test("define does not replace a shadowed local binding", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      "function read(process) { return process.env.NODE_ENV; }\n" +
      'export const mode = read({ env: { NODE_ENV: "local" } });\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.mode, "local");
});

test("non-erasable TypeScript syntax fails with a located error", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'export * from "./colors.ts";\n',
    "src/colors.ts": "enum Color { Red }\nexport const c = Color.Red;\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      "src/colors.ts:1:1: enum is not erasable syntax\n" +
      "  help: only erasable TypeScript syntax is supported; " +
      "use a plain object with `as const` instead of an enum",
  });
});

test("ambient module declarations erase like other type-only syntax", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'export { out } from "./types.ts";\n',
    "src/types.ts":
      'declare module "hono" {\n' +
      "  interface ContextRenderer {\n" +
      "    (\n" +
      "      root: unknown,\n" +
      "      options?: { nonce?: string; status?: number },\n" +
      "    ): Response | Promise<Response>;\n" +
      "  }\n" +
      "}\n" +
      "export const out = 42;\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
});

test("hashed chunk filenames change when referenced content changes", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { value } from "./lib.js";\nexport { value };\nexport const load = () => import("./lazy.js");\n',
    "src/lazy.js": 'import { value } from "./lib.js";\nexport { value };\n',
    "src/lib.js": 'export const value = "one";\n',
  });
  const lazyFile = (result) =>
    result.manifest.bundles.main.chunks.find((chunk) =>
      chunk.modules.some((module) => module.endsWith("src/lazy.js")),
    ).file;

  // Act
  const first = lazyFile(await buildMain(root));
  const repeat = lazyFile(await buildMain(root));
  fs.writeFileSync(path.join(root, "src/lib.js"), 'export const value = "two";\n');
  const changed = lazyFile(await buildMain(root));

  // Assert
  assert.equal(repeat, first);
  assert.notEqual(changed, first);
});

test("JSX compiles to the automatic runtime", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'export { el } from "./view.jsx";\n',
    "src/view.jsx": 'export const el = <div className="box">hi</div>;\n',
    "node_modules/react/package.json":
      '{"name":"react","type":"module","exports":{"./jsx-runtime":"./jsx-runtime.js"}}',
    "node_modules/react/jsx-runtime.js":
      "export function jsx(type, props) { return { type, props }; }\n" +
      "export const jsxs = jsx;\n" +
      'export const Fragment = "fragment";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.el, {
    type: "div",
    props: { className: "box", children: "hi" },
  });
});

test("JSX text keeps spaces adjacent to expressions", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'export { el } from "./view.jsx";\n',
    "src/view.jsx":
      "export const el = (\n" + "  <div>\n" + "    Count: {42} items\n" + "  </div>\n" + ");\n",
    "node_modules/react/package.json":
      '{"name":"react","type":"module","exports":{"./jsx-runtime":"./jsx-runtime.js"}}',
    "node_modules/react/jsx-runtime.js":
      "export function jsx(type, props) { return { type, props }; }\n" +
      "export const jsxs = jsx;\n" +
      'export const Fragment = "fragment";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.el.props.children, ["Count: ", 42, " items"]);
});

test("url imports emit the asset into the named bundle", async (t) => {
  // Arrange: a server bundle importing an image URL for the
  // browser bundle.
  const root = makeProject(t, {
    "src/index.js":
      'import imgUrl from "./img.png" with { type: "url", bundle: "browser" };\n' +
      "export const out = imgUrl;\n",
    "src/browser.js": "export const boot = true;\n",
    "src/img.png": Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x00, 0xff]),
  });

  // Act
  const result = await build({
    root,
    bundles: {
      main: { entries: ["./src/index.js"], platform: "node" },
      browser: { entries: ["./src/browser.js"], platform: "browser" },
    },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.match(entry.out, /^\/img-[0-9a-f]{8}\.png$/);
  const browser = result.manifest.bundles.browser;
  assert.equal(browser.assets.length, 1);
  assert.equal("/" + browser.assets[0].file, entry.out);
  const emitted = fs.readFileSync(path.join(root, browser.outDir, browser.assets[0].file));
  assert.deepEqual([...emitted], [0x89, 0x50, 0x4e, 0x47, 0x00, 0xff]);
});

test("url imports run asset transformation plugins", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import imgUrl from "./img.png" with { type: "url", bundle: "main" };\n' +
      "export const out = imgUrl;\n",
    "src/img.png": Buffer.from([1, 2, 3]),
  });

  // Act
  const result = await buildMain(root, {
    plugins: [
      {
        name: "invert",
        transform(moduleType, content) {
          if (moduleType !== "url") return null;
          return {
            content: Uint8Array.from(content, (byte) => 255 - byte),
            moduleType: "url",
          };
        },
      },
    ],
  });
  const entry = await importEntry(root, result);

  // Assert
  const asset = result.manifest.bundles.main.assets[0];
  assert.equal("/" + asset.file, entry.out);
  const emitted = fs.readFileSync(path.join(root, result.manifest.bundles.main.outDir, asset.file));
  assert.deepEqual([...emitted], [254, 253, 252]);
});

test("unknown-extension modules are transformed by plugins pre-parse", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "./data.foo";\nexport const out = value;\n',
    "src/data.foo": "value = 41 + 1\n",
  });
  const plugin = {
    name: "foo",
    transform(moduleType, content, id) {
      if (moduleType !== "unknown" || !id.endsWith(".foo")) return null;
      return {
        content: `export const ${String(content).trim()};\n`,
        moduleType: "module",
      };
    },
  };

  // Act
  const result = await buildMain(root, { plugins: [plugin] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
  await assert.rejects(buildMain(root), /no plugin handled the "\.foo" module type/);
});

// A framework plugin declaring asset injection per
// transform result, as the @jundle/* framework plugins do.
function frameworkPlugin(name, injectAssets = true) {
  return {
    name,
    transform(moduleType, content) {
      if (!injectAssets || typeof content !== "string") return null;
      if (!content.includes('"use server-entry"')) return null;
      return {
        content,
        moduleType: "module",
        assets: { register: `${name}/server` },
      };
    },
  };
}

test("solid injectAssets false skips the server-entry assets transform", async (t) => {
  // Arrange
  const files = {
    "src/render.js":
      '"use server-entry";\nimport "./browser.js";\nexport function render() { return "ok"; }\n',
    "src/browser.js": '"use client-entry";\nexport const boot = true;\n',
    "node_modules/@jundle/solid/package.json":
      '{"name":"@jundle/solid","type":"module","exports":{".":"./index.js","./server":"./server.js"}}',
    "node_modules/@jundle/solid/index.js": "export {};\n",
    "node_modules/@jundle/solid/server.js":
      "export function registerAssets(assets) { (globalThis.__solidAssets ??= []).push(assets); }\n",
  };
  const config = (root, injectAssets) => ({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: {},
      node: { entries: ["./src/render.js"] },
    },
    plugins: [frameworkPlugin("@jundle/solid", injectAssets)],
  });

  // Act
  const onRoot = makeProject(t, files);
  const on = await build(config(onRoot, true));
  const onEntry = await importEntry(onRoot, on, "node");
  const offRoot = makeProject(t, files);
  const off = await build(config(offRoot, false));
  const offEntry = await importEntry(offRoot, off, "node");

  // Assert: rendering registers assets only when enabled.
  globalThis.__solidAssets = [];
  assert.equal(onEntry.render(), "ok");
  assert.equal(globalThis.__solidAssets.length, 1);
  assert.match(globalThis.__solidAssets[0].scripts[0], /^\/browser-.*\.js$/);
  globalThis.__solidAssets = [];
  assert.equal(offEntry.render(), "ok");
  assert.equal(globalThis.__solidAssets.length, 0);
});

test("solid lazy module $$moduleUrl names its client chunk", async (t) => {
  // Arrange: a lazy page reached by dynamic import from both
  // the client entry and the server entry, plus a server-only
  // module (no client copy). Solid's lazy() preloads a
  // server-rendered component through the loaded module's
  // $$moduleUrl, so the plugin must inject it on server
  // copies, expanded to the client chunk URL; the
  // server-only module's must expand to "" instead of
  // failing the build.
  const root = makeProject(t, {
    "src/browser.ts": '"use client-entry";\nexport const load = () => import("./page.ts");\n',
    "src/page.ts": 'export default function Page() { return "hi"; }\n',
    "src/server-only.ts": "export const serverOnly = 1;\n",
    "src/render.ts":
      '"use server-entry";\n' +
      'import "./browser.ts";\n' +
      'import * as serverOnlyModule from "./server-only.ts";\n' +
      "export async function render() {\n" +
      '  const page = await import("./page.ts");\n' +
      "  return [page.$$moduleUrl, serverOnlyModule.$$moduleUrl];\n" +
      "}\n",
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: { graph: { resolution: { context: "solid-client" } } },
      node: {
        entries: ["./src/render.ts"],
        graph: { resolution: { context: "solid-server" } },
      },
    },
    plugins: [solid()],
  });
  const entry = await importEntry(root, result, "node");
  const [pageUrl, serverOnlyUrl] = await entry.render();

  // Assert: the lazy page names an emitted client chunk;
  // the server-only module has no client URL.
  assert.match(pageUrl, /^\/page-.*\.js$/);
  const browserOut = path.join(root, result.manifest.bundles.browser.outDir);
  assert.equal(fs.existsSync(path.join(browserOut, pageUrl)), true);
  assert.equal(serverOnlyUrl, "");
});

test("remix injectAssets false skips the server-entry assets transform", async (t) => {
  // Arrange
  const files = {
    "src/render.js": '"use server-entry";\nimport "./browser.js";\nexport const router = {};\n',
    "src/browser.js": '"use client-entry";\nexport const boot = true;\n',
    "node_modules/@jundle/remix/package.json":
      '{"name":"@jundle/remix","type":"module","exports":{".":"./index.js","./server":"./server.js"}}',
    "node_modules/@jundle/remix/index.js": "export {};\n",
    "node_modules/@jundle/remix/server.js":
      "export function registerAssets(assets) { (globalThis.__remixAssets ??= []).push(assets); }\n",
  };
  const config = (root, injectAssets) => ({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: {},
      node: { entries: ["./src/render.js"] },
    },
    plugins: [frameworkPlugin("@jundle/remix", injectAssets)],
  });

  // Act
  globalThis.__remixAssets = [];
  const onRoot = makeProject(t, files);
  const on = await build(config(onRoot, true));
  await importEntry(onRoot, on, "node");
  const offRoot = makeProject(t, files);
  const off = await build(config(offRoot, false));
  await importEntry(offRoot, off, "node");

  // Assert: a router-exporting server entry registers
  // assets at load only when enabled.
  assert.equal(globalThis.__remixAssets.length, 1);
  assert.match(globalThis.__remixAssets[0].scripts[0], /^\/browser-.*\.js$/);
  assert.equal(globalThis.__remixAssets.length, 1);
});

test("framework preloads include deps of new URL client chunks", async (t) => {
  // Arrange: two client chunks referenced only via new URL
  // (the Remix clientEntry pattern) share a dep chunk.
  const root = makeProject(t, {
    "src/render.js":
      '"use server-entry";\nimport "./browser.js";\n' +
      'export const counter = new URL("./counter.js", import.meta.url).pathname;\n' +
      'export const seconds = new URL("./seconds.js", import.meta.url).pathname;\n',
    "src/browser.js": '"use client-entry";\nexport const boot = true;\n',
    "src/counter.js": 'import { dep } from "./dep.js";\nexport const counter = dep;\n',
    "src/seconds.js": 'import { dep } from "./dep.js";\nexport const seconds = dep;\n',
    "src/dep.js": "export const dep = 1;\n",
    "node_modules/@jundle/remix/package.json":
      '{"name":"@jundle/remix","type":"module","exports":{".":"./index.js","./server":"./server.js"}}',
    "node_modules/@jundle/remix/index.js": "export {};\n",
    "node_modules/@jundle/remix/server.js":
      "export function registerAssets(assets) { (globalThis.__remixAssets ??= []).push(assets); }\n",
  });

  // Act
  globalThis.__remixAssets = [];
  const result = await build({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: {},
      node: { entries: ["./src/render.js"] },
    },
    plugins: [frameworkPlugin("@jundle/remix")],
  });
  await importEntry(root, result, "node");

  // Assert: the shared dep chunk is preloaded, the client
  // chunks themselves are not scripts.
  const { preloads, scripts } = globalThis.__remixAssets[0];
  assert.ok(preloads.some((href) => /^\/shared-.*\.js$/.test(href)));
  assert.ok(!scripts.some((href) => href.includes("counter")));
});

test("minify does not duplicate declarators after define folding", async (t) => {
  // Arrange: the folded if shares its else body with the
  // original block; compress visiting both must not
  // re-append merged declarators.
  const root = makeProject(t, {
    "src/index.js":
      "export function f(flag) {\n" +
      '  if (typeof ngJitMode !== "undefined" && !ngJitMode) {\n' +
      "    return 0;\n" +
      "  } else {\n" +
      "    const a = flag + 1;\n" +
      "    const b = a + 1;\n" +
      "    const c = b + 1;\n" +
      "    return c;\n" +
      "  }\n" +
      "}\n",
  });

  // Act
  const result = await build({
    root,
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "browser",
        define: { ngJitMode: "true" },
      },
    },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.f(1), 4);
});

test("mixed framework plugins declare assets per server entry", async (t) => {
  // Arrange: two framework plugins in one graph; each
  // declares asset injection only on its own server entry,
  // and both declare on a shared entry.
  const files = {
    "src/render-a.js":
      '"use server-entry";\nimport "framework-a";\nimport "./browser-a.js";\nexport function renderA() { return "a"; }\n',
    "src/render-b.js":
      '"use server-entry";\nimport "framework-b";\nimport "./browser-b.js";\nexport function renderB() { return "b"; }\n',
    "src/render-both.js":
      '"use server-entry";\nimport "framework-a";\nimport "framework-b";\nimport "./browser-a.js";\nexport function renderBoth() { return "both"; }\n',
    "src/browser-a.js": '"use client-entry";\nexport const boot = "a";\n',
    "src/browser-b.js": '"use client-entry";\nexport const boot = "b";\n',
    "node_modules/framework-a/package.json":
      '{"name":"framework-a","type":"module","exports":{".":"./index.js","./server":"./server.js"}}',
    "node_modules/framework-a/index.js": "export {};\n",
    "node_modules/framework-a/server.js":
      "export function registerAssets(assets) { (globalThis.__assetsA ??= []).push(assets); }\n",
    "node_modules/framework-b/package.json":
      '{"name":"framework-b","type":"module","exports":{".":"./index.js","./server":"./server.js"}}',
    "node_modules/framework-b/index.js": "export {};\n",
    "node_modules/framework-b/server.js":
      "export function registerAssets(assets) { (globalThis.__assetsB ??= []).push(assets); }\n",
  };
  const pluginFor = (framework) => ({
    name: framework,
    transform(moduleType, content) {
      if (typeof content !== "string") return null;
      if (!content.includes('"use server-entry"')) return null;
      if (!content.includes(`"${framework}"`)) return null;
      return {
        content,
        moduleType: "module",
        assets: { register: `${framework}/server` },
      };
    },
  });
  const root = makeProject(t, files);

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: {},
      node: {
        entries: ["./src/render-a.js", "./src/render-b.js", "./src/render-both.js"],
      },
    },
    plugins: [pluginFor("framework-a"), pluginFor("framework-b")],
  });
  globalThis.__assetsA = [];
  globalThis.__assetsB = [];
  const entries = {};
  const nodeManifest = result.manifest.bundles.node;
  for (const chunk of nodeManifest.chunks.filter((c) => c.isEntry)) {
    const file = path.join(root, nodeManifest.outDir, chunk.file);
    Object.assign(entries, await import(pathToFileURL(file).href));
  }
  entries.renderA();
  entries.renderB();
  entries.renderBoth();

  // Assert: each registrar saw its own entry plus the
  // shared one, with that entry's client script.
  assert.equal(globalThis.__assetsA.length, 2);
  assert.equal(globalThis.__assetsB.length, 2);
  assert.match(globalThis.__assetsA[0].scripts[0], /^\/browser-a-.*\.js$/);
  assert.match(globalThis.__assetsB[0].scripts[0], /^\/browser-b-.*\.js$/);
});

test("css url imports point at the transformed CSS asset", async (t) => {
  // Arrange: the stylesheet is also imported normally, so
  // exactly one transformed asset should exist.
  const root = makeProject(t, {
    "src/index.js":
      'import cssUrl from "./styles.css" with { type: "url", bundle: "browser" };\n' +
      "export const out = cssUrl;\n",
    "src/browser.js": 'import "./styles.css";\nexport const boot = true;\n',
    "src/styles.css": ".box { color: red; }\n",
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    bundles: {
      main: { entries: ["./src/index.js"], platform: "node" },
      browser: { entries: ["./src/browser.js"], platform: "browser" },
    },
  });
  const entry = await importEntry(root, result);

  // Assert
  const browser = result.manifest.bundles.browser;
  assert.equal(browser.cssAssets.length, 1);
  assert.equal(entry.out, "/" + browser.cssAssets[0].file);
  assert.equal(browser.assets.length, 0);
});

test("url imports default to the client bundle", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import imgUrl from "./img.png" with { type: "url" };\n' + "export const out = imgUrl;\n",
    "src/browser.js": "export const boot = true;\n",
    "src/img.png": "png",
  });
  const unknown = makeProject(t, {
    "src/index.js":
      'import imgUrl from "./img.png" with { type: "url", bundle: "nope" };\n' +
      "export const out = imgUrl;\n",
    "src/img.png": "png",
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    bundles: {
      main: { entries: ["./src/index.js"], platform: "node" },
      browser: { entries: ["./src/browser.js"], platform: "browser" },
    },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(result.manifest.bundles.browser.assets.length, 1);
  assert.equal("/" + result.manifest.bundles.browser.assets[0].file, entry.out);
  await assert.rejects(buildMain(unknown), /unknown bundle "nope" in url import/);
});

test("assets imports describe a cross-bundle entry as data", async (t) => {
  // Arrange: a server bundle importing two browser entries
  // (sharing a chunk) and a stylesheet, all as assets. No
  // bundle attribute: the client bundle is the default.
  const root = makeProject(t, {
    "src/index.js":
      'import client from "./client.js" with { type: "assets" };\n' +
      'import admin from "./admin.js" with { type: "assets" };\n' +
      'import styles from "./styles.css" with { type: "assets" };\n' +
      "export const out = { client, admin, styles };\n" +
      'export const load = () => import("./client.js", { with: { type: "assets" } });\n',
    "src/client.js":
      'import { shared } from "./shared.js";\nimport "./client.css";\nconsole.log("client", shared);\n',
    "src/admin.js": 'import { shared } from "./shared.js";\nconsole.log("admin", shared);\n',
    "src/shared.js": 'export const shared = "shared";\n',
    "src/client.css": ".client { color: blue; }\n",
    "src/styles.css": ".box { color: red; }\n",
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    bundles: {
      main: { entries: ["./src/index.js"], platform: "node" },
      browser: { platform: "browser" },
    },
  });
  const entry = await importEntry(root, result);
  const browser = result.manifest.bundles.browser;
  const emitted = (url) => fs.existsSync(path.join(root, browser.outDir, url.slice(1)));

  // Assert: object entries, fingerprinted script + preload
  // closure + styles, all emitted into the browser bundle.
  assert.equal(entry.out.client.scripts.length, 1);
  assert.match(entry.out.client.scripts[0].src, /^\/client-[0-9a-f]{8}\.js$/);
  assert.ok(emitted(entry.out.client.scripts[0].src));
  assert.equal(entry.out.admin.scripts.length, 1);
  assert.match(entry.out.admin.scripts[0].src, /^\/admin-[0-9a-f]{8}\.js$/);
  const sharedPreload = entry.out.client.preloads.find(({ href }) =>
    /^\/shared-[0-9a-f]{8}\.js$/.test(href),
  );
  assert.ok(sharedPreload, "shared chunk is in the preload closure");
  assert.ok(emitted(sharedPreload.href));
  assert.deepEqual(
    entry.out.admin.preloads.map(({ href }) => href),
    entry.out.client.preloads.map(({ href }) => href),
  );
  assert.equal(entry.out.client.styles.length, 1);
  assert.match(entry.out.client.styles[0].href, /^\/client-[0-9a-f]{8}\.css$/);
  assert.ok(emitted(entry.out.client.styles[0].href));

  // Assets roots are entries in the target bundle, even with
  // no configured browser entries.
  const entryFiles = browser.chunks.filter((c) => c.isEntry).map((c) => c.file);
  assert.deepEqual(entryFiles.sort(), [
    entry.out.admin.scripts[0].src.slice(1),
    entry.out.client.scripts[0].src.slice(1),
  ]);

  // CSS-only entry: styles populated, no scripts/preloads.
  assert.deepEqual(entry.out.styles.scripts, []);
  assert.deepEqual(entry.out.styles.preloads, []);
  assert.equal(entry.out.styles.styles.length, 1);
  assert.match(entry.out.styles.styles[0].href, /^\/styles-[0-9a-f]{8}\.css$/);
  assert.ok(emitted(entry.out.styles.styles[0].href));
  // A CSS-only assets root emits no phantom JS entry chunk.
  assert.ok(!browser.chunks.some((c) => c.modules.includes("browser::src/styles.css")));

  // Dynamic assets import resolves to the same data.
  const loaded = await entry.load();
  assert.deepEqual(loaded.default, entry.out.client);
});

test("a module can self-import its own assets", async (t) => {
  // Arrange: the browser entry self-imports statically and
  // dynamically; the server entry self-imports in its own
  // bundle while also importing the client's assets; a
  // non-entry module self-imports and is re-exported through
  // a local binding.
  const root = makeProject(t, {
    "src/server.js":
      'import client from "./client.js" with { type: "assets" };\n' +
      'import self from "./server.js" with { type: "assets", bundle: "main" };\n' +
      'export { default as re } from "./server.js" with { type: "assets", bundle: "main" };\n' +
      "export const out = { client, self };\n",
    "src/client.js":
      'import self from "./client.js" with { type: "assets" };\n' +
      'import "./client.css";\n' +
      "export const out = self;\n" +
      'export const load = () => import("./client.js", { with: { type: "assets" } });\n',
    "src/client.css": ".client { color: blue; }\n",
  });
  const libRoot = makeProject(t, {
    "src/index.js": 'import { out } from "./lib.js";\nexport { out };\n',
    "src/lib.js":
      'import self from "./lib.js" with { type: "assets", bundle: "main" };\n' +
      "export const out = self;\n",
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    bundles: {
      main: { entries: ["./src/server.js"], platform: "node" },
      browser: { entries: ["./src/client.js"], platform: "browser" },
    },
  });
  const server = await importEntry(root, result);
  const browserEntry = result.manifest.bundles.browser.chunks.find((c) => c.isEntry);
  const client = await import(
    pathToFileURL(path.join(root, result.manifest.bundles.browser.outDir, browserEntry.file)).href
  );
  const libResult = await buildMain(libRoot);
  const libEntry = await importEntry(libRoot, libResult);

  // Assert: self data matches the cross-bundle view of the
  // same entry, dynamic self-import resolves identically,
  // and the server's own styles do not claim the client's.
  assert.deepEqual(client.out, server.out.client);
  assert.match(client.out.scripts[0].src, /^\/client-[0-9a-f]{8}\.js$/);
  assert.equal(client.out.styles.length, 1);
  assert.deepEqual((await client.load()).default, client.out);
  assert.deepEqual(server.out.self.scripts, [{ src: "/server.js" }]);
  assert.deepEqual(server.out.self.styles, []);
  assert.deepEqual(server.re, server.out.self);
  assert.deepEqual(libEntry.out.scripts, [{ src: "/lib.js" }]);
});

test("assets imports reject unknown bundles and named imports", async (t) => {
  const unknown = makeProject(t, {
    "src/index.js":
      'import client from "./client.js" with { type: "assets", bundle: "nope" };\n' +
      "export const out = client;\n",
    "src/client.js": "console.log(1);\n",
  });
  const named = makeProject(t, {
    "src/index.js":
      'import { scripts } from "./client.js" with { type: "assets" };\n' +
      "export const out = scripts;\n",
    "src/client.js": "console.log(1);\n",
  });

  await assert.rejects(buildMain(unknown), /unknown bundle "nope" in assets import/);
  await assert.rejects(
    build({
      root: named,
      clientBundle: "browser",
      bundles: {
        main: { entries: ["./src/index.js"], platform: "node" },
        browser: { platform: "browser" },
      },
    }),
    /assets modules have only a default export \(the entry assets object\)/,
  );
});

test("fingerprintEntries defaults on for browser, off elsewhere", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": "export const out = 1;\n",
  });

  // Act
  const result = await build({
    root,
    bundles: {
      browser: { entries: ["./src/index.js"], platform: "browser" },
      node: { entries: ["./src/index.js"], platform: "node" },
      neutral: { entries: ["./src/index.js"], platform: "neutral" },
    },
  });

  // Assert
  assert.match(entryChunk(result, "browser").file, /^index-[0-9a-f]{8}\.js$/);
  assert.equal(entryChunk(result, "node").file, "index.js");
  assert.equal(entryChunk(result, "neutral").file, "index.js");
});

test("fingerprintEntries explicit config overrides the platform default", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": "export const out = 1;\n",
  });

  // Act
  const result = await build({
    root,
    bundles: {
      browser: { entries: ["./src/index.js"], platform: "browser", fingerprintEntries: false },
      node: { entries: ["./src/index.js"], platform: "node", fingerprintEntries: true },
    },
  });

  // Assert
  assert.equal(entryChunk(result, "browser").file, "index.js");
  assert.match(entryChunk(result, "node").file, /^index-[0-9a-f]{8}\.js$/);
  await assert.rejects(
    build({
      root,
      bundles: {
        browser: { entries: ["./src/index.js"], platform: "browser", fingerprintEntries: "yes" },
      },
    }),
    /bundle "browser": fingerprintEntries must be a boolean/,
  );
});

test("assets-only roots are entries for fingerprinting, the build log, and Sonda", async (t) => {
  // Arrange: the Cloudflare-template shape — the browser
  // bundle has no configured entries; its only root is the
  // assets import from the worker bundle.
  const files = {
    "src/index.js":
      'import client from "./client.js" with { type: "assets" };\n' +
      "export const out = client;\n",
    "src/client.js": 'console.log("client");\n',
  };
  const buildWith = async (fingerprintEntries, browserEntries = []) => {
    const root = makeProject(t, files);
    const config = {
      root,
      clientBundle: "browser",
      bundles: {
        main: { entries: ["./src/index.js"], platform: "node" },
        browser: { entries: browserEntries, platform: "browser", fingerprintEntries },
      },
    };
    const result = await build(config);
    const entry = await importEntry(root, result);
    const browser = result.manifest.bundles.browser;
    return { root, config, result, browser, src: entry.out.scripts[0].src };
  };

  // Act + Assert: default (browser) fingerprints the entry;
  // fingerprintEntries: false keeps the stable name. Both
  // point at the single emitted entry chunk.
  const hashed = await buildWith(undefined);
  assert.match(hashed.src, /^\/client-[0-9a-f]{8}\.js$/);
  assert.equal(hashed.browser.chunks.filter((c) => c.isEntry).length, 1);
  assert.equal(hashed.src, "/" + hashed.browser.chunks.find((c) => c.isEntry).file);
  assert.ok(fs.existsSync(path.join(hashed.root, hashed.browser.outDir, hashed.src.slice(1))));
  const stable = await buildWith(false);
  assert.equal(stable.src, "/client.js");
  assert.equal(stable.browser.chunks.filter((c) => c.isEntry).length, 1);
  assert.ok(fs.existsSync(path.join(stable.root, stable.browser.outDir, "client.js")));

  // Also a configured entry: still one entry chunk, no dupes.
  const configured = await buildWith(false, ["./src/client.js"]);
  assert.equal(configured.src, "/client.js");
  assert.equal(configured.browser.chunks.filter((c) => c.isEntry).length, 1);
  assert.equal(configured.browser.chunks.length, 1);

  // The build log includes the browser bundle row.
  const lines = [];
  const originalLog = console.log;
  console.log = (...args) => lines.push(args.join(" "));
  try {
    const manifest = structuredClone(stable.result.manifest);
    for (const bundle of Object.values(manifest.bundles)) {
      bundle.outDir = path.join(stable.root, bundle.outDir);
    }
    logBuildResult({ ...stable.result, manifest }, stable.config);
  } finally {
    console.log = originalLog;
  }
  assert.ok(lines.includes("browser:"), lines.join("\n"));
  assert.equal(lines.filter((line) => line.includes("src/client.js")).length, 1, lines.join("\n"));

  // Sonda connects the chunk as an entrypoint.
  const report = createSondaReport(stable.result, stable.config);
  assert.ok(
    report.connections.some(
      (c) =>
        c.kind === "entrypoint" &&
        c.source === "browser/root/client.js" &&
        c.target === "src/client.js",
    ),
    JSON.stringify(report.connections),
  );
});

test("import.meta.env reflects the build mode", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      "export const out = [import.meta.env.MODE, import.meta.env.DEV, import.meta.env.PROD];\n",
  });

  // Act
  const prod = await importEntry(root, await buildMain(root));
  const devRoot = makeProject(t, {
    "src/index.js":
      "export const out = [import.meta.env.MODE, import.meta.env.DEV, import.meta.env.PROD];\n",
  });
  const dev = await importEntry(devRoot, await buildMain(devRoot, { mode: "development" }));

  // Assert
  assert.deepEqual(prod.out, ["production", false, true]);
  assert.deepEqual(dev.out, ["development", true, false]);
});

test("import.meta.env.CONTEXT is the graph resolution context", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { ctx as altCtx } from "./alt.js" with { env: "alt" };\n' +
      "export const out = [import.meta.env.CONTEXT, altCtx, import.meta.env, import.meta.env.BUNDLE];\n",
    "src/alt.js": "export const ctx = import.meta.env.CONTEXT;\n",
  });

  // Act
  const result = await build({
    root,
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "node",
        graph: {
          resolution: { context: "react-server" },
          environments: { alt: { context: "react-client" } },
        },
      },
    },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out[0], "react-server");
  assert.equal(entry.out[1], "react-client");
  assert.equal(entry.out[2].CONTEXT, "react-server");
  assert.equal(entry.out[2].BUNDLE, "main");
  assert.equal(entry.out[3], "main");
});

test("context accepts an array: CONTEXT is the context set", async (t) => {
  // Arrange: one graph serving two frameworks; an alt
  // environment with its own set and a none environment
  // explicitly clearing the inherited set with [].
  const root = makeProject(t, {
    "src/index.js":
      'import { ctx as altCtx } from "./alt.js" with { env: "alt" };\n' +
      'import { ctx as noneCtx } from "./none.js" with { env: "none" };\n' +
      "export const out = [import.meta.env.CONTEXT, altCtx, noneCtx, import.meta.env];\n",
    "src/alt.js": "export const ctx = import.meta.env.CONTEXT;\n",
    "src/none.js": "export const ctx = import.meta.env.CONTEXT;\n",
  });

  // Act
  const result = await build({
    root,
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "node",
        graph: {
          resolution: { context: ["react-server", "vue-server", "react-server"] },
          environments: {
            alt: { context: ["react-client", "vue-client"] },
            none: { context: [] },
          },
        },
      },
    },
  });
  const entry = await importEntry(root, result);

  // Assert: duplicates deduped, order preserved.
  assert.deepEqual(entry.out[0], ["react-server", "vue-server"]);
  assert.deepEqual(entry.out[1], ["react-client", "vue-client"]);
  assert.equal(entry.out[2], undefined);
  assert.deepEqual(entry.out[3].CONTEXT, ["react-server", "vue-server"]);
});

test("invalid context config fails loudly", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": "export const out = 1;\n",
  });
  const buildWith = (context) =>
    build({
      root,
      bundles: {
        main: {
          entries: ["./src/index.js"],
          platform: "node",
          graph: { resolution: { context } },
        },
      },
    });

  // Act / Assert
  for (const context of [42, "", "  ", ["ok", ""], ["ok", 42], { name: "x" }]) {
    await assert.rejects(
      buildWith(context),
      /bundle "main": context must be a non-empty string or an array of non-empty strings/,
      JSON.stringify(context),
    );
  }
  await assert.rejects(
    build({
      root,
      bundles: {
        main: {
          entries: ["./src/index.js"],
          platform: "node",
          graph: { environments: { alt: { context: [null] } } },
        },
      },
    }),
    /bundle "main" environment "alt": context must be/,
  );
});

test("array contexts compile each framework's client and server variants", async (t) => {
  // Arrange: one client graph and one server graph, each
  // carrying every framework's context.
  const root = makeProject(t, {
    "src/App.vue": "<template><div>vue</div></template>\n",
    "src/App.svelte": "<div>svelte</div>\n",
    "src/Counter.tsx": "export function Counter() { return <div>solid</div>; }\n",
    "src/browser.js":
      'import AppVue from "./App.vue";\nimport AppSvelte from "./App.svelte";\n' +
      'import { Counter } from "./Counter.tsx";\n' +
      "export const out = [AppVue, AppSvelte, Counter];\n",
    "src/server.js":
      'import AppVue from "./App.vue";\nimport AppSvelte from "./App.svelte";\n' +
      'import { Counter } from "./Counter.tsx";\n' +
      "export const out = [AppVue, AppSvelte, Counter];\n",
  });
  const externals = ["...", "vue", "svelte", "solid-js", "@solidjs/web"];

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: {
        entries: ["./src/browser.js"],
        platform: "browser",
        graph: {
          resolution: {
            context: ["react-client", "vue-client", "svelte-client", "solid-client"],
            externals,
          },
        },
      },
      node: {
        entries: ["./src/server.js"],
        platform: "node",
        graph: {
          resolution: {
            context: ["react-server", "vue-server", "svelte-server", "solid-server"],
            externals,
          },
        },
      },
    },
    plugins: [vue(), svelte(), solid()],
  });
  const codeOf = (bundle) =>
    result.manifest.bundles[bundle].chunks
      .map((chunk) => readChunk(root, result, chunk, bundle))
      .join("\n");
  const browserCode = codeOf("browser");
  const nodeCode = codeOf("node");

  // Assert: membership picks each framework's variant.
  assert.match(browserCode, /ssrRender|render/);
  assert.ok(!browserCode.includes("ssrRender"), "vue client has no ssrRender");
  assert.ok(nodeCode.includes("ssrRender"), "vue server has ssrRender");
  assert.ok(browserCode.includes("svelte/internal/client"), "svelte client-compiled");
  assert.ok(!nodeCode.includes("svelte/internal/client"), "svelte server-compiled");
  assert.ok(browserCode.includes("getNextElement"), "solid dom-compiled");
  assert.ok(nodeCode.includes("ssrHydrationKey"), "solid ssr-compiled");
});

test("import.meta.glob expands lazy and eager patterns", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'export const lazy = import.meta.glob("./pages/*.js");\n' +
      'export const eager = import.meta.glob("./pages/*.js", { eager: true, import: "default" });\n' +
      'export const urls = import.meta.glob("./img/*.png", { eager: true, query: "?url", import: "default" });\n' +
      'export const negated = import.meta.glob(["./pages/*.js", "!./pages/b.js"], { eager: true });\n' +
      'export const alt = import.meta.glob("./pages/a.js", { eager: true, env: "alt" });\n',
    "src/browser.js": "export const boot = true;\n",
    "src/pages/a.js": 'export default "a";\nexport const name = "a";\n',
    "src/pages/b.js": 'export default "b";\nexport const name = "b";\n',
    "src/img/logo.png": "png",
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "node",
        graph: { environments: { alt: {} } },
      },
      browser: { entries: ["./src/browser.js"], platform: "browser" },
    },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(Object.keys(entry.lazy).sort(), ["./pages/a.js", "./pages/b.js"]);
  assert.equal((await entry.lazy["./pages/a.js"]()).default, "a");
  assert.deepEqual(entry.eager, { "./pages/a.js": "a", "./pages/b.js": "b" });
  assert.match(entry.urls["./img/logo.png"], /^\/logo-[0-9a-f]{8}\.png$/);
  assert.equal(result.manifest.bundles.browser.assets.length, 1);
  assert.deepEqual(Object.keys(entry.negated), ["./pages/a.js"]);
  assert.equal(entry.alt["./pages/a.js"].default, "a");
  assert.ok(
    result.manifest.bundles.main.chunks.some((c) => c.modules.includes("main:alt::src/pages/a.js")),
  );
});

test("glob caseSensitive false matches differently-cased files", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'export const insensitive = import.meta.glob("./PAGES/*.JS", { eager: true, caseSensitive: false });\n' +
      'export const sensitive = import.meta.glob("./PAGES/*.JS", { eager: true });\n',
    "src/pages/a.js": 'export default "a";\n',
  });
  const bad = makeProject(t, {
    "src/index.js": 'export const out = import.meta.glob("./pages/*.js", { eagr: true });\n',
    "src/pages/a.js": 'export default "a";\n',
  });
  const nonLiteral = makeProject(t, {
    "src/index.js":
      'const flag = true;\nexport const out = import.meta.glob("./pages/*.js", { eager: flag });\n',
    "src/pages/a.js": 'export default "a";\n',
  });

  // Act
  const entry = await importEntry(root, await buildMain(root));

  // Assert
  assert.deepEqual(Object.keys(entry.insensitive), ["./pages/a.js"]);
  assert.deepEqual(Object.keys(entry.sensitive), []);
  await assert.rejects(buildMain(bad), /unknown import\.meta\.glob option "eagr"/);
  await assert.rejects(
    buildMain(nonLiteral),
    /import\.meta\.glob option "eager" must be a boolean literal/,
  );
});

test("new URL asset references build images, css, and js chunks", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'export const img = new URL("./img.png", import.meta.url).pathname;\n' +
      'export const css = new URL("./styles.css", import.meta.url).pathname;\n' +
      'export const worker = new URL("./worker.js", import.meta.url).pathname;\n',
    "src/browser.js": "export const boot = true;\n",
    "src/img.png": "png",
    "src/styles.css": ".box { color: red; }\n",
    "src/worker.js": 'import { msg } from "./msg.js";\nself.postMessage(msg);\n',
    "src/msg.js": 'export const msg = "hi";\n',
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    bundles: {
      main: { entries: ["./src/index.js"], platform: "node" },
      browser: { entries: ["./src/browser.js"], platform: "browser" },
    },
  });
  const entry = await importEntry(root, result);
  const browser = result.manifest.bundles.browser;

  // Assert
  assert.match(entry.img, /^\/img-[0-9a-f]{8}\.png$/);
  assert.equal(entry.css, "/" + browser.cssAssets[0].file);
  assert.match(entry.worker, /^\/worker-[0-9a-f]+\.js$/);
  const workerChunk = browser.chunks.find((c) => "/" + c.file === entry.worker);
  assert.ok(workerChunk);
  assert.ok(readChunk(root, result, workerChunk, "browser").includes("hi"));
});

test("RSC client and server references are registered", async (t) => {
  // Arrange: stub runtime packages so the test needs no real React.
  const root = makeProject(t, {
    "src/server.js":
      '"use server-entry";\n' +
      'import { Counter } from "./counter.js";\n' +
      'import { greet } from "./actions.js";\n' +
      'import serverFunctions, { referenceExports } from "jundle:server-functions-manifest";\n' +
      'import { serverReferenceExports } from "jundle:ssr-manifest";\n' +
      "export const page = () => [Counter, greet];\n" +
      "export const serverManifest = { loaders: serverFunctions, referenceExports, serverReferenceExports };\n",
    "src/counter.js":
      '"use client";\nimport { Boundary } from "boundary-lib";\n' +
      "export function Counter() { return Boundary; }\n",
    // The package resolves to different files per platform:
    // browser takes `module`, node (SSR) takes `main`.
    "node_modules/boundary-lib/package.json":
      '{"name":"boundary-lib","main":"./index.cjs","module":"./index.js"}',
    "node_modules/boundary-lib/index.cjs":
      '"use client";\nexports.Boundary = function Boundary() { return "boundary"; };\n',
    "node_modules/boundary-lib/index.js":
      '"use client";\nexport function Boundary() { return "boundary"; }\n',
    "src/actions.js": '"use server";\nexport async function greet() { return "hi"; }\n',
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
      "export function registerServerReference(fn, id, name) { fn.$$id = id + '#' + name; return fn; }\n",
    "node_modules/react-server-dom-jundle/client.js":
      "export function createServerReference(id) { const f = async () => id; f.$$id = id; return f; }\n" +
      'export function useNonce() { return "test-nonce"; }\n' +
      "export function setCallServer() {}\n",
  });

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
  const [Counter, greet] = server.page();
  const moduleId = greet.$$id.split("#")[0];
  const loaded = await server.serverManifest.loaders[moduleId]?.();

  // Assert
  assert.match(Counter.$$id, /#Counter$/);
  assert.match(greet.$$id, /#greet$/);
  assert.equal(await greet(), "hi");
  assert.deepEqual(server.serverManifest.referenceExports[moduleId], ["greet"]);
  assert.deepEqual(server.serverManifest.serverReferenceExports[moduleId], ["greet"]);
  assert.equal(loaded?.greet, greet);
});

test("client components merge into chunks by server-entry usage", async (t) => {
  // Arrange: X and Y are used by both pages, Z only by page A,
  // Dyn is dynamically imported by page A, and the orphans are
  // only reachable from the client entry.
  const root = makeProject(t, {
    "src/page-a.js":
      '"use server-entry";\n' +
      'import { X } from "./x.js";\n' +
      'import { Y } from "./y.js";\n' +
      'import { Z } from "./z.js";\n' +
      "export const page = () => [X, Y, Z];\n" +
      'export const loadDyn = () => import("./dyn.js");\n',
    "src/page-b.js":
      '"use server-entry";\n' +
      'import { X } from "./x.js";\n' +
      'import { Y } from "./y.js";\n' +
      "export const page = () => [X, Y];\n",
    "src/browser.js":
      'import { OrphanA } from "./orphan-a.js";\n' +
      'import { OrphanB } from "./orphan-b.js";\n' +
      "export const orphans = [OrphanA, OrphanB];\n",
    "src/shared.js": 'export const shared = "shared";\n',
    "src/x.js":
      '"use client";\nimport { shared } from "./shared.js";\n' +
      "export function X() { return shared; }\n" +
      'export const unusedX = "UNUSED_X_MARKER";\n',
    "src/y.js": '"use client";\nexport function Y() { return "y"; }\n',
    "src/z.js":
      '"use client";\nimport { shared } from "./shared.js";\n' +
      "export function Z() { return shared; }\n",
    "src/dyn.js":
      '"use client";\nexport function Dyn() { return "dyn"; }\n' +
      'export const unusedDyn = "UNUSED_DYN_MARKER";\n',
    "src/orphan-a.js": '"use client";\nexport function OrphanA() { return "a"; }\n',
    "src/orphan-b.js": '"use client";\nexport function OrphanB() { return "b"; }\n',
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
      "export function registerServerReference(fn, id, name) { fn.$$id = id + '#' + name; return fn; }\n",
    "node_modules/react-server-dom-jundle/client.js":
      "export function createServerReference(id) { const f = async () => id; f.$$id = id; return f; }\n" +
      'export function useNonce() { return "test-nonce"; }\n' +
      "export function setCallServer() {}\n",
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: {
        entries: ["./src/browser.js"],
        graph: { resolution: { context: "react-client" } },
      },
      node: {
        entries: ["./src/page-a.js", "./src/page-b.js"],
        graph: {
          resolution: { conditions: ["react-server", "..."], context: "react-server" },
          environments: { "react-client": { context: "react-client" } },
        },
      },
    },
    plugins: [react()],
  });
  const chunkOf = (bundle, file) =>
    result.manifest.bundles[bundle].chunks.find((chunk) =>
      chunk.modules.some((module) => module.endsWith(file)),
    );

  // Assert: same-signature components share a chunk in both the
  // client bundle and the SSR graph; different signatures,
  // dynamic targets, and orphans stay separate.
  assert.equal(chunkOf("browser", "src/x.js"), chunkOf("browser", "src/y.js"));
  assert.notEqual(chunkOf("browser", "src/x.js"), chunkOf("browser", "src/z.js"));
  assert.notEqual(chunkOf("browser", "src/z.js"), chunkOf("browser", "src/dyn.js"));
  // Orphans imported directly by the client entry are ordinary
  // modules in its chunk, not split points.
  assert.equal(chunkOf("browser", "src/orphan-a.js").isEntry, true);
  assert.equal(chunkOf("browser", "src/orphan-b.js").isEntry, true);
  assert.equal(chunkOf("node", "src/x.js"), chunkOf("node", "src/y.js"));
  assert.notEqual(chunkOf("node", "src/x.js"), chunkOf("node", "src/z.js"));
  // "use client" modules are not entry points: unreferenced
  // exports tree-shake away, while a dynamically imported
  // module keeps its exports (usage cannot be tracked).
  const groupCode = readChunk(root, result, chunkOf("browser", "src/x.js"), "browser");
  const dynCode = readChunk(root, result, chunkOf("browser", "src/dyn.js"), "browser");
  assert.equal(groupCode.includes("UNUSED_X_MARKER"), false);
  assert.equal(dynCode.includes("UNUSED_DYN_MARKER"), true);
});

test("async plugin resolve and load hooks are awaited", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { v } from "virtual:thing";\nexport const out = v;\n',
  });
  const virtualId = path.join(root, "virtual-thing.js");
  const plugin = {
    name: "virtual-thing",
    async resolve(request) {
      await new Promise((resolve) => setTimeout(resolve, 5));
      if (request === "virtual:thing") {
        return { external: false, id: virtualId, moduleType: "module" };
      }
    },
    async load(id) {
      await new Promise((resolve) => setTimeout(resolve, 5));
      if (id.endsWith("virtual-thing.js")) {
        return { content: 'export const v = "from-plugin";', moduleType: "module" };
      }
    },
  };

  // Act
  const result = await buildMain(root, { plugins: [plugin] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "from-plugin");
});

test("RegExp externals keep the import and skip bundling", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { x } from "left-pad";\nexport const y = x;\n',
  });

  // Act
  const result = await build({
    root,
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "node",
        graph: { resolution: { externals: [/^left-/] } },
      },
    },
  });
  const code = readChunk(root, result, entryChunk(result));

  // Assert
  assert.equal(code.includes('from"left-pad"'), true);
  assert.deepEqual(entryChunk(result).modules, ["main::src/index.js"]);
});

test("unresolvable imports fail with a located error", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./nope.js";\n',
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      'src/index.js:1:8: Failed to resolve "./nope.js" from "src/index.js": ' +
      "no such file or directory: src/nope.js.",
  });
});

test("esModuleInterop default import of CJS is module.exports", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json": '{ "compilerOptions": { "esModuleInterop": true } }',
    "src/index.js": 'import lib from "./lib.cjs";\nexport const out = lib;\n',
    "src/lib.cjs": 'exports.answer = 42;\nexports.name = "lib";\n',
  });

  // Act
  const result = await buildMain(root, { plugins: [cjsToEsm()] });
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, { answer: 42, name: "lib" });
});

test("esModuleInterop is inherited through tsconfig extends", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json": '{ "extends": "./tsconfig.base.json" }',
    "tsconfig.base.json": '{ // comment\n  "compilerOptions": { "esModuleInterop": true, }, }',
    "src/index.js": 'import lib from "./lib.cjs";\nexport const out = lib.answer;\n',
    "src/lib.cjs": "module.exports = { answer: 42 };\n",
  });

  // Act
  const result = await buildMain(root, { plugins: [cjsToEsm()] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
});

test("default import of a CJS package that conditionally re-exports another CJS module", async (t) => {
  // Arrange: the scheduler shape — an entry default-imports a
  // package whose index conditionally assigns module.exports
  // from a require of its production/development implementation.
  const root = makeProject(t, {
    "tsconfig.json": '{ "compilerOptions": { "esModuleInterop": true } }',
    "src/index.js":
      'import Scheduler from "scheduler";\nexport const out = Scheduler.unstable_now();\n',
    "node_modules/scheduler/package.json": '{"name":"scheduler","main":"index.js"}',
    "node_modules/scheduler/index.js":
      "'use strict';\n" +
      "if (process.env.NODE_ENV === 'production') {\n" +
      "  module.exports = require('./cjs/scheduler.production.js');\n" +
      "} else {\n" +
      "  module.exports = require('./cjs/scheduler.development.js');\n" +
      "}\n",
    "node_modules/scheduler/cjs/scheduler.production.js":
      "'use strict';\nexports.unstable_now = function () { return 42; };\n",
    "node_modules/scheduler/cjs/scheduler.development.js":
      "'use strict';\nexports.unstable_now = function () { return 7; };\n",
  });

  // Act
  const result = await buildMain(root, { plugins: [cjsToEsm()] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
});

test("production build emits no chunk for the dead development branch of a CJS package", async (t) => {
  // Arrange: the scheduler shape, with a development
  // implementation whose top-level assignments are not
  // side-effect free, so only correct dead-branch elimination
  // keeps it out of the output.
  const root = makeProject(t, {
    "tsconfig.json": '{ "compilerOptions": { "esModuleInterop": true } }',
    "src/index.js":
      'import Scheduler from "scheduler";\nexport const out = Scheduler.unstable_now();\n',
    "node_modules/scheduler/package.json": '{"name":"scheduler","main":"index.js"}',
    "node_modules/scheduler/index.js":
      "'use strict';\n" +
      "if (process.env.NODE_ENV === 'production') {\n" +
      "  module.exports = require('./cjs/scheduler.production.js');\n" +
      "} else {\n" +
      "  module.exports = require('./cjs/scheduler.development.js');\n" +
      "}\n",
    "node_modules/scheduler/cjs/scheduler.production.js":
      "'use strict';\nexports.unstable_now = function () { return 42; };\n",
    "node_modules/scheduler/cjs/scheduler.development.js":
      "'use strict';\nexports.unstable_now = function () { return 7; };\n",
  });

  // Act
  const result = await buildMain(root, { plugins: [cjsToEsm()] });
  const entry = await importEntry(root, result);
  const chunks = result.manifest.bundles.main.chunks;

  // Assert
  assert.equal(entry.out, 42);
  assert.equal(
    chunks.some((chunk) => chunk.file.includes("development")),
    false,
  );
  assert.equal(
    chunks.some((chunk) => chunk.modules.some((module) => module.includes("development"))),
    false,
  );
});

test("default import of CJS without esModuleInterop fails with an explanation", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import lib from "./lib.cjs";\nexport const out = lib;\n',
    "src/lib.cjs": "exports.answer = 42;\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root, { plugins: [cjsToEsm()] }), {
    message:
      'src/index.js:1:8: Cannot resolve export "default" of main::src/lib.cjs ' +
      'imported by main::src/index.js: "src/lib.cjs" is a CommonJS module with ' +
      "no default export, and esModuleInterop is not enabled. " +
      'Set "esModuleInterop": true in tsconfig.json compilerOptions to import ' +
      "module.exports as the default, or use a named import.",
  });
});

test("missing named export import fails loudly", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { nope } from "./lib.js";\nexport const out = nope;\n',
    "src/lib.js": "export const answer = 42;\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      'src/index.js:1:10: Cannot resolve export "nope" of main::src/lib.js ' +
      "imported by main::src/index.js",
  });
});

test("missing named export re-export fails loudly", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'export { nope } from "./lib.js";\n',
    "src/lib.js": "export const answer = 42;\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      /Cannot resolve export "nope" of main::src\/lib\.js re-exported by main::src\/index\.js/,
  });
});

test("missing named export from CommonJS fails loudly", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { nope } from "./lib.cjs";\nexport const out = nope;\n',
    "src/lib.cjs": "exports.answer = 42;\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root, { plugins: [cjsToEsm()] }), {
    message: /Cannot resolve export "nope" of main::src\/lib\.cjs imported by main::src\/index\.js/,
  });
});

test("plugin virtual ids reach the load hook verbatim and key the manifest", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { v } from "virtual:thing";\nexport const out = v;\n',
  });
  const loadedIds = [];
  const plugin = {
    name: "virtual-thing",
    resolve(request) {
      if (request === "virtual:thing") {
        return { external: false, id: "virtual:thing", moduleType: "module" };
      }
    },
    load(id) {
      loadedIds.push(id);
      if (id === "virtual:thing") {
        return { content: 'export const v = "virtual";', moduleType: "module" };
      }
    },
  };

  // Act
  const result = await buildMain(root, { plugins: [plugin] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "virtual");
  assert.deepEqual(loadedIds, ["virtual:thing"]);
  assert.deepEqual(entryChunk(result).modules, ["main::src/index.js", "main::virtual:thing"]);
});

test("null-prefixed plugin ids are virtual modules", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { v } from "thing";\nexport const out = v;\n',
  });
  const plugin = {
    name: "null-virtual",
    resolve(request) {
      if (request === "thing") {
        return { external: false, id: "\0thing", moduleType: "module" };
      }
    },
    load(id) {
      if (id === "\0thing") {
        return { content: 'export const v = "null-virtual";', moduleType: "module" };
      }
    },
  };

  // Act
  const result = await buildMain(root, { plugins: [plugin] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "null-virtual");
  assert.deepEqual(entryChunk(result).modules, ["main::src/index.js", "main::\0thing"]);
});

test("CommonJS without the cjs plugin fails with a hint to add it", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { answer } from "./lib.cjs";\nexport const out = answer;\n',
    "src/lib.cjs": "exports.answer = 42;\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      '"src/lib.cjs" is a CommonJS module, but the cjsToEsm plugin is not enabled. ' +
      'Add cjsToEsm() from "jundle/plugins/cjs-to-esm" to the plugins array ' +
      "to bundle CommonJS modules, or mark it external.",
  });
});

test("JSON import attribute gives the parsed value as default export", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import data from "./data.json" with { type: "json" };\nexport const out = data;\n',
    "src/data.json": '{"name":"jundle","count":3,"nested":[true,null]}',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, { name: "jundle", count: 3, nested: [true, null] });
});

test("JSON module keeps __proto__ as an own property like JSON.parse", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import data from "./data.json" with { type: "json" };\n' +
      "export const own = Object.prototype.hasOwnProperty.call(data, '__proto__');\n" +
      "export const value = data.__proto__.polluted;\n",
    "src/data.json": '{"__proto__":{"polluted":"no"}}',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.own, true);
  assert.equal(entry.value, "no");
  assert.equal({}.polluted, undefined);
});

test("JSON type attribute parses contents regardless of extension", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import data from "./data.js" with { type: "json" };\nexport const out = data.answer;\n',
    "src/data.js": '{"answer":42}',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
});

test("importing JSON without the type attribute fails with a hint", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import data from "./data.json";\nexport const out = data;\n',
    "src/data.json": '{"answer":42}',
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      '"src/data.json" is a JSON module and must be imported with a type attribute: ' +
      'import data from "src/data.json" with { type: "json" }. ' +
      "JSON modules have only a default export, the parsed JSON value.",
  });
});

test("invalid JSON fails with a located error", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import data from "./data.json" with { type: "json" };\nexport const out = data;\n',
    "src/data.json": '{\n  "answer": 42,\n}',
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      "src/data.json:3:1: invalid JSON module: the file contents are not valid JSON " +
      "(JSON modules are parsed with JSON.parse semantics).",
  });
});

test("named import from a JSON module fails because only default exists", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { answer } from "./data.json" with { type: "json" };\nexport const out = answer;\n',
    "src/data.json": '{"answer":42}',
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      'src/index.js:1:10: Cannot resolve export "answer" of main::src/data.json?type=json ' +
      "imported by main::src/index.js: json modules have only a default export " +
      "(the parsed JSON value). Import the default and read the property from it.",
  });
});

test("text import attribute gives the file contents as default export", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import text from "./note.txt" with { type: "text" };\nexport const out = text;\n',
    "src/note.txt": 'hello\n"quoted" \\ text\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 'hello\n"quoted" \\ text\n');
});

test("same file imported as JSON and as text is two modules", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import data from "./data.json" with { type: "json" };\n' +
      'import text from "./data.json" with { type: "text" };\n' +
      "export const out = [data.answer, text];\n",
    "src/data.json": '{"answer":42}',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, [42, '{"answer":42}']);
  assert.deepEqual(entryChunk(result).modules, [
    "main::src/index.js",
    "main::src/data.json?type=text",
    "main::src/data.json?type=json",
  ]);
});

test("unknown import attribute type fails with a located error", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import data from "./data.json" with { type: "yaml" };\nexport const out = data;\n',
    "src/data.json": '{"answer":42}',
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      'src/index.js:1:45: unsupported import attribute type "yaml": supported types ' +
      'are "json" (JSON modules), "text" (import text), "url" (asset URL), ' +
      'and "assets" (entry assets). ' +
      "Remove the type " +
      "attribute to import the module as JavaScript.",
  });
});

test("re-exporting a JSON default export works with the type attribute", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'export { default as data } from "./data.json" with { type: "json" };\n',
    "src/data.json": '{"answer":42}',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.data, { answer: 42 });
});

test("dynamic import with JSON type attribute resolves to the parsed value", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'export const load = () => import("./data.json", { with: { type: "json" } });\n',
    "src/data.json": '{"answer":42}',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const loaded = await entry.load();

  // Assert
  assert.deepEqual(loaded.default, { answer: 42 });
});

test("dynamic import with text type attribute resolves to the contents", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'export const load = () => import("./note.txt", { with: { type: "text" } });\n',
    "src/note.txt": "dynamic text",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const loaded = await entry.load();

  // Assert
  assert.equal(loaded.default, "dynamic text");
});

test("type and env import attributes coexist", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import data from "./data.json" with { type: "json", env: "alt" };\nexport const out = data.answer;\n',
    "src/data.json": '{"answer":42}',
  });

  // Act
  const result = await build({
    root,
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "node",
        graph: { environments: { alt: {} } },
      },
    },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
  assert.deepEqual(entryChunk(result).modules, [
    "main::src/index.js",
    "main:alt::src/data.json?type=json",
  ]);
});

test("external JSON import keeps its type attribute for the runtime", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import data from "pkg/data.json" with { type: "json" };\nexport const out = data.answer;\n',
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","exports":{"./data.json":"./data.json"}}',
    "node_modules/pkg/data.json": '{"answer":42}',
  });

  // Act
  const result = await build({
    root,
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "node",
        graph: { resolution: { externals: ["pkg"] } },
      },
    },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
});

test("shared chunk facade exports keep their names for a CJS library", async (t) => {
  // Arrange: two dynamic entries share a CJS library with
  // many named exports, so it lands in a shared chunk whose
  // facade re-exports them (the React template shape).
  const names = [
    "createContext",
    "useState",
    "useEffect",
    "useSyncExternalStore",
    "startTransition",
    "useActionState",
    "useOptimistic",
    "createFromReadableStream",
  ];
  const lib = names.map((name, i) => `exports.${name} = () => ${i};`).join("\n") + "\n";
  const imports = names.join(", ");
  const root = makeProject(t, {
    "src/index.js":
      'export const loadA = () => import("./a.js");\n' +
      'export const loadB = () => import("./b.js");\n',
    "src/a.js": `import { ${imports} } from "./lib.cjs";\nexport const value = [${names
      .map((name) => `${name}()`)
      .join(", ")}];\n`,
    "src/b.js": `import { ${imports} } from "./lib.cjs";\nexport const value = [${names
      .map((name) => `${name}()`)
      .join(", ")}];\n`,
    "src/lib.cjs": lib,
  });

  // Act
  const result = await buildMain(root, { plugins: [cjsToEsm()] });
  const entry = await importEntry(root, result);
  const a = await entry.loadA();
  const b = await entry.loadB();

  // Assert
  assert.deepEqual(a.value, [0, 1, 2, 3, 4, 5, 6, 7]);
  assert.deepEqual(b.value, [0, 1, 2, 3, 4, 5, 6, 7]);
});

test("generic cross-context hooks generate client references and chain server transforms", async (t) => {
  // Arrange: no framework plugin; two generic plugins. The
  // first declines the client reference, the second
  // generates it. Both transform the "use server" module in
  // place, in order.
  const calls = [];
  const first = {
    name: "first",
    transformClientModuleForServerGraph(args) {
      calls.push(["first-client", args.fromContext, args.toContext]);
      return null;
    },
    transformServerModuleForServerGraph(args) {
      calls.push(["first-server", args.context, args.exports.map((e) => e.name)]);
      return {
        content: args.content + '\nexport const firstMark = "first";\n',
        moduleType: "module",
      };
    },
  };
  const second = {
    name: "second",
    transformClientModuleForServerGraph(args) {
      calls.push(["second-client", args.exports.map((e) => e.name)]);
      const lines = args.exports
        .filter((e) => e.name)
        .map((e) => `export const ${e.name} = "ref:${e.name}";`);
      return { content: lines.join("\n") + "\n", moduleType: "module" };
    },
    transformServerModuleForServerGraph(args) {
      calls.push(["second-server", args.content.includes("firstMark")]);
      return {
        content: args.content + '\nexport const secondMark = "second";\n',
        moduleType: "module",
      };
    },
  };
  const root = makeProject(t, {
    "src/server.js":
      'import { Counter } from "./counter.js";\n' +
      'import { greet, firstMark, secondMark } from "./actions.js";\n' +
      "export const out = [Counter, firstMark, secondMark];\n" +
      "export const greetOut = greet;\n",
    "src/counter.js": '"use client";\nexport function Counter() { return "real"; }\n',
    "src/actions.js": '"use server";\nexport async function greet() { return "hi"; }\n',
    "src/browser.js": 'import { Counter } from "./counter.js";\nexport const out = Counter;\n',
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: {
        entries: ["./src/browser.js"],
        platform: "browser",
        graph: { resolution: { context: "react-client" } },
      },
      node: {
        entries: ["./src/server.js"],
        platform: "node",
        graph: {
          resolution: { context: "react-server" },
          environments: { "react-client": { context: "react-client" } },
        },
      },
    },
    plugins: [first, second],
  });
  const entry = await importEntry(root, result, "node");

  // Assert: the server graph got the second plugin's
  // generated reference (not the real component), the server
  // module kept its identity with both in-place transforms
  // applied in order, and the hooks saw the contexts/exports.
  assert.deepEqual(entry.out, ["ref:Counter", "first", "second"]);
  assert.equal(await entry.greetOut(), "hi");
  assert.deepEqual(calls, [
    ["first-client", "react-server", "react-client"],
    ["second-client", ["Counter"]],
    ["first-server", "react-server", ["greet"]],
    ["second-server", true],
  ]);
});

test("cross-context hooks receive context arrays for multi-context graphs", async (t) => {
  // Arrange: client and server graphs each carry two
  // frameworks' contexts; routing is by intersection.
  const calls = [];
  const plugin = {
    name: "multi",
    transformClientModuleForServerGraph(args) {
      calls.push(["client", args.fromContext, args.toContext]);
      return {
        content: 'export const Counter = "ref:Counter";\n',
        moduleType: "module",
      };
    },
    transformServerModuleForServerGraph(args) {
      calls.push(["server", args.context]);
      return null;
    },
  };
  const root = makeProject(t, {
    "src/server.js":
      'import { Counter } from "./counter.js";\nimport "./actions.js";\n' +
      "export const out = Counter;\n",
    "src/counter.js": '"use client";\nexport const Counter = "real";\n',
    "src/actions.js": '"use server";\nexport async function greet() { return "hi"; }\n',
    "src/browser.js": 'import { Counter } from "./counter.js";\nexport const out = Counter;\n',
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: {
        entries: ["./src/browser.js"],
        platform: "browser",
        graph: { resolution: { context: ["react-client", "vue-client"] } },
      },
      node: {
        entries: ["./src/server.js"],
        platform: "node",
        graph: {
          resolution: { context: ["react-server", "vue-server"] },
          environments: { ssr: { context: ["react-client", "vue-client"] } },
        },
      },
    },
    plugins: [plugin],
  });
  const server = await importEntry(root, result, "node");
  const browser = await importEntry(root, result, "browser");

  // Assert: routed from the server graph, in place in the
  // client graph, hook args carry the full sets.
  assert.equal(server.out, "ref:Counter");
  assert.equal(browser.out, "real");
  assert.deepEqual(calls, [
    ["client", ["react-server", "vue-server"], ["react-client", "vue-client"]],
    ["server", ["react-server", "vue-server"]],
  ]);
});

test("transformClientModuleForServerGraph first non-null result wins", async (t) => {
  // Arrange: both plugins generate a reference.
  const calls = [];
  const reference = (name, mark) => ({
    name,
    transformClientModuleForServerGraph() {
      calls.push(name);
      return { content: `export const Counter = "${mark}";\n`, moduleType: "module" };
    },
  });
  const root = makeProject(t, {
    "src/server.js": 'import { Counter } from "./counter.js";\nexport const out = Counter;\n',
    "src/counter.js": '"use client";\nexport function Counter() { return "real"; }\n',
    "src/browser.js": "export const out = 1;\n",
  });

  // Act
  const result = await build({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: {
        entries: ["./src/browser.js"],
        platform: "browser",
        graph: { resolution: { context: "react-client" } },
      },
      node: {
        entries: ["./src/server.js"],
        platform: "node",
        graph: {
          resolution: { context: "react-server" },
          environments: { "react-client": { context: "react-client" } },
        },
      },
    },
    plugins: [reference("p1", "first"), reference("p2", "second")],
  });
  const entry = await importEntry(root, result, "node");

  // Assert: the first plugin's reference is used and the
  // second plugin is never consulted.
  assert.equal(entry.out, "first");
  assert.deepEqual(calls, ["p1"]);
});

test("a core child killed by a signal rejects with the signal and its stderr", async (t) => {
  // Arrange: a stand-in core that reports a diagnostic on
  // stderr, then dies by signal once a request is in flight.
  // The exit event's code is null for a signal kill; the
  // error must name the signal and carry the diagnostic
  // instead of "exited with code null".
  const root = makeProject(t, { "src/index.js": "export const x = 1;\n" });
  const fake = path.join(root, "fake-core.mjs");
  fs.writeFileSync(
    fake,
    "#!/usr/bin/env node\n" +
      "process.stdin.once('data', () => {\n" +
      "  console.error('fake core: simulated panic diagnostic');\n" +
      "  process.kill(process.pid, 'SIGKILL');\n" +
      "});\n",
  );
  fs.chmodSync(fake, 0o755);
  const previous = process.env.JUNDLE_CORE_BIN;
  process.env.JUNDLE_CORE_BIN = fake;
  t.after(() => {
    if (previous === undefined) delete process.env.JUNDLE_CORE_BIN;
    else process.env.JUNDLE_CORE_BIN = previous;
  });

  // Act / Assert.
  await assert.rejects(buildMain(root), (error) => {
    assert.match(error.message, /killed by SIGKILL/);
    assert.match(error.message, /simulated panic diagnostic/);
    assert.doesNotMatch(error.message, /code null/);
    return true;
  });
});

test("a core child exiting non-zero rejects with the code and its stderr", async (t) => {
  const root = makeProject(t, { "src/index.js": "export const x = 1;\n" });
  const fake = path.join(root, "fake-core.mjs");
  fs.writeFileSync(
    fake,
    "#!/usr/bin/env node\n" +
      "process.stdin.once('data', () => {\n" +
      "  console.error('fake core: could not load the graph');\n" +
      "  process.exit(3);\n" +
      "});\n",
  );
  fs.chmodSync(fake, 0o755);
  const previous = process.env.JUNDLE_CORE_BIN;
  process.env.JUNDLE_CORE_BIN = fake;
  t.after(() => {
    if (previous === undefined) delete process.env.JUNDLE_CORE_BIN;
    else process.env.JUNDLE_CORE_BIN = previous;
  });

  await assert.rejects(buildMain(root), (error) => {
    assert.match(error.message, /exited with code 3/);
    assert.match(error.message, /could not load the graph/);
    return true;
  });
});

test("a core child dead on arrival rejects instead of hanging", { timeout: 15000 }, async (t) => {
  // Arrange: the stand-in dies before any request is made.
  const root = makeProject(t, { "src/index.js": "export const x = 1;\n" });
  const fake = path.join(root, "fake-core.mjs");
  fs.writeFileSync(
    fake,
    "#!/usr/bin/env node\n" +
      "console.error('fake core: died immediately');\n" +
      "process.exit(1);\n",
  );
  fs.chmodSync(fake, 0o755);
  const previous = process.env.JUNDLE_CORE_BIN;
  process.env.JUNDLE_CORE_BIN = fake;
  t.after(() => {
    if (previous === undefined) delete process.env.JUNDLE_CORE_BIN;
    else process.env.JUNDLE_CORE_BIN = previous;
  });

  await assert.rejects(buildMain(root), (error) => {
    assert.match(error.message, /exited with code 1/);
    assert.match(error.message, /died immediately/);
    return true;
  });
});

test("a binding aliased through a re-export chain avoids names shadowed in the aliaser", async (t) => {
  // Arrange: the defining module is reached through a barrel,
  // so the aliasing module is not a direct importer of the
  // definer. Its nested `shift` parameter would shadow the
  // bare wide name at the alias's use site; the claim must
  // take a suffixed name instead of failing the build.
  const root = makeProject(t, {
    "src/shift.js": 'export function shift() { return "shift"; }\n',
    "src/barrel.js": 'export { shift } from "./shift.js";\n',
    "src/index.js":
      'import { shift as floatingShift } from "./barrel.js";\n' +
      "export function use(shift) { return floatingShift() + shift; }\n",
  });

  // Act / Assert: builds, and the alias still reads the
  // imported binding, not the parameter.
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  assert.equal(entry.use("x"), "shiftx");
});
