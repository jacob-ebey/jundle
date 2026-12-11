// Public build() API, matching jundle-js's shape. The bundler core
// is a native Zig binary over yuku as a library; this host spawns
// it and services runPluginHooks over length-prefixed stdio
// frames (see src/host.zig). Module resolution and file I/O are
// native in the core (src/resolver.zig, src/host.zig); the config
// carries the canonical root for root-relative paths.
//
// Config crosses to Zig once as JSON (serializeConfig below):
// bundles as an insertion-ordered array, environments likewise,
// plugins by name + JSON options. Manifest JSON crosses back.
// Everything else is raw strings: paths, specifiers, sources.
import { spawn, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";

import type {
  BuildManifest,
  DevGraph,
  DevModuleCode,
  JundleConfig,
  JundlePlugin,
} from "./types.ts";

export type * from "./types.ts";

const require = createRequire(import.meta.url);

/**
 * Locate the native core binary: the per-target optional dependency
 * (@jundle/<platform>-<arch>, installed only when os/cpu match),
 * falling back to a local zig build for development.
 * JUNDLE_CORE_BIN overrides the location outright (a locally
 * built core, or a stand-in in tests).
 */
function binaryPath(): string {
  const override = process.env.JUNDLE_CORE_BIN;
  if (override) return override;
  const target = `${process.platform}-${process.arch}`;
  const exe = process.platform === "win32" ? "jundle.exe" : "jundle";
  try {
    return require.resolve(`@jundle/${target}/${exe}`);
  } catch {
    throw new Error(
      `jundle: no native binary for ${target}. ` +
        `Install @jundle/${target} or build locally with zig.`,
    );
  }
}

/**
 * Canonicalize a path for root-relative module identity: resolve it
 * absolute, then realpath the longest existing prefix (the path
 * itself may be a plugin's virtual id that does not exist on disk).
 * The core resolver returns real paths, so relativizing against a
 * non-canonical root (e.g. macOS /var -> /private/var temp dirs)
 * would produce ../../.. module keys and diagnostic paths.
 */
const canonicalCache = new Map<string, string>();
export function canonicalPath(file: string): string {
  const cached = canonicalCache.get(file);
  if (cached) return cached;
  const result = canonicalPathUncached(file);
  canonicalCache.set(file, result);
  return result;
}
function canonicalPathUncached(file: string): string {
  let absolute = path.resolve(file);
  const suffix: string[] = [];
  for (;;) {
    try {
      return path.join(fs.realpathSync(absolute), ...suffix);
    } catch {
      const parent = path.dirname(absolute);
      if (parent === absolute) return path.resolve(file);
      suffix.unshift(path.basename(absolute));
      absolute = parent;
    }
  }
}

/** Root-relative, `/`-separated path for the Zig core. */
const rootRelativeCache = new Map<string, string>();
function rootRelativePath(root: string, file: string): string {
  const key = `${root}\0${file}`;
  const cached = rootRelativeCache.get(key);
  if (cached !== undefined) return cached;
  const result = path.relative(root, canonicalPath(file)).split(path.sep).join("/");
  rootRelativeCache.set(key, result);
  return result;
}

/**
 * Plugin virtual ids (Rollup convention): a `\0`-prefixed id, a
 * scheme id like `virtual:thing`, or any bare id that is not a
 * filesystem path. They cross to the core verbatim and come back
 * to load/transform hooks verbatim; only real paths are made
 * root-relative / absolute at the boundary.
 */
function isVirtualId(id: string): boolean {
  if (id.startsWith("\0")) return true;
  if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(id) && !/^[a-zA-Z]:[\\/]/.test(id)) {
    return true;
  }
  return false;
}

/** Plugin resolve result id -> core id. */
function pluginIdToCore(root: string, id: string): string {
  if (isVirtualId(id)) return id;
  if (path.isAbsolute(id)) return rootRelativePath(root, id);
  if (id.startsWith("./") || id.startsWith("../")) {
    return rootRelativePath(root, path.resolve(root, id));
  }
  // Bare id: a virtual module name, kept verbatim.
  return id;
}

/** Core id -> id handed to plugin hooks. */
function coreIdToHook(root: string, id: string, virtualIds: ReadonlySet<string>): string {
  if (isVirtualId(id) || virtualIds.has(id)) return id;
  return path.resolve(root, id);
}

/** Whether a plugin resolve result id is virtual (not a path). */
function isVirtualPluginId(id: string): boolean {
  return isVirtualId(id) || (!path.isAbsolute(id) && !id.startsWith("./") && !id.startsWith("../"));
}

/** Parse JSONC (tsconfig): strip comments and trailing commas. */
function parseJsonc(text: string): unknown {
  let out = "";
  let inString = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (inString) {
      out += c;
      if (c === "\\") out += text[++i] ?? "";
      else if (c === '"') inString = false;
    } else if (c === '"') {
      inString = true;
      out += c;
    } else if (c === "/" && text[i + 1] === "/") {
      while (i < text.length && text[i] !== "\n") i++;
      out += "\n";
    } else if (c === "/" && text[i + 1] === "*") {
      i += 2;
      while (i < text.length && !(text[i] === "*" && text[i + 1] === "/")) i++;
      i++;
    } else {
      out += c;
    }
  }
  return JSON.parse(out.replace(/,\s*([}\]])/g, "$1"));
}

