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
function canonicalPath(file: string): string {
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
function rootRelativePath(root: string, file: string): string {
  return path.relative(root, canonicalPath(file)).split(path.sep).join("/");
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
  const json = JSON.stringify({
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
    plugins: plugins.map((plugin) => ({
      name: plugin.name,
      options: (plugin as { options?: unknown }).options ?? {},
    })),
  });
  return { json, plugins, root };
}

function detectModuleType(file: string): string {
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
  const builtinNames = new Set(["jundle:cjs-to-esm", "jundle:react"]);
  const resolvers = new Map<string, { id: number; factory: ResolverFactory }>();
  const resolversById = new Map<number, ResolverFactory>();
  let nextResolverId = 1;

  const { json: configJson, plugins, root } = await serializeConfig(config);
  // Core ids of plugin virtual modules, so load/transform hooks
  // receive them verbatim instead of as resolved filesystem paths.
  const virtualIds = new Set<string>();
  const child = spawn(binaryPath(), [], { stdio: ["pipe", "pipe", "inherit"] });

  const result = await new Promise<BuildManifest>((resolvePromise, reject) => {
    let buffer = Buffer.alloc(0);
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
          const dest = path.resolve(root, field(0));
          fs.mkdirSync(path.dirname(dest), { recursive: true });
          fs.writeFileSync(dest, frame.fields[1] ?? Buffer.alloc(0));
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
              respond(null);
            } else {
              const moduleType =
                (resolved as { moduleType?: string }).moduleType ??
                detectModuleType(resolved.path);
              respond(
                `${moduleType}\t${rootRelativePath(root, resolved.path)}`,
              );
            }
          } catch (error) {
            respondError(error);
          }
          break;
        }
        case "M": {
          settled = true;
          child.stdin.end();
          resolvePromise(JSON.parse(field(0)) as BuildManifest);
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
      buffer = Buffer.concat([buffer, chunk]);
      for (;;) {
        if (buffer.length < 4) return;
        const payloadLen = buffer.readUInt32LE(0);
        if (buffer.length < 4 + payloadLen) return;
        const payload = buffer.subarray(4, 4 + payloadLen);
        buffer = buffer.subarray(4 + payloadLen);
        const fields: Buffer[] = [];
        let at = 1;
        while (at < payload.length) {
          const fieldLen = payload.readUInt32LE(at);
          at += 4;
          fields.push(payload.subarray(at, at + fieldLen));
          at += fieldLen;
        }
        const frame = { tag: String.fromCharCode(payload[0]), fields };
        queue = queue
          .then(() => handle(frame))
          .catch((error: unknown) => {
            fail(error instanceof Error ? error : new Error(String(error)));
          });
      }
    });

    child.stdin.write(encodeFrame("C", [configJson]));
  });

  return { manifest: result };
}
