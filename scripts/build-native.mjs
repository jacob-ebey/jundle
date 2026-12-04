// Build the native Zig core. Default: host target into
// packages/jundle-<host>/ (the per-target optional-dependency
// package) plus packages/jundle/zig-out as a dev fallback.
// --all cross-compiles every published target.
// Optimize mode/strip defaults live in build.zig (ReleaseFast +
// stripped), so plain `zig build` and this script agree.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const targets = {
  "darwin-arm64": "aarch64-macos",
  "darwin-x64": "x86_64-macos",
  "linux-x64": "x86_64-linux-gnu",
  "linux-arm64": "aarch64-linux-gnu",
  "win32-x64": "x86_64-windows-gnu",
};
const host = `${process.platform}-${process.arch}`;
const selected = process.argv.includes("--all") ? Object.keys(targets) : [host];

for (const target of selected) {
  const zigTarget = targets[target];
  if (!zigTarget) throw new Error(`unsupported host target ${target}`);
  const exe = target.startsWith("win32") ? "jundle.exe" : "jundle";
  const prefix = path.join(root, "packages", `jundle-${target}`, ".zig-out");
  execFileSync(
    "zig",
    ["build", `-Dtarget=${zigTarget}`, "-p", prefix],
    { cwd: root, stdio: "inherit" },
  );
  const built = path.join(prefix, "bin", exe);
  const dest = path.join(root, "packages", `jundle-${target}`, exe);
  fs.copyFileSync(built, dest);
  fs.chmodSync(dest, 0o755);
  if (target === host) {
    const devDir = path.join(root, "packages", "jundle", "zig-out", "bin");
    fs.mkdirSync(devDir, { recursive: true });
    fs.copyFileSync(built, path.join(devDir, exe));
  }
  fs.rmSync(prefix, { recursive: true, force: true });
  console.log(`built @jundle/${target}`);
}