type TsConfig = {
  extends?: string | string[];
  compilerOptions?: Record<string, unknown>;
};

function readTsConfigFile(file: string): TsConfig | null {
  try {
    return parseJsonc(fs.readFileSync(file, "utf8")) as TsConfig;
  } catch {
    return null;
  }
}

function resolveExtends(root: string, fromDir: string, spec: string): string | null {
  const candidates =
    spec.startsWith(".") || path.isAbsolute(spec)
      ? [path.resolve(fromDir, spec)]
      : (() => {
          const req = createRequire(path.join(root, "package.json"));
          const found: string[] = [];
          for (const candidate of [spec, `${spec}.json`, `${spec}/tsconfig.json`]) {
            try {
              found.push(req.resolve(candidate));
            } catch {
              // try next candidate
            }
          }
          return found;
        })();
  for (const candidate of candidates) {
    for (const file of [candidate, `${candidate}.json`, path.join(candidate, "tsconfig.json")]) {
      if (fs.existsSync(file) && fs.statSync(file).isFile()) return file;
    }
  }
  return null;
}

type TsConfigPaths = {
  /** Absolute directory substitutions resolve against. */
  base: string;
  /** Whether baseUrl was set (enables baseUrl-relative lookup). */
  baseUrl: boolean;
  patterns: { pattern: string; substitutions: string[] }[];
};

/**
 * Effective compilerOptions from the root tsconfig.json, following
 * `extends` (string or array; later entries and the extending
 * config win): esModuleInterop (absent means false, matching
 * TypeScript's default) and `paths`/`baseUrl` for the core
 * resolver. Relative `baseUrl` resolves against the directory of
 * the config that declared it; path substitutions resolve against
 * baseUrl, or against the declaring config's directory when no
 * baseUrl is set (TypeScript semantics). A bare baseUrl with no
 * paths still crosses, for baseUrl-relative bare specifiers.
 */
function readTsConfig(root: string): {
  esModuleInterop: boolean;
  tsconfigPaths?: TsConfigPaths;
} {
  const seen = new Set<string>();
  type Effective = {
    options: Record<string, unknown>;
    /** Directory of the config that declared each option. */
    origins: Record<string, string>;
  };
  const visit = (file: string): Effective => {
    if (seen.has(file)) return { options: {}, origins: {} };
    seen.add(file);
    const config = readTsConfigFile(file);
    if (!config) return { options: {}, origins: {} };
    let effective: Effective = { options: {}, origins: {} };
    const extendsList =
      config.extends == null
        ? []
        : Array.isArray(config.extends)
          ? config.extends
          : [config.extends];
    for (const spec of extendsList) {
      const resolved = resolveExtends(root, path.dirname(file), spec);
      if (!resolved) continue;
      const inherited = visit(resolved);
      effective = {
        options: { ...effective.options, ...inherited.options },
        origins: { ...effective.origins, ...inherited.origins },
      };
    }
    const dir = path.dirname(file);
    for (const [key, value] of Object.entries(config.compilerOptions ?? {})) {
      effective.options[key] = value;
      effective.origins[key] = dir;
    }
    return effective;
  };
  const { options, origins } = visit(path.join(root, "tsconfig.json"));

  const baseUrl = typeof options.baseUrl === "string" ? options.baseUrl : undefined;
  const rawPaths =
    options.paths != null && typeof options.paths === "object" && !Array.isArray(options.paths)
      ? (options.paths as Record<string, unknown>)
      : undefined;
  let tsconfigPaths: TsConfigPaths | undefined;
  if (baseUrl !== undefined || rawPaths !== undefined) {
    const base = canonicalPath(
      baseUrl !== undefined
        ? path.resolve(origins.baseUrl ?? root, baseUrl)
        : (origins.paths ?? root),
    );
    const patterns: TsConfigPaths["patterns"] = [];
    for (const [pattern, substitutions] of Object.entries(rawPaths ?? {})) {
      if (!Array.isArray(substitutions)) continue;
      const strings = substitutions.filter((entry): entry is string => typeof entry === "string");
      if (strings.length > 0) patterns.push({ pattern, substitutions: strings });
    }
    tsconfigPaths = { base, baseUrl: baseUrl !== undefined, patterns };
  }
  return { esModuleInterop: options.esModuleInterop === true, tsconfigPaths };
}

type SerializedResolution = {
  conditions?: string[];
  externals?: (string | { regex: string; flags: string })[];
  context?: string[];
  extensions?: string[];
  mainFields?: string[];
  alias?: { from: string; to: string | null }[];
};

/**
 * Normalize a resolution `context` (string or string array)
 * to the deduped context set crossing to the core. Absent
 * stays absent (an environment inherits its bundle's); an
 * empty array is an explicit empty set. Anything else —
 * a non-string, an empty/whitespace-only name — is a loud
 * config error naming the scope, never silently dropped.
 */
function serializeContext(
  context: string | string[] | undefined,
  label: string,
): string[] | undefined {
  if (context === undefined) return undefined;
  const list = Array.isArray(context) ? context : [context];
  const contexts: string[] = [];
  for (const entry of list) {
    if (typeof entry !== "string" || entry.trim() === "") {
      throw new Error(
        `${label}: context must be a non-empty string or an array of non-empty strings, ` +
          `got ${JSON.stringify(context)}.`,
      );
    }
    if (!contexts.includes(entry)) contexts.push(entry);
  }
  return contexts;
}

