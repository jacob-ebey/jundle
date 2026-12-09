#!/usr/bin/env node

import * as fs from "node:fs";
import * as path from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

import { build, createSondaReport, dev, logBuildResult, watch } from "./dist/node/mod.js";

const usage = `Usage:
  jundle [--config <path>] [--mode development|production] [--report <path>] [--watch]
  jundle dev [--config <path>] [--port <port>] [--host <host>]
  jundle analyze <report.json> [--port <port>] [--host <host>] [--no-open]
  jundle init [--template <name>] [--dir <path>]`;

if (process.argv[2] === "--help" || process.argv[2] === "-h" || process.argv[2] === "help") {
  console.log(usage);
} else if (process.argv[2] === "init") {
  const { values, positionals } = parseArgs({
    args: process.argv.slice(3),
    allowPositionals: true,
    options: {
      template: { type: "string" },
      dir: { type: "string" },
      help: { type: "boolean", short: "h", default: false },
    },
  });
  if (values.help) {
    console.log("Usage: jundle init [--template <name>] [--dir <path>]");
  } else if (positionals.length > 0) {
    console.error(`Unexpected argument ${JSON.stringify(positionals[0])}.`);
    console.error("Usage: jundle init [--template <name>] [--dir <path>]");
    process.exit(1);
  } else {
    const { init } = await import("./dist/node/init.js");
    try {
      await init({ template: values.template, dir: values.dir });
    } catch (error) {
      console.error(error.message);
      process.exit(1);
    }
  }
} else if (process.argv[2] === "analyze") {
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
  const isDev = process.argv[2] === "dev";
  const { values } = parseArgs({
    args: isDev ? process.argv.slice(3) : process.argv.slice(2),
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
      port: { type: "string" },
      host: { type: "string" },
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

  if (isDev) {
    let server = await dev(config, {
      port: values.port === undefined ? undefined : Number(values.port),
      host: values.host,
    });
    console.log(`jundle dev listening at ${server.url}`);
    // Config change restarts the dev session on the same port.
    let restarting = false;
    fs.watch(path.resolve(values.config), async () => {
      if (restarting) return;
      restarting = true;
      try {
        const port = Number(new URL(server.url).port);
        await server.close();
        server = await dev(await loadConfig(), {
          port: values.port === undefined ? port : Number(values.port),
          host: values.host,
        });
        console.log(`jundle dev listening at ${server.url}`);
      } catch (error) {
        console.error(error.message);
      } finally {
        restarting = false;
      }
    });
  } else if (values.watch) {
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
