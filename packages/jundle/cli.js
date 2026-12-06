#!/usr/bin/env node

import * as path from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

import { build, logBuildResult } from "./dist/node/mod.js";

const { values } = parseArgs({
  options: {
    config: {
      type: "string",
      short: "c",
      default: "jundle.config.ts",
    },
  },
});

const configUrl = pathToFileURL(path.resolve(values.config)).href;
const { default: config } = await import(configUrl);

const result = await build(config);
logBuildResult(result, config);
