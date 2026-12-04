// Run the react-10000 bench: warmups, then timed cold builds in
// fresh processes (startup included), then one JUNDLE_PROFILE=1
// build whose phase breakdown is printed as a table (not counted
// in the median). Usage:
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

function oneBuild(env) {
  fs.rmSync(path.join(dir, "dist"), { recursive: true, force: true });
  const start = performance.now();
  const r = spawnSync(process.execPath, ["build.mjs"], {
    cwd: dir,
    encoding: "utf8",
    env: env ? { ...process.env, ...env } : process.env,
  });
  const ms = performance.now() - start;
  if (r.status !== 0) {
    process.stderr.write(r.stdout + r.stderr);
    throw new Error(`build failed with exit code ${r.status}`);
  }
  return { ms, out: r.stdout.trim(), stderr: r.stderr };
}

// Parse `jundle-profile core|host key=value ...` lines into a
// phase table, slowest first. file_load/file_write are native
// core I/O (profile keys rpc_load/rpc_write, retained from the
// RPC era); plugin RPC is host.rpc_P / core.rpc_plugin.
function printPhaseProfile() {
  const { ms, stderr } = oneBuild({ JUNDLE_PROFILE: "1" });
  const metrics = new Map();
  for (const line of stderr.split("\n")) {
    if (!line.startsWith("jundle-profile ")) continue;
    const [, scope, ...pairs] = line.split(" ");
    for (const pair of pairs) {
      const eq = pair.indexOf("=");
      if (eq > 0) metrics.set(`${scope}.${pair.slice(0, eq)}`, Number(pair.slice(eq + 1)));
    }
  }
  if (metrics.size === 0) {
    console.log(`\nphase profile: no jundle-profile lines in build output:\n${stderr}`);
    return;
  }
  const labels = {
    "core.rpc_load": "core.file_load",
    "core.rpc_write": "core.file_write",
    "host.rpc_P": "host.plugin_rpc",
  };
  const rows = [...metrics.entries()]
    // spawn_to_first_frame duplicates total now that file I/O is
    // native (the first frame is usually the manifest).
    .filter(
      ([key, value]) =>
        key.endsWith("_ms") && value >= 0.05 && key !== "host.spawn_to_first_frame_ms",
    )
    .map(([key, value]) => {
      const base = key.slice(0, -"_ms".length);
      const count = metrics.get(`${base}_count`);
      const bytes = metrics.get(`${base}_bytes`);
      return {
        label: labels[base] ?? base,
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
