// Fixture build profile: wall time + phase timings, low-noise
// methodology (warmups, interleaved modes, medians).
//
// Usage: pnpm run profile [-- --runs=9 --warmup=2 --mode=both|auto|sequential]
//
// Each run is a cold `node fixture/build.js` subprocess with
// JUNDLE_PROFILE=1. In `both` mode (default) sequential
// (JUNDLE_THREADS=1) and auto (CPU-count threads) runs interleave,
// alternating order each round so machine drift hits both modes
// equally. Output hashes are compared across modes: parallel
// output must be byte-identical to sequential.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const fixture = path.join(root, "fixture");

const args = Object.fromEntries(
  process.argv.slice(2).map((arg) => {
    const [key, value] = arg.replace(/^--/, "").split("=");
    return [key, value ?? "true"];
  }),
);
const runs = Number(args.runs ?? 9);
const warmup = Number(args.warmup ?? 2);
const mode = args.mode ?? "both";
const modes =
  mode === "both" ? ["sequential", "auto"] : [mode === "sequential" ? "sequential" : "auto"];

function parseProfile(stderr) {
  const metrics = {};
  for (const line of stderr.split("\n")) {
    if (!line.startsWith("jundle-profile ")) continue;
    const [, scope, ...pairs] = line.split(" ");
    for (const pair of pairs) {
      const eq = pair.indexOf("=");
      if (eq > 0) metrics[`${scope}.${pair.slice(0, eq)}`] = Number(pair.slice(eq + 1));
    }
  }
  return metrics;
}

function distHash() {
  const hash = createHash("sha256");
  const walk = (dir) => {
    for (const entry of fs
      .readdirSync(dir, { withFileTypes: true })
      .sort((a, b) => a.name.localeCompare(b.name))) {
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(file);
      else {
        hash.update(path.relative(fixture, file));
        hash.update(fs.readFileSync(file));
      }
    }
  };
  walk(path.join(fixture, "dist"));
  return hash.digest("hex");
}

function runOnce(modeName) {
  const env = { ...process.env, JUNDLE_PROFILE: "1" };
  if (modeName === "sequential") env.JUNDLE_THREADS = "1";
  else delete env.JUNDLE_THREADS;
  const start = performance.now();
  const result = spawnSync(process.execPath, ["build.js"], {
    cwd: fixture,
    env,
    encoding: "utf8",
  });
  const wall = performance.now() - start;
  if (result.status !== 0) {
    console.error(result.stderr);
    throw new Error(`fixture build failed (${modeName}) with code ${result.status}`);
  }
  return { wall, metrics: parseProfile(result.stderr), hash: distHash() };
}

const median = (values) => {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
};

console.log(
  `jundle fixture profile: ${os.platform()}/${os.arch()} ` +
    `${os.cpus().length} CPUs (${os.cpus()[0]?.model ?? "unknown"}), node ${process.version}`,
);
console.log(`warmup=${warmup} runs=${runs} modes=${modes.join(",")} (interleaved, medians)`);

for (let i = 0; i < warmup; i++) {
  for (const modeName of modes) runOnce(modeName);
}

const samples = Object.fromEntries(modes.map((m) => [m, []]));
for (let round = 0; round < runs; round++) {
  const order = round % 2 === 0 ? modes : [...modes].reverse();
  for (const modeName of order) samples[modeName].push(runOnce(modeName));
}

const hashes = new Set(
  Object.values(samples)
    .flat()
    .map((s) => s.hash),
);
for (const modeName of modes) {
  const list = samples[modeName];
  const walls = list.map((s) => s.wall);
  console.log(
    `\n${modeName}: wall median ${median(walls).toFixed(1)}ms ` +
      `(min ${Math.min(...walls).toFixed(1)}, max ${Math.max(...walls).toFixed(1)})`,
  );
  const keys = Object.keys(list[0].metrics).filter((k) => k.endsWith("_ms"));
  const phases = keys
    .map((key) => [key, median(list.map((s) => s.metrics[key] ?? 0))])
    .filter(([, value]) => value >= 0.5)
    .sort((a, b) => b[1] - a[1]);
  for (const [key, value] of phases) {
    console.log(`  ${key.padEnd(36)} ${value.toFixed(1).padStart(7)}ms`);
  }
  const counts = Object.keys(list[0].metrics).filter((k) => k.endsWith("_count"));
  if (counts.length > 0) {
    console.log(
      "  counts: " +
        counts
          .map(
            (k) =>
              `${k.replace(/^(core|host)\./, "").replace(/_count$/, "")}=${list[0].metrics[k]}`,
          )
          .join(" "),
    );
  }
}

if (modes.length > 1) {
  const seq = median(samples.sequential.map((s) => s.wall));
  const auto = median(samples.auto.map((s) => s.wall));
  console.log(
    `\nparallel speedup: ${(seq / auto).toFixed(2)}x (${seq.toFixed(1)}ms -> ${auto.toFixed(1)}ms)`,
  );
}
console.log(`output hashes identical across all runs: ${hashes.size === 1 ? "yes" : "NO"}`);
if (hashes.size !== 1) process.exitCode = 1;
