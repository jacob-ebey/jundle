// Run the react-10000 bench: warmups, then timed cold builds in
// fresh processes (startup included). Usage:
//   node run.mjs [--runs=N] [--warmup=N]
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const dir = path.dirname(fileURLToPath(import.meta.url));
const args = Object.fromEntries(
  process.argv.slice(2).map((a) => {
    const [k, v] = a.replace(/^--/, "").split("=");
    return [k, Number(v)];
  }),
);
const runs = args.runs ?? 5;
const warmup = args.warmup ?? 1;

function oneBuild() {
  fs.rmSync(path.join(dir, "dist"), { recursive: true, force: true });
  const start = performance.now();
  const r = spawnSync(process.execPath, ["build.mjs"], {
    cwd: dir,
    encoding: "utf8",
  });
  const ms = performance.now() - start;
  if (r.status !== 0) {
    process.stderr.write(r.stdout + r.stderr);
    throw new Error(`build failed with exit code ${r.status}`);
  }
  return { ms, out: r.stdout.trim() };
}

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
console.log(
  `\n${summary}\nmedian ${median.toFixed(1)}ms  min ${times[0].toFixed(1)}ms  max ${times[times.length - 1].toFixed(1)}ms  (${runs} runs, ${warmup} warmup)`,
);
