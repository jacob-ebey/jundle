// Release check: build everything publishable, then dry-run
// pack every package and assert the tarball contents.
//
// Usage: pnpm run release:check [-- --skip-build]
//
// Builds all native targets (build:all-targets) and every JS
// package under packages/, then `pnpm pack --dry-run --json`
// each publishable package (which also runs its prepack guard)
// and asserts: LICENSE and every exports/bin target are in the
// tarball, no src/zig-out/node_modules/tsconfig leakage, the
// packed manifest carries a license, and no workspace:/catalog:
// ranges survive into the packed manifest (pnpm rewrites them;
// plain npm publish would ship them broken). Fails loudly with
// every problem found. Publishes nothing.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const skipBuild = process.argv.includes("--skip-build");

// pnpm may not be on PATH (this repo's VM); fall back to npx.
function pnpmCommand() {
  const probe = spawnSync("pnpm", ["--version"], { encoding: "utf8" });
  if (probe.status === 0) return ["pnpm"];
  return ["npx", "-y", "pnpm@11"];
}
const pnpm = pnpmCommand();

function run(command, args, options = {}) {
  const result = spawnSync(command, args, {
    cwd: root,
    stdio: "inherit",
    ...options,
  });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    throw new Error(`${command} ${args.join(" ")} exited with ${result.status}`);
  }
  return result;
}

if (!skipBuild) {
  console.log("building native targets...");
  run(process.execPath, [path.join(root, "scripts", "build-native.mjs"), "--all"]);
  console.log("building JS packages...");
  run(pnpm[0], [...pnpm.slice(1), "--filter", "./packages/*", "-r", "run", "build"]);
}

const packagesDir = path.join(root, "packages");
const packageDirs = fs
  .readdirSync(packagesDir, { withFileTypes: true })
  .filter((entry) => entry.isDirectory())
  .map((entry) => path.join(packagesDir, entry.name))
  .filter((dir) => fs.existsSync(path.join(dir, "package.json")))
  .sort();

const allowedTopLevel = new Set([
  "dist",
  "LICENSE",
  "README.md",
  "package.json",
  "cli.js",
  "types.d.ts",
  "jundle",
  "jundle.exe",
]);
const dependencyFields = [
  "dependencies",
  "devDependencies",
  "peerDependencies",
  "optionalDependencies",
];

const problems = [];
let checked = 0;

for (const dir of packageDirs) {
  const manifest = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8"));
  if (manifest.private) continue;
  checked += 1;

  const result = spawnSync(pnpm[0], [...pnpm.slice(1), "pack", "--dry-run", "--json"], {
    cwd: dir,
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  if (result.status !== 0) {
    problems.push(`${manifest.name}: pnpm pack failed:\n${(result.stderr ?? "").trim()}`);
    continue;
  }

  let packed;
  try {
    packed = JSON.parse(result.stdout);
  } catch {
    problems.push(`${manifest.name}: could not parse pnpm pack --json output`);
    continue;
  }

  const packedFiles = new Set(packed.files.map((file) => file.path));
  const fail = (message) => problems.push(`${manifest.name}: ${message}`);

  if (!packed.manifest.license) fail("packed manifest has no license field");
  if (!packedFiles.has("LICENSE")) fail("LICENSE missing from tarball");
  if (!packedFiles.has("package.json")) fail("package.json missing from tarball");

  // Every consumer-reachable manifest target must be packed.
  const targets = new Set();
  const collect = (value) => {
    if (typeof value === "string") {
      if (value.startsWith("./")) targets.add(value.slice(2));
    } else if (value && typeof value === "object") {
      for (const nested of Object.values(value)) collect(nested);
    }
  };
  collect(manifest.exports);
  collect(manifest.bin);
  collect(manifest.main);
  collect(manifest.types);
  collect(manifest.typings);
  for (const target of targets) {
    if (!packedFiles.has(target)) fail(`manifest target missing from tarball: ./${target}`);
  }

  for (const file of packedFiles) {
    const top = file.split("/")[0];
    if (!allowedTopLevel.has(top)) fail(`unexpected file in tarball: ${file}`);
  }

  for (const field of dependencyFields) {
    for (const [dep, range] of Object.entries(packed.manifest[field] ?? {})) {
      if (typeof range === "string" && /^(workspace|catalog):/.test(range)) {
        fail(`packed manifest still has ${field}.${dep} = "${range}" (publish with pnpm)`);
      }
    }
  }

  console.log(`${manifest.name}@${manifest.version}: ${packedFiles.size} files`);
}

if (problems.length > 0) {
  console.error(`\nrelease check failed (${problems.length} problem(s)):`);
  for (const problem of problems) console.error(`  - ${problem}`);
  process.exit(1);
}
console.log(`\nrelease check passed: ${checked} packages pack cleanly.`);
