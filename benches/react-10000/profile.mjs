// Profile the react-10000 bench: timed cold builds in fresh
// processes (startup included), then one JUNDLE_PROFILE=1 build
// whose phase breakdown is printed as a table (not counted in
// the median). Usage:
//   node profile.mjs [--runs=N] [--warmup=N]
// Report the whole output when sharing results.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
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

function oneBuild(env) {
  fs.rmSync(path.join(dir, "dist"), { recursive: true, force: true });
  const start = performance.now();
  const r = spawnSync(process.execPath, ["build.mjs"], {
    cwd: dir,
    encoding: "utf8",
    env: env ? { ...process.env, ...env } : process.env,
    maxBuffer: 64 * 1024 * 1024,
  });
  const ms = performance.now() - start;
  if (r.status !== 0) {
    process.stderr.write(r.stdout + r.stderr);
    throw new Error(`build failed with exit code ${r.status}`);
  }
  return { ms, out: r.stdout.trim(), stderr: r.stderr };
}

function printPhaseProfile() {
  const { ms, stderr } = oneBuild({ JUNDLE_PROFILE: "1" });
  const metrics = new Map();
  for (const line of stderr.split("\n")) {
    if (!line.startsWith("jundle-profile ")) continue;
    const [, scope, ...pairs] = line.split(" ");
    for (const pair of pairs) {
      const eq = pair.indexOf("=");
      if (eq > 0) {
        metrics.set(`${scope}.${pair.slice(0, eq)}`, Number(pair.slice(eq + 1)));
      }
    }
  }
  if (metrics.size === 0) {
    console.log(`\nphase profile: no jundle-profile lines in build output:\n${stderr}`);
    return;
  }
  const rows = [...metrics.entries()]
    .filter(([key, value]) => key.endsWith("_ms") && value >= 0.05)
    .map(([key, value]) => {
      const base = key.slice(0, -"_ms".length);
      const count = metrics.get(`${base}_count`);
      const bytes = metrics.get(`${base}_bytes`);
      return {
        label: base,
        ms: value,
        extra: [
          count !== undefined ? `count=${count}` : null,
          bytes !== undefined ? `bytes=${bytes}` : null,
        ]
          .filter(Boolean)
          .join(" "),
      };
    })
    .sort((a, b) => b.ms - a.ms);
  const info = ["modules", "chunks", "threads", "cpus"]
    .filter((key) => metrics.has(`core.${key}`))
    .map((key) => `${metrics.get(`core.${key}`)} ${key}`)
    .join(", ");
  console.log(
    `\nphase profile (one JUNDLE_PROFILE=1 build, wall ${ms.toFixed(1)}ms${info ? `, ${info}` : ""}):`,
  );
  for (const row of rows) {
    console.log(
      `  ${row.label.padEnd(28)} ${row.ms.toFixed(1).padStart(8)}ms${row.extra ? `  ${row.extra}` : ""}`,
    );
  }
  console.log(
    "  (phases overlap; work metrics are cumulative across threads — do not sum)",
  );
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
console.log(
  `\n${summary}\nmedian ${median.toFixed(1)}ms  min ${times[0].toFixed(1)}ms  max ${times[times.length - 1].toFixed(1)}ms  (${runs} runs, ${warmup} warmup)`,
);

printPhaseProfile();
