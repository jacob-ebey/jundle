// Behavior tests for minification (on by default per bundle,
// `minify: false` opts out): minified output is executed and
// compared against the same program built unminified, plus
// CSS asset contents. Run with `pnpm test` from the repo root.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

import { build } from "../packages/jundle/dist/node/mod.js";

function makeProject(t, files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-minify-test-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, "package.json"), '{"type":"module"}');
  for (const [file, contents] of Object.entries(files)) {
    const dest = path.join(root, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  }
  return root;
}

let buildCounter = 0;
async function buildAndImport(root, { minify, mode, bundles } = {}) {
  buildCounter += 1;
  const outDir = `dist-${buildCounter}`;
  const result = await build({
    root,
    ...(mode === undefined ? {} : { mode }),
    outputDir: outDir,
    bundles: bundles ?? {
      main: {
        entries: ["./src/index.js"],
        platform: "node",
        ...(minify === undefined ? {} : { minify }),
      },
    },
  });
  const manifest = result.manifest.bundles.main;
  const entry = manifest.chunks.find((chunk) => chunk.isEntry);
  const mod = await import(
    `${pathToFileURL(path.join(root, manifest.outDir, entry.file)).href}?v=${buildCounter}`
  );
  const files = {};
  for (const file of fs.readdirSync(path.join(root, manifest.outDir))) {
    files[file] = fs.readFileSync(path.join(root, manifest.outDir, file), "utf8");
  }
  return { result, manifest, mod, files };
}

/// Build the same project minified (default) and unminified;
/// both must export deep-equal `out`.
async function assertSameBehavior(t, files) {
  const root = makeProject(t, files);
  const minified = await buildAndImport(root);
  const plain = await buildAndImport(root, { minify: false });
  assert.deepEqual(minified.mod.out, plain.mod.out);
  return { root, minified, plain };
}

test("minify is on by default and shortens identifiers", async (t) => {
  const { minified, plain } = await assertSameBehavior(t, {
    "src/index.js": `
      const someLongVariableName = 40;
      const anotherLongName = 2;
      export const out = someLongVariableName + anotherLongName;
    `,
  });
  const jsOnly = (files) =>
    Object.entries(files)
      .filter(([name]) => name.endsWith(".js"))
      .map(([, contents]) => contents)
      .join("");
  const minCode = jsOnly(minified.files);
  const plainCode = jsOnly(plain.files);
  assert.ok(!minCode.includes("someLongVariableName"));
  assert.ok(plainCode.includes("someLongVariableName"));
  assert.equal(minified.mod.out, 42);
});

test("development mode disables minify by default", async (t) => {
  const root = makeProject(t, {
    "src/index.js": `
      const someLongVariableName = 40;
      export const out = someLongVariableName + 2;
    `,
  });
  const jsOnly = (files) =>
    Object.entries(files)
      .filter(([name]) => name.endsWith(".js"))
      .map(([, contents]) => contents)
      .join("");

  const dev = await buildAndImport(root, { mode: "development" });
  const devMinified = await buildAndImport(root, { mode: "development", minify: true });

  assert.ok(jsOnly(dev.files).includes("someLongVariableName"));
  assert.ok(!jsOnly(devMinified.files).includes("someLongVariableName"));
  assert.equal(dev.mod.out, 42);
});

test("closures and shadowing survive mangling", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      function makeCounter(startingValue) {
        let currentValue = startingValue;
        return function incrementCounter(stepAmount) {
          let currentValueShadow = currentValue + stepAmount;
          currentValue = currentValueShadow;
          return currentValue;
        };
      }
      const counterInstance = makeCounter(10);
      const resultsList = [counterInstance(1), counterInstance(2), counterInstance(3)];
      export const out = resultsList;
    `,
  });
  assert.deepEqual(minified.mod.out, [11, 13, 16]);
});

test("direct eval keeps local names observable", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      const secretValue = 1234;
      export const keepAlive = secretValue;
      function readViaEval() {
        const localSecret = 7;
        return eval("secretValue + localSecret");
      }
      export const out = readViaEval();
    `,
  });
  assert.equal(minified.mod.out, 1241);
});

