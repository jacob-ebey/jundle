// Behavior tests for @jundle/tailwindcss through the public
// build() API: emitted CSS assets are read back from the
// manifest. Run with `pnpm test` from the repo root.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

import { build } from "../packages/jundle/dist/node/mod.js";
import { tailwindcss } from "../packages/jundle-tailwindcss/dist/node/mod.js";

function makeProject(t, files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-tailwind-test-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, "package.json"), '{"type":"module"}');
  for (const [file, contents] of Object.entries(files)) {
    const dest = path.join(root, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  }
  return root;
}

function buildMain(root, bundle = {}, plugins = [tailwindcss()]) {
  return build({
    root,
    bundles: { main: { entries: ["./src/index.js"], platform: "node", ...bundle } },
    plugins,
  });
}

function readCssAssets(root, result) {
  const manifest = result.manifest.bundles.main;
  return manifest.cssAssets.map((asset) =>
    fs.readFileSync(path.join(root, manifest.outDir, asset.file), "utf8"),
  );
}

async function importEntry(root, result) {
  const manifest = result.manifest.bundles.main;
  const entry = manifest.chunks.find((chunk) => chunk.isEntry);
  return import(pathToFileURL(path.join(root, manifest.outDir, entry.file)).href);
}

test("utilities are generated from JSX and HTML candidates", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./app.css";\nexport const out = "ran";\n',
    "src/app.css":
      '@import "tailwindcss";\n@theme { --color-brand: #123456; }\n',
    "src/App.jsx":
      'export const App = () => <div className="p-4 hover:bg-red-500" />;\n',
    "index.html": '<div class="w-[10px] bg-brand"></div>\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const [css] = readCssAssets(root, result);

  // Assert
  assert.equal(entry.out, "ran");
  assert.match(css, /\.p-4\{/);
  assert.match(css, /\.hover\\:bg-red-500:hover/);
  assert.match(css, /\.w-\\\[10px\\\]\{width:10px\}/);
  assert.match(css, /\.bg-brand\{background-color:var\(--color-brand\)\}/);
  assert.match(css, /--color-brand:#123456/);
  // Unused utilities are not generated.
  assert.ok(!css.includes(".underline"), css);
  assert.ok(!css.includes(".m-8"), css);
});

test("@apply works in plain CSS without a Tailwind import", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./app.css";\nexport const out = "ran";\n',
    "src/app.css": ".btn { @apply p-4 font-bold; }\n",
  });

  // Act
  const result = await buildMain(root);
  const [css] = readCssAssets(root, result);

  // Assert
  assert.match(css, /\.btn\{[^}]*padding:calc\(var\(--spacing/);
  assert.match(css, /\.btn\{[^}]*font-weight:var\(--font-weight-bold, 700\)/);
});

test("non-Tailwind CSS is left untouched", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./app.css";\nexport const out = "ran";\n',
    "src/app.css":
      "/* mentions @apply and @theme in prose */\n.plain { color: red; }\n",
  });

  // Act
  const result = await buildMain(root);
  const [css] = readCssAssets(root, result);

  // Assert
  assert.equal(css, ".plain{color:red}");
});

test("CSS modules are unaffected, including @reference @apply", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import * as styles from "./styles.module.css";\n' +
      'import "./plain.module.css";\nexport const out = styles;\n',
    "src/styles.module.css":
      '@reference "tailwindcss";\n.btn { @apply p-4; }\n',
    "src/plain.module.css": ".box { color: red; }\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const css = readCssAssets(root, result).join("\n");

  // Assert
  assert.match(entry.out.btn, /^btn_[0-9a-f]+$/);
  assert.ok(css.includes(`.${entry.out.btn}{`), css);
  assert.match(css, /padding:calc\(var\(--spacing/);
  assert.match(css, /\.box_[0-9a-f]+\{color:red\}/);
});

test("generated CSS is minified by default and readable with minify false", async (t) => {
  // Arrange
  const files = {
    "src/index.js": 'import "./app.css";\nexport const out = "ran";\n',
    "src/app.css": '@import "tailwindcss";\n',
    "index.html": '<div class="p-4"></div>\n',
  };
  const minifiedRoot = makeProject(t, files);
  const readableRoot = makeProject(t, files);

  // Act
  const [minified] = readCssAssets(minifiedRoot, await buildMain(minifiedRoot));
  const [readable] = readCssAssets(
    readableRoot,
    await buildMain(readableRoot, { minify: false }),
  );

  // Assert
  assert.ok(!minified.includes("\n  "), minified.slice(0, 200));
  assert.ok(readable.includes("\n  "), readable.slice(0, 200));
  assert.ok(minified.length < readable.length);
});

test("repeat builds produce identical CSS", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./app.css";\nexport const out = "ran";\n',
    "src/app.css": '@import "tailwindcss";\n',
    "index.html": '<div class="p-4 hover:bg-red-500"></div>\n',
  });

  // Act
  const first = readCssAssets(root, await buildMain(root));
  const second = readCssAssets(root, await buildMain(root));

  // Assert
  assert.deepEqual(second, first);
});

test("local url() in Tailwind CSS is rewritten by the core", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./app.css";\nexport const out = "ran";\n',
    "src/app.css":
      '@import "tailwindcss";\n.hero { background: url("./dot.png"); }\n',
    "src/dot.png": "PNGDATA",
    "index.html": '<div class="p-4"></div>\n',
  });

  // Act
  const result = await buildMain(root);
  const [css] = readCssAssets(root, result);
  const match = css.match(/url\("\.\/(dot-[0-9a-f]+\.png)"\)/);

  // Assert
  assert.ok(match, css);
  const emitted = fs.readFileSync(
    path.join(root, result.manifest.bundles.main.outDir, match[1]),
    "utf8",
  );
  assert.equal(emitted, "PNGDATA");
});

test("base option scopes automatic source detection", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./app.css";\nexport const out = "ran";\n',
    "src/app.css": '@import "tailwindcss";\n',
    "src/App.jsx": 'export const App = () => <div className="p-4" />;\n',
    "index.html": '<div class="underline"></div>\n',
  });

  // Act
  const result = await buildMain(root, {}, [
    tailwindcss({ base: path.join(root, "src"), optimize: true }),
  ]);
  const [css] = readCssAssets(root, result);

  // Assert
  assert.match(css, /\.p-4\{/);
  assert.ok(!css.includes(".underline"), css);
});

test("compile failures name the stylesheet", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import "./app.css";\nexport const out = "ran";\n',
    "src/app.css":
      '@import "tailwindcss";\n.btn { @apply no-such-utility; }\n',
  });

  // Act / Assert
  await assert.rejects(buildMain(root), /Tailwind CSS compilation failed for .*app\.css/);
});
