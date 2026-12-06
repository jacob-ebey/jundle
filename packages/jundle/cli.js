#!/usr/bin/env node

import * as fs from "node:fs";
import * as path from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

import { build, createMermaidTreemap, logBuildResult } from "./dist/node/mod.js";

const { values } = parseArgs({
  options: {
    config: {
      type: "string",
      short: "c",
      default: "jundle.config.ts",
    },
    mode: {
      type: "string",
    },
    treemap: {
      type: "string",
    },
  },
});

if (
  values.mode !== undefined &&
  values.mode !== "development" &&
  values.mode !== "production"
) {
  console.error(
    `Invalid --mode ${JSON.stringify(values.mode)}: expected "development" or "production".`,
  );
  process.exit(1);
}

const configUrl = pathToFileURL(path.resolve(values.config)).href;
const { default: loaded } = await import(configUrl);
const resolved = typeof loaded === "function" ? await loaded() : await loaded;
const config =
  values.mode === undefined ? resolved : { ...resolved, mode: values.mode };

const result = await build(config);
logBuildResult(result, config);
if (values.treemap !== undefined) {
  const treemapPath = path.resolve(values.treemap);
  fs.mkdirSync(path.dirname(treemapPath), { recursive: true });
  fs.writeFileSync(treemapPath, createMermaidTreemap(result));
}