test("with statements bail mangling for the module", async (t) => {
  const root = makeProject(t, {
    "src/index.js": `
      export function computeWith(scopeObject) {
        const fallbackValue = 5;
        with (scopeObject) {
          return value + fallbackValue;
        }
      }
      export const out = computeWith;
    `,
  });
  buildCounter += 1;
  const result = await build({
    root,
    outputDir: `dist-${buildCounter}`,
    bundles: { main: { entries: ["./src/index.js"], platform: "node" } },
  });
  const manifest = result.manifest.bundles.main;
  const entry = manifest.chunks.find((chunk) => chunk.isEntry);
  const code = fs.readFileSync(
    path.join(root, manifest.outDir, entry.file),
    "utf8",
  );
  assert.ok(code.includes("fallbackValue"));
  assert.ok(code.includes("scopeObject"));
});

test("classes, private fields, and getters survive mangling", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      class BankAccount {
        #balanceAmount;
        constructor(initialBalance) {
          this.#balanceAmount = initialBalance;
        }
        get balanceAmount() {
          return this.#balanceAmount;
        }
        depositFunds(depositAmount) {
          this.#balanceAmount += depositAmount;
          return this.#balanceAmount;
        }
      }
      const accountInstance = new BankAccount(100);
      accountInstance.depositFunds(23);
      export const out = accountInstance.balanceAmount;
    `,
  });
  assert.equal(minified.mod.out, 123);
});

test("generators and async functions survive mangling", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      function* generateNumbers(limitValue) {
        for (let currentNumber = 0; currentNumber < limitValue; currentNumber++) {
          yield currentNumber * currentNumber;
        }
      }
      async function fetchTotal() {
        let runningTotal = 0;
        for (const squaredValue of generateNumbers(4)) {
          runningTotal += await Promise.resolve(squaredValue);
        }
        return runningTotal;
      }
      export const out = await fetchTotal();
    `,
  });
  assert.equal(minified.mod.out, 14);
});

test("destructuring and default parameters survive mangling", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      function describePerson({ firstName, lastName = "Unknown", address: { cityName } }, greetingWord = "Hello") {
        return greetingWord + " " + firstName + " " + lastName + " of " + cityName;
      }
      const [firstItem, , thirdItem = 3, ...remainingItems] = [1, 2];
      export const out = [
        describePerson({ firstName: "Ada", address: { cityName: "London" } }),
        firstItem + thirdItem + remainingItems.length,
      ];
    `,
  });
  assert.deepEqual(minified.mod.out, ["Hello Ada Unknown of London", 4]);
});

test("labels, break, and continue survive mangling", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      let totalSum = 0;
      outerLoop: for (let rowIndex = 0; rowIndex < 5; rowIndex++) {
        for (let columnIndex = 0; columnIndex < 5; columnIndex++) {
          if (columnIndex > rowIndex) continue outerLoop;
          if (rowIndex === 3) break outerLoop;
          totalSum += 1;
        }
      }
      export const out = totalSum;
    `,
  });
  assert.equal(minified.mod.out, 6);
});

test("try/catch binding survives mangling", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      function attemptOperation(shouldFail) {
        try {
          if (shouldFail) throw new Error("operation failed");
          return "succeeded";
        } catch (caughtError) {
          return "caught: " + caughtError.message;
        } finally {
          // finally block
        }
      }
      export const out = [attemptOperation(true), attemptOperation(false)];
    `,
  });
  assert.deepEqual(minified.mod.out, ["caught: operation failed", "succeeded"]);
});

test("arguments object survives mangling", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      function sumAllArguments(firstValue) {
        let argumentTotal = 0;
        for (let argumentIndex = 0; argumentIndex < arguments.length; argumentIndex++) {
          argumentTotal += arguments[argumentIndex];
        }
        return argumentTotal + firstValue;
      }
      export const out = sumAllArguments(1, 2, 3);
    `,
  });
  assert.equal(minified.mod.out, 7);
});

test("exported function and class names stay observable via .name", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      export function namedExportedFunction() {}
      export class NamedExportedClass {}
      export const arrowFunctionValue = () => {};
      function internalFunction() {}
      const observedNames = [
        namedExportedFunction.name,
        NamedExportedClass.name,
        arrowFunctionValue.name,
        internalFunction.name,
      ];
      export const out = observedNames;
    `,
  });
  assert.deepEqual(minified.mod.out.slice(0, 3), [
    "namedExportedFunction",
    "NamedExportedClass",
    "arrowFunctionValue",
  ]);
});

test("exports facade keeps public names", async (t) => {
  const root = makeProject(t, {
    "src/index.js": `
      const internalValue = 99;
      export { internalValue as publicName };
      export default internalValue + 1;
    `,
  });
  const { mod } = await buildAndImport(root);
  assert.equal(mod.publicName, 99);
  assert.equal(mod.default, 100);
});

test("cross-chunk dynamic import survives mangling", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      const lazyModule = await import("./lazy.js");
      export const out = lazyModule.computeLazyValue(20);
    `,
    "src/lazy.js": `
      const multiplierValue = 2;
      export function computeLazyValue(inputValue) {
        const doubledValue = inputValue * multiplierValue;
        return doubledValue + 2;
      }
    `,
  });
  assert.equal(minified.mod.out, 42);
});

