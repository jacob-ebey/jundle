// Public build() API, matching jundle-js's shape. The bundler core
// is a native Zig binary over yuku as a library; this host spawns
// it and services loadFile/writeFile/runPluginHooks/createResolver/
// resolve over length-prefixed stdio frames (see src/host.zig).
//
// Config crosses to Zig once as JSON (serializeConfig below):
// bundles as an insertion-ordered array, environments likewise,
// plugins by name + JSON options. Manifest JSON crosses back.
// Everything else is raw strings: paths, specifiers, sources.
import { spawn } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import { ResolverFactory } from "oxc-resolver";

import type { BuildManifest, JundleConfig, JundlePlugin } from "./types.ts";

export type * from "./types.ts";

const require = createRequire(import.meta.url);

/**
 * Locate the native core binary: the per-target optional dependency
 * (@jundle/<platform>-<arch>, installed only when os/cpu match),
 * falling back to a local zig build for development.
 */
function binaryPath(): string {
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
 * The resolver returns real paths, so relativizing against a
 * non-canonical root (e.g. macOS /var -> /private/var temp dirs)
 * would produce ../../.. module keys and diagnostic paths.
 */
const canonicalCache = new Map<string, string>();
function canonicalPath(file: string): string {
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
function coreIdToHook(
  root: string,
  id: string,
  virtualIds: ReadonlySet<string>,
): string {
  if (isVirtualId(id) || virtualIds.has(id)) return id;
  return path.resolve(root, id);
}

/** Whether a plugin resolve result id is virtual (not a path). */
function isVirtualPluginId(id: string): boolean {
  return (
    isVirtualId(id) ||
    (!path.isAbsolute(id) && !id.startsWith("./") && !id.startsWith("../"))
  );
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

function resolveExtends(
  root: string,
  fromDir: string,
  spec: string,
): string | null {
  const candidates =
    spec.startsWith(".") || path.isAbsolute(spec)
      ? [path.resolve(fromDir, spec)]
      : (() => {
          const req = createRequire(path.join(root, "package.json"));
          const found: string[] = [];
          for (const candidate of [
            spec,
            `${spec}.json`,
            `${spec}/tsconfig.json`,
          ]) {
            try {
              found.push(req.resolve(candidate));
            } catch {
              // try next candidate
            }
          }
          return found;
        })();
  for (const candidate of candidates) {
    for (const file of [
      candidate,
      `${candidate}.json`,
      path.join(candidate, "tsconfig.json"),
    ]) {
      if (fs.existsSync(file) && fs.statSync(file).isFile()) return file;
    }
  }
  return null;
}

/**
 * Effective compilerOptions.esModuleInterop from the root
 * tsconfig.json, following `extends` (string or array; later
 * entries and the extending config win). Absent tsconfig or
 * option means false, matching TypeScript's default.
 */
function readEsModuleInterop(root: string): boolean {
  const seen = new Set<string>();
  const visit = (file: string): Record<string, unknown> => {
    if (seen.has(file)) return {};
    seen.add(file);
    const config = readTsConfigFile(file);
    if (!config) return {};
    let options: Record<string, unknown> = {};
    const extendsList =
      config.extends == null
        ? []
        : Array.isArray(config.extends)
          ? config.extends
          : [config.extends];
    for (const spec of extendsList) {
      const resolved = resolveExtends(root, path.dirname(file), spec);
      if (resolved) options = { ...options, ...visit(resolved) };
    }
    return { ...options, ...config.compilerOptions };
  };
  const options = visit(path.join(root, "tsconfig.json"));
  return options.esModuleInterop === true;
}

type SerializedResolution = {
  conditions?: string[];
  externals?: (string | { regex: string; flags: string })[];
  context?: string;
};

function serializeResolution(
  resolution:
    | {
        conditions?: string[];
        externals?: (string | RegExp)[];
        context?: string;
      }
    | undefined,
): SerializedResolution | undefined {
  if (!resolution) return undefined;
  return {
    conditions: resolution.conditions,
    externals: resolution.externals?.map((external) =>
      typeof external === "string"
        ? external
        : { regex: external.source, flags: external.flags },
    ),
    context: resolution.context,
  };
}

/**
 * Serialize the user config for the Zig core. Plugin config hooks
 * run here first (they may replace the config); built-in plugins
 * cross by name/options and run in Zig. Function-valued options
 * (chunkFileNames, moduleSideEffects) cannot cross and are
 * rejected loudly rather than silently dropped.
 */
async function serializeConfig(config: JundleConfig): Promise<{
  json: string;
  plugins: JundlePlugin[];
  root: string;
}> {
  let resolved = config;
  const pluginsOf = (cfg: JundleConfig) =>
    (cfg.plugins ?? []).filter(
      (plugin): plugin is JundlePlugin =>
        typeof plugin === "object" && plugin !== null,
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
    throw new Error(
      "output.chunkFileNames is not supported by the Zig core yet.",
    );
  }
  if (
    typeof resolved.treeshake === "object" &&
    typeof resolved.treeshake.moduleSideEffects === "function"
  ) {
    throw new Error(
      "treeshake.moduleSideEffects function is not supported by the Zig core yet.",
    );
  }
  const root = canonicalPath(resolved.root ?? process.cwd());
  const threads = Number.parseInt(process.env.JUNDLE_THREADS ?? "", 10);
  const json = JSON.stringify({
    profile: Boolean(process.env.JUNDLE_PROFILE),
    threads: Number.isFinite(threads) && threads > 0 ? threads : undefined,
    esModuleInterop: readEsModuleInterop(root),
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
        resolution: serializeResolution(bundle.graph?.resolution),
        environments: Object.entries(bundle.graph?.environments ?? {}).map(
          ([envName, resolution]) => ({
            name: envName,
            ...serializeResolution(resolution),
          }),
        ),
      },
      define: bundle.define,
      outDir: bundle.outDir,
      sourceMaps: bundle.sourceMaps,
    })),
    pluginHooks: {
      resolve: plugins.some((p) => !["jundle:cjs-to-esm", "jundle:react"].includes(p.name) && p.resolve),
      load: plugins.some((p) => !["jundle:cjs-to-esm", "jundle:react"].includes(p.name) && p.load),
      transform: plugins.some(
        (p) =>
          !["jundle:cjs-to-esm", "jundle:react"].includes(p.name) &&
          (p.transform || (p as { transformSource?: unknown }).transformSource),
      ),
      moduleSideEffects: plugins.some(
        (p) => !["jundle:cjs-to-esm", "jundle:react"].includes(p.name) && p.moduleSideEffects,
      ),
    },
    plugins: plugins.map((plugin) => ({
      name: plugin.name,
      options: (plugin as { options?: unknown }).options ?? {},
    })),
  });
  return { json, plugins, root };
}

