import test from "node:test";
import assert from "node:assert/strict";
import {
  createMapper,
  parseMappings,
  installStackInterceptor,
  uninstallStackInterceptor,
  SOURCE_MAP_REGISTRY,
} from "../packages/jundle-cloudflare/dist/node/stack-interceptor.js";
import { boom } from "./fixtures/boom-module.mjs";

// The interceptor installs its Error.prepareStackTrace hook
// on import; these tests install and uninstall it
// explicitly around the captures that need V8's default.

const map = {
  version: 3,
  file: "worker::src/boom.js",
  sources: ["src/boom.js"],
  sourcesContent: ['export function boom() {\n  throw new Error("boom");\n}\n'],
  names: [],
  // Generated line 0: column 0 maps to source (0, 0),
  // column 12 maps to source (1, 2). (VLQ: AAAA = 0,0,0,0;
  // YACE = +12 generated column, +0 source, +1 source line,
  // +2 source column.)
  mappings: "AAAA,YACE",
};

test("parseMappings decodes a two-segment line", () => {
  const lines = parseMappings("AAAA,YACE");
  assert.equal(lines.length, 1);
  assert.equal(lines[0].length, 2);
  assert.deepEqual(lines[0][0], { column: 0, source: 0, line: 0, columnInSource: 0 });
  assert.deepEqual(lines[0][1], { column: 12, source: 0, line: 1, columnInSource: 2 });
});

test("createMapper maps generated positions to source positions", () => {
  const mapper = createMapper(JSON.stringify(map));
  assert.ok(mapper);
  assert.deepEqual(mapper(0, 0), { source: "src/boom.js", line: 0, column: 0 });
  assert.deepEqual(mapper(0, 12), { source: "src/boom.js", line: 1, column: 2 });
  // Between segments: the last segment at or before the column.
  assert.deepEqual(mapper(0, 20), { source: "src/boom.js", line: 1, column: 2 });
  // Before the first segment, or past the last line: unmapped.
  assert.equal(mapper(1, 0), null);
});

test("createMapper returns null for malformed maps", () => {
  assert.equal(createMapper("not json"), null);
  assert.equal(createMapper(JSON.stringify({ version: 3 })), null);
  assert.equal(createMapper(JSON.stringify({ version: 3, sources: [], mappings: "!!!" })), null);
});

test("hook formats a synchronous unmapped stack exactly like V8's default", () => {
  function thrower() {
    throw new Error("plain");
  }
  // Same call site for both captures, so the stacks must match.
  function capture() {
    return thrower();
  }
  const stacks = [];
  for (let i = 0; i < 2; i++) {
    if (i === 0) uninstallStackInterceptor();
    else installStackInterceptor();
    try {
      capture();
    } catch (error) {
      stacks.push(error.stack);
    }
  }
  uninstallStackInterceptor();
  assert.equal(stacks[1], stacks[0]);
});

test("hook keeps V8's async prefix on async frames", async () => {
  installStackInterceptor();
  try {
    async function thrower() {
      throw new Error("plain");
    }
    let stack;
    try {
      await thrower();
    } catch (error) {
      stack = error.stack;
    }
    // The async prefix marks frames resumed after an await.
    assert.match(stack, /at async /);
  } finally {
    uninstallStackInterceptor();
  }
});

test("hook remaps a registered module's frames to source positions", () => {
  // The fixture's throw is at generated (4, 8) 0-based.
  // Map that position to source (10, 5) -> displayed 11:6.
  const fixtureMap = {
    version: 3,
    sources: ["src/boom.js"],
    names: [],
    // Lines 0-3 empty; line 4 one segment: generated column
    // 8 (+8), source 0 (+0), source line 10 (+10), source
    // column 5 (+5). VLQ: 8 -> 16 -> 'Q'; 0 -> 'A';
    // 10 -> 20 -> 'U'; 5 -> 10 -> 'K'.
    mappings: "",
  };
  fixtureMap.mappings = ";;;;QAUK";
  const registry = (globalThis[SOURCE_MAP_REGISTRY] ??= new Map());
  registry.set(
    new URL("./fixtures/boom-module.mjs", import.meta.url).href,
    JSON.stringify(fixtureMap),
  );
  installStackInterceptor();
  try {
    let stack;
    try {
      boom();
    } catch (error) {
      stack = error.stack;
    }
    assert.match(stack, /at boom \(src\/boom\.js:11:6\)/);
  } finally {
    registry.delete(new URL("./fixtures/boom-module.mjs", import.meta.url).href);
    uninstallStackInterceptor();
  }
});

test("hook decodes a canonical id when its module has no map", () => {
  installStackInterceptor();
  try {
    const fn = new Function(
      `"use strict";\nthrow new Error("nope");\n//# sourceURL=worker%3A%3Asrc%2Fnope.ts`,
    );
    let stack;
    try {
      fn();
    } catch (error) {
      stack = error.stack;
    }
    assert.match(stack, /worker::src\/nope\.ts:\d+:\d+/);
    assert.doesNotMatch(stack, /worker%3A/);
  } finally {
    uninstallStackInterceptor();
  }
});
