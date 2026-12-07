#!/usr/bin/env node

import * as fs from "node:fs";
import * as path from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

import { build, createSondaReport, logBuildResult, watch } from "./dist/node/mod.js";

if (process.argv[2] === "analyze") {
  const { values, positionals } = parseArgs({
    args: process.argv.slice(3),
    allowPositionals: true,
    options: {
      port: { type: "string" },
      host: { type: "string" },
      "no-open": { type: "boolean", default: false },
    },
  });
  if (positionals.length !== 1) {
    console.error("Usage: jundle analyze <report.json> [--port N] [--host H] [--no-open]");
    process.exit(1);
  }
  const { analyze } = await import("./dist/node/analyze.js");
  await analyze(positionals[0], {
    port: values.port === undefined ? undefined : Number(values.port),
    host: values.host,
    open: !values["no-open"],
  });
  // Server keeps the process alive.
} else {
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
      report: {
        type: "string",
      },
      watch: {
        type: "boolean",
        default: false,
      },
    },
  });

  if (values.mode !== undefined && values.mode !== "development" && values.mode !== "production") {
    console.error(
      `Invalid --mode ${JSON.stringify(values.mode)}: expected "development" or "production".`,
    );
    process.exit(1);
  }

  const loadConfig = async () => {
    const configUrl = pathToFileURL(path.resolve(values.config)).href;
    // Cache-bust so config changes restart with fresh values.
    const { default: loaded } = await import(`${configUrl}?t=${Date.now()}`);
    const resolved = typeof loaded === "function" ? await loaded() : await loaded;
    return {
      ...resolved,
      ...(values.mode === undefined ? {} : { mode: values.mode }),
      ...(values.report === undefined ? {} : { sonda: true }),
    };
  };
  const config = await loadConfig();

  if (values.watch) {
    let handle = null;
    const start = async (cfg) => {
      handle = await watch(cfg, {
        onBuild(error, result) {
          if (error) console.error(error.message);
          else logBuildResult(result, cfg);
        },
      });
    };
    await start(config);
    // Config change restarts the session.
    let restarting = false;
    fs.watch(path.resolve(values.config), async () => {
      if (restarting) return;
      restarting = true;
      try {
        await handle?.close();
        await start(await loadConfig());
      } catch (error) {
        console.error(error.message);
      } finally {
        restarting = false;
      }
    });
  } else {
    const result = await build(config);
    logBuildResult(result, config);
    if (values.report !== undefined) {
      const sondaPath = path.resolve(values.report);
      fs.mkdirSync(path.dirname(sondaPath), { recursive: true });
      fs.writeFileSync(
        sondaPath,
        JSON.stringify(createSondaReport(result, config), null, 2) + "\n",
      );
    }
  }
}