function serializeResolution(
  resolution:
    | {
        conditions?: string[];
        externals?: (string | RegExp)[];
        context?: string | string[];
        extensions?: string[];
        mainFields?: string[];
        alias?: Record<string, string | false>;
      }
    | undefined,
  label: string,
): SerializedResolution | undefined {
  if (!resolution) return undefined;
  return {
    conditions: resolution.conditions,
    externals: resolution.externals?.map((external) =>
      typeof external === "string" ? external : { regex: external.source, flags: external.flags },
    ),
    context: serializeContext(resolution.context, label),
    extensions: resolution.extensions,
    mainFields: resolution.mainFields,
    // Ordered entries: exact (`$`) aliases win over prefix
    // aliases; within each kind, first match in key order wins.
    alias: resolution.alias
      ? Object.entries(resolution.alias).map(([from, to]) => ({
          from,
          to: to === false ? null : to,
        }))
      : undefined,
  };
}

/**
 * Boolean env override: recognized true/false spellings win,
 * anything else (including unset/empty) leaves the config
 * value in charge.
 */
function envBool(name: string): boolean | undefined {
  const value = process.env[name]?.trim().toLowerCase();
  if (value === "1" || value === "true" || value === "yes" || value === "on") {
    return true;
  }
  if (value === "0" || value === "false" || value === "no" || value === "off") {
    return false;
  }
  return undefined;
}

/**
 * Non-negative integer env override: the whole trimmed value
 * must be decimal digits (`4abc` is invalid, not 4).
 * Anything else leaves the core default in charge.
 */
function envNonNegativeInt(name: string): number | undefined {
  const value = process.env[name]?.trim();
  if (!value || !/^\d+$/.test(value)) return undefined;
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) ? parsed : undefined;
}

/**
 * Serialize the user config for the Zig core. Plugin config hooks
 * run here first (they may replace the config); built-in plugins
 * cross by name/options and run in Zig. Function-valued options
 * (chunkFileNames, moduleSideEffects) cannot cross and are
 * rejected loudly rather than silently dropped.
 */
