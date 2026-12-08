// Behavior tests for watch mode: full bundle rebuilds on change,
// broken edits keep last good output, stale outputs are cleaned,
// transform dependencies invalidate cached transforms.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

import { build, watch } from "../packages/jundle/dist/node/mod.js";

function makeProject(t, files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-watch-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, "package.json"), '{"type":"module"}');
  for (const [file, contents] of Object.entries(files)) {
    const dest = path.join(root, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  }
  return root;
}

function config(root, extra = {}) {
  return {
    root,
    bundles: { main: { entries: ["./src/index.js"], platform: "node" } },
    ...extra,
  };
}

// Collect onBuild events; waitFor resolves on the next matching one.
function events() {
  const seen = [];
  const waiters = [];
  return {
    onBuild(error, result) {
      const event = { error, result };
      seen.push(event);
      for (const waiter of waiters) waiter(event);
    },
    waitFor(predicate, timeoutMs = 15000) {
      const existing = seen.find(predicate);
      if (existing) return Promise.resolve(existing);
      return new Promise((resolve, reject) => {
        const timer = setTimeout(
          () => reject(new Error("timed out waiting for watch build")),
          timeoutMs,
        );
        waiters.push((event) => {
          if (predicate(event)) {
            clearTimeout(timer);
            resolve(event);
          }
        });
      });
    },
    seen,
  };
}

async function importEntry(root, result) {
  const manifest = result.manifest.bundles.main;
  const entry = manifest.chunks.find((chunk) => chunk.isEntry);
  const file = path.join(root, manifest.outDir, entry.file);
  return import(`${pathToFileURL(file).href}?t=${Date.now()}-${Math.random()}`);
}

test("watch rebuilds on edit and output matches a cold build", async (t) => {
  const root = makeProject(t, {
    "src/index.js": 'import { msg } from "./msg.js";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "one";\n',
  });
  const ev = events();
  const handle = await watch(config(root), { onBuild: ev.onBuild });
  t.after(() => handle.close());

  const first = await ev.waitFor((e) => e.result);
  assert.equal((await importEntry(root, first.result)).out, "one");

  fs.writeFileSync(path.join(root, "src/msg.js"), 'export const msg = "two";\n');
  const second = await ev.waitFor((e) => e.result && e.result !== first.result);
  assert.equal((await importEntry(root, second.result)).out, "two");

  // Cold-build oracle: same files on disk.
  const cold = await build(config(root, { output: { dir: "dist-cold" } }));
  const read = (result) => {
    const manifest = result.manifest.bundles.main;
    const entry = manifest.chunks.find((chunk) => chunk.isEntry);
    return fs.readFileSync(path.join(root, manifest.outDir, entry.file), "utf8");
  };
  assert.equal(read(second.result), read(cold));
});

test("watch keeps last good output on a broken edit, then recovers", async (t) => {
  const root = makeProject(t, {
    "src/index.js": 'export const out = "ok";\n',
  });
  const ev = events();
  const handle = await watch(config(root), { onBuild: ev.onBuild });
  t.after(() => handle.close());
  const first = await ev.waitFor((e) => e.result);
  const entryFile = path.join(
    root,
    first.result.manifest.bundles.main.outDir,
    first.result.manifest.bundles.main.chunks.find((c) => c.isEntry).file,
  );
  const goodCode = fs.readFileSync(entryFile, "utf8");

  fs.writeFileSync(path.join(root, "src/index.js"), "export const out = ;\n");
  const broken = await ev.waitFor((e) => e.error);
  assert.ok(broken.error.message.length > 0);
  assert.equal(fs.readFileSync(entryFile, "utf8"), goodCode);

  fs.writeFileSync(path.join(root, "src/index.js"), 'export const out = "fixed";\n');
  const fixed = await ev.waitFor((e) => e.result && e.result !== first.result);
  assert.equal((await importEntry(root, fixed.result)).out, "fixed");
});

