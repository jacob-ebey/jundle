// Watch mode: full bundle mode, rebuilt on change. The core
// session persists across rebuilds; plugin transforms are cached
// and invalidated by declared dependencies. Output is identical
// to a cold build after any edit sequence: every rebuild runs
// the full bundle pipeline, incrementality is only in session
// reuse. Stale manifest-owned outputs are deleted after a
// successful rebuild; a broken edit keeps the last good output.
import fs from "node:fs";
import path from "node:path";

import { canonicalPath, CoreSession, pluginWatchFiles } from "./build.ts";
import type { BuildManifest, JundleConfig, WatchOptions } from "./types.ts";

function manifestOutputs(root: string, manifest: BuildManifest): Set<string> {
  const outputs = new Set<string>();
  for (const bundle of Object.values(manifest.bundles)) {
    const outDir = path.resolve(root, bundle.outDir);
    for (const chunk of bundle.chunks) {
      outputs.add(path.join(outDir, chunk.file));
      if (chunk.mapFile) outputs.add(path.join(outDir, chunk.mapFile));
    }
    for (const asset of bundle.cssAssets) outputs.add(path.join(outDir, asset.file));
    for (const asset of bundle.assets) outputs.add(path.join(outDir, asset.file));
  }
  return outputs;
}

export async function watch(
  config: JundleConfig,
  options: WatchOptions = {},
): Promise<{ close(): Promise<void> }> {
  const root = canonicalPath(config.root ?? process.cwd());
  const session = new CoreSession();
  // Keyed by `${recursive}\0${dir}` so reinstalls can diff:
  // recreating every watcher after each build leaves a gap
  // (notably macOS FSEvents re-arm) in which an edit made
  // right after onBuild is silently missed.
  const watchers = new Map<string, fs.FSWatcher>();
  let watchedFiles = new Set<string>();
  let watchedDirs: string[] = [];
  let previousOutputs = new Set<string>();
  let building = false;
  let dirty = false;
  let closed = false;
  let debounce: NodeJS.Timeout | null = null;
  const changed = new Set<string>();
  let snapshotChecks: NodeJS.Timeout[] = [];

  const statKey = (file: string): string => {
    try {
      const stat = fs.statSync(file);
      return `${stat.mtimeMs}:${stat.size}`;
    } catch {
      return "";
    }
  };

  // Backstop for missed fs events: an edit made right after
  // onBuild can land before a newly installed watcher is
  // actually delivering (macOS FSEvents establishment is
  // asynchronous) or be coalesced away, and then no event
  // ever arrives. Snapshot watched files before onBuild and
  // diff shortly after; a normal event cancels the checks.
  const armSnapshotCheck = () => {
    for (const timer of snapshotChecks) clearTimeout(timer);
    snapshotChecks = [];
    const snapshot = new Map([...watchedFiles].map((file) => [file, statKey(file)]));
    for (const delay of [50, 250, 1000]) {
      snapshotChecks.push(
        setTimeout(() => {
          if (closed) return;
          let missed = false;
          for (const [file, key] of snapshot) {
            if (statKey(file) !== key) {
              changed.add(file);
              missed = true;
            }
          }
          if (missed) schedule();
        }, delay),
      );
    }
  };

  const entryFiles = () => {
    const files: string[] = [];
    for (const bundle of Object.values(config.bundles ?? {})) {
      for (const entry of bundle.entries ?? []) {
        const request = typeof entry === "string" ? entry : entry.request;
        if (request.startsWith(".")) files.push(path.resolve(root, request));
      }
    }
    return files;
  };

  const installWatchers = () => {
    const dirs = new Map<string, boolean>(); // dir -> recursive
    for (const file of watchedFiles) {
      const dir = path.dirname(file);
      if (!dirs.has(dir)) dirs.set(dir, false);
    }
    for (const dir of watchedDirs) dirs.set(dir, true);
    const desired = new Map<string, [string, boolean]>();
    for (const [dir, recursive] of dirs) {
      desired.set(`${recursive}\0${dir}`, [dir, recursive]);
    }
    // Add new watchers before closing removed ones so a
    // recursive upgrade never leaves the directory unwatched.
    for (const [key, [dir, recursive]] of desired) {
      if (watchers.has(key)) continue;
      try {
        const watcher = fs.watch(dir, { recursive }, (_event, filename) => {
          if (closed) return;
          if (!filename) {
            // Some platforms coalesce events without a name;
            // conservatively report the watched files here.
            for (const file of watchedFiles) {
              if (file.startsWith(dir + path.sep)) changed.add(file);
            }
            schedule();
            return;
          }
          const file = canonicalPath(path.join(dir, filename.toString()));
          const inGlobDir = watchedDirs.some(
            (globDir) => file === globDir || file.startsWith(globDir + path.sep),
          );
          if (!watchedFiles.has(file) && !inGlobDir) return;
          changed.add(file);
          schedule();
        });
        watcher.on("error", () => {});
        watchers.set(key, watcher);
      } catch {
        // Directory may not exist yet (deleted module); the
        // parent watch from another file or a later rebuild
        // re-installs watchers.
      }
    }
    for (const [key, watcher] of watchers) {
      if (!desired.has(key)) {
        watcher.close();
        watchers.delete(key);
      }
    }
  };

  const rebuild = async () => {
    if (building) {
      dirty = true;
      return;
    }
    building = true;
    try {
      do {
        dirty = false;
        const changedFiles = [...changed];
        changed.clear();
        if (changedFiles.length > 0) await session.invalidate(changedFiles);
        try {
          const result = await session.build(config, { watch: true });
          const outputs = manifestOutputs(root, result.manifest);
          for (const stale of previousOutputs) {
            if (!outputs.has(stale)) {
              try {
                fs.rmSync(stale, { force: true });
              } catch {
                // already gone
              }
            }
          }
          previousOutputs = outputs;
          const pluginWatch = await pluginWatchFiles(config, root);
          watchedFiles = new Set([
            ...(result.manifest.watchFiles ?? []).map((file) =>
              canonicalPath(path.resolve(root, file)),
            ),
            ...session.transformDependencies,
            ...pluginWatch.files,
            ...entryFiles(),
            path.join(root, "tsconfig.json"),
            path.join(root, "package.json"),
          ]);
          watchedDirs = [
            ...(result.manifest.watchDirs ?? []).map((dir) =>
              canonicalPath(path.resolve(root, dir)),
            ),
            ...pluginWatch.dirs,
          ];
          installWatchers();
          armSnapshotCheck();
          options.onBuild?.(null, result);
        } catch (error) {
          // Keep last good output and watch set; make sure the
          // changed files stay watched so fixing them rebuilds.
          for (const file of changedFiles) watchedFiles.add(file);
          installWatchers();
          armSnapshotCheck();
          options.onBuild?.(error instanceof Error ? error : new Error(String(error)), null);
        }
      } while (dirty && !closed);
    } finally {
      building = false;
    }
  };

  const schedule = () => {
    for (const timer of snapshotChecks) clearTimeout(timer);
    snapshotChecks = [];
    if (debounce) clearTimeout(debounce);
    debounce = setTimeout(() => {
      debounce = null;
      void rebuild();
    }, 30);
  };

  const close = async () => {
    if (closed) return;
    closed = true;
    for (const timer of snapshotChecks) clearTimeout(timer);
    snapshotChecks = [];
    if (debounce) clearTimeout(debounce);
    for (const watcher of watchers.values()) watcher.close();
    watchers.clear();
    session.close();
  };

  if (options.signal) {
    if (options.signal.aborted) {
      await close();
      return { close };
    }
    options.signal.addEventListener("abort", () => void close(), { once: true });
  }

  watchedFiles = new Set(entryFiles());
  await rebuild();
  return { close };
}
