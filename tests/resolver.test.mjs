// Behavior tests for native module resolution (src/resolver.zig),
// exercised through the public build() API: each test arranges a
// fresh project, builds it, and asserts by executing the emitted
// bundle (or on the manifest / error where that is the contract).
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

import { build } from "../packages/jundle/dist/node/mod.js";
import { cjsToEsm } from "../packages/jundle/dist/node/plugins/cjs-to-esm.js";

// Arrange helper: write a project to a fresh temp dir. A
// "package.json" entry in `files` overrides the default.
function makeProject(t, files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-resolver-test-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, "package.json"), '{"type":"module"}');
  for (const [file, contents] of Object.entries(files)) {
    const dest = path.join(root, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  }
  return root;
}

function buildMain(root, resolution, extra = {}) {
  return build({
    root,
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "node",
        graph: resolution ? { resolution } : undefined,
      },
    },
    ...extra,
  });
}

function buildBrowser(root, resolution, extra = {}) {
  return build({
    root,
    bundles: {
      main: {
        entries: ["./src/index.js"],
        platform: "browser",
        graph: resolution ? { resolution } : undefined,
      },
    },
    ...extra,
  });
}

function entryChunk(result) {
  return result.manifest.bundles.main.chunks.find((chunk) => chunk.isEntry);
}

function importEntry(root, result) {
  const manifest = result.manifest.bundles.main;
  const file = path.join(root, manifest.outDir, entryChunk(result).file);
  return import(pathToFileURL(file).href);
}

function readEntry(root, result) {
  const manifest = result.manifest.bundles.main;
  return fs.readFileSync(path.join(root, manifest.outDir, entryChunk(result).file), "utf8");
}

// Transient-I/O honesty: non-absence filesystem failures
// (EACCES, ELOOP, oversize) must surface detailed, never as
// missing/index/farther fallthrough. Permission tests are
// POSIX-only and meaningless as root (root bypasses mode
// bits); chmod is always restored in a finally, before the
// project cleanup hook removes the tree.
const permSkip =
  process.platform === "win32" || process.getuid?.() === 0
    ? "POSIX permissions (skipped on win32/root)"
    : false;
const symlinkSkip = process.platform === "win32" ? "POSIX symlinks (skipped on win32)" : false;

function permTest(name, fn) {
  test(name, { skip: permSkip }, fn);
}

function symlinkTest(name, fn) {
  test(name, { skip: symlinkSkip }, fn);
}

async function withChmod(target, mode, restoreMode, fn) {
  fs.chmodSync(target, mode);
  try {
    return await fn();
  } finally {
    fs.chmodSync(target, restoreMode);
  }
}

test("extensionless relative imports probe extensions in order", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { msg } from "./msg";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "from-js";\n',
    "src/msg.json": '{"msg":"from-json"}',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "from-js");
});

test("directory imports resolve through package.json main, then index", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { a } from "./with-main";\nimport { b } from "./with-index";\nexport const out = [a, b];\n',
    "src/with-main/package.json": '{"type":"module","main":"entry.js"}',
    "src/with-main/entry.js": 'export const a = "main-entry";\n',
    "src/with-main/index.js": 'export const a = "index";\n',
    "src/with-index/index.js": 'export const b = "index-entry";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["main-entry", "index-entry"]);
});

test("package exports select by condition in key order", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { where } from "pkg";\nexport const out = where;\n',
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","exports":{".":{"browser":"./browser.js","node":"./node.js","default":"./default.js"}}}',
    "node_modules/pkg/browser.js": 'export const where = "browser";\n',
    "node_modules/pkg/node.js": 'export const where = "node";\n',
    "node_modules/pkg/default.js": 'export const where = "default";\n',
  });

  // Act
  const result = await buildMain(root, {
    conditions: ["browser", "import", "default"],
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "browser");
});