test("watch recovers from a broken edit under a symlinked root", async (t) => {
  // macOS tmpdir is a symlink (/var -> /private/var): the
  // configured root and fs event paths must canonicalize to
  // the same watched-file paths or edits are filtered out.
  const real = makeProject(t, {
    "src/index.js": 'export const out = "ok";\n',
  });
  const root = `${real}-link`;
  fs.symlinkSync(real, root, "dir");
  t.after(() => fs.rmSync(root, { force: true }));
  const ev = events();
  const handle = await watch(config(root), { onBuild: ev.onBuild });
  t.after(() => handle.close());
  const first = await ev.waitFor((e) => e.result);

  fs.writeFileSync(path.join(root, "src/index.js"), "export const out = ;\n");
  await ev.waitFor((e) => e.error);

  fs.writeFileSync(path.join(root, "src/index.js"), 'export const out = "fixed";\n');
  const fixed = await ev.waitFor((e) => e.result && e.result !== first.result);
  assert.equal((await importEntry(root, fixed.result)).out, "fixed");
});

test("watch deletes stale manifest-owned outputs", async (t) => {
  const root = makeProject(t, {
    "src/index.js": 'export const load = () => import("./lazy.js");\n',
    "src/lazy.js": 'export const value = "lazy";\n',
  });
  const ev = events();
  const handle = await watch(config(root), { onBuild: ev.onBuild });
  t.after(() => handle.close());
  const first = await ev.waitFor((e) => e.result);
  const outDir = path.join(root, first.result.manifest.bundles.main.outDir);
  const firstFiles = fs.readdirSync(outDir);
  assert.ok(firstFiles.length > 1, "entry + lazy chunk");

  fs.writeFileSync(path.join(root, "src/index.js"), "export const load = null;\n");
  await ev.waitFor((e) => e.result && e.result !== first.result);
  const secondFiles = fs.readdirSync(outDir);
  assert.ok(secondFiles.length < firstFiles.length, "lazy chunk removed");
});

test("watch invalidates cached transforms via declared dependencies", async (t) => {
  const root = makeProject(t, {
    "src/index.js": 'export const out = "PLACEHOLDER";\n',
    "src/value.txt": "first",
  });
  let transforms = 0;
  const plugin = {
    name: "test:placeholder",
    transform(_type, content, id) {
      if (!id.endsWith("index.js")) return null;
      transforms++;
      const value = fs.readFileSync(path.join(root, "src/value.txt"), "utf8");
      return {
        content: String(content).replace("PLACEHOLDER", value),
        moduleType: "module",
        dependencies: [path.join(root, "src/value.txt")],
      };
    },
  };
  const ev = events();
  const handle = await watch(config(root, { plugins: [plugin] }), {
    onBuild: ev.onBuild,
  });
  t.after(() => handle.close());
  const first = await ev.waitFor((e) => e.result);
  assert.equal((await importEntry(root, first.result)).out, "first");

  fs.writeFileSync(path.join(root, "src/value.txt"), "second");
  const second = await ev.waitFor((e) => e.result && e.result !== first.result);
  assert.equal((await importEntry(root, second.result)).out, "second");
  assert.ok(transforms >= 2);
});

test("watch stops on abort signal", async (t) => {
  const root = makeProject(t, { "src/index.js": "export const out = 1;\n" });
  const ev = events();
  const controller = new AbortController();
  await watch(config(root), { onBuild: ev.onBuild, signal: controller.signal });
  await ev.waitFor((e) => e.result);
  controller.abort();
  const count = ev.seen.length;
  fs.writeFileSync(path.join(root, "src/index.js"), "export const out = 2;\n");
  await new Promise((resolve) => setTimeout(resolve, 300));
  assert.equal(ev.seen.length, count);
});

test("watch defaults to production mode like build", async (t) => {
  const root = makeProject(t, {
    "src/index.js":
      "export const out = process.env.NODE_ENV;\nexport const mode = import.meta.env.MODE;\n",
  });
  const ev = events();
  const handle = await watch(config(root), { onBuild: ev.onBuild });
  t.after(() => handle.close());
  const first = await ev.waitFor((e) => e.result);
  const entry = await importEntry(root, first.result);
  assert.equal(entry.out, "production");
  assert.equal(entry.mode, "production");
});

test("watch runs in development mode when configured", async (t) => {
  const root = makeProject(t, {
    "src/index.js":
      "export const out = process.env.NODE_ENV;\nexport const mode = import.meta.env.MODE;\n",
  });
  const ev = events();
  const handle = await watch(config(root, { mode: "development" }), {
    onBuild: ev.onBuild,
  });
  t.after(() => handle.close());
  const first = await ev.waitFor((e) => e.result);
  const entry = await importEntry(root, first.result);
  assert.equal(entry.out, "development");
  assert.equal(entry.mode, "development");
});