const moduleTypeCache = new Map<string, string>();
function detectModuleType(file: string): string {
  const cached = moduleTypeCache.get(file);
  if (cached) return cached;
  const result = detectModuleTypeUncached(file);
  moduleTypeCache.set(file, result);
  return result;
}
function detectModuleTypeUncached(file: string): string {
  if (file.endsWith(".cjs") || file.endsWith(".cts")) return "commonjs";
  if (file.endsWith(".mjs") || file.endsWith(".mts")) return "module";
  if (file.endsWith(".json")) return "json";
  if (file.endsWith(".wasm")) return "wasm";
  if (file.endsWith(".node")) return "addon";
  if (file.endsWith(".js") || file.endsWith(".jsx")) {
    let dir = path.dirname(file);
    for (;;) {
      try {
        const pkg = JSON.parse(
          fs.readFileSync(path.join(dir, "package.json"), "utf8"),
        ) as {
          type?: string;
        };
        return pkg.type === "module" ? "module" : "commonjs";
      } catch {
        const parent = path.dirname(dir);
        if (parent === dir) return "commonjs";
        dir = parent;
      }
    }
  }
  return "module";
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

export async function build(
  config: JundleConfig,
): Promise<{ manifest: BuildManifest }> {
  const profileEnabled = Boolean(process.env.JUNDLE_PROFILE);
  const profileStart = performance.now();
  const rpcStats = new Map<string, { count: number; ms: number }>();
  let serializeMs = 0;
  let spawnMs = 0;
  let firstFrameMs = 0;
  const builtinNames = new Set(["jundle:cjs-to-esm", "jundle:react"]);
  const resolvers = new Map<string, { id: number; factory: ResolverFactory }>();
  const resolversById = new Map<number, ResolverFactory>();
  const resolveCache = new Map<string, string | null>();
  const mkdirCache = new Map<string, Promise<void>>();
  const pendingWrites: Promise<void>[] = [];
  let writeWaitMs = 0;
  let nextResolverId = 1;

  const serialized = await serializeConfig(config);
  serializeMs = performance.now() - profileStart;
  const { json: configJson, plugins, root } = serialized;
  // Core ids of plugin virtual modules, so load/transform hooks
  // receive them verbatim instead of as resolved filesystem paths.
  const virtualIds = new Set<string>();
  const spawnStart = performance.now();
  const child = spawn(binaryPath(), [], { stdio: ["pipe", "pipe", "inherit"] });
  spawnMs = performance.now() - spawnStart;

  const result = await new Promise<BuildManifest>((resolvePromise, reject) => {
    // Frame parser over a chunk queue: payload bytes are copied
    // once, when a complete frame is consumed, not on every pipe
    // chunk (large writeFile frames arrive in many chunks).
    const chunks: Buffer[] = [];
    let buffered = 0;
    let chunkOffset = 0;
    const peekUInt32 = (): number => {
      const first = chunks[0];
      if (first.length - chunkOffset >= 4) return first.readUInt32LE(chunkOffset);
      const tmp = Buffer.alloc(4);
      let at = 0;
      for (let i = 0; at < 4; i++) {
        const part = chunks[i].subarray(i === 0 ? chunkOffset : 0);
        const take = Math.min(4 - at, part.length);
        part.copy(tmp, at, 0, take);
        at += take;
      }
      return tmp.readUInt32LE(0);
    };
    const consume = (length: number): Buffer => {
      buffered -= length;
      const first = chunks[0];
      if (first.length - chunkOffset >= length) {
        const out = first.subarray(chunkOffset, chunkOffset + length);
        chunkOffset += length;
        if (chunkOffset === first.length) {
          chunks.shift();
          chunkOffset = 0;
        }
        return out;
      }
      const parts: Buffer[] = [];
      let remaining = length;
      while (remaining > 0) {
        const part = chunks[0].subarray(chunkOffset);
        const take = Math.min(remaining, part.length);
        parts.push(part.subarray(0, take));
        remaining -= take;
        if (take === part.length) {
          chunks.shift();
          chunkOffset = 0;
        } else {
          chunkOffset += take;
        }
      }
      return Buffer.concat(parts, length);
    };
    let settled = false;
    const fail = (error: Error) => {
      if (!settled) {
        settled = true;
        child.kill();
        reject(error);
      }
    };
    child.on("error", fail);
    child.on("exit", (code) => {
      if (!settled) fail(new Error(`jundle core exited with code ${code}`));
    });

    const respond = (value: string | Buffer | null) => {
      child.stdin.write(
        value === null ? encodeFrame("n", []) : encodeFrame("r", [value]),
      );
    };
    const respondError = (error: unknown) => {
      const message = error instanceof Error ? error.message : String(error);
      child.stdin.write(encodeFrame("e", [message]));
    };

    // Plugin hooks may be async: handle() awaits them while the
    // core blocks on the response frame. Frames are processed in
    // order through a promise chain so a slow hook cannot let a
    // later frame (e.g. writeFile) overtake its response.
    const handle = async (frame: Frame): Promise<void> => {
      const field = (i: number) => frame.fields[i]?.toString() ?? "";
      switch (frame.tag) {
        case "L": {
          try {
            respond(fs.readFileSync(path.resolve(root, field(0)), "utf8"));
          } catch (error) {
            const code = (error as NodeJS.ErrnoException).code;
            if (code === "ENOENT" || code === "ENOTDIR" || code === "EISDIR") {
              if (process.env.JUNDLE_DEBUG)
                console.error("loadFile miss:", field(0));
              respond(null);
            } else {
              respondError(
                new Error(
                  `failed to load "${field(0)}": ${(error as Error).message}`,
                ),
              );
            }
          }
          break;
        }
        case "W": {
          // Async writes overlap core emission/manifest work; the
          // manifest frame waits for them before build() returns.
          const dest = path.resolve(root, field(0));
          const dir = path.dirname(dest);
          const data = frame.fields[1] ?? Buffer.alloc(0);
          let mkdir = mkdirCache.get(dir);
          if (!mkdir) {
            mkdir = fs.promises.mkdir(dir, { recursive: true }).then(() => {});
            mkdirCache.set(dir, mkdir);
          }
          const write = mkdir.then(() => fs.promises.writeFile(dest, data));
          // M frame awaits these; avoid unhandled rejection if a
          // write fails before it arrives.
          write.catch(() => {});
          pendingWrites.push(write);
          break;
        }
        case "P": {
          try {
            respond(await runPluginHooks(field(0), field(1)));
          } catch (error) {
            respondError(error);
          }
          break;
        }
        case "R": {
          try {
            const optionsJson = field(0);
            let entry = resolvers.get(optionsJson);
            if (!entry) {
              const options = JSON.parse(optionsJson) as {
                conditionNames?: string[];
              };
              const factory = new ResolverFactory({
                conditionNames: options.conditionNames,
                moduleType: true,
                tsconfig: "auto",
              } as never);
              entry = { id: nextResolverId++, factory };
              resolvers.set(optionsJson, entry);
              resolversById.set(entry.id, factory);
            }
            const idBuf = Buffer.alloc(4);
            idBuf.writeUInt32LE(entry.id);
            respond(idBuf);
          } catch (error) {
            respondError(error);
          }
          break;
        }
        case "S": {
          try {
            const id = frame.fields[0].readUInt32LE(0);
            const spec = field(1);
            const importer = field(2);
            const dir = importer
              ? path.dirname(path.resolve(root, importer))
              : root;
            const cacheKey = `${id}\0${dir}\0${spec}`;
            if (resolveCache.has(cacheKey)) {
              respond(resolveCache.get(cacheKey) ?? null);
              break;
            }
            const resolved = resolversById.get(id)!.sync(dir, spec);
            if (!resolved.path) {
              if (process.env.JUNDLE_DEBUG) {
                console.error(
                  "resolve miss:",
                  spec,
                  "from",
                  importer,
                  resolved.error ?? "",
                );
              }
              resolveCache.set(cacheKey, null);
              respond(null);
            } else {
              const moduleType =
                (resolved as { moduleType?: string }).moduleType ??
                detectModuleType(resolved.path);
              const response = `${moduleType}\t${rootRelativePath(root, resolved.path)}`;
              resolveCache.set(cacheKey, response);
              respond(response);
            }
          } catch (error) {
            respondError(error);
          }
          break;
        }
        case "M": {
          // Mark settled before awaiting writes: the core may exit
          // while they flush, and that is not a failure.
          settled = true;
          const manifest = JSON.parse(field(0)) as BuildManifest;
          const waitStart = performance.now();
          await Promise.all(pendingWrites);
          writeWaitMs = performance.now() - waitStart;
          child.stdin.end();
          resolvePromise(manifest);
          break;
        }
        case "E": {
          fail(new Error(field(0) || "jundle build failed"));
          break;
        }
        default:
          fail(new Error(`jundle core sent unknown frame "${frame.tag}"`));
      }
    };

    // Hooks run sequentially in plugin order; each may return a
    // promise. The first non-null result wins for resolve/load/
    // moduleSideEffects. Transform is invoked per plugin by the
    // core (payload names the plugin), so ordering matches the
    // built-in plugins interleaved in the plugin list.
    const runPluginHooks = async (
      hook: string,
      payload: string,
    ): Promise<string | null> => {
      const userPlugins = plugins.filter(
        (plugin) => !builtinNames.has(plugin.name),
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
              args.importer
                ? coreIdToHook(root, args.importer, virtualIds)
                : undefined,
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
            return JSON.stringify({
              content:
                typeof pluginResult.content === "string"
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
        const source = payload.slice(nl + 1);
        const plugin = userPlugins.find((p) => p.name === args.plugin);
        if (!plugin) return null;
        try {
          const transformSource = (
            plugin as {
              transformSource?: (
                path: string,
                source: string,
              ) => string | null | Promise<string | null>;
            }
          ).transformSource;
          if (transformSource) {
            const pluginResult = await transformSource(args.id, source);
            return pluginResult != null && pluginResult !== source
              ? `${args.moduleType}\n${pluginResult}`
              : null;
          }
          const pluginResult = await plugin.transform?.(
            args.moduleType as never,
            source,
            coreIdToHook(root, args.id, virtualIds),
            args.environment ?? undefined,
            args.bundleName,
          );
          if (!pluginResult) return null;
          if (
            typeof pluginResult.content !== "string" &&
            !(pluginResult.content instanceof Uint8Array)
          ) {
            throw new Error(
              "returning a SourceFile AST from transform is not supported by the Zig core; return source text",
            );
          }
          const content =
            typeof pluginResult.content === "string"
              ? pluginResult.content
              : Buffer.from(pluginResult.content).toString();
          return `${pluginResult.moduleType ?? args.moduleType}\n${content}`;
        } catch (error) {
          throw new Error(
            `plugin "${plugin.name}" transform hook failed for "${args.id}": ${(error as Error).message ?? error}`,
          );
        }
      }
      if (hook === "moduleSideEffects") {
        const args = JSON.parse(payload) as { id: string };
        for (const plugin of userPlugins) {
          let pluginResult;
          try {
            pluginResult = await plugin.moduleSideEffects?.(
              coreIdToHook(root, args.id, virtualIds),
            );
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
    };

    let queue: Promise<void> = Promise.resolve();
    child.stdout.on("data", (chunk: Buffer) => {
      chunks.push(chunk);
      buffered += chunk.length;
      for (;;) {
        if (buffered < 4) return;
        const payloadLen = peekUInt32();
        if (buffered < 4 + payloadLen) return;
        consume(4);
        const payload = consume(payloadLen);
        const fields: Buffer[] = [];
        let at = 1;
        while (at < payload.length) {
          const fieldLen = payload.readUInt32LE(at);
          at += 4;
          fields.push(payload.subarray(at, at + fieldLen));
          at += fieldLen;
        }
        const frame = { tag: String.fromCharCode(payload[0]), fields };
        if (profileEnabled && firstFrameMs === 0) {
          firstFrameMs = performance.now() - spawnStart;
        }
        queue = queue
          .then(async () => {
            const start = performance.now();
            await handle(frame);
            if (profileEnabled) {
              const stat = rpcStats.get(frame.tag) ?? { count: 0, ms: 0 };
              stat.count++;
              stat.ms += performance.now() - start;
              rpcStats.set(frame.tag, stat);
            }
          })
          .catch((error: unknown) => {
            fail(error instanceof Error ? error : new Error(String(error)));
          });
      }
    });

    child.stdin.write(encodeFrame("C", [configJson]));
  });

  if (profileEnabled) {
    const rpc = [...rpcStats.entries()]
      .map(([tag, stat]) => `rpc_${tag}_ms=${stat.ms.toFixed(3)} rpc_${tag}_count=${stat.count}`)
      .join(" ");
    console.error(
      `jundle-profile host total_ms=${(performance.now() - profileStart).toFixed(3)} ` +
        `config_ms=${serializeMs.toFixed(3)} spawn_ms=${spawnMs.toFixed(3)} ` +
        `spawn_to_first_frame_ms=${firstFrameMs.toFixed(3)} write_wait_ms=${writeWaitMs.toFixed(3)} ${rpc}`,
    );
  }
  return { manifest: result };
}
