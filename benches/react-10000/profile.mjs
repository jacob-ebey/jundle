// Profile the react-10000 bench: timed cold builds in fresh
// processes (startup included), then one JUNDLE_PROFILE=1 build
// whose phase breakdown is printed as a table (not counted in
// the median). Usage:
//   node profile.mjs [--runs=N] [--warmup=N] [--threads=N]
// Report the whole output when sharing results.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { printPhaseProfile } from "./profile-report.mjs";

const dir = path.dirname(fileURLToPath(import.meta.url));
const args = Object.fromEntries(
  process.argv.slice(2).map((a) => {
    const [k, v] = a.replace(/^--/, "").split("=");
    return [k, Number(v)];
  }),
);
const runs = args.runs ?? 5;
const warmup = args.warmup ?? 1;
const threads = args.threads;

function oneBuild(env) {
  fs.rmSync(path.join(dir, "dist"), { recursive: true, force: true });
  const start = performance.now();
  const r = spawnSync(process.execPath, ["build.mjs"], {
    cwd: dir,
    encoding: "utf8",
    env: {
      ...process.env,
      ...(threads ? { JUNDLE_THREADS: String(threads) } : {}),
      ...env,
    },
    maxBuffer: 64 * 1024 * 1024,
  });
  const ms = performance.now() - start;
  if (r.status !== 0) {
    process.stderr.write(r.stdout + r.stderr);
    throw new Error(`build failed with exit code ${r.status}`);
  }
  return { ms, out: r.stdout.trim(), stderr: r.stderr };
}

console.log(
  `${os.platform()}/${os.arch()} ${os.cpus().length} cpus (${os.cpus()[0]?.model ?? "unknown"}), node ${process.version}`,
);
for (let i = 0; i < warmup; i++) oneBuild();

const times = [];
let summary = "";
for (let i = 0; i < runs; i++) {
  const { ms, out } = oneBuild();
  times.push(ms);
  summary = out;
  console.log(`run ${i + 1}: ${ms.toFixed(1)}ms`);
}

times.sort((a, b) => a - b);
const median = times[Math.floor(times.length / 2)];
const summaryModules = Number(summary.match(/^(\d+) modules/)?.[1] ?? 0);
const medianModulesPerSec =
  summaryModules > 0 ? Math.round(summaryModules / (median / 1000)) : 0;
console.log(
  `\n${summary}\nmedian ${median.toFixed(1)}ms  min ${times[0].toFixed(1)}ms  max ${times[times.length - 1].toFixed(1)}ms  (${runs} runs, ${warmup} warmup)` +
    (medianModulesPerSec
      ? `\nmedian throughput ${medianModulesPerSec.toLocaleString("en-US")} modules/sec`
      : ""),
);

{
  const profile = oneBuild({ JUNDLE_PROFILE: "1" });
  printPhaseProfile(profile.stderr, profile.ms, median);
}