export async function serializeConfig(
  config: JundleConfig,
  opts?: { watch?: boolean; dev?: boolean },
): Promise<{
  json: string;
  plugins: JundlePlugin[];
  root: string;
  resolved: JundleConfig;
}> {
  let resolved = config;
  const pluginsOf = (cfg: JundleConfig) =>
    (cfg.plugins ?? []).filter(
      (plugin): plugin is JundlePlugin => typeof plugin === "object" && plugin !== null,
    );
  // Config hooks may be async and may replace the config (including
  // the plugin list); re-read the list after each hook so plugins
  // added by an earlier hook still get their config hook run.
  const seen = new Set<JundlePlugin>();
  for (;;) {
    const next = pluginsOf(resolved).find((plugin) => !seen.has(plugin));
    if (!next) break;
    seen.add(next);
    resolved = (await next.config?.(resolved)) || resolved;
  }
  const plugins = pluginsOf(resolved);
  if (resolved.output?.chunkFileNames) {
    throw new Error("output.chunkFileNames is not supported by the Zig core yet.");
  }
  if (
    typeof resolved.treeshake === "object" &&
    typeof resolved.treeshake.moduleSideEffects === "function"
  ) {
    throw new Error("treeshake.moduleSideEffects function is not supported by the Zig core yet.");
  }
  if (
    resolved.mode !== undefined &&
    resolved.mode !== "development" &&
    resolved.mode !== "production"
  ) {
    throw new Error(
      `Invalid mode ${JSON.stringify(resolved.mode)}: expected "development" or "production".`,
    );
  }
  for (const [name, bundle] of Object.entries(resolved.bundles ?? {})) {
    if (bundle.fingerprintEntries !== undefined && typeof bundle.fingerprintEntries !== "boolean") {
      throw new Error(
        `bundle "${name}": fingerprintEntries must be a boolean, got ${JSON.stringify(bundle.fingerprintEntries)}.`,
      );
    }
  }
  const root = canonicalPath(resolved.root ?? process.cwd());
  const tsconfig = readTsConfig(root);
  const threads = envNonNegativeInt("JUNDLE_THREADS");
  const openConcurrency = envNonNegativeInt("JUNDLE_OPEN_CONCURRENCY");
  const json = JSON.stringify({
    root,
    nodePath: (process.env.NODE_PATH ?? "").split(path.delimiter).filter(Boolean),
    profile: envBool("JUNDLE_PROFILE") ?? false,
    threads: threads !== undefined && threads > 0 ? threads : undefined,
    // Internal only (not public config): directory listings
    // cache per build run by default;
    // JUNDLE_CACHE_DIR_LISTINGS=0 selects the uncached mode
    // kept for future dev/watch modes.
    internalCacheDirListings: envBool("JUNDLE_CACHE_DIR_LISTINGS") ?? true,
    // Internal only: file contents cache per build run by
    // default; JUNDLE_CACHE_FILE_LOADS=0 selects uncached
    // mode kept for future dev/watch modes.
    internalCacheFileLoads: envBool("JUNDLE_CACHE_FILE_LOADS") ?? true,
    // Internal only: cap concurrent openat syscalls in the
    // core (macOS kernel contention); unset defaults in the
    // core to max(1, cpus/2), =0 selects unlimited.
    internalOpenConcurrency: openConcurrency,
    esModuleInterop: tsconfig.esModuleInterop,
    tsconfigPaths: tsconfig.tsconfigPaths,
    mode: resolved.mode,
    sonda: resolved.sonda,
    watch: opts?.watch ?? false,
    clientBundle: resolved.clientBundle,
    serverBundle: resolved.serverBundle,
    treeshake: resolved.treeshake !== false,
    moduleSideEffects:
      typeof resolved.treeshake === "object" &&
      typeof resolved.treeshake.moduleSideEffects === "boolean"
        ? resolved.treeshake.moduleSideEffects
        : undefined,
    output: {
      dir: resolved.output?.dir,
      sourceMaps: resolved.output?.sourceMaps,
    },
    bundles: Object.entries(resolved.bundles ?? {}).map(([name, bundle]) => ({
      name,
      platform: bundle.platform,
      entries: (bundle.entries ?? []).map((entry) =>
        typeof entry === "string" ? { request: entry } : entry,
      ),
      graph: {
        resolution: serializeResolution(bundle.graph?.resolution, `bundle "${name}"`),
        environments: Object.entries(bundle.graph?.environments ?? {}).map(
          ([envName, resolution]) => ({
            name: envName,
            ...serializeResolution(resolution, `bundle "${name}" environment "${envName}"`),
          }),
        ),
      },
      define: bundle.define,
      outDir: bundle.outDir,
      sourceMaps: bundle.sourceMaps,
      minify: bundle.minify,
      fingerprintEntries: bundle.fingerprintEntries,
    })),
    pluginHooks: {
      resolve: plugins.some(
        (p) =>
          p.name !== "jundle:cjs-to-esm" && (opts?.dev || p.name !== "jundle:react") && p.resolve,
      ),
      load: plugins.some(
        (p) => p.name !== "jundle:cjs-to-esm" && (opts?.dev || p.name !== "jundle:react") && p.load,
      ),
      transform: plugins.some(
        (p) =>
          p.name !== "jundle:cjs-to-esm" &&
          (opts?.dev || p.name !== "jundle:react") &&
          (p.transform || (p as { transformSource?: unknown }).transformSource),
      ),
      moduleSideEffects: plugins.some(
        (p) => !["jundle:cjs-to-esm", "jundle:react"].includes(p.name) && p.moduleSideEffects,
      ),
      transformClientModuleForServerGraph: plugins.some(
        (p) => !builtinNames.has(p.name) && p.transformClientModuleForServerGraph,
      ),
      transformServerModuleForClientGraph: plugins.some(
        (p) => !builtinNames.has(p.name) && p.transformServerModuleForClientGraph,
      ),
      transformServerModuleForServerGraph: plugins.some(
        (p) => !builtinNames.has(p.name) && p.transformServerModuleForServerGraph,
      ),
    },
    plugins: plugins.map((plugin) => ({
      name: plugin.name,
      options: (plugin as { options?: unknown }).options ?? {},
    })),
  });
  return { json, plugins, root, resolved };
}

/**
 * Collect plugin-declared watch paths (`watchFiles` hooks) for
 * dev/watch. Paths are canonicalized absolute; a throwing hook
 * is logged and contributes nothing, so one plugin's broken
 * config cannot take down watching for everything else (the
 * config error itself surfaces through the config hook on the
 * next invalidation/rebuild).
 */
export async function pluginWatchFiles(
  config: JundleConfig,
  root: string,
): Promise<{ files: Set<string>; dirs: Set<string> }> {
  const files = new Set<string>();
  const dirs = new Set<string>();
  const plugins = (config.plugins ?? []).filter(
    (plugin): plugin is JundlePlugin => typeof plugin === "object" && plugin !== null,
  );
  for (const plugin of plugins) {
    if (!plugin.watchFiles) continue;
    try {
      const result = await plugin.watchFiles({ ...config, root });
      for (const file of result?.files ?? []) {
        files.add(canonicalPath(path.resolve(root, file)));
      }
      for (const dir of result?.dirs ?? []) {
        dirs.add(canonicalPath(path.resolve(root, dir)));
      }
    } catch (error) {
      console.error(
        `jundle: plugin "${plugin.name}" watchFiles hook failed: ` +
          `${error instanceof Error ? error.message : String(error)}`,
      );
    }
  }
  return { files, dirs };
}

type Frame = { tag: string; fields: Buffer[] };

function encodeFrame(tag: string, fields: (string | Buffer)[]): Buffer {
  const parts: Buffer[] = [];
  let payloadLen = 1;
  for (const field of fields) {
    const data = typeof field === "string" ? Buffer.from(field) : field;
    const len = Buffer.alloc(4);
    len.writeUInt32LE(data.length);
    parts.push(len, data);
    payloadLen += 4 + data.length;
  }
  const header = Buffer.alloc(4);
  header.writeUInt32LE(payloadLen);
  return Buffer.concat([header, Buffer.from(tag), ...parts]);
}

