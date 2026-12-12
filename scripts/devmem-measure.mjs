// Dev-mode memory/speed measurement harness.
//
// Spawns `jundle dev` in an app directory, drives route
// requests (plus a browser-like BFS over the client module
// URLs the HTML references), makes source edits to force
// invalidations, and samples RSS of the whole dev process
// tree after each step, grouped by process name.
//
// Usage:
//   node scripts/devmem-measure.mjs <appDir> [port] [edits]
//
// Env: JUNDLE_BIN overrides the jundle CLI entry (default
// <appDir>/node_modules/.bin/jundle); JUNDLE_CORE_BIN is
// passed through to the dev server.
import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const appDir = path.resolve(process.argv[2] ?? ".");
const port = Number(process.argv[3] ?? 4399);
const editCount = Number(process.argv[4] ?? 3);
const base = `http://127.0.0.1:${port}`;
const bin = process.env.JUNDLE_BIN ?? path.join(appDir, "node_modules/.bin/jundle");

function treeRss(rootPid) {
  const procs = new Map();
  for (const name of fs.readdirSync("/proc")) {
    if (!/^\d+$/.test(name)) continue;
    try {
      const stat = fs.readFileSync(`/proc/${name}/stat`, "utf8");
      const close = stat.lastIndexOf(")");
      const fields = stat.slice(close + 2).split(" ");
      const ppid = Number(fields[1]);
      const rssPages = Number(fields[21]);
      const cmdline = fs
        .readFileSync(`/proc/${name}/cmdline`, "utf8")
        .split("\0")
        .filter(Boolean)
        .join(" ");
      procs.set(Number(name), { ppid, rss: rssPages * 4096, cmdline });
    } catch {}
  }
  const members = [];
  const queue = [rootPid];
  const seen = new Set();
  while (queue.length) {
    const pid = queue.shift();
    if (seen.has(pid)) continue;
    seen.add(pid);
    const proc = procs.get(pid);
    if (!proc) continue;
    members.push({ pid, ...proc });
    for (const [childPid, child] of procs) {
      if (child.ppid === pid) queue.push(childPid);
    }
  }
  return members;
}

function label(cmdline) {
  if (cmdline.includes("workerd")) return "workerd";
  if (cmdline.includes("cli.js")) return "host(node)";
  if (cmdline.includes("node")) return "node(other)";
  const first = cmdline.split(" ")[0];
  return path.basename(first) || "?";
}

const t0 = Date.now();
function sample(step) {
  const members = treeRss(child.pid);
  const byLabel = new Map();
  let total = 0;
  for (const m of members) {
    const key = `${label(m.cmdline)}[${m.pid}]`;
    byLabel.set(key, (byLabel.get(key) ?? 0) + m.rss);
    total += m.rss;
  }
  const parts = [...byLabel.entries()]
    .sort((a, b) => b[1] - a[1])
    .map(([k, v]) => `${k}=${(v / 1048576).toFixed(0)}MB`)
    .join(" ");
  console.log(
    `[${((Date.now() - t0) / 1000).toFixed(1)}s] ${step}: total=${(total / 1048576).toFixed(0)}MB ${parts}`,
  );
  return total;
}

async function get(urlPath, { quiet = false } = {}) {
  const start = Date.now();
  try {
    const res = await fetch(base + urlPath, { redirect: "manual" });
    const body = await res.text();
    const ms = Date.now() - start;
    if (!quiet) console.log(`  GET ${urlPath} -> ${res.status} ${body.length}B ${ms}ms`);
    return { status: res.status, body, ms };
  } catch (error) {
    console.log(`  GET ${urlPath} -> ERROR ${error.cause?.code ?? error.message}`);
    return { status: 0, body: "", ms: Date.now() - start };
  }
}

// Browser-like: fetch a page, then BFS the /@<bundle>/ module
// URLs it (transitively) references, like a browser loading
// the client graph.
async function loadPage(urlPath) {
  const page = await get(urlPath);
  const seen = new Set();
  let frontier = [...page.body.matchAll(/\/@[a-zA-Z0-9_-]+\/[^"'\s<>)]+/g)].map((m) => m[0]);
  let fetched = 0;
  let bytes = 0;
  const start = Date.now();
  while (frontier.length && fetched < 4000) {
    const batch = frontier.splice(0, 32).filter((u) => !seen.has(u));
    for (const u of batch) seen.add(u);
    const results = await Promise.all(batch.map((u) => get(u, { quiet: true })));
    for (const r of results) {
      fetched++;
      bytes += r.body.length;
      for (const m of r.body.matchAll(/\/@[a-zA-Z0-9_-]+\/[^"'\s<>)]+/g)) {
        if (!seen.has(m[0])) frontier.push(m[0]);
      }
    }
  }
  console.log(
    `  client graph: ${fetched} modules, ${(bytes / 1048576).toFixed(1)}MB in ${Date.now() - start}ms`,
  );
  return page;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

console.log(`app=${appDir} bin=${bin} port=${port} edits=${editCount}`);
const child = spawn(bin, ["dev", "--host", "127.0.0.1", "--port", String(port)], {
  cwd: appDir,
  env: { ...process.env },
  stdio: ["ignore", "pipe", "pipe"],
});
let logTail = "";
for (const stream of [child.stdout, child.stderr]) {
  stream.on("data", (chunk) => {
    logTail = (logTail + chunk.toString()).slice(-4000);
  });
}
let childExit = null;
child.on("exit", (code, signal) => {
  childExit = { code, signal };
  console.log(`dev server exited code=${code} signal=${signal}`);
});

// Wait for readiness.
let ready = false;
for (let i = 0; i < 120 && !childExit; i++) {
  const r = await get("/__jundle/ping", { quiet: true }).catch(() => ({ status: 0 }));
  if (r.status !== 0) {
    ready = true;
    break;
  }
  await sleep(500);
}
console.log(`ready=${ready} after ${((Date.now() - t0) / 1000).toFixed(1)}s`);
sample("after start");

if (ready) {
  await loadPage("/");
  sample("after GET / + client graph");
  await loadPage("/new");
  sample("after GET /new + client graph");
  await loadPage("/demand/did:plc:example/abc123");
  sample("after GET /demand/... + client graph");
  await loadPage("/");
  sample("after repeat GET / (warm)");

  // Edits: append a comment to a route file (via rename so
  // hardlinked repro copies never mutate the source tree).
  const editFile = path.join(appDir, "src/routes/home.tsx");
  const original = fs.readFileSync(editFile, "utf8");
  for (let i = 1; i <= editCount && !childExit; i++) {
    const tmp = `${editFile}.devmem-tmp`;
    fs.writeFileSync(tmp, `${original}\n// devmem edit ${i} ${Date.now()}\n`);
    fs.renameSync(tmp, editFile);
    await sleep(1500);
    sample(`after edit ${i} (before request)`);
    await loadPage("/");
    sample(`after edit ${i} + GET /`);
  }
  const tmp = `${editFile}.devmem-tmp`;
  fs.writeFileSync(tmp, original);
  fs.renameSync(tmp, editFile);
}

console.log("--- dev server log tail ---");
console.log(logTail);
if (!childExit) {
  child.kill("SIGTERM");
  await sleep(1000);
  if (!childExit) child.kill("SIGKILL");
}
console.log(`done, childExit=${JSON.stringify(childExit)}`);
