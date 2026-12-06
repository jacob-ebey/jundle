#!/usr/bin/env node

import * as fs from "node:fs";
import * as path from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

import { build, createSondaReport, logBuildResult } from "./dist/node/mod.js";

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
    sonda: {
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
const config = {
  ...resolved,
  ...(values.mode === undefined ? {} : { mode: values.mode }),
  ...(values.sonda === undefined ? {} : { sonda: true }),
};

const result = await build(config);
logBuildResult(result, config);
if (values.sonda !== undefined) {
  const sondaPath = path.resolve(values.sonda);
  fs.mkdirSync(path.dirname(sondaPath), { recursive: true });
  fs.writeFileSync(sondaPath, JSON.stringify(createSondaReport(result, config), null, 2) + "\n");
}