const builtinNames = new Set(["jundle:cjs-to-esm", "jundle:react"]);

type TransformCacheEntry = {
  plugin: string;
  response: string | null;
  /** Absolute paths: the module file plus declared dependencies. */
  files: string[];
};

/**
 * A persistent core session: one native process serving build
 * after build over the frame protocol. One-shot `build()` is a
 * session of one; watch/dev keep the session (and its plugin
 * transform cache) alive across rebuilds. Builds are serialized:
 * the core services one config frame at a time.
 */
export type CoreSessionShared = {
  transformCache: Map<string, TransformCacheEntry>;
  transformDependencies: Set<string>;
};

export class CoreSession {
  private child: ChildProcess;
  private chunks: Buffer[] = [];
  private buffered = 0;
  private chunkOffset = 0;
  private queue: Promise<void> = Promise.resolve();
  private buildQueue: Promise<unknown> = Promise.resolve();
  private pending: {
    resolve: (payload: Buffer) => void;
    reject: (error: Error) => void;
  } | null = null;
  private plugins: JundlePlugin[] = [];
  private devSession = false;
  private root = process.cwd();
  private virtualIds = new Set<string>();
  private transformCache: Map<string, TransformCacheEntry>;
  private cacheTransforms = false;
  private closed = false;
  /** Tail of the core's stderr, for error messages: the
   * core's own diagnostic (a panic, a failed assertion)
   * goes there, and the exit event alone says only that
   * it died — with a null code when a signal killed it. */
  private stderrTail = "";
  /** Set when the core child dies or fails to spawn: later
   * requests fail with it immediately instead of hanging
   * on a stdin nobody reads. */
  private dead: Error | null = null;
  /** Absolute dependency files declared by transforms, for watching. */
  readonly transformDependencies: Set<string>;

  constructor(shared?: CoreSessionShared) {
    this.transformCache = shared?.transformCache ?? new Map();
    this.transformDependencies = shared?.transformDependencies ?? new Set();
    this.child = spawn(binaryPath(), [], { stdio: ["pipe", "pipe", "pipe"] });
    this.child.on("error", (error) => {
      const tail = this.stderrTail.trim();
      if (tail && !error.message.includes(tail)) error.message += `\n${tail}`;
      this.dead ??= error;
      this.failPending(error);
    });
    this.child.on("close", (code, signal) => {
      if (!this.closed) {
        const error = this.childError(
          signal ? `jundle core was killed by ${signal}` : `jundle core exited with code ${code}`,
        );
        this.dead ??= error;
        this.failPending(error);
      }
    });
    this.child.stdin!.on("error", () => {});
    this.child.stdout!.on("data", (chunk: Buffer) => this.onData(chunk));
    this.child.stderr!.on("data", (chunk: Buffer) => {
      // Forward live (the previous inherit behavior) and
      // keep the tail for the error message.
      process.stderr.write(chunk);
      this.stderrTail = (this.stderrTail + chunk.toString()).slice(-4096);
    });
  }

  /** An error from the core child, with its stderr tail
   * attached when there is one. */
  private childError(message: string): Error {
    const tail = this.stderrTail.trim();
    return new Error(tail ? `${message}\n${tail}` : message);
  }

  private failPending(error: Error) {
    const pending = this.pending;
    this.pending = null;
    pending?.reject(error);
  }

  close() {
    this.closed = true;
    try {
      this.child.stdin!.end();
    } catch {
      // already gone
    }
    this.child.kill();
  }

  /**
   * Files changed (absolute paths): drop cached transforms that
   * depend on them and notify plugin watchChange hooks.
   */
  async invalidate(files: string[]) {
    const changed = new Set(files.map((file) => canonicalPath(file)));
    const watchChangePlugins = new Set(
      this.plugins.filter((plugin) => plugin.watchChange).map((plugin) => plugin.name),
    );
    for (const [key, entry] of this.transformCache) {
      // Plugins with watchChange manage state beyond declared
      // dependencies (e.g. Tailwind candidate scanning), so any
      // change drops their cached transforms.
      if (watchChangePlugins.has(entry.plugin) || entry.files.some((file) => changed.has(file))) {
        this.transformCache.delete(key);
      }
    }
    for (const plugin of this.plugins) {
      if (!plugin.watchChange) continue;
      for (const file of changed) await plugin.watchChange(file);
    }
  }

  async build(
    config: JundleConfig,
    opts?: { watch?: boolean },
  ): Promise<{ manifest: BuildManifest }> {
    const run = async () => {
      this.cacheTransforms = opts?.watch ?? false;
      this.devSession = false;
      const { json, plugins, root, resolved } = await serializeConfig(config, opts);
      this.plugins = plugins;
      this.root = root;
      this.virtualIds = new Set();
      const payload = await this.request("C", json);
      const result = { manifest: JSON.parse(payload.toString()) as BuildManifest };
      // buildEnd hooks run with output on disk, in plugin
      // order, after every successful build/watch rebuild.
      for (const plugin of plugins) {
        if (!plugin.buildEnd) continue;
        try {
          await plugin.buildEnd(result, { ...resolved, root });
        } catch (error) {
          throw new Error(
            `plugin "${plugin.name}" buildEnd hook failed: ` +
              `${error instanceof Error ? error.message : String(error)}`,
          );
        }
      }
      return result;
    };
    const result = this.buildQueue.then(run, run);
    this.buildQueue = result.catch(() => {});
    return result;
  }

