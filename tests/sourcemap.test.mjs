// Unit tests for the source-map stack remapper used by
// @jundle/cloudflare's structured-log handler: VLQ mappings
// decoding and V8 stack-frame rewriting.
import assert from "node:assert/strict";
import { test } from "node:test";

import { createMapper, remapStackText } from "../packages/jundle-cloudflare/dist/node/sourcemap.js";

// Hand-built map. Line 0: (gen 0 -> src 0:0:0) and
// (gen 9 -> src 0:0:9); line 1: (gen 0 -> src 0:1:0).
// Columns are cumulative deltas across lines, so line 1's
// segment carries a -9 column delta (T) to return to 0.
const mapJson = JSON.stringify({
  version: 3,
  sources: ["src/foo.ts"],
  names: [],
  mappings: "AAAA,SAAS;AACT",
});

test("createMapper maps generated positions to source positions", () => {
  const mapper = createMapper(mapJson);
  assert.ok(mapper);
  assert.deepEqual(mapper(0, 0), { source: "src/foo.ts", line: 0, column: 0 });
  // Between segments: the last segment at or before the column wins.
  assert.deepEqual(mapper(0, 5), { source: "src/foo.ts", line: 0, column: 0 });
  assert.deepEqual(mapper(0, 9), { source: "src/foo.ts", line: 0, column: 9 });
  assert.deepEqual(mapper(0, 20), { source: "src/foo.ts", line: 0, column: 9 });
  assert.deepEqual(mapper(1, 0), { source: "src/foo.ts", line: 1, column: 0 });
  // No mapping for a line past the end.
  assert.equal(mapper(2, 0), null);
});

test("createMapper handles five-field segments and rejects bad maps", () => {
  // One segment with a name index (5 fields).
  const named = createMapper(
    JSON.stringify({ version: 3, sources: ["src/foo.ts"], names: ["boom"], mappings: "AAAAA" }),
  );
  assert.ok(named);
  assert.deepEqual(named(0, 0), { source: "src/foo.ts", line: 0, column: 0 });
  assert.equal(createMapper("not json"), null);
  assert.equal(createMapper(JSON.stringify({ version: 3, sources: ["src/foo.ts"] })), null);
  assert.equal(createMapper(JSON.stringify({ version: 3, mappings: "AAAA" })), null);
});

test("remapStackText decodes ids and remaps positions, leaving other lines alone", async () => {
  const getMap = async (id) => (id === "worker::src/foo.ts" ? mapJson : null);
  const input = [
    "Error: oops",
    "    at boom (worker%3A%3Asrc%2Ffoo.ts:1:10)",
    "    at other (file:///home/x/worker.js:5:3)",
    "    at plain (worker%3A%3Asrc%2Funknown.ts:2:1)",
    "    at Array.forEach (<anonymous>)",
    "plain line, no frame",
  ].join("\n");
  const output = await remapStackText(input, getMap);
  assert.equal(
    output,
    [
      "Error: oops",
      // Generated (1, 10) is 0-based (0, 9): the second segment.
      "    at boom (src/foo.ts:1:10)",
      "    at other (file:///home/x/worker.js:5:3)",
      // Unknown module: decoded, but no map to remap through.
      "    at plain (worker::src/unknown.ts:2:1)",
      "    at Array.forEach (<anonymous>)",
      "plain line, no frame",
    ].join("\n"),
  );
});

test("remapStackText decodes a known module whose position is unmapped", async () => {
  const getMap = async () => mapJson;
  const output = await remapStackText(
    "    at boom (worker%3A%3Asrc%2Ffoo.ts:9:1)",
    getMap,
  );
  // Line 9 has no mappings: the id is decoded, the numbers stay.
  assert.equal(output, "    at boom (worker::src/foo.ts:9:1)");
});