test("namespace import survives mangling", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      import * as utilityModule from "./utility.js";
      export const out = utilityModule.firstValue + utilityModule.secondValue;
    `,
    "src/utility.js": `
      export const firstValue = 19;
      export const secondValue = 23;
    `,
  });
  assert.equal(minified.mod.out, 42);
});

test("compress transforms preserve behavior", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      function pickValue(conditionFlag) {
        if (conditionFlag) return "yes-value";
        else return "no-value";
      }
      function throwValue(conditionFlag) {
        if (conditionFlag) throw new Error("first error");
        else throw new Error("second error");
      }
      let sideEffectCount = 0;
      function recordSideEffect() { sideEffectCount += 1; }
      const conditionTrue = true;
      if (conditionTrue) recordSideEffect();
      if (!conditionTrue) recordSideEffect();
      else recordSideEffect();
      "inert string statement";
      42;
      void 0;
      const firstDeclared = 1;
      const secondDeclared = 2;
      let thirdDeclared = 3;
      let fourthDeclared = 4;
      const undefinedValue = undefined;
      const undefinedType = typeof undefined;
      let caughtMessage = "";
      try { throwValue(false); } catch (errorValue) { caughtMessage = errorValue.message; }
      export const out = [
        pickValue(true), pickValue(false), sideEffectCount,
        firstDeclared + secondDeclared + thirdDeclared + fourthDeclared,
        undefinedValue === undefined, undefinedType, caughtMessage,
      ];
    `,
  });
  assert.deepEqual(minified.mod.out, [
    "yes-value", "no-value", 2, 10, true, "undefined", "second error",
  ]);
});