  private request(tag: string, payload: string): Promise<Buffer> {
    if (this.dead) return Promise.reject(this.dead);
    return new Promise<Buffer>((resolve, reject) => {
      this.pending = { resolve, reject };
      this.child.stdin!.write(encodeFrame(tag, [payload]));
    });
  }

  private enqueue<T>(run: () => Promise<T>): Promise<T> {
    const result = this.buildQueue.then(run, run);
    this.buildQueue = result.catch(() => {});
    return result;
  }

  /** Load (or reload) the dev graph; returns graph metadata. */
  async devLoad(config: JundleConfig): Promise<DevGraph> {
    return this.enqueue(async () => {
      this.cacheTransforms = true;
      this.devSession = true;
      const { json, plugins, root } = await serializeConfig(config, {
        watch: true,
        dev: true,
      });
      this.plugins = plugins;
      this.root = root;
      this.virtualIds = new Set();
      const payload = await this.request("D", json);
      return JSON.parse(payload.toString()) as DevGraph;
    });
  }

  async devModule(id: string): Promise<DevModuleCode> {
    return this.enqueue(async () => {
      const payload = await this.request("T", JSON.stringify({ id }));
      return JSON.parse(payload.toString()) as DevModuleCode;
    });
  }

  async devResolve(request: {
    bundle: string;
    environment?: string;
    specifier: string;
    importer?: string;
  }): Promise<{
    id: string;
    external: boolean;
    file: string;
    moduleType: string;
    graph: DevGraph;
  }> {
    return this.enqueue(async () => {
      const payload = await this.request("R", JSON.stringify(request));
      return JSON.parse(payload.toString());
    });
  }

  async devLoadRoot(request: {
    bundle: string;
    environment?: string;
    request: string;
  }): Promise<{ id: string; graph: DevGraph }> {
    return this.enqueue(async () => {
      const payload = await this.request("L", JSON.stringify(request));
      return JSON.parse(payload.toString());
    });
  }

  async devAsset(file: string): Promise<Buffer> {
    return this.enqueue(() => this.request("A", file));
  }

  async devCss(id: string): Promise<string> {
    return this.enqueue(async () => (await this.request("Y", id)).toString());
  }

  private peekUInt32(): number {
    const first = this.chunks[0];
    if (first.length - this.chunkOffset >= 4) {
      return first.readUInt32LE(this.chunkOffset);
    }
    const tmp = Buffer.alloc(4);
    let at = 0;
    for (let i = 0; at < 4; i++) {
      const part = this.chunks[i].subarray(i === 0 ? this.chunkOffset : 0);
      const take = Math.min(4 - at, part.length);
      part.copy(tmp, at, 0, take);
      at += take;
    }
    return tmp.readUInt32LE(0);
  }

  private consume(length: number): Buffer {
    this.buffered -= length;
    const first = this.chunks[0];
    if (first.length - this.chunkOffset >= length) {
      const out = first.subarray(this.chunkOffset, this.chunkOffset + length);
      this.chunkOffset += length;
      if (this.chunkOffset === first.length) {
        this.chunks.shift();
        this.chunkOffset = 0;
      }
      return out;
    }
    const parts: Buffer[] = [];
    let remaining = length;
    while (remaining > 0) {
      const part = this.chunks[0].subarray(this.chunkOffset);
      const take = Math.min(remaining, part.length);
      parts.push(part.subarray(0, take));
      remaining -= take;
      if (take === part.length) {
        this.chunks.shift();
        this.chunkOffset = 0;
      } else {
        this.chunkOffset += take;
      }
    }
    return Buffer.concat(parts, length);
  }

  private onData(chunk: Buffer) {
    this.chunks.push(chunk);
    this.buffered += chunk.length;
    for (;;) {
      if (this.buffered < 4) return;
      const payloadLen = this.peekUInt32();
      if (this.buffered < 4 + payloadLen) return;
      this.consume(4);
      const payload = this.consume(payloadLen);
      const fields: Buffer[] = [];
      let at = 1;
      while (at < payload.length) {
        const fieldLen = payload.readUInt32LE(at);
        at += 4;
        fields.push(payload.subarray(at, at + fieldLen));
        at += fieldLen;
      }
      const frame: Frame = { tag: String.fromCharCode(payload[0]), fields };
      this.queue = this.queue
        .then(() => this.handle(frame))
        .catch((error: unknown) => {
          this.failPending(error instanceof Error ? error : new Error(String(error)));
        });
    }
  }

  private respond(value: string | Buffer | null) {
    this.child.stdin!.write(value === null ? encodeFrame("n", []) : encodeFrame("r", [value]));
  }

  private respondError(error: unknown) {
    const message = error instanceof Error ? error.message : String(error);
    this.child.stdin!.write(encodeFrame("e", [message]));
  }

