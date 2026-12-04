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
async function serializeConfig(config: JundleConfig): Promise<string> {
  let resolved = config;
  const plugins = (resolved.plugins ?? []).filter(
    (plugin): plugin is JundlePlugin =>
      typeof plugin === "object" && plugin !== null,
  );
  for (const plugin of plugins) {
    resolved = (await plugin.config?.(resolved)) || resolved;
  }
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
  return JSON.stringify({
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
  const root = config.root ?? process.cwd();
  const plugins = (config.plugins ?? []).filter(
    (plugin): plugin is JundlePlugin =>
      typeof plugin === "object" && plugin !== null,
  );
  const builtinNames = new Set(["jundle:cjs-to-esm", "jundle:react"]);
  const resolvers = new Map<string, { id: number; factory: ResolverFactory }>();
  const resolversById = new Map<number, ResolverFactory>();
  let nextResolverId = 1;

  const configJson = await serializeConfig(config);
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

    const handle = (frame: Frame) => {
      const field = (i: number) => frame.fields[i]?.toString() ?? "";
      switch (frame.tag) {
        case "L": {
          try {
            respond(fs.readFileSync(path.resolve(root, field(0)), "utf8"));
          } catch {
            if (process.env.JUNDLE_DEBUG)
              console.error("loadFile miss:", field(0));
            respond(null);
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
          respond(runPluginHooks(field(0), field(1)));
          break;
        }
        case "R": {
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
          break;
        }
        case "S": {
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
            respond(`${moduleType}\t${path.relative(root, resolved.path)}`);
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

    // Plugin hooks are synchronous from the core's perspective;
    // async plugin hooks cannot cross this boundary yet.
    const runPluginHooks = (hook: string, payload: string): string | null => {
      const userPlugins = plugins.filter(
        (plugin) => !builtinNames.has(plugin.name),
      );
      if (hook === "resolve") {
        const args = JSON.parse(payload) as {
          request: string;
          importer?: string;
        };
        for (const plugin of userPlugins) {
          const pluginResult = plugin.resolve?.(
            args.request,
            args.importer || undefined,
          );
          if (pluginResult && !(pluginResult instanceof Promise)) {
            return JSON.stringify({
              ...pluginResult,
              id: pluginResult.external
                ? pluginResult.id
                : path.relative(root, pluginResult.id),
            });
          }
        }
        return null;
      }
      if (hook === "load") {
        const args = JSON.parse(payload) as { id: string; moduleType?: string };
        for (const plugin of userPlugins) {
          const pluginResult = plugin.load?.(
            path.resolve(root, args.id),
            args.moduleType as never,
          ) as unknown;
          if (pluginResult && !(pluginResult instanceof Promise)) {
            const load = pluginResult as {
              content: string | Uint8Array;
              moduleType: string;
            };
            return JSON.stringify({
              content:
                typeof load.content === "string"
                  ? load.content
                  : Buffer.from(load.content).toString(),
              moduleType: load.moduleType,
            });
          }
        }
        return null;
      }
      if (hook === "transform") {
        const nl = payload.indexOf("\n");
        const args = JSON.parse(payload.slice(0, nl)) as { id: string };
        let source = payload.slice(nl + 1);
        let changed = false;
        for (const plugin of userPlugins) {
          const transformSource = (
            plugin as {
              transformSource?: (path: string, source: string) => string | null;
            }
          ).transformSource;
          const pluginResult = transformSource?.(args.id, source);
          if (pluginResult != null && pluginResult !== source) {
            source = pluginResult;
            changed = true;
          }
        }
        return changed ? source : null;
      }
      if (hook === "moduleSideEffects") {
        const args = JSON.parse(payload) as { id: string };
        for (const plugin of userPlugins) {
          const pluginResult = plugin.moduleSideEffects?.(
            path.resolve(root, args.id),
          );
          if (
            pluginResult !== null &&
            pluginResult !== undefined &&
            !(pluginResult instanceof Promise)
          ) {
            return JSON.stringify(pluginResult);
          }
        }
        return null;
      }
      return null;
    };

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
        try {
          handle({ tag: String.fromCharCode(payload[0]), fields });
        } catch (error) {
          fail(error instanceof Error ? error : new Error(String(error)));
          return;
        }
      }
    });

    child.stdin.write(encodeFrame("C", [configJson]));
  });

  return { manifest: result };
}
