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
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","exports":{".":"./index.js"}}',
    "node_modules/pkg/index.js": "export const x = 1;\n",
    "node_modules/pkg/loose.js": "export const x = 2;\n",
  });

  // Act / Assert
  await assert.rejects(buildMain(root), {
    message:
      'src/index.js:1:19: Failed to resolve "pkg/loose" from "src/index.js": ' +
      '"./loose" is not exported from package "pkg" under conditions ' +
      "[node, import, default] (see \"exports\" in node_modules/pkg/package.json).",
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
    "package.json":
      '{"name":"rootpkg","type":"module","exports":{".":"./src/self.js"}}',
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
    alias: { "@": "./src", "exact$": "./src/exact.js" },
  });
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["aliased", "exact"]);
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
  fs.symlinkSync(
    path.join(root, "src/real"),
    path.join(root, "src/link"),
    "junction",
  );

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.deepEqual(entry.out, ["thing", "thing"]);
  assert.deepEqual(entryChunk(result).modules, [
    "main::src/index.js",
    "main::src/real/thing.js",
  ]);
});

test("module type comes from the nearest package.json type", async (t) => {
  // Arrange
  const root = makeProject(t, {
    "src/index.js": 'import { answer } from "cjspkg";\nexport const out = answer;\n',
    "node_modules/cjspkg/package.json":
      '{"name":"cjspkg","type":"commonjs","main":"index.js"}',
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
    "vendor/vendored/package.json":
      '{"name":"vendored","type":"module","main":"index.js"}',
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
    "tsconfig.json":
      '{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./src/*"]}}}',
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
    "src/index.js":
      'import { msg } from "@/special";\nexport const out = msg;\n',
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
    "src/index.js":
      'import { msg } from "@/lib/thing.js";\nexport const out = msg;\n',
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
    "src/index.js":
      'import { msg } from "@/msg.js";\nexport const out = msg;\n',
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
    "src/index.js":
      'import { msg } from "@/msg.js";\nexport const out = msg;\n',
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
    "tsconfig.json":
      '{"compilerOptions":{"baseUrl":".","paths":{"pkg":["./src/pkg.js"]}}}',
    "src/index.js": 'import { msg } from "pkg";\nexport const out = msg;\n',
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","main":"index.js"}',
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
    "tsconfig.json":
      '{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./src/*"]}}}',
    "src/index.js":
      'import { msg } from "@/msg.js";\nexport const out = msg;\n',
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
    "config/tsconfig.base.json":
      '{"compilerOptions":{"baseUrl":"..","paths":{"@/*":["./src/*"]}}}',
    "src/index.js":
      'import { msg } from "@/msg.js";\nexport const out = msg;\n',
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
    "tsconfig.json":
      '{"compilerOptions":{"baseUrl":".","paths":{"./msg.js":["./src/other.js"]}}}',
    "src/index.js":
      'import { msg } from "./msg.js";\nexport const out = msg;\n',
    "src/msg.js": 'export const msg = "relative";\n',
    "src/other.js": 'export const msg = "paths";\n',
  });

  // Act
  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  // Assert
  assert.equal(entry.out, "relative");
});