  private async handle(frame: Frame): Promise<void> {
    const field = (i: number) => frame.fields[i]?.toString() ?? "";
    switch (frame.tag) {
      case "P": {
        try {
          this.respond(await this.runPluginHooks(field(0), field(1)));
        } catch (error) {
          this.respondError(error);
        }
        break;
      }
      case "M": {
        const pending = this.pending;
        this.pending = null;
        pending?.resolve(frame.fields[0] ?? Buffer.alloc(0));
        break;
      }
      case "E": {
        const message = field(0);
        this.failPending(message ? new Error(message) : this.childError("jundle build failed"));
        break;
      }
      default:
        this.failPending(new Error(`jundle core sent unknown frame "${frame.tag}"`));
    }
  }

  // Hooks run sequentially in plugin order; each may return a
  // promise. The first non-null result wins for resolve/load/
  // moduleSideEffects. Transform is invoked per plugin by the
  // core (payload names the plugin), so ordering matches the
  // built-in plugins interleaved in the plugin list.
  private async runPluginHooks(hook: string, payload: string): Promise<string | null> {
    const { root, virtualIds } = this;
    // Built-ins run in Zig, except jundle:react's host hooks
    // (React Refresh), which exist only in dev sessions.
    const userPlugins = this.plugins.filter(
      (plugin) =>
        !builtinNames.has(plugin.name) || (this.devSession && plugin.name === "jundle:react"),
    );
    if (hook === "resolve") {
      const args = JSON.parse(payload) as {
        request: string;
        importer?: string;
        attributes?: Record<string, string>;
      };
      for (const plugin of userPlugins) {
        let pluginResult;
        try {
          pluginResult = await plugin.resolve?.(
            args.request,
            args.importer ? coreIdToHook(root, args.importer, virtualIds) : undefined,
            args.attributes ?? {},
          );
        } catch (error) {
          throw new Error(
            `plugin "${plugin.name}" resolve hook failed for "${args.request}"` +
              (args.importer ? ` imported from "${args.importer}"` : "") +
              `: ${(error as Error).message ?? error}`,
          );
        }
        if (pluginResult) {
          for (const dep of pluginResult.dependencies ?? []) {
            this.transformDependencies.add(
              canonicalPath(path.isAbsolute(dep) ? dep : path.resolve(root, dep)),
            );
          }
          const coreId = pluginResult.external
            ? pluginResult.id
            : pluginIdToCore(root, pluginResult.id);
          if (!pluginResult.external && isVirtualPluginId(pluginResult.id)) {
            virtualIds.add(coreId);
          }
          return JSON.stringify({ ...pluginResult, id: coreId });
        }
      }
      return null;
    }
    if (hook === "load") {
      const args = JSON.parse(payload) as { id: string; moduleType?: string };
      for (const plugin of userPlugins) {
        let pluginResult;
        try {
          pluginResult = await plugin.load?.(
            coreIdToHook(root, args.id, virtualIds),
            args.moduleType as never,
          );
        } catch (error) {
          throw new Error(
            `plugin "${plugin.name}" load hook failed for "${args.id}": ${(error as Error).message ?? error}`,
          );
        }
        if (pluginResult) {
          for (const dep of pluginResult.dependencies ?? []) {
            this.transformDependencies.add(
              canonicalPath(path.isAbsolute(dep) ? dep : path.resolve(root, dep)),
            );
          }
          return JSON.stringify({
            content:
              args.moduleType === "url"
                ? Buffer.from(pluginResult.content as never).toString("base64")
                : typeof pluginResult.content === "string"
                  ? pluginResult.content
                  : Buffer.from(pluginResult.content).toString(),
            moduleType: pluginResult.moduleType,
          });
        }
      }
      return null;
    }
    if (hook === "transform") {
      const nl = payload.indexOf("\n");
      const args = JSON.parse(payload.slice(0, nl)) as {
        plugin: string;
        id: string;
        moduleType: string;
        environment: string | null;
        bundleName: string;
      };
      const cacheKey = this.cacheTransforms
        ? [
            args.plugin,
            args.bundleName,
            args.environment ?? "",
            args.id,
            args.moduleType,
            createHash("sha256")
              .update(payload.slice(nl + 1))
              .digest("hex"),
          ].join("\0")
        : null;
      if (cacheKey) {
        const cached = this.transformCache.get(cacheKey);
        if (cached) return cached.response;
      }
      const source =
        args.moduleType === "url"
          ? Buffer.from(payload.slice(nl + 1), "base64")
          : payload.slice(nl + 1);
      const plugin = userPlugins.find((p) => p.name === args.plugin);
      if (!plugin) return null;
      let dependencies: string[] = [];
      let response: string | null;
      try {
        const transformSource = (
          plugin as {
            transformSource?: (
              path: string,
              source: string,
            ) => string | null | Promise<string | null>;
          }
        ).transformSource;
        if (transformSource && typeof source === "string") {
          const pluginResult = await transformSource(args.id, source);
          response =
            pluginResult != null && pluginResult !== source
              ? `${JSON.stringify({ moduleType: args.moduleType })}\n${pluginResult}`
              : null;
        } else {
          const pluginResult = await plugin.transform?.(
            args.moduleType as never,
            source as never,
            coreIdToHook(root, args.id, virtualIds),
            args.environment ?? undefined,
            args.bundleName,
          );
          if (!pluginResult) {
            response = null;
          } else {
            if (
              typeof pluginResult.content !== "string" &&
              !(pluginResult.content instanceof Uint8Array)
            ) {
              throw new Error(
                "returning a SourceFile AST from transform is not supported by the Zig core; return source text",
              );
            }
            dependencies = (pluginResult.dependencies ?? []).map((dep) =>
              canonicalPath(path.isAbsolute(dep) ? dep : path.resolve(root, dep)),
            );
            const content =
              args.moduleType === "url"
                ? Buffer.from(pluginResult.content as never).toString("base64")
                : typeof pluginResult.content === "string"
                  ? pluginResult.content
                  : Buffer.from(pluginResult.content).toString();
            const header = JSON.stringify({
              moduleType: pluginResult.moduleType ?? args.moduleType,
              ...(pluginResult.assets ? { assets: pluginResult.assets } : {}),
              ...(pluginResult.map
                ? {
                    map:
                      typeof pluginResult.map === "string"
                        ? pluginResult.map
                        : JSON.stringify(pluginResult.map),
                  }
                : {}),
              ...(pluginResult.hot ? { hot: pluginResult.hot } : {}),
            });
            response = `${header}\n${content}`;
          }
        }
      } catch (error) {
        throw new Error(
          `plugin "${plugin.name}" transform hook failed for "${args.id}": ${(error as Error).message ?? error}`,
        );
      }
      if (cacheKey) {
        const files = [
          ...(isVirtualId(args.id) ? [] : [canonicalPath(path.resolve(root, args.id))]),
          ...dependencies,
        ];
        this.transformCache.set(cacheKey, { plugin: args.plugin, response, files });
        for (const dep of dependencies) this.transformDependencies.add(dep);
      }
      return response;
    }
    if (
      hook === "transformClientModuleForServerGraph" ||
      hook === "transformServerModuleForClientGraph" ||
      hook === "transformServerModuleForServerGraph"
    ) {
      const nl = payload.indexOf("\n");
      const args = JSON.parse(nl === -1 ? payload : payload.slice(0, nl)) as any;
      const plugin = userPlugins.find((p) => p.name === args.plugin);
      const fn = plugin?.[hook] as ((args: any) => Promise<any>) | undefined;
      if (!plugin || !fn) return null;
      const hookArgs =
        hook === "transformServerModuleForServerGraph"
          ? { ...args, content: nl === -1 ? "" : payload.slice(nl + 1) }
          : args;
      delete hookArgs.plugin;
      if (hookArgs.fromContext === null) hookArgs.fromContext = undefined;
      let pluginResult;
      try {
        pluginResult = await fn.call(plugin, hookArgs);
      } catch (error) {
        throw new Error(
          `plugin "${plugin.name}" ${hook} hook failed for "${args.id}": ${(error as Error).message ?? error}`,
        );
      }
      if (!pluginResult) return null;
      if (typeof pluginResult.content !== "string") {
        throw new Error(
          "returning a SourceFile AST from a cross-context transform is not supported by the Zig core; return source text",
        );
      }
      for (const dep of pluginResult.dependencies ?? []) {
        this.transformDependencies.add(
          canonicalPath(path.isAbsolute(dep) ? dep : path.resolve(root, dep)),
        );
      }
      const header = JSON.stringify({
        moduleType: pluginResult.moduleType ?? "module",
        ...(pluginResult.assets ? { assets: pluginResult.assets } : {}),
        ...(pluginResult.map
          ? {
              map:
                typeof pluginResult.map === "string"
                  ? pluginResult.map
                  : JSON.stringify(pluginResult.map),
            }
          : {}),
        ...(pluginResult.hot ? { hot: pluginResult.hot } : {}),
      });
      return `${header}\n${pluginResult.content}`;
    }
    if (hook === "moduleSideEffects") {
      const args = JSON.parse(payload) as { id: string };
      for (const plugin of userPlugins) {
        let pluginResult;
        try {
          pluginResult = await plugin.moduleSideEffects?.(coreIdToHook(root, args.id, virtualIds));
        } catch (error) {
          throw new Error(
            `plugin "${plugin.name}" moduleSideEffects hook failed for "${args.id}": ${(error as Error).message ?? error}`,
          );
        }
        if (pluginResult !== null && pluginResult !== undefined) {
          return JSON.stringify(pluginResult);
        }
      }
      return null;
    }
    return null;
  }
}

export async function build(config: JundleConfig): Promise<{ manifest: BuildManifest }> {
  const profileEnabled = envBool("JUNDLE_PROFILE") ?? false;
  const profileStart = performance.now();
  const profileCpuStart = profileEnabled ? process.resourceUsage() : null;
  const session = new CoreSession();
  try {
    const result = await session.build(config);
    if (profileEnabled) {
      const cpu = process.resourceUsage();
      const userMs = profileCpuStart ? (cpu.userCPUTime - profileCpuStart.userCPUTime) / 1000 : 0;
      const systemMs = profileCpuStart
        ? (cpu.systemCPUTime - profileCpuStart.systemCPUTime) / 1000
        : 0;
      console.error(
        `jundle-profile host total_ms=${(performance.now() - profileStart).toFixed(3)} ` +
          `user_ms=${userMs.toFixed(3)} system_ms=${systemMs.toFixed(3)}`,
      );
    }
    return result;
  } finally {
    session.close();
  }
}