test("shadowed undefined is not rewritten", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      function checkUndefined(undefined) {
        return undefined === 12345;
      }
      export const out = checkUndefined(12345);
    `,
  });
  assert.equal(minified.mod.out, true);
});

test("CSS is minified by default, preserving calc and strings", async (t) => {
  const root = makeProject(t, {
    "src/index.js": 'import "./styles.css";\nexport const out = "ran";\n',
    "src/styles.css": `
      /* a comment */
      .example .child {
        color: red;
        width: calc(100% - 10px);
        margin: calc(1px + 2px) auto;
        content: "keep  these   spaces";
      }
      @media screen and (min-width: 600px) {
        .example { color: blue; }
      }
    `,
  });
  const { manifest, files } = await buildAndImport(root);
  const css = files[manifest.cssAssets[0].file];
  assert.ok(css.includes(".example .child{color:red;width:calc(100% - 10px)"));
  assert.ok(css.includes("margin:calc(1px + 2px) auto"));
  assert.ok(css.includes('content:"keep  these   spaces"'));
  assert.ok(css.includes("@media screen and (min-width:600px){.example{color:blue}}"));
  assert.ok(!css.includes("a comment"));
});

test("CSS minify can be disabled per bundle", async (t) => {
  const root = makeProject(t, {
    "src/index.js": 'import "./styles.css";\nexport const out = "ran";\n',
    "src/styles.css": ".example { color: red; }\n",
  });
  const { manifest, files } = await buildAndImport(root, { minify: false });
  assert.ok(files[manifest.cssAssets[0].file].includes(".example { color: red; }"));
});

test("CSS modules keep exported class names under minify", async (t) => {
  const root = makeProject(t, {
    "src/index.js": `
      import * as styles from "./widget.module.css";
      export const out = styles.widgetContainer;
    `,
    "src/widget.module.css": ".widgetContainer { display: grid; gap: 0.5rem; }\n",
  });
  const { manifest, files, mod } = await buildAndImport(root);
  const css = files[manifest.cssAssets[0].file];
  assert.ok(css.includes(`.${mod.out}{display:grid;gap:0.5rem}`));
});

test("custom properties and var() keep token-stream spacing", async (t) => {
  const root = makeProject(t, {
    "src/index.js": 'import "./styles.css";\nexport const out = "ran";\n',
    "src/styles.css": `
      :root { --shadow-value: 0 1px 2px rgb(0 0 0 / 0.5); }
      .card { box-shadow: var(--shadow-value, 0 0 1px black); }
    `,
  });
  const { manifest, files } = await buildAndImport(root);
  const css = files[manifest.cssAssets[0].file];
  assert.ok(css.includes("--shadow-value:0 1px 2px rgb(0 0 0 / 0.5)"));
  assert.ok(css.includes("box-shadow:var(--shadow-value, 0 0 1px black)"));
});

test("source maps remain valid JSON with names array", async (t) => {
  const root = makeProject(t, {
    "src/index.js": `
      const someLongVariableName = 42;
      export const out = someLongVariableName;
    `,
  });
  buildCounter += 1;
  const result = await build({
    root,
    outputDir: `dist-${buildCounter}`,
    bundles: {
      main: { entries: ["./src/index.js"], platform: "node", sourceMaps: true },
    },
  });
  const manifest = result.manifest.bundles.main;
  const mapFile = fs
    .readdirSync(path.join(root, manifest.outDir))
    .find((file) => file.endsWith(".map"));
  const map = JSON.parse(
    fs.readFileSync(path.join(root, manifest.outDir, mapFile), "utf8"),
  );
  assert.equal(map.version, 3);
  assert.ok(Array.isArray(map.names));
  assert.ok(typeof map.mappings === "string" && map.mappings.length > 0);
});

test("generated names never collide with short original names", async (t) => {
  const { minified } = await assertSameBehavior(t, {
    "src/index.js": `
      const is = 1;
      const ab = 2;
      function commitHostSingletonAcquisition() { return 39; }
      export const out = is + ab + commitHostSingletonAcquisition();
    `,
  });
  assert.equal(minified.mod.out, 42);
});

test("mangling candidate probes stay near-linear in module count", async (t) => {
  // Scaling guard for the candidate allocator: rescanning
  // candidates from index 0 per binding is quadratic and
  // made a 19k-module build take ~14.5s. The probe counter
  // (not wall clock) must stay a small multiple of the
  // module count.
  const modules = 1200;
  const files = {};
  for (let i = 0; i < modules; i++) {
    const kids = [2 * i + 1, 2 * i + 2].filter((k) => k < modules);
    const imports = kids
      .map(
        (k, j) =>
          `import { value${k} as childValue${j}For${i} } from "./m${k}.js";`,
      )
      .join("\n");
    const kidSum = kids.length
      ? kids.map((k, j) => `childValue${j}For${i}`).join(" + ")
      : "0";
    files[`src/m${i}.js`] = `${imports}
      const firstConstant${i} = ${i % 97};
      const secondConstant${i} = firstConstant${i} + 3;
      const multiplierValue${i} = secondConstant${i} * 2;
      function helperFunction${i}(inputValue${i}, scaleFactor${i}) {
        const intermediateResult${i} = inputValue${i} * scaleFactor${i};
        const adjustedResult${i} = intermediateResult${i} + secondConstant${i};
        return adjustedResult${i};
      }
      export const value${i} = helperFunction${i}(${kidSum}, 2) + multiplierValue${i};
    `;
  }
  files["src/index.js"] =
    'import { value0 } from "./m0.js";\nexport const out = value0;\n';
  const root = makeProject(t, files);
  const buildUrl = new URL(
    "../packages/jundle/dist/node/mod.js",
    import.meta.url,
  ).href;
  fs.writeFileSync(
    path.join(root, "build.mjs"),
    `import { build } from ${JSON.stringify(buildUrl)};
     await build({
       root: ${JSON.stringify(root)},
       bundles: { main: { entries: ["./src/index.js"], platform: "node" } },
     });\n`,
  );
  const run = spawnSync(process.execPath, [path.join(root, "build.mjs")], {
    encoding: "utf8",
    env: { ...process.env, JUNDLE_PROFILE: "1" },
  });
  assert.equal(run.status, 0, run.stderr);
  const probes = /minify_candidate_probes_count=(\d+)/.exec(run.stderr);
  assert.ok(probes, `profile line missing probe count: ${run.stderr}`);
  assert.ok(
    Number(probes[1]) < 40 * modules,
    `candidate probes ${probes[1]} not near-linear for ${modules} modules`,
  );
});
