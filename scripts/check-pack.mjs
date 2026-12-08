// Prepack guard for publishable packages.
//
// `files` whitelists do not fail when a listed file is missing:
// a native package without its binary (or a JS package without
// a built dist/) packs silently into a broken tarball. This
// guard runs as every package's `prepack` script and fails
// loudly instead. It checks, for the package in the cwd:
//   - a license field is present
//   - every `files` entry exists
//   - every exports/bin/main/types target exists, is a
//     non-empty file, and is covered by the `files` whitelist
//     (package.json is always packed, so it is exempt)
// Silent on success so `pnpm pack --json` stdout stays parseable.
import fs from "node:fs";
import path from "node:path";

const dir = process.cwd();
const manifestPath = path.join(dir, "package.json");
const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
const name = manifest.name ?? dir;
const problems = [];

if (!manifest.license) problems.push('missing "license" field');

const files = manifest.files ?? [];
if (files.length === 0) problems.push('missing "files" whitelist');

function stat(rel) {
  try {
    return fs.statSync(path.join(dir, rel));
  } catch {
    return null;
  }
}

for (const entry of files) {
  if (!stat(entry)) problems.push(`"files" entry does not exist: ${entry}`);
}

// Collect every path a consumer can reach through the manifest.
const targets = new Set();
function collect(value) {
  if (typeof value === "string") {
    if (value.startsWith("./")) targets.add(value.slice(2));
  } else if (value && typeof value === "object") {
    for (const nested of Object.values(value)) collect(nested);
  }
}
collect(manifest.exports);
collect(manifest.bin);
collect(manifest.main);
collect(manifest.types);
collect(manifest.typings);

function covered(target) {
  return files.some(
    (entry) => target === entry || target.startsWith(`${entry.replace(/\/$/, "")}/`),
  );
}

for (const target of targets) {
  if (target === "package.json") continue;
  const info = stat(target);
  if (!info || !info.isFile()) {
    problems.push(`manifest target does not exist: ./${target} (build first?)`);
  } else if (info.size === 0) {
    problems.push(`manifest target is empty: ./${target}`);
  } else if (!covered(target)) {
    problems.push(`manifest target is not in "files" whitelist: ./${target}`);
  }
}

if (problems.length > 0) {
  console.error(`prepack check failed for ${name}:`);
  for (const problem of problems) console.error(`  - ${problem}`);
  process.exit(1);
}
