// Behavior tests for CommonJS conversion: each project is built
// and the emitted bundle is executed. Run with `pnpm test`, which
// builds the native core and host first.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

import { build } from "../packages/jundle/dist/node/mod.js";
import { cjsToEsm } from "../packages/jundle/dist/node/plugins/cjs-to-esm.js";

function makeProject(t, files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-cjs-test-"));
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
    plugins: [cjsToEsm()],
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

test("reserved-word CJS exports are valid named exports", async (t) => {
  const root = makeProject(t, {
    "src/index.js":
      'import def, { class as cls, delete as del, eval as ev, arguments as args, yield as y, await as aw } from "./lib.cjs";\n' +
      'import * as plain from "./plain.cjs";\n' +
      "export const out = [cls, def, del, ev, args, y, aw, plain.class, plain.default];\n",
    "src/lib.cjs":
      "exports.class = 1;\nexports.default = 2;\nexports.delete = 3;\n" +
      "exports.eval = 4;\nexports.arguments = 5;\nexports.yield = 6;\nexports.await = 7;\n",
    "src/plain.cjs": "module.exports = { class: 8, default: 9 };\n",
  });

  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  assert.deepEqual(entry.out, [1, 2, 3, 4, 5, 6, 7, 8, 9]);
});

test("defineProperty value, live getter, and require re-export", async (t) => {
  const root = makeProject(t, {
    "src/index.js":
      'import { value, class as cls } from "./value.cjs";\n' +
      'import { foo, bump } from "./getter.cjs";\n' +
      'import { depFoo, depBump } from "./reexport.cjs";\n' +
      'import * as marked from "./marked.cjs";\n' +
      'import { foo as propsFoo, bar as propsBar } from "./props.cjs";\n' +
      'import * as tagged from "./tagged.cjs";\n' +
      "export { foo, bump, depFoo, depBump };\n" +
      "export const out = [value, cls, Object.keys(marked).sort(), marked.foo, propsFoo, propsBar, tagged.answer, Object.keys(tagged)];\n",
    "src/value.cjs":
      'Object.defineProperty(exports, "value", { value: 42 });\n' +
      'Object.defineProperty(module.exports, "class", { enumerable: true, value: 1 });\n',
    "src/getter.cjs":
      "let x = 1;\n" +
      'Object.defineProperty(exports, "foo", { enumerable: true, get() { return x; } });\n' +
      "exports.bump = () => { x = 2; };\n",
    "src/dep.cjs": "exports.depFoo = 10;\nexports.depBump = () => { exports.depFoo = 11; };\n",
    "src/reexport.cjs":
      "exports.depFoo = void 0;\nexports.depBump = void 0;\n" +
      'const dep = require("./dep.cjs");\n' +
      'Object.defineProperty(exports, "depFoo", { enumerable: true, get() { return dep.depFoo; } });\n' +
      'Object.defineProperty(exports, "depBump", { enumerable: true, get() { return dep.depBump; } });\n',
    "src/marked.cjs":
      'Object.defineProperty(module.exports, "__esModule", { value: true });\n' +
      'Object.defineProperty(exports, "__es" + "Module", { value: true });\n' +
      "exports.__esModule = true;\nexports.foo = 3;\n",
    "src/tagged.cjs":
      'Object.defineProperty(exports, Symbol.toStringTag, { value: "Module" });\n' +
      "exports.answer = 42;\n",
    "src/props.cjs":
      "let x = 2;\n" +
      "Object.defineProperties(exports, { foo: { value: 1 }, bar: { get() { return x; } } });\n",
  });

  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  assert.deepEqual(entry.out, [42, 1, ["foo"], 3, 1, 2, 42, ["answer"]]);
  assert.equal(entry.foo, 1);
  entry.bump();
  assert.equal(entry.foo, 2);
  assert.equal(entry.depFoo, 10);
  entry.depBump();
  assert.equal(entry.depFoo, 11);
});

test("arbitrary and dynamic CJS export shapes are detailed build errors", async (t) => {
  const cases = [
    [
      'Object.defineProperty(exports, "foo", { get() { return Math.random(); } });\n',
      /src\/lib\.cjs:1:1: unsupported CommonJS export pattern: Object\.defineProperty\(exports, "foo", \.\.\.\) has an arbitrary getter/,
    ],
    [
      'Object.defineProperty(exports, "foo", { set(v) { globalThis.x = v; } });\n',
      /has a setter, which cannot be converted/,
    ],
    [
      "const name = globalThis.name;\nexports[name] = 1;\n",
      /assignment to exports\[<computed>\] has a dynamic export name/,
    ],
    [
      "Object.assign(exports, globalThis.source);\n",
      /Object\.assign\(exports, <computed>\) has dynamic export names/,
    ],
    [
      "module.exports = require(globalThis.spec);\n",
      /dynamic require\(\) with a non-literal specifier/,
    ],
  ];
  for (const [lib, message] of cases) {
    const root = makeProject(t, {
      "src/index.js": 'import "./lib.cjs";\nexport const out = 1;\n',
      "src/lib.cjs": lib,
    });
    await assert.rejects(buildMain(root), { message });
  }
});

test("alias divergence follows the final module.exports identity", async (t) => {
  const root = makeProject(t, {
    "tsconfig.json": '{ "compilerOptions": { "esModuleInterop": true } }',
    "src/index.js":
      'import emptyDef, * as empty from "./empty.cjs";\n' +
      'import fnDef, * as fn from "./fn.cjs";\n' +
      'import plainDef, * as plain from "./plain.cjs";\n' +
      'import multiDef, * as multi from "./multi.cjs";\n' +
      'import fnPropDef, { foo, bump } from "./fnprop.cjs";\n' +
      "export { foo, bump };\n" +
      "export const out = {\n" +
      "  emptyKeys: Object.keys(empty).sort(), emptyDef,\n" +
      "  fnKeys: Object.keys(fn).sort(), fnType: typeof fnDef, fnFoo: fnDef.foo,\n" +
      "  plainKeys: Object.keys(plain).sort(), plainDef,\n" +
      "  multiKeys: Object.keys(multi).sort(), multiDef,\n" +
      "  fnPropDef,\n" +
      "};\n",
    "src/empty.cjs":
      "exports = { foo: (globalThis.__cjsSide = (globalThis.__cjsSide || 0) + 1, 1) };\n",
    "src/fn.cjs":
      "module.exports = function () {};\n" +
      "exports.foo = (globalThis.__cjsSide = (globalThis.__cjsSide || 0) + 1, 2);\n",
    "src/plain.cjs": "exports.foo = 1;\nmodule.exports = { bar: 2 };\n",
    "src/multi.cjs": "module.exports = { a: 1 };\nmodule.exports = { b: 2 };\n",
    "src/fnprop.cjs":
      "module.exports = function () {};\nmodule.exports.foo = 1;\n" +
      "module.exports.bump = () => { module.exports.foo++; };\n",
  });

  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  assert.deepEqual(entry.out.emptyKeys, ["default"]);
  assert.deepEqual(entry.out.emptyDef, {});
  assert.deepEqual(entry.out.fnKeys, ["default"]);
  assert.equal(entry.out.fnType, "function");
  assert.equal(entry.out.fnFoo, undefined);
  assert.deepEqual(entry.out.plainKeys, ["bar", "default"]);
  assert.deepEqual(entry.out.plainDef, { bar: 2 });
  assert.deepEqual(entry.out.multiKeys, ["b", "default"]);
  assert.deepEqual(entry.out.multiDef, { b: 2 });
  assert.equal(globalThis.__cjsSide, 2);
  delete globalThis.__cjsSide;
  assert.equal(entry.foo, 1);
  assert.equal(entry.out.fnPropDef.foo, 1);
  entry.bump();
  assert.equal(entry.foo, 2);
  assert.equal(entry.out.fnPropDef.foo, 2);
});

test("nested, conditional, sequence, compound, chained, and Object.assign writes", async (t) => {
  const root = makeProject(t, {
    "src/index.js":
      'import { foo as nestedFoo, bar as nestedBar } from "./nested.cjs";\n' +
      'import { foo as condFoo } from "./conditional.cjs";\n' +
      'import { foo as seqFoo, bar as seqBar } from "./sequence.cjs";\n' +
      'import { foo as compoundFoo, bar as compoundBar, baz } from "./compound.cjs";\n' +
      'import { foo as chainedFoo, bar as chainedBar } from "./chained.cjs";\n' +
      'import { foo as assignFoo, bar as assignBar, class as assignClass } from "./assign.cjs";\n' +
      'import { foo as getterFoo, bar as getterBar } from "./assign-getter.cjs";\n' +
      'import { foo as defineFoo } from "./define-nested.cjs";\n' +
      "export const out = [nestedFoo, nestedBar, condFoo, seqFoo, seqBar,\n" +
      "  compoundFoo, compoundBar, chainedFoo, chainedBar,\n" +
      "  assignFoo, assignBar, assignClass, getterFoo, getterBar, defineFoo];\n" +
      "export const bazIsNaN = Number.isNaN(baz);\n",
    "src/nested.cjs":
      "const flag = globalThis.__cjsFlag ?? true;\n" +
      "if (flag) { exports.foo = 1; } else { exports.foo = 2; }\n" +
      "exports.setBar = () => { exports.bar = 3; };\nexports.setBar();\n",
    "src/conditional.cjs":
      "const flag = globalThis.__cjsFlag ?? true;\nflag ? exports.foo = 1 : exports.foo = 2;\n",
    "src/sequence.cjs": "(exports.foo = 1, exports.bar = 2);\n",
    "src/compound.cjs": "exports.foo ??= 3;\nexports.bar ||= 4;\nexports.baz += 1;\n",
    "src/chained.cjs": "exports.foo = exports.bar = 1;\n",
    "src/assign.cjs":
      "Object.assign(exports, { foo: 1, class: 2 });\nObject.assign(module.exports, { bar: 3 });\n",
    "src/assign-getter.cjs": "Object.assign(exports, { get foo() { return 4; }, bar: 5 });\n",
    "src/define-nested.cjs":
      "const flag = globalThis.__cjsFlag ?? true;\n" +
      'if (flag) Object.defineProperty(exports, "foo", { value: 6 });\n',
  });

  const result = await buildMain(root);
  const entry = await importEntry(root, result);
  const code = readEntry(root, result);

  assert.deepEqual(entry.out, [1, 3, 1, 1, 2, 3, 4, 1, 1, 1, 3, 2, 4, 5, 6]);
  assert.equal(entry.bazIsNaN, true);
  assert.equal(/\bexports\b/.test(code), false);
  assert.equal(/\bmodule\b/.test(code), false);
});

test("chained whole assignments and re-aliasing keep exports live", async (t) => {
  const root = makeProject(t, {
    "src/index.js":
      'import chainedDef, { foo as chainedFoo } from "./chained.cjs";\n' +
      'import realiasDef, { foo as realiasFoo } from "./realias.cjs";\n' +
      'import { foo as moduleEqFoo } from "./module-eq-exports.cjs";\n' +
      'import { foo as chainedPlainFoo } from "./chained-plain.cjs";\n' +
      'import chainedReqDef, { foo as chainedReqFoo } from "./chained-require.cjs";\n' +
      "export const out = [typeof chainedDef, chainedFoo, chainedDef.foo,\n" +
      "  typeof realiasDef, realiasFoo, realiasDef.foo, moduleEqFoo,\n" +
      "  chainedPlainFoo, chainedReqFoo, chainedReqDef.foo];\n",
    "src/chained.cjs": "module.exports = exports = function () {};\nexports.foo = 1;\n",
    "src/realias.cjs":
      "module.exports = function () {};\nexports = module.exports;\nexports.foo = 2;\n",
    "src/module-eq-exports.cjs": "exports = { foo: 3 };\nmodule.exports = exports;\n",
    "src/chained-plain.cjs": "module.exports = exports = { foo: 4 };\n",
    "src/chained-require.cjs": 'module.exports = exports = require("./dep.cjs");\n',
    "src/dep.cjs": "exports.foo = 5;\n",
  });

  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  assert.deepEqual(entry.out, ["function", 1, 1, "function", 2, 2, 3, 4, 5, 5]);
});

test("exports.default and a default property on a function differ", async (t) => {
  const root = makeProject(t, {
    "src/index.js":
      'import namedDef, { foo } from "./named.cjs";\n' +
      'import fnDef from "./fn.cjs";\n' +
      "export const out = [namedDef, foo, typeof fnDef, fnDef.default];\n",
    "src/named.cjs": "exports.default = 2;\nexports.foo = 1;\n",
    "src/fn.cjs": "module.exports = function () {};\nmodule.exports.default = 3;\n",
  });

  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  assert.deepEqual(entry.out, [2, 1, "function", 3]);
});

test("dead alias reads see the diverged object, not the final exports", async (t) => {
  const root = makeProject(t, {
    "src/index.js":
      'import { bar } from "./plain.cjs";\n' +
      'import fnDef from "./fn.cjs";\n' +
      "export const out = [bar, globalThis.__cjsRead1, fnDef.foo, globalThis.__cjsRead2];\n",
    "src/plain.cjs":
      "exports.foo = 1;\nglobalThis.__cjsRead1 = exports.foo;\nmodule.exports = { bar: 2 };\n",
    "src/fn.cjs":
      "module.exports = function () {};\nexports.foo = 2;\nglobalThis.__cjsRead2 = exports.foo;\n",
  });

  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  assert.deepEqual(entry.out, [2, 1, undefined, 2]);
  delete globalThis.__cjsRead1;
  delete globalThis.__cjsRead2;
});

test("shadowed exports parameter is not converted", async (t) => {
  const root = makeProject(t, {
    "src/index.js":
      'import { foo, out as libOut } from "./lib.cjs";\nexport const out = [foo, libOut];\n',
    "src/lib.cjs":
      "exports.foo = 1;\n" +
      "function g(exports) { exports.foo = 99; return exports.foo; }\n" +
      "exports.out = g({ foo: 5 });\n",
  });

  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  assert.deepEqual(entry.out, [1, 99]);
});

test("computed module member read falls back like React development builds", async (t) => {
  const root = makeProject(t, {
    "src/index.js": 'import { read } from "./lib.cjs";\nexport const out = read();\n',
    "src/lib.cjs":
      "exports.read = () => {\n" +
      "  try {\n" +
      '    return module[("req" + Math.random()).slice(0, 7)].call(module, "timers");\n' +
      "  } catch {\n" +
      '    return "fallback";\n' +
      "  }\n" +
      "};\n",
  });

  const result = await buildMain(root);
  const entry = await importEntry(root, result);

  assert.equal(entry.out, "fallback");
});