test("package exports subpath patterns substitute the capture", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "pkg/features/answer";\nexport const out = value;\n',
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","exports":{"./features/*":"./src/features/*.js"}}',
    "node_modules/pkg/src/features/answer.js": "export const value = 42;\n",
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
});

test("unexported package subpaths fail with a detailed error", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { x } from "pkg/loose";\nexport const out = x;\n',
    "node_modules/pkg/package.json": '{"name":"pkg","type":"module","exports":{".":"./index.js"}}',
    "node_modules/pkg/index.js": "export const x = 1;\n",
    "node_modules/pkg/loose.js": "export const x = 2;\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      'src/index.js:1:19: Failed to resolve "pkg/loose" from "src/index.js": ' +
      '"./loose" is not exported from package "pkg" under conditions ' +
      '[node, production, import, default] (see "exports" in node_modules/pkg/package.json).',
  });
});

test("imports field resolves internal specifiers and patterns", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "package.json":
      '{"name":"rootpkg","type":"module","imports":{"#dep":"./src/dep.js","#pat/*":"./src/pat/*.js"}}',
    "src/index.js":
      'import { a } from "#dep";\nimport { b } from "#pat/thing";\nexport const out = [a, b];\n',
    "src/dep.js": 'export const a = "dep";\n',
    "src/pat/thing.js": 'export const b = "pattern";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["dep", "pattern"]);
});

test("a package can import itself by name through its exports", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "package.json": '{"name":"rootpkg","type":"module","exports":{".":"./src/self.js"}}',
    "src/index.js": 'import { value } from "rootpkg";\nexport const out = value;\n',
    "src/self.js": 'export const value = "self";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "self");
});

test("scoped packages resolve through node_modules", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "@scope/pkg/sub";\nexport const out = value;\n',
    "node_modules/@scope/pkg/package.json":
      '{"name":"@scope/pkg","type":"module","exports":{"./sub":"./sub.js"}}',
    "node_modules/@scope/pkg/sub.js": 'export const value = "scoped";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "scoped");
});

test("mainFields config selects browser and module fields", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { where } from "legacy";\nexport const out = where;\n',
    "node_modules/legacy/package.json":
      '{"name":"legacy","type":"module","main":"main.js","module":"esm.js","browser":"browser.js"}',
    "node_modules/legacy/main.js": 'export const where = "main";\n',
    "node_modules/legacy/esm.js": 'export const where = "module";\n',
    "node_modules/legacy/browser.js": 'export const where = "browser";\n',
  });

  // Act
  const result = await buildMain(root, {
    mainFields: ["browser", "module", "main"],
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "browser");
});

test("extensions config probes TypeScript files", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { msg } from "./msg";\nexport const out = msg;\n',
    "src/msg.ts": 'export const msg: string = "from-ts";\n',
  });

  // Act
  const result = await buildMain(root, { extensions: [".ts", ".js"] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "from-ts");
});

test("alias config rewrites prefix and exact requests", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { a } from "@/msg.js";\nimport { b } from "exact";\nexport const out = [a, b];\n',
    "src/msg.js": 'export const a = "aliased";\n',
    "src/exact.js": 'export const b = "exact";\n',
    "src/exact-other.js": 'export const b = "other";\n',
  });

  // Act
  const result = await buildMain(root, {
    alias: { "@": "./src", exact$: "./src/exact.js" },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["aliased", "exact"]);
});

test("externals match the aliased specifier", async (t) => {
  // Arrange: react/jsx-runtime aliases into pkg, and pkg is
  // external, so the import stays external under its
  // aliased name instead of bundling pkg.
  const root = makeProject(t, {
    "src/index.js":
      'import { jsx } from "react/jsx-runtime";\nexport const out = jsx;\n',
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","exports":{"./jsx-runtime":"./jsx-runtime.js"}}',
    "node_modules/pkg/jsx-runtime.js": 'export const jsx = "external";\n',
  });

  // Act
  const result = await buildMain(root, {
    alias: { "react/jsx-runtime$": "pkg/jsx-runtime" },
    externals: ["pkg"],
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "external");
  assert.match(readEntry(root, result), /from\s*"pkg\/jsx-runtime"/);
});

test("exact alias rewrites an exact subpath request only", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { a } from "react-dom";\nimport { b } from "react-dom/client";\n' +
      'import { c } from "react-dom/server";\nexport const out = [a, b, c];\n',
    "node_modules/react-dom/package.json":
      '{"name":"react-dom","type":"module","exports":{".":"./index.js",' +
      '"./client":"./client.js","./profiling":"./profiling.js",' +
      '"./server":"./server.js"}}',
    "node_modules/react-dom/index.js": 'export const a = "react-dom";\n',
    "node_modules/react-dom/profiling.js": 'export const b = "profiling";\n',
    "node_modules/react-dom/client.js": 'export const b = "client";\n',
    "node_modules/react-dom/server.js": 'export const c = "server";\n',
  });

  // Act
  const result = await buildMain(root, {
    alias: { "react-dom/client$": "react-dom/profiling" },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["react-dom", "profiling", "server"]);
});

test("exact alias wins over a prefix alias listed before it", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { a } from "thing";\nimport { b } from "thing/other";\n' +
      "export const out = [a, b];\n",
    "src/prefix.js": 'export const a = "prefix";\n',
    "src/prefix/other.js": 'export const b = "prefix-other";\n',
    "src/exact.js": 'export const a = "exact";\n',
  });

  // Act
  const result = await buildMain(root, {
    alias: { thing: "./src/prefix", thing$: "./src/exact.js" },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["exact", "prefix-other"]);
});

test("exact alias matches a scoped package name only", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { a } from "@scope/pkg";\nimport { b } from "@scope/pkg/sub";\n' +
      "export const out = [a, b];\n",
    "src/scoped-exact.js": 'export const a = "scoped-exact";\n',
    "node_modules/@scope/pkg/package.json":
      '{"name":"@scope/pkg","type":"module","exports":{".":"./index.js","./sub":"./sub.js"}}',
    "node_modules/@scope/pkg/index.js": 'export const a = "scoped";\n',
    "node_modules/@scope/pkg/sub.js": 'export const b = "sub";\n',
  });

  // Act
  const result = await buildMain(root, {
    alias: { "@scope/pkg$": "./src/scoped-exact.js" },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["scoped-exact", "sub"]);
});

test("exact aliases chain through bare targets", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { a } from "first";\nexport const out = a;\n',
    "src/final.js": 'export const a = "final";\n',
  });

  // Act
  const result = await buildMain(root, {
    alias: { first$: "second", second$: "./src/final.js" },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "final");
});

test("exact alias loops are a detailed error", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { a } from "first";\nexport const out = a;\n',
  });

  // Act / Assert
  await assert.rejects(
    buildMain(root, { alias: { first$: "second", second$: "first" } }),
    /too many alias\/imports redirects/,
  );
});

test("exact alias accepts an absolute target", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { a } from "abs";\nexport const out = a;\n',
    "src/abs.js": 'export const a = "absolute";\n',
  });

  // Act
  const result = await buildMain(root, {
    alias: { abs$: path.join(root, "src/abs.js") },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "absolute");
});

test("alias false externalizes the request", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { x } from "gone";\nexport const out = x;\n',
    "node_modules/gone/package.json": '{"name":"gone","type":"module","main":"index.js"}',
    "node_modules/gone/index.js": "export const x = 1;\n",
  });

  // Act
  const result = await buildMain(root, { alias: { gone: false } });
  const code = readEntry(root, result);

  // Assert
  assert.equal(code.includes('from"gone"'), true);
  assert.deepEqual(entryChunk(result).modules, ["main::src/index.js"]);
});

test("symlinked modules canonicalize to one module identity", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { a } from "./link/thing.js";\nimport { b } from "./real/thing.js";\nexport const out = [a, b];\n',
    "src/real/thing.js": 'export const a = "thing";\nexport const b = "thing";\n',
  });
  fs.symlinkSync(path.join(root, "src/real"), path.join(root, "src/link"), "junction");

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["thing", "thing"]);
  assert.deepEqual(entryChunk(result).modules, ["main::src/index.js", "main::src/real/thing.js"]);
});

test("module type comes from the nearest package.json type", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { answer } from "cjspkg";\nexport const out = answer;\n',
    "node_modules/cjspkg/package.json": '{"name":"cjspkg","type":"commonjs","main":"index.js"}',
    "node_modules/cjspkg/index.js": "exports.answer = 42;\n",
  });

  // Act
  const result = await buildMain(root, undefined, { plugins: [cjsToEsm()] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, 42);
});

test("plugin resolve hooks take precedence over native resolution", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "pkg";\nexport const out = value;\n',
    "node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "node_modules/pkg/index.js": 'export const value = "native";\n',
  });
  const plugin = {
    name: "redirect-pkg",
    resolve(request) {
      if (request === "pkg") {
        return { external: false, id: "virtual:pkg", moduleType: "module" };
      }
    },
    load(id) {
      if (id === "virtual:pkg") {
        return { content: 'export const value = "plugin";', moduleType: "module" };
      }
    },
  };

  // Act
  const result = await buildMain(root, undefined, { plugins: [plugin] });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "plugin");
});

test("invalid package.json fails with a located error", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { x } from "badpkg";\nexport const out = x;\n',
    "node_modules/badpkg/package.json": "{invalid",
    "node_modules/badpkg/index.js": "export const x = 1;\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      'src/index.js:1:19: Failed to resolve "badpkg" from "src/index.js": ' +
      "invalid package.json at node_modules/badpkg/package.json:1:2: invalid JSON.",
  });
});

test("NODE_PATH directories are searched for packages", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "vendored";\nexport const out = value;\n',
    "vendor/vendored/package.json": '{"name":"vendored","type":"module","main":"index.js"}',
    "vendor/vendored/index.js": 'export const value = "vendored";\n',
  });
  const previous = process.env.NODE_PATH;
  process.env.NODE_PATH = path.join(root, "vendor");
  t.after(() => {
    if (previous === undefined) delete process.env.NODE_PATH;
    else process.env.NODE_PATH = previous;
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "vendored");
});

test("tsconfig paths wildcard resolves against baseUrl", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json": '{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./src/*"]}}}',
    "src/index.js": 'import { msg } from "@/msg";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "from-paths";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "from-paths");
});

test("tsconfig paths exact pattern beats a wildcard pattern", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json":
      '{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./src/*"],"@/special":["./src/exact.js"]}}}',
    "src/index.js": 'import { msg } from "@/special";\nexport const out = msg;\n',
    "src/special.js": 'export const msg = "wildcard";\n',
    "src/exact.js": 'export const msg = "exact";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "exact");
});

test("tsconfig paths longest wildcard prefix wins", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json":
      '{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./src/*"],"@/lib/*":["./vendor/*"]}}}',
    "src/index.js": 'import { msg } from "@/lib/thing.js";\nexport const out = msg;\n',
    "src/lib/thing.js": 'export const msg = "src";\n',
    "vendor/thing.js": 'export const msg = "vendor";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "vendor");
});

test("tsconfig paths substitutions are tried in order", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json":
      '{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./missing/*","./src/*"]}}}',
    "src/index.js": 'import { msg } from "@/msg.js";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "second-substitution";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "second-substitution");
});

test("tsconfig paths without baseUrl resolve relative to the tsconfig", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json": '{"compilerOptions":{"paths":{"@/*":["./src/*"]}}}',
    "src/index.js": 'import { msg } from "@/msg.js";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "no-base-url";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "no-base-url");
});

test("tsconfig paths fall through to node_modules when the file is missing", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json": '{"compilerOptions":{"baseUrl":".","paths":{"pkg":["./src/pkg.js"]}}}',
    "src/index.js": 'import { msg } from "pkg";\nexport const out = msg;\n',
    "node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "node_modules/pkg/index.js": 'export const msg = "node-modules";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "node-modules");
});

test("tsconfig paths take precedence over alias config", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json": '{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./src/*"]}}}',
    "src/index.js": 'import { msg } from "@/msg.js";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "paths";\n',
    "other/msg.js": 'export const msg = "alias";\n',
  });

  // Act
  const result = await buildMain(root, { alias: { "@": "./other" } });
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "paths");
});

test("baseUrl resolves bare specifiers relative to it", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json": '{"compilerOptions":{"baseUrl":"./src"}}',
    "src/index.js": 'import { msg } from "msg.js";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "base-url";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "base-url");
});

test("tsconfig paths are inherited through extends", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json": '{"extends":"./config/tsconfig.base.json"}',
    "config/tsconfig.base.json": '{"compilerOptions":{"baseUrl":"..","paths":{"@/*":["./src/*"]}}}',
    "src/index.js": 'import { msg } from "@/msg.js";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "inherited";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "inherited");
});

test("tsconfig paths do not apply to relative imports", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "tsconfig.json": '{"compilerOptions":{"baseUrl":".","paths":{"./msg.js":["./src/other.js"]}}}',
    "src/index.js": 'import { msg } from "./msg.js";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "relative";\n',
    "src/other.js": 'export const msg = "paths";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "relative");
});

test("browser object map remaps bare specifiers, false is an empty module", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "package.json":
      '{"type":"module","browser":{"fs":false,"path":"./src/path-shim.js","util":"util-shim"}}',
    "src/index.js":
      'import fsDefault, * as fsNs from "fs";\n' +
      'import { readFileSync } from "fs";\n' +
      'import { join } from "path";\n' +
      'import { format } from "util";\n' +
      "export const out = { fsDefault, fsNs, readFileSync, join, format };\n",
    "src/path-shim.js": 'export const join = "path-shim";\n',
    "node_modules/util-shim/package.json": '{"name":"util-shim","type":"module","main":"index.js"}',
    "node_modules/util-shim/index.js": 'export const format = "util-shim";\n',
  });

  // Act
  const result = await buildBrowser(root);
  const entry = await importEntry(root, result);

  // Assert: false is webpack's module.exports = {} -- default
  // is the object, the namespace is exactly { default }, and
  // named imports are undefined rather than a link error.
  assert.deepEqual(entry.out.fsDefault, {});
  assert.deepEqual(Object.keys(entry.out.fsNs), ["default"]);
  assert.equal(entry.out.fsNs.default, entry.out.fsDefault);
  assert.equal(entry.out.readFileSync, undefined);
  assert.equal(entry.out.join, "path-shim");
  assert.equal(entry.out.format, "util-shim");

  // Dynamic import of the empty module alone: its chunk
  // namespace is exactly { default }.
  const dynamicRoot = makeProject(t, {
    "package.json": '{"type":"module","browser":{"fs":false}}',
    "src/index.js": 'export async function loadFs() { return import("fs"); }\n',
  });
  const dynamicEntry = await importEntry(dynamicRoot, await buildBrowser(dynamicRoot));
  const dynamic = await dynamicEntry.loadFs();
  assert.deepEqual(Object.keys(dynamic), ["default"]);
  assert.deepEqual(dynamic.default, {});
});

test("browser object map applies from the importer's package scope", async (t) => {
  // Arrange: the map lives in pkg, and the importing file is
  // nested below pkg's root.
  const root = makeProject(t, {
    "src/index.js": 'import { out } from "pkg";\nexport { out };\n',
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","main":"index.js","browser":{"fs":false,"dep":"./shim.js"}}',
    "node_modules/pkg/index.js":
      'import { value } from "./lib/inner.js";\nexport const out = value;\n',
    "node_modules/pkg/lib/inner.js":
      'import fs from "fs";\nimport { dep } from "dep";\n' + "export const value = [fs, dep];\n",
    "node_modules/pkg/shim.js": 'export const dep = "pkg-shim";\n',
    "node_modules/dep/package.json": '{"name":"dep","type":"module","main":"index.js"}',
    "node_modules/dep/index.js": 'export const dep = "real-dep";\n',
  });

  // Act
  const result = await buildBrowser(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, [{}, "pkg-shim"]);
});

test("browser object map relative keys remap resolved files", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js":
      'import { where } from "pkg";\n' +
      'import { where as subWhere } from "pkg/lib/server";\n' +
      'import onlyNode, { thing } from "pkg/lib/only-node.js";\n' +
      'import { feature } from "pkg2/feature.js";\n' +
      'import { lib } from "pkg2/lib";\n' +
      "export const out = { where, subWhere, onlyNode, thing, feature, lib };\n",
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","main":"lib/server.js",' +
      '"browser":{"./lib/server.js":"./lib/browser.js","./lib/only-node.js":false}}',
    "node_modules/pkg/lib/server.js": 'export const where = "server";\n',
    "node_modules/pkg/lib/browser.js": 'export const where = "browser";\n',
    "node_modules/pkg/lib/only-node.js": 'export const thing = "node";\n',
    // Extensionless and directory keys probe like requests.
    "node_modules/pkg2/package.json":
      '{"name":"pkg2","type":"module","main":"index.js",' +
      '"browser":{"./feature":"./feature-browser.js","./lib":"./lib/browser-index.js"}}',
    "node_modules/pkg2/index.js": 'export const main = "pkg2";\n',
    "node_modules/pkg2/feature.js": 'export const feature = "feature-server";\n',
    "node_modules/pkg2/feature-browser.js": 'export const feature = "feature-browser";\n',
    "node_modules/pkg2/lib/index.js": 'export const lib = "lib-server";\n',
    "node_modules/pkg2/lib/browser-index.js": 'export const lib = "lib-browser";\n',
  });

  // Act
  const result = await buildBrowser(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out.where, "browser");
  assert.equal(entry.out.subWhere, "browser");
  assert.deepEqual(entry.out.onlyNode, {});
  assert.equal(entry.out.thing, undefined);
  assert.equal(entry.out.feature, "feature-browser");
  assert.equal(entry.out.lib, "lib-browser");
});

test("node platform ignores the browser object map", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "package.json": '{"type":"module","browser":{"mydep":false}}',
    "src/index.js":
      'import { value } from "mydep";\nimport { where } from "pkg";\n' +
      "export const out = [value, where];\n",
    "node_modules/mydep/package.json": '{"name":"mydep","type":"module","main":"index.js"}',
    "node_modules/mydep/index.js": 'export const value = "real-mydep";\n',
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","main":"server.js","browser":{"./server.js":"./browser.js"}}',
    "node_modules/pkg/server.js": 'export const where = "server";\n',
    "node_modules/pkg/browser.js": 'export const where = "browser";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["real-mydep", "server"]);
});

test("string browser field is a default main field on browser platform", async (t) => {
  // Arrange: separate roots per build, so importing each
  // emitted entry does not hit Node's module cache.
  const files = {
    "src/index.js": 'import { where } from "legacy";\nexport const out = where;\n',
    "node_modules/legacy/package.json":
      '{"name":"legacy","type":"module","main":"main.js","module":"esm.js","browser":"browser.js"}',
    "node_modules/legacy/main.js": 'export const where = "main";\n',
    "node_modules/legacy/esm.js": 'export const where = "module";\n',
    "node_modules/legacy/browser.js": 'export const where = "browser";\n',
  };
  const browserRoot = makeProject(t, files);
  const nodeRoot = makeProject(t, files);
  const explicitRoot = makeProject(t, files);

  // Act
  const browserEntry = await importEntry(browserRoot, await buildBrowser(browserRoot));
  const nodeEntry = await importEntry(nodeRoot, await buildMain(nodeRoot));
  const explicitEntry = await importEntry(
    explicitRoot,
    await buildBrowser(explicitRoot, { mainFields: ["main"] }),
  );

  // Assert
  assert.equal(browserEntry.out, "browser");
  assert.equal(nodeEntry.out, "main");
  assert.equal(explicitEntry.out, "main");
});

test("browser map duplicate keys keep the last value in both extraction paths", async (t) => {
  // Arrange: pkg-a goes through the package.json scanner;
  // pkg-b has duplicate top-level keys, forcing the std.json
  // fallback. Both must agree: last duplicate wins.
  const root = makeProject(t, {
    "src/index.js":
      'import { a } from "pkg-a";\nimport { b } from "pkg-b";\n' + "export const out = [a, b];\n",
    "node_modules/pkg-a/package.json":
      '{"name":"pkg-a","type":"module","main":"index.js",' +
      '"browser":{"thing":"./first.js","thing":"./second.js"}}',
    "node_modules/pkg-a/index.js": 'import { value } from "thing";\nexport const a = value;\n',
    "node_modules/pkg-a/first.js": 'export const value = "first";\n',
    "node_modules/pkg-a/second.js": 'export const value = "second";\n',
    "node_modules/pkg-b/package.json":
      '{"name":"pkg-b","name":"pkg-b","type":"module","main":"index.js",' +
      '"browser":{"thing":"./first.js"},' +
      '"browser":{"thing":"./first.js","thing":"./second.js"}}',
    "node_modules/pkg-b/index.js": 'import { value } from "thing";\nexport const b = value;\n',
    "node_modules/pkg-b/first.js": 'export const value = "first";\n',
    "node_modules/pkg-b/second.js": 'export const value = "second";\n',
  });

  // Act
  const result = await buildBrowser(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["second", "second"]);
});

test("browser map bare remaps chain and loops are depth-capped", async (t) => {
  // Arrange
  const chain = makeProject(t, {
    "package.json": '{"type":"module","browser":{"a":"b","b":"./src/shim.js"}}',
    "src/index.js": 'import { value } from "a";\nexport const out = value;\n',
    "src/shim.js": 'export const value = "chained";\n',
  });
  const loop = makeProject(t, {
    "package.json": '{"type":"module","browser":{"a":"b","b":"a"}}',
    "src/index.js": 'import { value } from "a";\nexport const out = value;\n',
  });
  const relativeLoop = makeProject(t, {
    "src/index.js": 'import { value } from "pkg/a.js";\nexport const out = value;\n',
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","browser":{"./a.js":"./b.js","./b.js":"./a.js"}}',
    "node_modules/pkg/a.js": 'export const value = "a";\n',
    "node_modules/pkg/b.js": 'export const value = "b";\n',
  });

  // Act / Assert
  const entry = await importEntry(chain, await buildBrowser(chain));
  assert.equal(entry.out, "chained");
  await assert.rejects(buildBrowser(loop), /too many browser field redirects/);
  await assert.rejects(buildBrowser(relativeLoop), /too many browser field redirects/);
});

test("alias and tsconfig paths take precedence over the browser map", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "package.json": '{"type":"module","browser":{"aliased":false,"pathed":false}}',
    "tsconfig.json": '{"compilerOptions":{"baseUrl":".","paths":{"pathed":["./src/pathed.js"]}}}',
    "src/index.js":
      'import { a } from "aliased";\nimport { b } from "pathed";\n' +
      "export const out = [a, b];\n",
    "src/aliased.js": 'export const a = "alias";\n',
    "src/pathed.js": 'export const b = "paths";\n',
  });

  // Act
  const result = await buildBrowser(root, {
    alias: { aliased: "./src/aliased.js" },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["alias", "paths"]);
});

test("browser map remap to a missing file fails with a detailed error", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "package.json": '{"type":"module","browser":{"thing":"./src/missing.js"}}',
    "src/index.js": 'import { value } from "thing";\nexport const out = value;\n',
  });

  // Act / Assert
  await assert.rejects(buildBrowser(root), {
    message:
      'src/index.js:1:23: Failed to resolve "thing" from "src/index.js": ' +
      '"browser" field maps "thing" to "./src/missing.js" in package.json, ' +
      "but that file does not exist.",
  });
});

test("empty module named re-export and cross-chunk import are undefined", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "package.json": '{"type":"module","browser":{"fs":false}}',
    "src/index.js":
      'export { readFileSync } from "fs";\n' +
      'export async function load() { return (await import("./lazy.js")).out; }\n',
    "src/lazy.js":
      'import fs, { readFileSync } from "fs";\n' + "export const out = [fs, readFileSync];\n",
  });

  // Act
  const result = await buildBrowser(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.readFileSync, undefined);
  assert.deepEqual(await entry.load(), [{}, undefined]);
});

permTest("unreadable nearer package.json fails instead of index or farther package", async (t) => {
  // Arrange: directory import with an index fallback.
  const dirRoot = makeProject(t, {
    "src/index.js": 'import { value } from "./pkg";\nexport const out = value;\n',
    "src/pkg/package.json": '{"type":"module","main":"main.js"}',
    "src/pkg/main.js": 'export const value = "main";\n',
    "src/pkg/index.js": 'export const value = "index";\n',
  });
  // Arrange: bare import with a valid farther package.
  const bareRoot = makeProject(t, {
    "src/index.js": 'import { value } from "pkg";\nexport const out = value;\n',
    "src/node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "src/node_modules/pkg/index.js": 'export const value = "nearer";\n',
    "node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "node_modules/pkg/index.js": 'export const value = "farther";\n',
  });

  // Act / Assert: EACCES is not absence, so neither the
  // index nor the farther package is used.
  await withChmod(path.join(dirRoot, "src/pkg/package.json"), 0o000, 0o644, () =>
    assert.rejects(buildMain(dirRoot), /EACCES: permission denied, open 'src\/pkg\/package\.json'/),
  );
  await withChmod(path.join(bareRoot, "src/node_modules/pkg/package.json"), 0o000, 0o644, () =>
    assert.rejects(
      buildMain(bareRoot),
      /EACCES: permission denied, open 'src\/node_modules\/pkg\/package\.json'/,
    ),
  );
});

permTest("unreadable type package.json fails instead of ancestor type", async (t) => {
  // Arrange: src/package.json declares the module type for
  // thing.js; the root type must not silently take over.
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "./thing.js";\nexport const out = value;\n',
    "src/package.json": '{"type":"module"}',
    "src/thing.js": 'export const value = "thing";\n',
  });

  // Act / Assert
  await withChmod(path.join(root, "src/package.json"), 0o000, 0o644, () =>
    assert.rejects(buildMain(root), /EACCES: permission denied, open 'src\/package\.json'/),
  );
});

test("oversize package.json fails detailed instead of index fallback", async (t) => {
  // Arrange: valid JSON past the 16 MiB package.json limit.
  const oversize =
    '{"name":"pkg","type":"module","main":"index.js","pad":"' + "x".repeat(16 * 1024 * 1024) + '"}';
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "pkg";\nexport const out = value;\n',
    "node_modules/pkg/package.json": oversize,
    "node_modules/pkg/index.js": 'export const value = "index";\n',
  });
  // Arrange: oversize type package.json for a .js file.
  const typeRoot = makeProject(t, {
    "src/index.js": 'import { value } from "./thing.js";\nexport const out = value;\n',
    "src/package.json": oversize,
    "src/thing.js": 'export const value = "thing";\n',
  });

  // Act / Assert
  await assert.rejects(
    buildMain(root),
    /package\.json at node_modules\/pkg\/package\.json exceeds the 16 MiB size limit/,
  );
  await assert.rejects(
    buildMain(typeRoot),
    /package\.json at src\/package\.json exceeds the 16 MiB size limit/,
  );
});

permTest("execute-only directory still builds via stat/open fallback", async (t) => {
  // Arrange: locked/ cannot be listed (no read), but its
  // files can be stat-ed and opened by path (execute).
  const root = makeProject(t, {
    "src/index.js":
      'import { a } from "./locked";\n' +
      'import { b } from "./locked/thing.js";\n' +
      "export const out = [a, b];\n",
    "src/locked/index.js": 'export const a = "index";\n',
    "src/locked/thing.js": 'export const b = "thing";\n',
  });

  // Act
  const entry = await withChmod(path.join(root, "src/locked"), 0o111, 0o755, async () =>
    importEntry(root, await buildMain(root)),
  );

  // Assert
  assert.deepEqual(entry.out, ["index", "thing"]);
});

permTest("no-permission directory fails detailed instead of farther package", async (t) => {
  // Arrange: nearer pkg directory has no permissions at
  // all; a valid farther pkg must not be used.
  const bareRoot = makeProject(t, {
    "src/index.js": 'import { value } from "pkg";\nexport const out = value;\n',
    "src/node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "src/node_modules/pkg/index.js": 'export const value = "nearer";\n',
    "node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "node_modules/pkg/index.js": 'export const value = "farther";\n',
  });
  // Arrange: relative import through a no-permission dir.
  const relRoot = makeProject(t, {
    "src/index.js": 'import { value } from "./locked/thing.js";\nexport const out = value;\n',
    "src/locked/thing.js": 'export const value = "thing";\n',
  });

  // Act / Assert
  await withChmod(path.join(bareRoot, "src/node_modules/pkg"), 0o000, 0o755, () =>
    assert.rejects(
      buildMain(bareRoot),
      /EACCES: permission denied, open 'src\/node_modules\/pkg\/package\.json'/,
    ),
  );
  await withChmod(path.join(relRoot, "src/locked"), 0o000, 0o755, () =>
    assert.rejects(buildMain(relRoot), /EACCES: permission denied, stat 'src\/locked\/thing\.js'/),
  );
});

symlinkTest("symlink loop fails with ELOOP instead of missing", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "./loop.js";\nexport const out = value;\n',
  });
  fs.symlinkSync("loop.js", path.join(root, "src/loop.js"));

  // Act / Assert
  await assert.rejects(
    buildMain(root),
    /ELOOP: too many levels of symbolic links, stat 'src\/loop\.js'/,
  );
});

symlinkTest("dangling symlink is still missing", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "./dangling.js";\nexport const out = value;\n',
  });
  fs.symlinkSync("gone.js", path.join(root, "src/dangling.js"));

  // Act / Assert
  await assert.rejects(buildMain(root), /no such file or directory: src\/dangling\.js/);
});

test("missing and ENOTDIR imports are still missing", async (t) => {
  // Arrange
  const missingRoot = makeProject(t, {
    "src/index.js": 'import { value } from "./missing.js";\nexport const out = value;\n',
  });
  const notDirRoot = makeProject(t, {
    "src/index.js": 'import { value } from "./file.js/thing.js";\nexport const out = value;\n',
    "src/file.js": 'export const value = "file";\n',
  });

  // Act / Assert
  await assert.rejects(buildMain(missingRoot), /no such file or directory: src\/missing\.js/);
  await assert.rejects(
    buildMain(notDirRoot),
    /no such file or directory: src\/file\.js\/thing\.js/,
  );
});

permTest("nearer success does not surface farther candidate errors", async (t) => {
  // Arrange: nearer pkg is valid; the farther candidate is
  // unreadable (package.json) in one project and unstat-able
  // (node_modules has no permissions) in the other. The
  // candidate list is built for the whole walk first, so
  // both farther errors must be deferred past the nearer
  // success.
  const pkgRoot = makeProject(t, {
    "src/index.js": 'import { value } from "pkg";\nexport const out = value;\n',
    "src/node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "src/node_modules/pkg/index.js": 'export const value = "nearer";\n',
    "node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "node_modules/pkg/index.js": 'export const value = "farther";\n',
  });
  const statRoot = makeProject(t, {
    "src/index.js": 'import { value } from "pkg";\nexport const out = value;\n',
    "src/node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "src/node_modules/pkg/index.js": 'export const value = "nearer";\n',
    "node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "node_modules/pkg/index.js": 'export const value = "farther";\n',
  });

  // Act
  const pkgEntry = await withChmod(
    path.join(pkgRoot, "node_modules/pkg/package.json"),
    0o000,
    0o644,
    async () => importEntry(pkgRoot, await buildMain(pkgRoot)),
  );
  const statEntry = await withChmod(path.join(statRoot, "node_modules"), 0o000, 0o755, async () =>
    importEntry(statRoot, await buildMain(statRoot)),
  );

  // Assert
  assert.equal(pkgEntry.out, "nearer");
  assert.equal(statEntry.out, "nearer");
});

permTest("deferred candidate stat error surfaces when the walk reaches it", async (t) => {
  // Arrange: no nearer pkg; the farther candidate cannot
  // be stat-ed because node_modules has no permissions.
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "pkg";\nexport const out = value;\n',
    "node_modules/pkg/package.json": '{"name":"pkg","type":"module","main":"index.js"}',
    "node_modules/pkg/index.js": 'export const value = "farther";\n',
  });

  // Act / Assert: detailed EACCES, not "cannot find package".
  await withChmod(path.join(root, "node_modules"), 0o000, 0o755, () =>
    assert.rejects(buildMain(root), /EACCES: permission denied, stat 'node_modules\/pkg'/),
  );
});

permTest("unreadable module file fails with a detailed load error", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "./secret.js";\nexport const out = value;\n',
    "src/secret.js": 'export const value = "secret";\n',
  });

  // Act / Assert
  await withChmod(path.join(root, "src/secret.js"), 0o000, 0o644, () =>
    assert.rejects(
      buildMain(root),
      /failed to load "src\/secret\.js": EACCES: permission denied, open '.*src\/secret\.js'/,
    ),
  );
});

test("package.json directory is absent, index resolves", async (t) => {
  // Arrange: EISDIR for package.json counts as absence.
  const root = makeProject(t, {
    "src/index.js": 'import { value } from "./pkg";\nexport const out = value;\n',
    "src/pkg/index.js": 'export const value = "index";\n',
  });
  fs.mkdirSync(path.join(root, "src/pkg/package.json"));

  // Act
  const entry = await importEntry(root, await buildMain(root));

  // Assert
  assert.equal(entry.out, "index");
});
