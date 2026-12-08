// cloudflareRunner plugin: explicit runners, one Miniflare
// instance per dev generation containing every configured
// bundle's Worker (so service bindings between bundles stay
// local), each Worker in its own workerd isolate. Modules are
// served shallowly on request through Miniflare's module
// fallback service: no dependency pre-bundling, stable module
// identity (the canonical jundle module id), and a changed
// module is a new version in the new generation's instance
// while in-flight requests finish on the old one.
//
// The dev server serves modules/publicDir before the runner:
// dispatch to a runner from a configureServer after-handler,
// as with nodeRunner, so jundle-internal URLs and publicDir
// files take precedence over Workers Assets and the Worker.
// There is deliberately no runner.import();
// runner.fetch(entry, request) is the dispatch surface, plus
// scheduled()/email() for manually dispatching those
// handlers in dev.
//
// Workers Assets routing is applied host-side per dispatched
// bundle (see assets.ts): Miniflare only routes assets on
// dispatchFetch, which targets the first Worker in an
// instance. Service-binding fetches to a Worker with assets
// are routed by Miniflare itself.
//
// Trigger ownership: only the current generation's
// default-entry instance runs cron/queue triggers.
// Alternate-entry instances are created without them, and a
// superseded default instance's synthetic main gates its
// scheduled handler (dropped) and queue handler (batches
// forwarded back through an internal producer binding so
// the current instance consumes them) on a host ownership
// check. Retained instances otherwise stay alive for
// in-flight work, Durable Object alarms, and Workflows.
//
// Production: the plugin's buildEnd hook writes a generated
// `wrangler.json` into each cloudflare bundle's output
// directory (the input Wrangler config is never mutated):
// `main` points at the built entry chunk, `assets.directory`
// at the client bundle's output (see `assetsBundle`), and a
// named environment is flattened into the output config
// (Wrangler's normalization merges `env.<name>` and suffixes
// the Worker name), so preview/deploy use the output config
// as-is with no `--env`. It also writes the deploy redirect
// Wrangler itself defines for generated configs
// (`.wrangler/deploy/config.json` beside the input config,
// `{ "configPath": ... }` relative to the redirect file),
// so plain `wrangler dev` / `wrangler deploy` after a build
// run against the compiled output, as with the official
// Vite plugin. `previewCloudflare(config)` serves
// that built output in Miniflare; `deployCloudflare(config)`
// hands it to `wrangler deploy`, service-binding
// dependencies first.
//
// Inspector: enabled by default on port 9229. Generations
// coexist as separate Miniflare instances, each with its own
// inspector proxy on an ephemeral port; a TCP proxy on the
// configured port forwards new connections to the current
// generation's instance, so the port survives edits (an
// already-connected DevTools session stays on its
// generation and reconnects to the new one). `/__debug` and
// `/__debug/<bundle>` on the dev server link to DevTools.
import { spawn, type ChildProcess } from "node:child_process";
import { randomUUID } from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import { builtinModules, createRequire } from "node:module";
import net from "node:net";
import path from "node:path";

import type {
  BuildManifest,
  BundleConfig,
  DevModuleService,
  DevServer,
  EntryConfig,
  JundleConfig,
  JundlePlugin,
  ModuleRunner,
  ResolutionConfig,
} from "jundle";
import {
  convertV4MiniflareOptions,
  Log,
  LogLevel,
  Miniflare,
  parseModuleFallbackRequest,
  type V4FetchHandler,
  type V4MiniflareOptions,
  type V4WorkerOptions,
} from "miniflare";
import {
  maybeStartOrUpdateRemoteProxySession,
  unstable_convertConfigBindingsToStartWorkerBindings,
  unstable_getMiniflareWorkerOptions,
  unstable_getVarsForDev,
  unstable_readConfig,
  unstable_resolveNamedTunnel,
  type Unstable_Config,
} from "wrangler";

import { resolveAssetsRequest, serveAssetFile, type AssetsRouting } from "./assets.ts";

export type CloudflareBundleOptions = {
  /**
   * Wrangler config for this bundle, relative to the jundle
   * root unless absolute. Defaults to the first of
   * `wrangler.jsonc`, `wrangler.json`, `wrangler.toml` in the
   * root; a bundle value of `true` is shorthand for the
   * default config.
   */
  configPath?: string;
  /** Named Wrangler environment (`env.<name>`) to run. */
  environment?: string;
  /**
   * Customize the normalized Wrangler config before it is
   * turned into Miniflare worker options. The prepared config
   * is cached until the Wrangler config or `.dev.vars`/`.env`
   * files change, so the customizer must be a pure function
   * of the config; mutate it or return a replacement.
   */
  config?: (config: Unstable_Config) => Unstable_Config | void | Promise<Unstable_Config | void>;
  /**
   * Where Miniflare persists local binding state (KV, R2, D1,
   * Durable Objects, queues). Defaults to `.wrangler/state`
   * beside the Wrangler config (the `v3` subdirectory is
   * appended, matching Wrangler); a string is a custom path
   * relative to the jundle root; `false` keeps state in
   * memory only. All bundles share one Miniflare instance, so
   * explicit values must agree across bundles.
   */
  persistState?: boolean | string;
  /**
   * Access remote bindings through a Wrangler remote proxy
   * session: per-binding `remote: true` in the Wrangler
   * config, plus bindings that only exist remotely (AI,
   * Vectorize with `remote: true`, ...). Defaults to true,
   * unless the Wrangler config sets `dev.remote: false`.
   * Starting the session requires Cloudflare auth
   * (CLOUDFLARE_API_TOKEN or `wrangler login`); missing auth
   * is a loud startup error, never a silent local stub.
   * `false` runs local simulators instead (like
   * `wrangler dev --local`); bindings with no local
   * simulator are then a loud error naming the binding.
   */
  remoteBindings?: boolean;
  /**
   * Expose the workerd inspector (Chrome DevTools protocol)
   * in dev. Enabled by default on port 9229 (host
   * 127.0.0.1); `{ port, host }` overrides, `false`
   * disables for this bundle. A TCP proxy on the configured
   * port follows the current generation, so edits do not
   * hang or move the inspector; `/__debug` on the dev
   * server links to DevTools. All bundles share one proxy,
   * so explicit port/host values must agree across bundles.
   * If the default port is already taken, dev continues
   * with a loud warning; an explicitly configured port
   * that cannot bind fails dev startup.
   */
  inspector?: boolean | { port?: number; host?: string };
  /**
   * Expose the dev server through a Cloudflare Tunnel when
   * dev starts: `true` for a Quick Tunnel (random
   * `*.trycloudflare.com` hostname, no account needed), a
   * string or `{ name }` for an existing named tunnel
   * (stable hostnames from its ingress rules; requires
   * Cloudflare auth). Runs the `cloudflared` binary from
   * `$CLOUDFLARED_PATH` or `PATH` — Wrangler's managed
   * download is not exported, so a missing binary is a loud
   * dev startup error naming the missing piece, never a
   * fake URL. The tunnel URL is logged when ready and
   * shown on `/__debug`. All bundles share one tunnel, so
   * values must agree across bundles.
   */
  tunnel?: boolean | string | { name?: string };
  /**
   * Miniflare observability (`unsafeObservability`): local
   * observability services for the Workers. Defaults to the
   * Wrangler config's `observability.enabled`. Worker
   * `console.*` output surfaces on the host console either
   * way (structured logs are re-printed at their level).
   */
  observability?: boolean;
  /**
   * Log requests reaching the Miniflare entry socket
   * (preview; dev dispatch bypasses the entry socket, so
   * this has no effect there). Defaults to false.
   */
  logRequests?: boolean;
  /**
   * Which bundle's output directory the generated output
   * config's `assets.directory` points at, when the
   * Wrangler config declares assets. Defaults to the
   * config's `clientBundle` (or a bundle named `browser`
   * when present): the built client is what Workers Assets
   * serves in production. A string names another bundle;
   * `false` keeps the configured assets directory (rebased
   * relative to the output config) for static asset dirs.
   * Dev always serves the configured directory.
   */
  assetsBundle?: string | false;
  /**
   * Name of a Miniflare `unsafeEvalBinding` for this bundle,
   * e.g. `"__JUNDLE_UNSAFE_EVAL_BINDING__"`. workerd forbids
   * `eval` (and `new Function`) in production, which some
   * development builds rely on (React's dev server renderer
   * probes it); Miniflare can expose an eval-capable
   * UnsafeEval object on `env` instead. When set, the plugin
   * passes the binding to Miniflare in dev and preview and,
   * in development mode only, defines `eval` as that
   * identifier in this bundle, binding the identifier from
   * `env` in modules that reference it (a bundle `define`
   * for `eval` still wins). Production builds keep the
   * native `eval` and never reference the binding, so
   * deployed output does not depend on it. `false` opts this
   * bundle out of a runner-level `unsafeEvalBinding`.
   */
  unsafeEvalBinding?: string | false;
};

export type CloudflareRunnerOptions = {
  /**
   * Bundles to run as Workers, keyed by bundle name. Each
   * bundle has its own Wrangler config and workerd isolate;
   * `true` selects the default Wrangler config in the root.
   */
  bundles: Record<string, boolean | CloudflareBundleOptions>;
  /**
   * Miniflare `unsafeEvalBinding` global name applied to
   * every bundle, e.g. `"__JUNDLE_UNSAFE_EVAL_BINDING__"`;
   * see the per-bundle option. A bundle's own
   * `unsafeEvalBinding` (including `false`) overrides this.
   */
  unsafeEvalBinding?: string;
};

/** Options for manually dispatching a scheduled handler in dev. */
export type CloudflareScheduledOptions = {
  /** Cron expression to report; defaults to the first configured trigger. */
  cron?: string;
  /** Scheduled time (ms epoch); defaults to now. */
  scheduledTime?: number;
};

/** A message for manually dispatching an email handler in dev. */
export type CloudflareEmailMessage = {
  from: string;
  to: string;
  /** Raw RFC 5322 message. */
  raw: string | Uint8Array | ReadableStream<Uint8Array>;
  headers?: HeadersInit;
};

/**
 * The runner registered for each cloudflare bundle: the
 * generic ModuleRunner fetch dispatch, plus manual
 * scheduled/email dispatch (the handlers Cloudflare invokes
 * from cron triggers and email routing, which have no HTTP
 * surface in dev).
 */
/** Options for manually dispatching a connect handler in dev. */
export type CloudflareConnectOptions = {
  /** Configured connect trigger port to select; defaults to the first. */
  port?: number;
  protocol?: "tcp" | "udp";
};

export type CloudflareModuleRunner = ModuleRunner & {
  scheduled(
    entry: string | EntryConfig,
    options?: CloudflareScheduledOptions,
  ): Promise<{ outcome: string; noRetry: boolean }>;
  email(entry: string | EntryConfig, message: CloudflareEmailMessage): Promise<void>;
  /**
   * Open a connection to the Worker's `connect` handler
   * (the Wrangler config's `connect` triggers), via
   * Miniflare's dispatchConnect. The returned socket is a
   * connected Node socket (TCP) or dgram socket (UDP). In
   * dev the triggers listen on ephemeral ports (generations
   * coexist, so the configured port cannot be bound by
   * every generation); the configured port listens in
   * preview and production.
   */
  connect(entry: string | EntryConfig, options?: CloudflareConnectOptions): Promise<net.Socket>;
};

type BundleOptions = CloudflareBundleOptions;

const bundleOptionKeys = new Set([
  "configPath",
  "environment",
  "config",
  "persistState",
  "remoteBindings",
  "inspector",
  "tunnel",
  "observability",
  "logRequests",
  "assetsBundle",
  "unsafeEvalBinding",
]);

function fail(message: string): never {
  throw new Error(`@jundle/cloudflare: ${message}`);
}

/**
 * The binding name becomes a global identifier in the Worker
 * (and the development `eval` define's replacement
 * expression), so it must be a plain identifier that is not
 * a reserved word and not `eval` itself.
 */
const reservedWords = new Set([
  "await",
  "break",
  "case",
  "catch",
  "class",
  "const",
  "continue",
  "debugger",
  "default",
  "delete",
  "do",
  "else",
  "eval",
  "export",
  "extends",
  "false",
  "finally",
  "for",
  "function",
  "if",
  "import",
  "in",
  "instanceof",
  "new",
  "null",
  "return",
  "super",
  "switch",
  "this",
  "throw",
  "true",
  "try",
  "typeof",
  "var",
  "void",
  "while",
  "with",
  "yield",
]);

function validateUnsafeEvalBinding(value: unknown, where: string): string {
  if (
    typeof value !== "string" ||
    !/^[A-Za-z_$][A-Za-z0-9_$]*$/.test(value) ||
    reservedWords.has(value)
  ) {
    fail(
      `unsafeEvalBinding ${where} must be a valid identifier name ` +
        `(e.g. "__JUNDLE_UNSAFE_EVAL_BINDING__"), got ${JSON.stringify(value)}`,
    );
  }
  return value;
}

function normalizeOptions(options: CloudflareRunnerOptions): Map<string, BundleOptions> {
  if (!options || typeof options !== "object" || !options.bundles) {
    fail("cloudflareRunner requires { bundles: { <bundle>: true | { ... } } }");
  }
  for (const key of Object.keys(options)) {
    if (key !== "bundles" && key !== "unsafeEvalBinding") {
      fail(`unknown cloudflareRunner option "${key}"`);
    }
  }
  const runnerEvalBinding =
    options.unsafeEvalBinding === undefined
      ? undefined
      : validateUnsafeEvalBinding(options.unsafeEvalBinding, "for cloudflareRunner");
  const entries = Object.entries(options.bundles);
  if (entries.length === 0) fail("cloudflareRunner requires at least one bundle");
  const normalized = new Map<string, BundleOptions>();
  for (const [bundle, value] of entries) {
    if (value === true) {
      normalized.set(bundle, { unsafeEvalBinding: runnerEvalBinding });
    } else if (value && typeof value === "object") {
      for (const key of Object.keys(value)) {
        if (!bundleOptionKeys.has(key)) {
          fail(`unknown option "${key}" for bundle "${bundle}"`);
        }
      }
      if (
        value.inspector !== undefined &&
        typeof value.inspector !== "boolean" &&
        (typeof value.inspector !== "object" || value.inspector === null)
      ) {
        fail(`inspector for bundle "${bundle}" must be a boolean or { port, host }`);
      }
      if (typeof value.inspector === "object" && value.inspector !== null) {
        for (const key of Object.keys(value.inspector)) {
          if (key !== "port" && key !== "host") {
            fail(`unknown inspector option "${key}" for bundle "${bundle}"`);
          }
        }
        const { port } = value.inspector;
        if (port !== undefined && (!Number.isInteger(port) || port < 0 || port > 65535)) {
          fail(`inspector port for bundle "${bundle}" must be an integer 0-65535`);
        }
      }
      if (value.tunnel !== undefined && typeof value.tunnel !== "boolean") {
        const name =
          typeof value.tunnel === "string"
            ? value.tunnel
            : typeof value.tunnel === "object" && value.tunnel !== null
              ? value.tunnel.name
              : undefined;
        if (typeof value.tunnel === "object" && value.tunnel !== null) {
          for (const key of Object.keys(value.tunnel)) {
            if (key !== "name") fail(`unknown tunnel option "${key}" for bundle "${bundle}"`);
          }
        }
        if (!name) {
          fail(
            `tunnel for bundle "${bundle}" must be true (Quick Tunnel), ` +
              "a named-tunnel name string, or { name }",
          );
        }
      }
      if (value.unsafeEvalBinding !== undefined && value.unsafeEvalBinding !== false) {
        validateUnsafeEvalBinding(value.unsafeEvalBinding, `for bundle "${bundle}"`);
      }
      normalized.set(bundle, {
        ...value,
        unsafeEvalBinding:
          value.unsafeEvalBinding === undefined ? runnerEvalBinding : value.unsafeEvalBinding,
      });
    } else {
      fail(`bundle "${bundle}" must be true or an options object`);
    }
  }
  return normalized;
}

/** Resolved unsafe-eval binding name for a bundle, if enabled. */
function unsafeEvalBindingName(options: BundleOptions): string | undefined {
  return typeof options.unsafeEvalBinding === "string" ? options.unsafeEvalBinding : undefined;
}

/** Wrangler config fields this plugin reads off the normalized config. */
type WranglerConfig = Unstable_Config & {
  name?: string;
  main?: string;
  compatibility_flags?: string[];
  configPath?: string;
  vars?: Record<string, unknown>;
  secrets?: unknown;
  account_id?: string;
  compliance_region?: string;
  dev?: { remote?: boolean };
  assets?: { directory?: string; binding?: string; [key: string]: unknown };
  upload_source_maps?: boolean;
  observability?: { enabled?: boolean };
  services?: { binding?: string; service?: string }[];
  durable_objects?: { bindings?: { script_name?: string }[] };
};

/** Bindings in start-worker form, as Wrangler converts the config. */
type StartWorkerBindings = ReturnType<typeof unstable_convertConfigBindingsToStartWorkerBindings>;

type DerivedWorkerOptions = {
  workerOptions: Record<string, unknown>;
  externalWorkers: V4WorkerOptions[];
};

type PreparedBundle = {
  bundle: string;
  options: BundleOptions;
  configPath: string;
  configDir: string;
  config: WranglerConfig;
  /**
   * Absolute path of the Wrangler `main` entry, absent for
   * an assets-only Worker (assets configured, no main).
   */
  main?: string;
  nodejsCompat: boolean;
  /** Config `upload_source_maps` (output config preserves it). */
  uploadSourceMaps?: boolean;
  /** Observability on: bundle option, else config `observability.enabled`. */
  observability: boolean;
  workerName: string;
  define: Record<string, string>;
  /** Assets routing derived from the config, if it declares assets. */
  assetsRouting?: AssetsRouting;
  /** Configured cron triggers (manual scheduled dispatch default). */
  cronTriggers: string[];
  bindings: StartWorkerBindings;
  remoteBindingsEnabled: boolean;
  /** Derived Miniflare options, cached per remote connection string. */
  derivedCache: Map<string, DerivedWorkerOptions>;
};

const defaultConfigNames = ["wrangler.jsonc", "wrangler.json", "wrangler.toml"];

function resolveConfigPath(root: string, bundle: string, options: BundleOptions): string {
  if (options.configPath) {
    const configPath = path.resolve(root, options.configPath);
    if (!fs.existsSync(configPath) || !fs.statSync(configPath).isFile()) {
      fail(
        `Wrangler config for bundle "${bundle}" does not exist: ${configPath} ` +
          `(configPath ${JSON.stringify(options.configPath)})`,
      );
    }
    return fs.realpathSync(configPath);
  }
  for (const name of defaultConfigNames) {
    const candidate = path.join(root, name);
    if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
      return fs.realpathSync(candidate);
    }
  }
  fail(
    `no Wrangler config for bundle "${bundle}": none of ` +
      `${defaultConfigNames.join(", ")} exists in ${root}; ` +
      "set configPath for this bundle",
  );
}

/**
 * Prepared-bundle cache, one per plugin instance. The config
 * hook runs on every generation and instance creation needs
 * the same prepared config; re-reading through Wrangler each
 * time would repeat its warnings on every edit. Entries are
 * keyed by bundle and invalidated by the mtime/size of the
 * Wrangler config and the `.dev.vars`/`.env` files beside it.
 */
type PreparedCache = Map<string, { stamp: string; prepared: Promise<PreparedBundle> }>;

/** `.dev.vars`/`.env` file names Wrangler reads beside a config. */
function envFileNames(environment: string | undefined): string[] {
  return [
    ".dev.vars",
    ".env",
    ".env.local",
    ...(environment
      ? [`.dev.vars.${environment}`, `.env.${environment}`, `.env.${environment}.local`]
      : []),
  ];
}

function preparedStamp(configPath: string, environment: string | undefined): string {
  const configDir = path.dirname(configPath);
  const files = [
    configPath,
    ...envFileNames(environment).map((name) => path.join(configDir, name)),
  ];
  return files
    .map((file) => {
      try {
        const stat = fs.statSync(file);
        return `${file}:${stat.mtimeMs}:${stat.size}`;
      } catch {
        return `${file}:missing`;
      }
    })
    .join("\0");
}

async function prepareBundle(
  root: string,
  bundle: string,
  options: BundleOptions,
  cache: PreparedCache,
): Promise<PreparedBundle> {
  const configPath = resolveConfigPath(root, bundle, options);
  const stamp = preparedStamp(configPath, options.environment);
  const cached = cache.get(bundle);
  if (cached && cached.stamp === stamp) {
    const prepared = await cached.prepared;
    if (!prepared.main || fs.existsSync(prepared.main)) return prepared;
    cache.delete(bundle);
  }
  const prepared = prepareBundleUncached(bundle, options, configPath);
  cache.set(bundle, { stamp, prepared });
  try {
    return await prepared;
  } catch (error) {
    if (cache.get(bundle)?.prepared === prepared) cache.delete(bundle);
    throw error;
  }
}

/**
 * Read and normalize one bundle's Wrangler config: entry,
 * compatibility flags, defines, and the Miniflare worker
 * options Wrangler derives from it (bindings, KV/R2/D1/DO/
 * queue/service bindings, assets, cron triggers, ...).
 * Vars and secrets from `.dev.vars`/`.env` (and their
 * environment variants) are merged into the bindings.
 */
async function prepareBundleUncached(
  bundle: string,
  options: BundleOptions,
  configPath: string,
): Promise<PreparedBundle> {
  const configDir = path.dirname(configPath);
  let config: WranglerConfig;
  try {
    config = unstable_readConfig({
      config: configPath,
      env: options.environment,
    }) as WranglerConfig;
    if (options.config) {
      config = ((await options.config(config)) ?? config) as WranglerConfig;
    }
  } catch (error) {
    fail(
      `failed to read Wrangler config for bundle "${bundle}" (${configPath}` +
        `${options.environment ? `, environment "${options.environment}"` : ""}): ` +
        `${error instanceof Error ? error.message : String(error)}`,
    );
  }
  // Assets-only Workers (assets, no main) are supported:
  // Miniflare serves them from an empty script with the
  // assets routing has_user_worker: false, as Wrangler does.
  // Neither main nor assets is a loud config error.
  if (!config.main && !config.assets?.directory) {
    fail(
      `Wrangler config for bundle "${bundle}" (${configPath}) has no "main" ` +
        'and no "assets.directory"; a Worker needs one or the other',
    );
  }
  const main = config.main ? path.resolve(configDir, config.main) : undefined;
  if (main && (!fs.existsSync(main) || !fs.statSync(main).isFile())) {
    fail(
      `Wrangler "main" for bundle "${bundle}" does not exist: ${main} ` + `(from ${configPath})`,
    );
  }
  const nodejsCompat = (config.compatibility_flags ?? []).includes("nodejs_compat");
  let bindings: StartWorkerBindings;
  try {
    bindings = unstable_convertConfigBindingsToStartWorkerBindings(config as Unstable_Config);
  } catch (error) {
    fail(
      `failed to convert bindings for bundle "${bundle}" (${configPath}): ` +
        `${error instanceof Error ? error.message : String(error)}`,
    );
  }
  const prepared: PreparedBundle = {
    bundle,
    options,
    configPath,
    configDir,
    config,
    main,
    nodejsCompat,
    uploadSourceMaps: config.upload_source_maps,
    observability: options.observability ?? config.observability?.enabled ?? false,
    workerName: config.name ?? bundle,
    define: {},
    cronTriggers: [],
    bindings,
    remoteBindingsEnabled: options.remoteBindings ?? config.dev?.remote !== false,
    derivedCache: new Map(),
  };
  // Derive once without a remote connection: validates the
  // config through Wrangler and yields defines, cron
  // triggers, and the assets routing. Instance creation
  // re-derives with the remote proxy connection string when
  // a session is active.
  const derived = deriveWorkerOptions(prepared, undefined);
  prepared.define = derived.define;
  prepared.cronTriggers = (derived.workerOptions.cronTriggers as string[] | undefined) ?? [];
  const assets = derived.workerOptions.assets as
    | (AssetsRouting & { directory?: string })
    | undefined;
  if (assets?.directory) {
    prepared.assetsRouting = {
      directory: path.resolve(configDir, assets.directory),
      // Assets-only Workers have no user env to pollute, so
      // an unconfigured binding becomes an internal ASSETS
      // binding on the Worker itself instead of a helper.
      binding: assets.binding ?? (main ? undefined : "ASSETS"),
      routerConfig: assets.routerConfig,
      assetConfig: assets.assetConfig,
    };
  }
  return prepared;
}

/**
 * Miniflare worker options Wrangler derives from the config
 * (bindings, KV/R2/D1/DO/queue/service bindings, assets,
 * cron triggers, ...), with vars/secrets from
 * `.dev.vars`/`.env` merged in. Cached per remote proxy
 * connection string on the prepared bundle.
 */
function deriveWorkerOptions(
  prepared: PreparedBundle,
  remoteProxyConnectionString: string | undefined,
): DerivedWorkerOptions & { define: Record<string, string> } {
  const cacheKey = remoteProxyConnectionString ?? "";
  const cached = prepared.derivedCache.get(cacheKey);
  if (cached) return { ...cached, define: prepared.define };
  const { bundle, options, config, configPath } = prepared;
  let miniflareOptions: ReturnType<typeof unstable_getMiniflareWorkerOptions>;
  try {
    miniflareOptions = unstable_getMiniflareWorkerOptions(
      config as Unstable_Config,
      options.environment,
      remoteProxyConnectionString
        ? { remoteProxyConnectionString: remoteProxyConnectionString as never }
        : undefined,
    );
  } catch (error) {
    fail(
      `failed to derive Miniflare options for bundle "${bundle}" (${configPath}): ` +
        `${error instanceof Error ? error.message : String(error)}`,
    );
  }
  const workerOptions = { ...miniflareOptions.workerOptions } as Record<string, unknown>;
  // convertV4MiniflareOptions cannot convert module rules
  // without losing behavior. Module types are jundle's job in
  // dev (the transform pipeline emits JS for every module), so
  // Wrangler's rules are dropped rather than half-applied.
  delete workerOptions.modulesRules;
  // Vars/secrets: workerOptions.bindings already carries the
  // config vars merged with .dev.vars, but merge
  // unstable_getVarsForDev explicitly so .env files and
  // environment variants are honored exactly as Wrangler dev
  // honors them.
  try {
    const vars = unstable_getVarsForDev(
      configPath,
      undefined,
      config.vars as never,
      options.environment,
      true,
      config.secrets as never,
    );
    const bindings = { ...(workerOptions.bindings as Record<string, unknown>) };
    for (const [name, binding] of Object.entries(vars)) {
      bindings[name] = (binding as { value: unknown }).value;
    }
    workerOptions.bindings = bindings;
  } catch (error) {
    fail(
      `failed to load vars/secrets for bundle "${bundle}" (${configPath}): ` +
        `${error instanceof Error ? error.message : String(error)}`,
    );
  }
  const derived: DerivedWorkerOptions = {
    workerOptions,
    externalWorkers: miniflareOptions.externalWorkers ?? [],
  };
  prepared.derivedCache.set(cacheKey, derived);
  return { ...derived, define: miniflareOptions.define ?? {} };
}

/**
 * Binding types with no local simulator (Wrangler's
 * binding-local-support table): always remote, or remote
 * when configured `remote: true`. With remote bindings
 * disabled these cannot run at all, so they are a loud
 * error instead of a stub that throws on first use.
 */
const alwaysRemoteBindingTypes = new Set([
  "ai",
  "ai_search",
  "ai_search_namespace",
  "media",
  "vpc_service",
  "vpc_network",
  "agent_memory",
  "analytics",
  "k2",
]);
const remoteOnlyBindingTypes = new Set([
  "vectorize",
  "mtls_certificate",
  "dispatch_namespace",
  "realtimekit",
]);

function assertRemoteBindingsAvailable(prepared: PreparedBundle): void {
  if (prepared.remoteBindingsEnabled) return;
  const unavailable: string[] = [];
  for (const [name, binding] of Object.entries(prepared.bindings ?? {})) {
    const { type, remote } = binding as { type: string; remote?: boolean };
    if (
      alwaysRemoteBindingTypes.has(type) ||
      (remoteOnlyBindingTypes.has(type) && remote === true)
    ) {
      unavailable.push(`${name} (${type})`);
    }
  }
  if (unavailable.length > 0) {
    fail(
      `bundle "${prepared.bundle}" has bindings with no local simulator ` +
        `(${unavailable.join(", ")}) but remote bindings are disabled ` +
        `(remoteBindings: false or dev.remote: false in ${prepared.configPath}); ` +
        "enable remote bindings to access the deployed resources",
    );
  }
}

/**
 * Remote proxy sessions, one per bundle, shared across
 * generations and updated in place when the config's remote
 * bindings change (maybeStartOrUpdateRemoteProxySession).
 * A session starts only when the config actually has remote
 * bindings; missing auth throws loudly from Wrangler.
 */
type RemoteSessionData = Awaited<ReturnType<typeof maybeStartOrUpdateRemoteProxySession>>;

class RemoteSessions {
  private data = new Map<string, RemoteSessionData>();
  private queue: Promise<void> = Promise.resolve();

  connectionString(prepared: PreparedBundle): Promise<string | undefined> {
    const run = this.queue.then(() => this.connectionStringLocked(prepared));
    this.queue = run.then(
      () => {},
      () => {},
    );
    return run;
  }

  private async connectionStringLocked(prepared: PreparedBundle): Promise<string | undefined> {
    assertRemoteBindingsAvailable(prepared);
    if (!prepared.remoteBindingsEnabled) return undefined;
    let data: RemoteSessionData;
    try {
      data = await maybeStartOrUpdateRemoteProxySession(
        {
          name: prepared.workerName,
          bindings: prepared.bindings as never,
          complianceRegion: prepared.config.compliance_region as never,
          account_id: prepared.config.account_id,
        },
        this.data.get(prepared.bundle) ?? null,
      );
    } catch (error) {
      fail(
        `failed to start remote bindings session for bundle "${prepared.bundle}" ` +
          `(${prepared.configPath}): ` +
          `${error instanceof Error ? error.message : String(error)}`,
      );
    }
    this.data.set(prepared.bundle, data);
    return data?.session.remoteProxyConnectionString as string | undefined;
  }

  async close(): Promise<void> {
    const sessions = [...this.data.values()];
    this.data.clear();
    await Promise.all(sessions.map((data) => data?.session.dispose().catch(() => {})));
  }
}

const cloudflareExternal = /^cloudflare:/;
const nodeBuiltinExternal = new RegExp(
  `^(?:node:)?(?:${[...new Set(builtinModules.map((name) => name.replace(/^node:/, "")))]
    .sort((a, b) => b.length - a.length)
    .map((name) => name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
    .join("|")})(?:/.*)?$`,
);

/**
 * Merge Workerd resolution into a bundle (or environment)
 * resolution: `workerd`/`worker` conditions first, and
 * `cloudflare:*` (plus Node builtins under nodejs_compat)
 * external, supplied by the runtime. User conditions and
 * externals are preserved; `"..."` keeps the platform
 * defaults when the user did not specify their own.
 */
function mergeResolution(
  resolution: ResolutionConfig | undefined,
  nodejsCompat: boolean,
  platform: "node" | "neutral",
): ResolutionConfig {
  const conditions = ["workerd", "worker"];
  if (nodejsCompat && platform === "neutral") conditions.push("node");
  for (const condition of resolution?.conditions ?? ["..."]) {
    if (!conditions.includes(condition)) conditions.push(condition);
  }
  const externals: (string | RegExp)[] = [cloudflareExternal];
  if (nodejsCompat) externals.push(nodeBuiltinExternal);
  for (const external of resolution?.externals ?? ["..."]) {
    const duplicate = externals.some(
      (existing) =>
        existing === external ||
        (existing instanceof RegExp &&
          external instanceof RegExp &&
          existing.source === external.source &&
          existing.flags === external.flags),
    );
    if (!duplicate) externals.push(external);
  }
  return { ...resolution, conditions, externals };
}

function entryRequest(root: string, main: string): string {
  const relative = path.relative(root, main).split(path.sep).join("/");
  return relative.startsWith("../") ? relative : `./${relative}`;
}

/**
 * Config hook: for each configured bundle, read its Wrangler
 * config, add the config's `main` as a bundle entry if absent
 * (relative to the config directory, deduped), default and
 * validate the platform, merge Wrangler defines (bundle
 * defines win), and merge Workerd resolution. Runs on every
 * generation, so Wrangler config edits are picked up by the
 * next invalidation.
 */
async function applyConfig(
  bundles: Map<string, BundleOptions>,
  userConfig: JundleConfig,
  cache: PreparedCache,
): Promise<JundleConfig> {
  const unresolvedRoot = path.resolve(userConfig.root ?? process.cwd());
  const root = fs.existsSync(unresolvedRoot) ? fs.realpathSync(unresolvedRoot) : unresolvedRoot;
  const nextBundles: Record<string, BundleConfig> = { ...userConfig.bundles };
  for (const [bundle, options] of bundles) {
    const existing = nextBundles[bundle];
    if (!existing) {
      fail(
        `bundle "${bundle}" is configured for cloudflareRunner but does not exist ` +
          `in the jundle config (bundles: ${Object.keys(nextBundles).join(", ") || "none"})`,
      );
    }
    const prepared = await prepareBundle(root, bundle, options, cache);
    let platform = existing.platform;
    if (platform === "browser") {
      fail(
        `bundle "${bundle}" has platform "browser"; a Workers bundle must be ` +
          `"node" (with the nodejs_compat compatibility flag) or "neutral"`,
      );
    }
    if (platform === undefined) {
      platform = prepared.nodejsCompat ? "node" : "neutral";
    } else if (platform === "node" && !prepared.nodejsCompat) {
      fail(
        `bundle "${bundle}" has platform "node" but its Wrangler config ` +
          `(${prepared.configPath}) does not set the "nodejs_compat" ` +
          `compatibility flag; add the flag or use platform "neutral"`,
      );
    }
    const entries = [...(existing.entries ?? [])];
    if (prepared.main) {
      const mainRequest = entryRequest(root, prepared.main);
      const hasMain = entries.some((entry) => {
        const request = typeof entry === "string" ? entry : entry.request;
        if (!request.startsWith("./") && !request.startsWith("../")) return false;
        return path.resolve(root, request) === prepared.main;
      });
      if (!hasMain) entries.push(mainRequest);
    }
    // upload_source_maps needs maps on disk for wrangler to
    // upload: force external source maps for this bundle
    // (an explicit bundle sourceMaps: false/inline would
    // silently drop them at deploy time).
    const sourceMaps = prepared.uploadSourceMaps ? true : existing.sourceMaps;
    const graph = existing.graph ?? {};
    const environments = graph.environments
      ? Object.fromEntries(
          Object.entries(graph.environments).map(([name, resolution]) => [
            name,
            mergeResolution(resolution, prepared.nodejsCompat, platform),
          ]),
        )
      : undefined;
    // The unsafe-eval binding exists only inside Miniflare
    // (dev and preview). Define `eval` as the binding global
    // in development mode only, so production output keeps
    // the native `eval` and never references a binding that
    // deployed workerd does not provide. An explicit bundle
    // define for `eval` still wins.
    const evalBinding = unsafeEvalBindingName(options);
    nextBundles[bundle] = {
      ...existing,
      platform,
      entries,
      sourceMaps,
      define: {
        ...prepared.define,
        ...(evalBinding && userConfig.mode === "development" ? { eval: evalBinding } : {}),
        ...existing.define,
      },
      graph: {
        ...graph,
        resolution: mergeResolution(graph.resolution, prepared.nodejsCompat, platform),
        ...(environments ? { environments } : {}),
      },
    };
  }
  return { ...userConfig, bundles: nextBundles };
}

type Instance = {
  id: string;
  generation: number;
  miniflare: Miniflare;
  workerNames: Map<string, string>;
  prepared: Map<string, PreparedBundle>;
  /** Bundle -> internal assets helper Worker name (no configured binding). */
  assetsHelpers: Map<string, string>;
  /** Bundle -> cached ASSETS binding fetcher (host-side serving). */
  assetsFetchers: Map<string, Promise<{ fetch(request: Request): Promise<Response> }>>;
  /** This instance's inspector proxy port, when inspector is enabled. */
  inspectorPort?: number;
  /** When the instance became ready (inspector dispose race guard). */
  readyAt: number;
};

/**
 * Dispose a Miniflare instance. With the inspector proxy
 * enabled, disposing immediately after ready races
 * Miniflare's inspector WebSocket to workerd: the reset is
 * unhandled upstream and surfaces as an uncaught
 * ECONNRESET (probed: immediate dispose always, >=10ms
 * after ready never). Young inspector instances wait out a
 * bounded grace period before disposal.
 */
async function disposeMiniflare(
  miniflare: Miniflare,
  inspectorEnabled: boolean,
  readyAt: number,
): Promise<void> {
  if (inspectorEnabled) {
    const age = Date.now() - readyAt;
    if (age < 250) await new Promise((resolve) => setTimeout(resolve, 250 - age));
  }
  await miniflare.dispose();
}

function disposeInstance(instance: Instance): Promise<void> {
  return disposeMiniflare(
    instance.miniflare,
    instance.inspectorPort !== undefined,
    instance.readyAt,
  );
}

/** Instance-wide inspector settings resolved from bundle options. */
type InspectorSettings = {
  /** Bundles whose Workers get an inspector target. */
  enabled: Set<string>;
  port: number;
  host: string;
  /** Any bundle set `inspector` explicitly (bind failures are loud). */
  explicit: boolean;
};

function inspectorSettings(bundles: Map<string, BundleOptions>): InspectorSettings {
  const enabled = new Set<string>();
  let port: number | undefined;
  let host: string | undefined;
  let explicit = false;
  for (const [bundle, options] of bundles) {
    if (options.inspector !== undefined) explicit = true;
    if (options.inspector === false) continue;
    enabled.add(bundle);
    if (typeof options.inspector === "object") {
      if (options.inspector.port !== undefined) {
        if (port !== undefined && port !== options.inspector.port) {
          fail(
            `conflicting inspector ports (${port} and ${options.inspector.port}): ` +
              "all bundles share one inspector proxy, so explicit values must agree",
          );
        }
        port = options.inspector.port;
      }
      if (options.inspector.host !== undefined) {
        if (host !== undefined && host !== options.inspector.host) {
          fail(
            `conflicting inspector hosts (${host} and ${options.inspector.host}): ` +
              "all bundles share one inspector proxy, so explicit values must agree",
          );
        }
        host = options.inspector.host;
      }
    }
  }
  return { enabled, port: port ?? 9229, host: host ?? "127.0.0.1", explicit };
}

/**
 * Persistence is instance-wide in Miniflare even though it
 * is configured per bundle: explicit values must agree;
 * defaults defer to any explicit value.
 */
function persistPath(prepared: Map<string, PreparedBundle>, root: string): string | false {
  let persist: string | false | undefined;
  for (const [bundle, bundlePrepared] of prepared) {
    const { persistState } = bundlePrepared.options;
    if (persistState !== undefined) {
      const value =
        persistState === false
          ? false
          : persistState === true
            ? path.join(bundlePrepared.configDir, ".wrangler", "state")
            : path.resolve(root, persistState);
      if (persist !== undefined && persist !== value) {
        fail(
          `conflicting persistState for bundle "${bundle}": all bundles share ` +
            "one Miniflare instance, so explicit persistState values must agree",
        );
      }
      persist = value;
    }
  }
  if (persist === undefined) {
    const configDirs = new Set([...prepared.values()].map((p) => p.configDir));
    const base = configDirs.size === 1 ? [...configDirs][0] : root;
    persist = path.join(base, ".wrangler", "state");
  }
  return persist;
}

function escapeHtml(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

/** Instance-wide tunnel settings; all bundles share one tunnel. */
function tunnelSettings(
  bundles: Map<string, BundleOptions>,
): { bundle: string; name?: string } | undefined {
  let result: { bundle: string; name?: string } | undefined;
  for (const [bundle, options] of bundles) {
    if (!options.tunnel) continue;
    const name =
      typeof options.tunnel === "string"
        ? options.tunnel
        : typeof options.tunnel === "object"
          ? options.tunnel.name
          : undefined;
    if (result && result.name !== name) {
      fail(
        "conflicting tunnel settings across bundles: all bundles share " +
          "one dev-server tunnel, so values must agree",
      );
    }
    result ??= { bundle, name };
  }
  return result;
}

/** cloudflared binary from $CLOUDFLARED_PATH or PATH, if present. */
function resolveCloudflared(): string | undefined {
  const fromEnv = process.env.CLOUDFLARED_PATH;
  if (fromEnv) {
    try {
      fs.accessSync(fromEnv, fs.constants.X_OK);
      return fromEnv;
    } catch {
      fail(`CLOUDFLARED_PATH is set but not executable: ${fromEnv}`);
    }
  }
  const names = process.platform === "win32" ? ["cloudflared.exe", "cloudflared"] : ["cloudflared"];
  for (const dir of (process.env.PATH ?? "").split(path.delimiter)) {
    if (!dir) continue;
    for (const name of names) {
      const candidate = path.join(dir, name);
      try {
        fs.accessSync(candidate, fs.constants.X_OK);
        return candidate;
      } catch {
        // keep searching
      }
    }
  }
  return undefined;
}

/**
 * Structured worker logs re-printed on the host console at
 * their level. Installing the handler replaces workerd's
 * own printing, so this is what surfaces `console.*` from
 * Workers in dev and preview.
 */
function printStructuredLog(log: { level: string; message: string }): void {
  const method =
    log.level === "error"
      ? console.error
      : log.level === "warn"
        ? console.warn
        : log.level === "debug"
          ? console.debug
          : console.log;
  method(log.message);
}

const warnedAssetsDirs = new Set<string>();

/**
 * Host side of trigger ownership. The current generation's
 * default-entry instance is the owner; synthetic mains in
 * default-entry instances check ownership over loopback HTTP
 * before running scheduled/queue handlers, so a retained
 * superseded instance drops cron firings and forwards queue
 * batches instead of duplicating or consuming with stale
 * code. The server starts lazily on first use and closes
 * with the runners.
 */
class TriggerGate {
  private server: http.Server | null = null;
  private ready: Promise<string> | null = null;
  private token = randomUUID();
  private ownerId: string | null = null;
  private ownerGeneration = -1;
  private loggedForward = new Set<string>();

  setOwner(instanceId: string, generation: number): void {
    if (generation < this.ownerGeneration) return;
    this.ownerId = instanceId;
    this.ownerGeneration = generation;
  }

  /** Gate check URL prefix for one instance; append the kind. */
  async urlFor(instanceId: string): Promise<string> {
    if (!this.ready) {
      this.ready = new Promise<string>((resolve, reject) => {
        const server = http.createServer((request, response) => {
          const url = new URL(request.url ?? "/", "http://127.0.0.1");
          if (url.pathname !== `/${this.token}/owner`) {
            response.writeHead(404).end();
            return;
          }
          const instance = url.searchParams.get("instance");
          const owner = instance !== null && instance === this.ownerId;
          if (!owner && url.searchParams.get("kind") === "queue" && instance) {
            if (!this.loggedForward.has(instance)) {
              this.loggedForward.add(instance);
              console.warn(
                "@jundle/cloudflare: forwarding queue batches from a " +
                  "superseded generation to the current one",
              );
            }
          }
          response
            .writeHead(200, { "content-type": "application/json" })
            .end(JSON.stringify({ owner }));
        });
        server.on("error", reject);
        server.listen(0, "127.0.0.1", () => {
          const address = server.address();
          const port = typeof address === "object" && address ? address.port : 0;
          resolve(`http://127.0.0.1:${port}/${this.token}/owner`);
        });
        this.server = server;
      });
    }
    const base = await this.ready;
    return `${base}?instance=${encodeURIComponent(instanceId)}&kind=`;
  }

  close(): void {
    this.server?.close();
    this.server = null;
    this.ready = null;
  }
}

type SyntheticGate = {
  /** Ownership check URL prefix; absent when no gate applies. */
  url?: string;
  /** Gate scheduled (default-entry instances only). */
  gateScheduled: boolean;
  /** Queue name -> internal producer binding for forwarding. */
  queueForward: Record<string, string>;
};

/**
 * Synthetic main for one Worker: re-export every named export
 * (Durable Object, workflow, and RPC entrypoint classes) and
 * wrap the default export so scheduled/queue handlers honor
 * trigger ownership. Object defaults are proxied (handlers
 * bound to the original); class defaults (WorkerEntrypoint
 * subclasses) are subclassed with gated overrides only for
 * handlers the class actually defines. Fetch, email, tail,
 * and RPC methods pass through untouched.
 */
function syntheticMain(specifier: string, hasDefault: boolean, gate: SyntheticGate): string {
  const lines = [`export * from ${JSON.stringify(specifier)};`];
  if (!hasDefault) return `${lines.join("\n")}\n`;
  lines.push(
    `import __jundle_default from ${JSON.stringify(specifier)};`,
    `const __jundle_gate = ${JSON.stringify(gate)};`,
    `async function __jundle_isOwner(kind) {`,
    `  if (!__jundle_gate.url) return true;`,
    `  try {`,
    `    const response = await fetch(__jundle_gate.url + kind);`,
    `    if (!response.ok) return null;`,
    `    return (await response.json()).owner === true;`,
    `  } catch { return null; }`,
    `}`,
    `async function __jundle_queueGate(batch, env, run) {`,
    `  const owner = await __jundle_isOwner("queue");`,
    `  if (owner) return run();`,
    `  const forward = __jundle_gate.queueForward[batch.queue];`,
    `  if (owner === false && forward && env && env[forward]) {`,
    `    for (const message of batch.messages) {`,
    `      await env[forward].send(message.body, {`,
    `        delaySeconds: 1,`,
    `        contentType: message.contentType,`,
    `      });`,
    `      message.ack();`,
    `    }`,
    `    return;`,
    `  }`,
    `  for (const message of batch.messages) message.retry({ delaySeconds: 5 });`,
    `}`,
    `function __jundle_wrapObject(def) {`,
    `  return new Proxy(def, {`,
    `    get(target, prop) {`,
    `      const value = Reflect.get(target, prop, target);`,
    `      if (typeof value !== "function") return value;`,
    `      if (prop === "scheduled" && __jundle_gate.gateScheduled) {`,
    `        return async (...args) => {`,
    `          if ((await __jundle_isOwner("scheduled")) === false) return;`,
    `          return value.apply(target, args);`,
    `        };`,
    `      }`,
    `      if (prop === "queue") {`,
    `        return (batch, env, ctx) =>`,
    `          __jundle_queueGate(batch, env, () => value.call(target, batch, env, ctx));`,
    `      }`,
    `      return value.bind(target);`,
    `    },`,
    `  });`,
    `}`,
    `function __jundle_wrapClass(def) {`,
    `  class Wrapped extends def {}`,
    `  if (__jundle_gate.gateScheduled && typeof def.prototype.scheduled === "function") {`,
    `    Wrapped.prototype.scheduled = async function (...args) {`,
    `      if ((await __jundle_isOwner("scheduled")) === false) return;`,
    `      return def.prototype.scheduled.apply(this, args);`,
    `    };`,
    `  }`,
    `  if (typeof def.prototype.queue === "function") {`,
    `    Wrapped.prototype.queue = function (batch, env, ctx) {`,
    `      return __jundle_queueGate(batch, env ?? this.env, () =>`,
    `        def.prototype.queue.call(this, batch, env, ctx));`,
    `    };`,
    `  }`,
    `  return Wrapped;`,
    `}`,
    `export default typeof __jundle_default === "function"`,
    `  ? __jundle_wrapClass(__jundle_default)`,
    `  : __jundle_default && typeof __jundle_default === "object"`,
    `    ? __jundle_wrapObject(__jundle_default)`,
    `    : __jundle_default;`,
  );
  return `${lines.join("\n")}\n`;
}

/** Binding names already present in derived worker options. */
function existingBindingNames(workerOptions: Record<string, unknown>): Set<string> {
  const names = new Set<string>();
  for (const key of [
    "bindings",
    "kvNamespaces",
    "r2Buckets",
    "d1Databases",
    "durableObjects",
    "queueProducers",
    "serviceBindings",
    "workflows",
    "hyperdrives",
    "vectorize",
    "analyticsEngineDatasets",
    "ratelimits",
    "dispatchNamespaces",
    "mtlsCertificates",
    "secretsStoreSecrets",
    "workerLoaders",
    "textBlobBindings",
    "dataBlobBindings",
    "wasmBindings",
  ]) {
    const value = workerOptions[key];
    if (value && typeof value === "object") {
      for (const name of Object.keys(value)) names.add(name);
    }
  }
  const assets = workerOptions.assets as { binding?: string } | undefined;
  if (assets?.binding) names.add(assets.binding);
  const ai = workerOptions.ai as { binding?: string } | undefined;
  if (ai?.binding) names.add(ai.binding);
  return names;
}

/**
 * One Miniflare instance for a generation and entry selection
 * (bundle -> canonical entry id). Every bundle is a Worker in
 * the instance. Only the default-entry selection carries
 * cron/queue triggers; alternate-entry instances have them
 * stripped so they cannot duplicate the owner's.
 */
async function createInstance(
  service: DevModuleService,
  bundles: Map<string, BundleOptions>,
  generation: number,
  selection: Map<string, string>,
  isDefaultSelection: boolean,
  instanceId: string,
  cache: PreparedCache,
  remote: RemoteSessions,
  gate: TriggerGate,
): Promise<Instance> {
  const prepared = new Map<string, PreparedBundle>();
  for (const [bundle, options] of bundles) {
    prepared.set(bundle, await prepareBundle(service.root, bundle, options, cache));
  }
  const workerNames = new Map<string, string>();
  const nameOwners = new Map<string, string>();
  for (const [bundle, bundlePrepared] of prepared) {
    const owner = nameOwners.get(bundlePrepared.workerName);
    if (owner) {
      fail(
        `bundles "${owner}" and "${bundle}" both resolve to Worker name ` +
          `"${bundlePrepared.workerName}"; service bindings would be ambiguous. ` +
          'Give each Wrangler config a distinct "name"',
      );
    }
    nameOwners.set(bundlePrepared.workerName, bundle);
    workerNames.set(bundle, bundlePrepared.workerName);
  }

  const persist = persistPath(prepared, service.root);

  const workers: V4WorkerOptions[] = [];
  const assetsHelpers = new Map<string, string>();
  const connectionStrings = new Map<string, string | undefined>();
  const inspector = inspectorSettings(bundles);
  for (const [bundle, bundlePrepared] of prepared) {
    const entryId = selection.get(bundle);
    if (entryId === undefined) {
      fail(`internal error: no entry selected for bundle "${bundle}"`);
    }
    const connectionString = await remote.connectionString(bundlePrepared);
    connectionStrings.set(bundle, connectionString);
    const derived = deriveWorkerOptions(bundlePrepared, connectionString);
    const workerOptions = { ...derived.workerOptions };
    const routing = bundlePrepared.assetsRouting;
    if (routing) {
      if (!fs.existsSync(routing.directory) || !fs.statSync(routing.directory).isDirectory()) {
        // A missing assets directory (typically a client build
        // output that does not exist yet in dev) must not crash
        // the dev server. Miniflare tolerates it and the ASSETS
        // binding stays present (empty), matching Wrangler;
        // the directory is watched, so creating it starts a
        // new generation with the real manifest.
        const warnKey = `${bundle}\0${routing.directory}`;
        if (!warnedAssetsDirs.has(warnKey)) {
          warnedAssetsDirs.add(warnKey);
          console.warn(
            `@jundle/cloudflare: assets directory for bundle "${bundle}" does ` +
              `not exist (${routing.directory}); serving no assets until it is created`,
          );
        }
      }
      if (!routing.binding) {
        // No configured ASSETS binding: an internal helper
        // Worker carries one so host-side routing can serve
        // through Miniflare (_headers/ETag/range) without
        // adding a binding to the user's env.
        let helperName = `jundle-assets-${bundle.replace(/[^A-Za-z0-9_-]/g, "-")}`;
        for (let suffix = 2; nameOwners.has(helperName); suffix++) {
          helperName = `jundle-assets-${bundle.replace(/[^A-Za-z0-9_-]/g, "-")}-${suffix}`;
        }
        nameOwners.set(helperName, bundle);
        assetsHelpers.set(bundle, helperName);
        workers.push({
          name: helperName,
          modules: true,
          compatibilityDate: workerOptions.compatibilityDate,
          compatibilityFlags: workerOptions.compatibilityFlags,
          script: "export default { fetch(request, env) { return env.ASSETS.fetch(request); } };\n",
          assets: {
            directory: routing.directory,
            binding: "ASSETS",
            routerConfig: { has_user_worker: false },
            assetConfig: {
              html_handling: routing.assetConfig?.html_handling,
              not_found_handling: "none",
            },
          },
        } as V4WorkerOptions);
      }
    }
    // Connect triggers bind a real listening port in
    // workerd, but generations coexist: two instances with
    // the configured port cannot both bind it, and the new
    // generation would fail to start on the first edit.
    // Dev instances therefore use ephemeral connect ports;
    // dispatch goes through runner.connect(). The configured
    // port is honored in preview/deploy output. Warn once
    // so the missing external listener is not silent.
    const connectHandlers = workerOptions.connectHandlers as
      | { protocol: string; port: number }[]
      | undefined;
    if (connectHandlers && connectHandlers.length > 0) {
      const warnKey = `connect\0${bundle}`;
      if (!warnedAssetsDirs.has(warnKey)) {
        warnedAssetsDirs.add(warnKey);
        console.warn(
          `@jundle/cloudflare: connect triggers for bundle "${bundle}" use ` +
            "ephemeral ports in dev (generations coexist); dispatch with " +
            "runner.connect() — the configured port listens in preview/deploy",
        );
      }
      workerOptions.connectHandlers = connectHandlers.map((handler) => ({
        ...handler,
        port: 0,
      }));
    }
    const cronTriggers = (workerOptions.cronTriggers as string[] | undefined) ?? [];
    const queueConsumers =
      (workerOptions.queueConsumers as Record<string, unknown> | undefined) ?? {};
    const queueForward: Record<string, string> = {};
    if (!isDefaultSelection) {
      workerOptions.cronTriggers = [];
      workerOptions.queueConsumers = {};
    } else if (Object.keys(queueConsumers).length > 0) {
      // Internal producer bindings the queue gate forwards
      // through when this instance is superseded.
      const taken = existingBindingNames(workerOptions);
      const producers: Record<string, unknown> = {
        ...(workerOptions.queueProducers as Record<string, unknown> | undefined),
      };
      for (const queue of Object.keys(queueConsumers)) {
        let binding = `__jundle_queue_forward_${queue.replace(/[^A-Za-z0-9_]/g, "_")}`;
        for (let suffix = 2; taken.has(binding); suffix++) {
          binding = `__jundle_queue_forward_${queue.replace(/[^A-Za-z0-9_]/g, "_")}_${suffix}`;
        }
        taken.add(binding);
        producers[binding] = { queueName: queue };
        queueForward[queue] = binding;
      }
      workerOptions.queueProducers = producers;
    }
    const needsGate =
      isDefaultSelection && (cronTriggers.length > 0 || Object.keys(queueConsumers).length > 0);
    let script: string;
    if (!bundlePrepared.main) {
      // Assets-only Worker: empty script; Miniflare's assets
      // routing (has_user_worker: false) serves everything,
      // including service-binding fetches. Host-side routing
      // uses the internal ASSETS binding.
      script = "export default {};\n";
      const assetsOptions = workerOptions.assets as Record<string, unknown> | undefined;
      if (assetsOptions && routing?.binding) assetsOptions.binding = routing.binding;
    } else {
      const entryModule = service.module(entryId, generation);
      const specifier = `/${encodeURIComponent(entryId)}`;
      script = syntheticMain(specifier, entryModule?.exports.includes("default") ?? false, {
        url: needsGate ? await gate.urlFor(instanceId) : undefined,
        gateScheduled: isDefaultSelection,
        queueForward,
      });
    }
    const evalBinding = unsafeEvalBindingName(bundlePrepared.options);
    if (evalBinding && existingBindingNames(workerOptions).has(evalBinding)) {
      fail(
        `unsafeEvalBinding "${evalBinding}" for bundle "${bundle}" collides ` +
          "with a binding of the same name in its Wrangler config; " +
          "rename one of them",
      );
    }
    workers.push({
      ...workerOptions,
      name: bundlePrepared.workerName,
      modules: true,
      script,
      unsafeUseModuleFallbackService: true,
      ...(evalBinding ? { unsafeEvalBinding: evalBinding } : {}),
      // Per-worker inspector proxy target; the instance gets
      // an ephemeral inspector port and the host TCP proxy
      // forwards the configured port to the current
      // generation. Connect handlers pass through in
      // workerOptions.connectHandlers (from the config's
      // `connect` triggers); the synthetic main's proxy
      // preserves the default export's connect handler.
      ...(inspector.enabled.has(bundle) ? { unsafeInspectorProxy: true } : {}),
    } as V4WorkerOptions);
  }
  // Workers Wrangler expects to exist outside this config
  // (e.g. a Durable Object class in another script). A bundle
  // in this instance with the same name wins: it is the local
  // implementation of that Worker.
  for (const bundlePrepared of prepared.values()) {
    const derived = deriveWorkerOptions(
      bundlePrepared,
      connectionStrings.get(bundlePrepared.bundle),
    );
    for (const external of derived.externalWorkers) {
      if (!external.name || nameOwners.has(external.name)) continue;
      nameOwners.set(external.name, bundlePrepared.bundle);
      const externalOptions = { ...external } as Record<string, unknown>;
      delete externalOptions.modulesRules;
      if (!isDefaultSelection) {
        externalOptions.cronTriggers = [];
        externalOptions.queueConsumers = {};
      }
      workers.push(externalOptions as V4WorkerOptions);
    }
  }

  const logRequests = [...bundles.values()].some((options) => options.logRequests);
  const miniflare = new Miniflare(
    convertV4MiniflareOptions({
      workers,
      // Miniflare's Request/Response types are its bundled
      // undici/workers types; the fallback handler only reads
      // the request through parseModuleFallbackRequest and
      // returns a JSON Response, so the boundary cast is safe.
      unsafeModuleFallbackService: ((request: Request) =>
        serveFallbackModule(service, generation, request)) as unknown as V4FetchHandler,
      // Ephemeral per-instance inspector port; the host TCP
      // proxy owns the configured port across generations.
      ...(inspector.enabled.size > 0 ? { inspectorPort: 0 } : {}),
      unsafeObservability: [...prepared.values()].some((p) => p.observability),
      handleStructuredLogs: printStructuredLog,
      ...(logRequests ? { logRequests: true, log: new Log(LogLevel.INFO) } : {}),
      ...(persist === false ? {} : { resourcePersistencePath: path.join(persist, "v3") }),
    } as V4MiniflareOptions),
  );
  let inspectorPort: number | undefined;
  try {
    await miniflare.ready;
    if (inspector.enabled.size > 0) {
      inspectorPort = Number((await miniflare.getInspectorURL()).port);
    }
  } catch (error) {
    await disposeMiniflare(miniflare, inspector.enabled.size > 0, Date.now()).catch(() => {});
    fail(
      `Miniflare failed to start for generation ${generation} ` +
        `(bundles: ${[...bundles.keys()].join(", ")}): ` +
        `${error instanceof Error ? error.message : String(error)}`,
    );
  }
  return {
    id: instanceId,
    generation,
    miniflare,
    workerNames,
    prepared,
    assetsHelpers,
    assetsFetchers: new Map(),
    inspectorPort,
    readyAt: Date.now(),
  };
}

/**
 * Module fallback: workerd asks for a module by the specifier
 * the importing module used. Transformed code imports other
 * modules by `/<encodeURIComponent(canonical id)>`, so the
 * canonical id (bundle + environment + root-relative file) is
 * the module's stable identity in the isolate; the response
 * name must match the requested specifier. Serving is shallow:
 * exactly one module is transformed per fallback request.
 */
async function serveFallbackModule(
  service: DevModuleService,
  generation: number,
  request: Request,
): Promise<Response> {
  const parsed = await parseModuleFallbackRequest(request as never);
  if (!parsed) {
    console.error("@jundle/cloudflare: malformed module fallback request");
    return new Response("malformed module fallback request", { status: 400 });
  }
  const name = parsed.specifier.replace(/^\//, "");
  let id: string;
  try {
    id = decodeURIComponent(name);
  } catch {
    id = name;
  }
  if (id === "jundle:empty") {
    return Response.json({ name, esModule: "export {};\n" });
  }
  let mod = service.module(id, generation);
  if (!mod || mod.kind === "external") {
    // A non-literal dynamic import reaches the fallback with
    // the raw specifier instead of a canonical id: resolve it
    // from the referrer module, as the node runner does.
    const referrer = parsed.referrer?.replace(/^\//, "");
    let referrerId: string | undefined;
    try {
      referrerId = referrer ? decodeURIComponent(referrer) : undefined;
    } catch {
      referrerId = referrer;
    }
    const referrerModule = referrerId ? service.module(referrerId, generation) : undefined;
    const rawSpecifier = parsed.rawSpecifier ?? id;
    if (referrerModule?.bundle && !rawSpecifier.startsWith("cloudflare:")) {
      try {
        const resolved = await service.resolve(
          referrerModule.bundle,
          referrerModule.environment ?? undefined,
          rawSpecifier,
          referrerId as string,
          generation,
        );
        if (!resolved.external) {
          id = resolved.id;
          mod = service.module(id, generation);
        }
      } catch {
        // fall through to the loud 404 below
      }
    }
  }
  if (!mod || mod.kind === "external") {
    console.error(
      `@jundle/cloudflare: workerd requested unknown module ` +
        `${JSON.stringify(parsed.specifier)} (rawSpecifier ` +
        `${JSON.stringify(parsed.rawSpecifier)}, referrer ` +
        `${JSON.stringify(parsed.referrer)}) in generation ${generation}`,
    );
    return new Response(`unknown module ${parsed.specifier}`, { status: 404 });
  }
  const code = await service.moduleCode(id, generation);
  let finalized = service.finalize(code, "runner", generation);
  // Canonical ids are not valid bare specifiers in workerd
  // (they would resolve relative to the referrer), so imports
  // use the absolute encoded form the fallback decodes above.
  // Externals already keep their exact specifier.
  for (const imp of code.imports) {
    if (imp.external) continue;
    finalized = finalized
      .split(JSON.stringify(imp.target))
      .join(JSON.stringify(`/${encodeURIComponent(imp.target)}`));
  }
  if (code.map) {
    const encoded = Buffer.from(code.map).toString("base64");
    finalized += `\n//# sourceMappingURL=data:application/json;base64,${encoded}\n`;
  }
  return Response.json({ name, esModule: finalized });
}

class CloudflareRunners {
  private service: DevModuleService;
  private bundles: Map<string, BundleOptions>;
  private cache: PreparedCache;
  private remote = new RemoteSessions();
  private gate = new TriggerGate();
  private instances = new Map<string, Promise<Instance>>();
  /** Remembered entry overrides per generation, bundle -> canonical id. */
  private overrides = new Map<number, Map<string, string>>();
  /** Default entry selection per generation, bundle -> canonical id. */
  private defaultSelections = new Map<number, Promise<Map<string, string>>>();
  private disposedGenerations = new Set<number>();
  private selectionQueue: Promise<void> = Promise.resolve();
  private closed = false;
  /** Inspector TCP proxy server (configured port -> current generation). */
  private inspectorProxy: net.Server | null = null;
  private inspectorProxyPort: number | undefined;
  /** cloudflared child process, when a tunnel is configured. */
  private tunnelChild: ChildProcess | null = null;
  private tunnelUrl: string | undefined;

  constructor(
    service: DevModuleService,
    bundles: Map<string, BundleOptions>,
    cache: PreparedCache,
  ) {
    this.service = service;
    this.bundles = bundles;
    this.cache = cache;
    service.onDisposeGeneration((generation) => {
      this.disposedGenerations.add(generation);
      this.overrides.delete(generation);
      this.defaultSelections.delete(generation);
      for (const [key, instance] of this.instances) {
        if (!key.startsWith(`${generation}\0`)) continue;
        this.instances.delete(key);
        void instance.then((resolved) => disposeInstance(resolved)).catch(() => {});
      }
    });
    // Start the current generation's default instance eagerly
    // so cron triggers and queue consumers run without waiting
    // for a first fetch, and start each new generation's as it
    // becomes current (it becomes the trigger owner; the
    // superseded instance gates its handlers). Creation
    // failures are stored and thrown by the next fetch instead
    // of crashing dev.
    this.startDefaultInstance(service.generation);
    service.onUpdate((update) => {
      if (update.type !== "error") this.startDefaultInstance(service.generation);
    });
  }

  private startDefaultInstance(generation: number) {
    void this.instanceFor(generation, new Map(), true).catch((error) => {
      if (this.closed) return;
      console.error(
        `@jundle/cloudflare: failed to start Miniflare for generation ` +
          `${generation}: ${error instanceof Error ? error.message : String(error)}`,
      );
    });
  }

  private defaultSelection(generation: number): Promise<Map<string, string>> {
    let selection = this.defaultSelections.get(generation);
    if (!selection) {
      selection = (async () => {
        const defaults = new Map<string, string>();
        for (const [bundle, options] of this.bundles) {
          const prepared = await prepareBundle(this.service.root, bundle, options, this.cache);
          // Assets-only bundles have no entry; "" is their
          // selection sentinel.
          defaults.set(
            bundle,
            prepared.main
              ? await this.service.entryId(
                  bundle,
                  undefined,
                  entryRequest(this.service.root, prepared.main),
                  generation,
                )
              : "",
          );
        }
        return defaults;
      })();
      this.defaultSelections.set(generation, selection);
    }
    return selection;
  }

  /**
   * The instance for a generation and entry selection. The
   * selection defaults to each bundle's Wrangler main;
   * `overrides` (the entry a dispatch named) replace the
   * remembered selection for that bundle in this generation,
   * so service bindings see the same entries the user
   * dispatched to. `forceDefault` ignores remembered
   * overrides (the trigger-owning instance).
   */
  private instanceFor(
    generation: number,
    overrides: Map<string, string>,
    forceDefault = false,
  ): Promise<Instance> {
    // Serialize selection mutation and instance creation so
    // concurrent fetches cannot create duplicate instances for
    // one selection. The queue waits only for the selection to
    // be computed, not for Miniflare to start.
    const run = this.selectionQueue.then(() =>
      this.instanceForLocked(generation, overrides, forceDefault),
    );
    this.selectionQueue = run.then(
      () => {},
      () => {},
    );
    return run.then(({ instance }) => instance);
  }

  private async instanceForLocked(
    generation: number,
    overrides: Map<string, string>,
    forceDefault: boolean,
  ): Promise<{ instance: Promise<Instance> }> {
    if (this.closed) fail("cloudflare runner is closed");
    if (this.disposedGenerations.has(generation)) {
      fail(`dev generation ${generation} is no longer available`);
    }
    const defaults = await this.defaultSelection(generation);
    // Closed/disposed while the selection computed: do not
    // start workerd for an instance nobody will own.
    if (this.closed) fail("cloudflare runner is closed");
    if (this.disposedGenerations.has(generation)) {
      fail(`dev generation ${generation} is no longer available`);
    }
    let remembered = this.overrides.get(generation);
    if (!remembered) {
      remembered = new Map();
      this.overrides.set(generation, remembered);
    }
    if (!forceDefault) {
      for (const [bundle, entryId] of overrides) remembered.set(bundle, entryId);
    }
    const selection = new Map(defaults);
    if (!forceDefault) {
      for (const [bundle, entryId] of remembered) selection.set(bundle, entryId);
    }
    const isDefaultSelection = [...defaults].every(
      ([bundle, entryId]) => selection.get(bundle) === entryId,
    );
    const key = `${generation}\0${JSON.stringify(
      [...selection.entries()].sort(([a], [b]) => a.localeCompare(b)),
    )}`;
    let instance = this.instances.get(key);
    if (!instance) {
      const instanceId = randomUUID();
      if (isDefaultSelection) this.gate.setOwner(instanceId, generation);
      instance = createInstance(
        this.service,
        this.bundles,
        generation,
        selection,
        isDefaultSelection,
        instanceId,
        this.cache,
        this.remote,
        this.gate,
      );
      this.instances.set(key, instance);
      if (this.closed) {
        // Closed while the selection was computing (dev
        // startup failure cleanup): dispose the instance
        // nobody will own instead of leaking workerd.
        this.instances.delete(key);
        void instance.then((resolved) => disposeInstance(resolved)).catch(() => {});
        fail("cloudflare runner is closed");
      }
    }
    return { instance };
  }

  /** ASSETS binding fetcher for host-side asset serving. */
  private assetsFetcher(
    instance: Instance,
    bundle: string,
  ): Promise<{ fetch(request: Request): Promise<Response> }> {
    let fetcher = instance.assetsFetchers.get(bundle);
    if (!fetcher) {
      const prepared = instance.prepared.get(bundle);
      const helper = instance.assetsHelpers.get(bundle);
      const workerName = helper ?? instance.workerNames.get(bundle);
      const binding = helper ? "ASSETS" : prepared?.assetsRouting?.binding;
      fetcher = (async () => {
        if (!workerName || !binding) {
          fail(`internal error: no assets binding for bundle "${bundle}"`);
        }
        const bindings = (await instance.miniflare.getBindings(workerName)) as Record<
          string,
          { fetch(request: Request): Promise<Response> }
        >;
        const bindingFetcher = bindings[binding];
        if (!bindingFetcher) {
          fail(
            `assets binding "${binding}" for bundle "${bundle}" is not available ` + "in Miniflare",
          );
        }
        return bindingFetcher;
      })();
      instance.assetsFetchers.set(bundle, fetcher);
    }
    return fetcher;
  }

  /**
   * Dev-server integration (plugin configureServer hook):
   * the inspector TCP proxy + `/__debug` pages, and the
   * tunnel when configured. Runs after createRunners.
   */
  async configureServer(server: DevServer): Promise<void> {
    const inspector = inspectorSettings(this.bundles);
    if (inspector.enabled.size > 0) {
      await this.startInspectorProxy(inspector);
    }
    server.use(async (request, next) => {
      const url = new URL(request.url);
      if (url.pathname !== "/__debug" && !url.pathname.startsWith("/__debug/")) {
        return next();
      }
      if (inspector.enabled.size === 0) {
        return new Response("inspector is disabled (inspector: false)", { status: 404 });
      }
      const bundle = url.pathname === "/__debug" ? undefined : url.pathname.slice(9);
      if (bundle !== undefined && !this.bundles.has(bundle)) {
        return new Response(`unknown bundle "${bundle}"`, { status: 404 });
      }
      if (bundle !== undefined && !inspector.enabled.has(bundle)) {
        return new Response(`inspector is disabled for bundle "${bundle}"`, { status: 404 });
      }
      const host = request.headers.get("host")?.split(":")[0] ?? inspector.host;
      const port = this.inspectorProxyPort ?? inspector.port;
      const rows: string[] = [];
      for (const name of bundle ? [bundle] : [...inspector.enabled]) {
        const options = this.bundles.get(name) as BundleOptions;
        const prepared = await prepareBundle(this.service.root, name, options, this.cache);
        const ws = `${host}:${port}/${prepared.workerName}`;
        const devtools =
          "https://devtools.devprod.cloudflare.dev/js_app" +
          `?theme=systemPreferred&debugger=true&ws=${encodeURIComponent(ws)}`;
        rows.push(
          `<li>${escapeHtml(name)} (${escapeHtml(prepared.workerName)}): ` +
            `<a href="${devtools}">DevTools</a> <code>ws://${escapeHtml(ws)}</code></li>`,
        );
      }
      const tunnel = this.tunnelUrl
        ? `<p>Tunnel: <a href="${escapeHtml(this.tunnelUrl)}">${escapeHtml(this.tunnelUrl)}</a></p>`
        : "";
      return new Response(
        `<!doctype html><title>jundle cloudflare debug</title>` +
          `<h1>Workers inspector</h1><ul>${rows.join("")}</ul>${tunnel}`,
        { headers: { "content-type": "text/html" } },
      );
    });
    const tunnel = tunnelSettings(this.bundles);
    if (tunnel) {
      const binary = resolveCloudflared();
      if (!binary) {
        fail(
          "tunnel is configured but the `cloudflared` binary was not found " +
            "($CLOUDFLARED_PATH or PATH); install it from " +
            "https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/downloads/ " +
            "or set CLOUDFLARED_PATH. Wrangler's managed cloudflared download " +
            "is not exported for reuse",
        );
      }
      void this.startTunnel(server, tunnel, binary);
    }
  }

  /**
   * TCP proxy on the configured inspector port forwarding
   * each new connection to the current generation's
   * Miniflare inspector proxy. Existing connections stay on
   * their generation; DevTools reconnects after an edit and
   * lands on the new one.
   */
  private async startInspectorProxy(inspector: InspectorSettings): Promise<void> {
    const proxy = net.createServer((socket) => {
      void (async () => {
        try {
          const instance = await this.instanceFor(this.service.generation, new Map(), true);
          if (!instance.inspectorPort) {
            socket.destroy();
            return;
          }
          const upstream = net.connect(instance.inspectorPort, "127.0.0.1");
          upstream.on("error", () => socket.destroy());
          socket.on("error", () => upstream.destroy());
          socket.pipe(upstream);
          upstream.pipe(socket);
        } catch (error) {
          console.error(
            `@jundle/cloudflare: inspector proxy connection failed: ` +
              `${error instanceof Error ? error.message : String(error)}`,
          );
          socket.destroy();
        }
      })();
    });
    try {
      await new Promise<void>((resolve, reject) => {
        proxy.once("error", reject);
        proxy.listen(inspector.port, inspector.host, () => resolve());
      });
    } catch (error) {
      if (inspector.explicit) {
        fail(
          `inspector proxy could not bind ${inspector.host}:${inspector.port}: ` +
            `${error instanceof Error ? error.message : String(error)}`,
        );
      }
      console.error(
        `@jundle/cloudflare: inspector port ${inspector.host}:${inspector.port} ` +
          `is unavailable (${error instanceof Error ? error.message : String(error)}); ` +
          "continuing without the inspector proxy. Set inspector: { port } " +
          "to choose another port or inspector: false to disable",
      );
      return;
    }
    proxy.on("error", (error) => {
      console.error(`@jundle/cloudflare: inspector proxy error: ${error.message}`);
    });
    const address = proxy.address();
    this.inspectorProxy = proxy;
    this.inspectorProxyPort =
      typeof address === "object" && address ? address.port : inspector.port;
  }

  /**
   * Start cloudflared once the dev server is listening
   * (server.url is set after configureServer hooks run).
   * Quick Tunnel URLs are parsed from cloudflared output;
   * named tunnels resolve through Wrangler (auth required)
   * and run with the issued token. Failures are loud on
   * the console; no URL is ever faked.
   */
  private async startTunnel(
    server: DevServer,
    tunnel: { bundle: string; name?: string },
    binary: string,
  ): Promise<void> {
    while (!server.url && !this.closed) {
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    if (this.closed || !server.url) return;
    const origin = new URL(server.url);
    let args: string[];
    let expectedUrl: string | undefined;
    if (tunnel.name) {
      try {
        const options = this.bundles.get(tunnel.bundle) as BundleOptions;
        const prepared = await prepareBundle(this.service.root, tunnel.bundle, options, this.cache);
        const resolved = await unstable_resolveNamedTunnel(tunnel.name, origin, {
          accountId: prepared.config.account_id,
          complianceRegion: prepared.config.compliance_region as never,
        });
        if (resolved.hostnames.length === 0) {
          fail(`named tunnel "${tunnel.name}" has no ingress hostname targeting ${origin.origin}`);
        }
        expectedUrl = `https://${resolved.hostnames[0]}`;
        args = ["tunnel", "--no-autoupdate", "run", "--token", resolved.token];
      } catch (error) {
        console.error(
          `@jundle/cloudflare: failed to start named tunnel "${tunnel.name}": ` +
            `${error instanceof Error ? error.message : String(error)} ` +
            "(named tunnels require Cloudflare auth: CLOUDFLARE_API_TOKEN or `wrangler login`)",
        );
        return;
      }
    } else {
      args = ["tunnel", "--no-autoupdate", "--url", origin.origin];
    }
    const child = spawn(binary, args, { stdio: ["ignore", "pipe", "pipe"] });
    this.tunnelChild = child;
    let output = "";
    let announced = false;
    const announce = (url: string) => {
      if (announced) return;
      announced = true;
      this.tunnelUrl = url;
      console.log(`@jundle/cloudflare: tunnel ready at ${url}`);
    };
    const onData = (chunk: Buffer) => {
      output = (output + chunk.toString()).slice(-8192);
      const match = /https:\/\/[a-z0-9-]+\.trycloudflare\.com/.exec(output);
      if (match) announce(match[0]);
      else if (
        expectedUrl &&
        /Registered tunnel connection|Connection .* registered/.test(output)
      ) {
        announce(expectedUrl);
      }
    };
    child.stdout?.on("data", onData);
    child.stderr?.on("data", onData);
    // Killing cloudflared on close can reset its pipes;
    // that is shutdown, not an uncaught error.
    child.stdout?.on("error", () => {});
    child.stderr?.on("error", () => {});
    child.on("error", (error) => {
      console.error(`@jundle/cloudflare: cloudflared failed to start: ${error.message}`);
    });
    child.on("exit", (code) => {
      if (this.tunnelChild === child) this.tunnelChild = null;
      if (!announced && !this.closed) {
        console.error(
          `@jundle/cloudflare: cloudflared exited with code ${code} before ` +
            `the tunnel was ready. Output:\n${output.trim()}`,
        );
      }
    });
    if (expectedUrl) {
      // Named tunnels may not print a registration line in
      // every version; announce once cloudflared has had a
      // moment to connect and is still running.
      setTimeout(() => {
        if (!this.closed && this.tunnelChild === child && child.exitCode === null) {
          announce(expectedUrl as string);
        }
      }, 3000).unref?.();
    }
  }

  runner(bundle: string): CloudflareModuleRunner {
    const dispatch = async (
      entry: string | EntryConfig,
      run: (instance: Instance, workerName: string) => Promise<Response>,
    ): Promise<Response> => {
      const pin = this.service.pinGeneration();
      try {
        const options = this.bundles.get(bundle) as BundleOptions;
        const prepared = await prepareBundle(this.service.root, bundle, options, this.cache);
        // Assets-only bundles have no entry to select; the
        // entry argument is ignored and assets routing (or
        // its 404) answers. Scheduled/email/connect dispatch
        // on such a bundle fails in Miniflare, loudly.
        const overrides = prepared.main
          ? new Map([
              [bundle, await this.service.entryId(bundle, undefined, entry, pin.generation)],
            ])
          : new Map<string, string>();
        const instance = await this.instanceFor(pin.generation, overrides);
        const workerName = instance.workerNames.get(bundle);
        if (!workerName) fail(`internal error: no Worker for bundle "${bundle}"`);
        const response = await run(instance, workerName);
        // Miniflare responses are cross-realm (its bundled
        // undici), so they fail `instanceof Response` in the
        // host. Always normalize to a host Response: body
        // responses stream through below; no-body responses
        // (HEAD, 204, 304 revalidation) must not be returned
        // raw or dev handlers see a non-Response. Null-body
        // statuses also cannot take a stream body in the
        // Response constructor.
        if (!response.body || [204, 205, 304].includes(response.status)) {
          await response.body?.cancel().catch(() => {});
          pin.release();
          return new Response(null, {
            status: response.status,
            statusText: response.statusText,
            headers: response.headers,
          });
        }
        // Hold the generation pin until the body drains so
        // the old instance is not disposed mid-stream.
        const reader = (response.body as ReadableStream<Uint8Array>).getReader();
        const body = new ReadableStream<Uint8Array>({
          async pull(controller) {
            try {
              const { done, value } = await reader.read();
              if (done) {
                controller.close();
                pin.release();
              } else {
                controller.enqueue(value);
              }
            } catch (error) {
              controller.error(error);
              pin.release();
            }
          },
          cancel(reason) {
            pin.release();
            return reader.cancel(reason);
          },
        });
        return new Response(body, {
          status: response.status,
          statusText: response.statusText,
          headers: response.headers,
        });
      } catch (error) {
        pin.release();
        throw error;
      }
    };
    return {
      bundle,
      fetch: (entry: string | EntryConfig, request: Request) =>
        dispatch(entry, async (instance, workerName) => {
          // Workers Assets routing for the dispatched bundle,
          // before the Worker where the config says so.
          const routing = instance.prepared.get(bundle)?.assetsRouting;
          if (routing) {
            const resolution = await resolveAssetsRequest(routing, request);
            if (resolution.kind === "response") return resolution.response;
            if (resolution.kind === "serve") {
              const fetcher = await this.assetsFetcher(instance, bundle);
              const url = new URL(request.url);
              const assetRequest = new Request(
                new URL(resolution.pathname + url.search, request.url),
                { method: request.method, headers: request.headers },
              );
              const response = await fetcher.fetch(assetRequest);
              if (response.status !== 404) return response;
              // Added after the instance's assets manifest
              // snapshot: serve from disk (_headers rules
              // apply from the next generation).
              await response.body?.cancel().catch(() => {});
              try {
                return serveAssetFile(resolution.file, request);
              } catch {
                return new Response(null, { status: 404 });
              }
            }
            if (!instance.prepared.get(bundle)?.main) {
              // Assets-only: no Worker to run on a miss;
              // not_found_handling applies, which the ASSETS
              // binding implements.
              const fetcher = await this.assetsFetcher(instance, bundle);
              return fetcher.fetch(request);
            }
          }
          const worker = (await instance.miniflare.getWorker(workerName)) as unknown as {
            fetch(request: Request): Promise<Response>;
          };
          return worker.fetch(request);
        }),
      scheduled: async (entry: string | EntryConfig, options: CloudflareScheduledOptions = {}) => {
        let result: { outcome: string; noRetry: boolean } | undefined;
        await dispatch(entry, async (instance, workerName) => {
          const worker = (await instance.miniflare.getWorker(workerName)) as unknown as {
            scheduled(options: {
              cron: string;
              scheduledTime: number;
            }): Promise<{ outcome: string; noRetry: boolean }>;
          };
          result = await worker.scheduled({
            cron: options.cron ?? instance.prepared.get(bundle)?.cronTriggers[0] ?? "* * * * *",
            scheduledTime: options.scheduledTime ?? Date.now(),
          });
          return new Response(null);
        });
        return result as { outcome: string; noRetry: boolean };
      },
      email: async (entry: string | EntryConfig, message: CloudflareEmailMessage) => {
        await dispatch(entry, async (instance, workerName) => {
          const worker = (await instance.miniflare.getWorker(workerName)) as unknown as {
            email(message: {
              from: string;
              to: string;
              raw: ReadableStream<Uint8Array>;
              headers: Headers;
            }): Promise<void>;
          };
          const raw =
            message.raw instanceof ReadableStream
              ? message.raw
              : new ReadableStream<Uint8Array>({
                  start(controller) {
                    controller.enqueue(
                      typeof message.raw === "string"
                        ? new TextEncoder().encode(message.raw)
                        : (message.raw as Uint8Array),
                    );
                    controller.close();
                  },
                });
          await worker.email({
            from: message.from,
            to: message.to,
            raw,
            headers: new Headers(message.headers),
          });
          return new Response(null);
        });
      },
      connect: async (entry: string | EntryConfig, options: CloudflareConnectOptions = {}) => {
        const pin = this.service.pinGeneration();
        try {
          const bundleOptions = this.bundles.get(bundle) as BundleOptions;
          const prepared = await prepareBundle(
            this.service.root,
            bundle,
            bundleOptions,
            this.cache,
          );
          if (!prepared.main) {
            fail(`bundle "${bundle}" is assets-only; it has no connect handler`);
          }
          const entryId = await this.service.entryId(bundle, undefined, entry, pin.generation);
          const instance = await this.instanceFor(pin.generation, new Map([[bundle, entryId]]));
          const workerName = instance.workerNames.get(bundle);
          if (!workerName) fail(`internal error: no Worker for bundle "${bundle}"`);
          // Dev connect triggers are ephemeral (see
          // createInstance); a configured port selects among
          // the config's triggers, and only the first is
          // dispatchable when several share the ephemeral
          // port — anything else is loud, not a wrong socket.
          const configured = (
            (prepared.config as { connect?: { protocol: string; port: number }[] }).connect ?? []
          ).filter((handler) => handler.protocol === (options.protocol ?? "tcp"));
          if (options.port !== undefined) {
            const index = configured.findIndex((handler) => handler.port === options.port);
            if (index === -1) {
              fail(
                `bundle "${bundle}" has no ${options.protocol ?? "tcp"} connect ` +
                  `trigger on port ${options.port} in its Wrangler config`,
              );
            }
            if (index > 0) {
              fail(
                `bundle "${bundle}" has multiple connect triggers; in dev they ` +
                  "share an ephemeral port per generation, so only the first " +
                  `(${configured[0].port}) is dispatchable via runner.connect()`,
              );
            }
          }
          const socket = (await instance.miniflare.dispatchConnect({
            workerName,
            protocol: options.protocol ?? "tcp",
          } as never)) as unknown as net.Socket;
          // Hold the generation pin until the socket closes
          // so its instance is not disposed mid-connection.
          socket.once("close", () => pin.release());
          socket.once("error", () => pin.release());
          return socket;
        } catch (error) {
          pin.release();
          throw error;
        }
      },
      // All bundle runners share the Miniflare instances, so
      // closing any one of them closes the shared state.
      close: async () => {
        if (this.closed) return;
        this.closed = true;
        await this.selectionQueue;
        const instances = [...this.instances.values()];
        this.instances.clear();
        this.overrides.clear();
        this.defaultSelections.clear();
        this.gate.close();
        this.inspectorProxy?.close();
        this.inspectorProxy = null;
        this.tunnelChild?.kill();
        this.tunnelChild = null;
        await Promise.all(
          instances.map((instance) =>
            instance.then((resolved) => disposeInstance(resolved)).catch(() => {}),
          ),
        );
        await this.remote.close();
      },
    };
  }
}

/** Plugin state preview/deploy recover from the config's plugin list. */
const cloudflareState = Symbol("jundle:cloudflare-state");

type CloudflareState = {
  bundles: Map<string, BundleOptions>;
  cache: PreparedCache;
};

function canonicalRoot(config: JundleConfig): string {
  const unresolved = path.resolve(config.root ?? process.cwd());
  return fs.existsSync(unresolved) ? fs.realpathSync(unresolved) : unresolved;
}

/** Bundle output directory, mirroring the core's default rule. */
function bundleOutDir(config: JundleConfig, bundle: string): string {
  const root = canonicalRoot(config);
  const outDir =
    config.bundles?.[bundle]?.outDir ?? path.join(config.output?.dir ?? "dist", bundle);
  return path.resolve(root, outDir);
}

function relativePosix(fromDir: string, to: string): string {
  const relative = path.relative(fromDir, to).split(path.sep).join("/");
  return relative.startsWith("../") || relative === ".." ? relative : `./${relative}`;
}

/**
 * Generated output `wrangler.json` per cloudflare bundle,
 * written by buildEnd into the bundle's output directory.
 * The input config is never mutated. A named environment
 * is flattened: Wrangler's normalization already merged
 * `env.<name>` into the top level (and suffixed the Worker
 * name), so the output config has no `env` block and
 * preview/deploy must not pass `--env`.
 */
async function writeOutputConfigs(
  bundles: Map<string, BundleOptions>,
  cache: PreparedCache,
  result: { manifest: BuildManifest },
  config: JundleConfig,
): Promise<void> {
  const root = canonicalRoot(config);
  const written: { bundle: string; prepared: PreparedBundle; outputConfigPath: string }[] = [];
  for (const [bundle, options] of bundles) {
    const manifestBundle = result.manifest.bundles[bundle];
    if (!manifestBundle) {
      fail(`bundle "${bundle}" is missing from the build manifest`);
    }
    const prepared = await prepareBundle(root, bundle, options, cache);
    const outputDir = path.resolve(root, manifestBundle.outDir);
    const output = JSON.parse(JSON.stringify(prepared.config)) as Record<string, unknown>;
    // Wrangler-internal normalization fields, the custom
    // build command (jundle already built), dev-only
    // settings, and the input tsconfig path do not belong
    // in the deployable output config.
    for (const key of [
      "configPath",
      "userConfigPath",
      "topLevelName",
      "definedEnvironments",
      "targetEnvironment",
      "build",
      "dev",
      "tsconfig",
      "env",
    ]) {
      delete output[key];
    }
    if (prepared.main) {
      const mainRelative = path.relative(root, prepared.main).split(path.sep).join("/");
      const entryChunks = manifestBundle.chunks.filter((chunk) => chunk.isEntry);
      const chunk =
        entryChunks.find((candidate) =>
          candidate.modules.some(
            (module) =>
              module === `${bundle}::${mainRelative}` || module.endsWith(`:${mainRelative}`),
          ),
        ) ?? (entryChunks.length === 1 ? entryChunks[0] : undefined);
      if (!chunk) {
        fail(
          `could not find the built entry chunk for bundle "${bundle}" ` +
            `(main ${prepared.main}); entry chunks: ` +
            entryChunks.map((candidate) => candidate.file).join(", "),
        );
      }
      output.main = relativePosix(outputDir, path.join(outputDir, chunk.file));
      if (prepared.uploadSourceMaps && !chunk.mapFile) {
        fail(
          `bundle "${bundle}" sets upload_source_maps but the built entry ` +
            `chunk ${chunk.file} has no source map`,
        );
      }
    } else {
      delete output.main;
    }
    // jundle already bundled: wrangler uploads the built
    // modules as-is, discovering chunk imports beside main.
    // find_additional_modules only collects files matching
    // `rules`, and renames them with a content hash unless
    // file names are preserved — either way the entry's
    // relative chunk imports would not resolve in workerd,
    // so the output config declares the built JS modules
    // explicitly. User rules for other module types are
    // kept; an existing ESModule rule is left alone.
    output.no_bundle = true;
    output.find_additional_modules = true;
    output.preserve_file_names = true;
    const rules = Array.isArray(output.rules) ? [...(output.rules as unknown[])] : [];
    const hasEsModuleRule = rules.some(
      (rule) =>
        rule !== null &&
        typeof rule === "object" &&
        (rule as Record<string, unknown>).type === "ESModule",
    );
    if (!hasEsModuleRule) {
      rules.push({ type: "ESModule", globs: ["**/*.js"] });
    }
    output.rules = rules;
    if (prepared.uploadSourceMaps !== undefined) {
      output.upload_source_maps = prepared.uploadSourceMaps;
    }
    const assets = output.assets as Record<string, unknown> | undefined;
    if (assets?.directory) {
      let directory: string;
      if (options.assetsBundle === false) {
        directory = path.resolve(prepared.configDir, assets.directory as string);
      } else {
        const assetsBundle =
          options.assetsBundle ??
          config.clientBundle ??
          (result.manifest.bundles.browser ? "browser" : undefined);
        if (assetsBundle && assetsBundle !== bundle) {
          const assetsManifest = result.manifest.bundles[assetsBundle];
          if (!assetsManifest) {
            fail(
              `assetsBundle "${assetsBundle}" for bundle "${bundle}" is not ` +
                "a bundle in the build manifest",
            );
          }
          directory = path.resolve(root, assetsManifest.outDir);
        } else {
          directory = path.resolve(prepared.configDir, assets.directory as string);
        }
      }
      output.assets = { ...assets, directory: relativePosix(outputDir, directory) };
    }
    // Rebase other path-valued fields from the input config
    // directory to the output config location.
    const site = output.site as Record<string, unknown> | undefined;
    if (site && typeof site.bucket === "string") {
      output.site = {
        ...site,
        bucket: relativePosix(outputDir, path.resolve(prepared.configDir, site.bucket)),
      };
    }
    for (const key of ["text_blobs", "data_blobs", "wasm_modules"]) {
      const blobs = output[key] as Record<string, unknown> | undefined;
      if (blobs && typeof blobs === "object") {
        output[key] = Object.fromEntries(
          Object.entries(blobs).map(([name, value]) => [
            name,
            typeof value === "string"
              ? relativePosix(outputDir, path.resolve(prepared.configDir, value))
              : value,
          ]),
        );
      }
    }
    // Prune Wrangler normalization defaults (empty binding
    // lists, default jsx factory, ...) so the generated
    // config stays readable and warning-free. Only
    // top-level containers are pruned; user values nested
    // inside vars/bindings are untouched.
    for (const [key, value] of Object.entries(output)) {
      if (Array.isArray(value) && value.length === 0) delete output[key];
      else if (
        value &&
        typeof value === "object" &&
        Object.values(value).every((nested) => Array.isArray(nested) && nested.length === 0)
      ) {
        delete output[key];
      }
    }
    if (output.jsx_factory === "React.createElement") delete output.jsx_factory;
    if (output.jsx_fragment === "React.Fragment") delete output.jsx_fragment;
    const pythonModules = output.python_modules as { exclude?: string[] } | undefined;
    if (
      pythonModules &&
      JSON.stringify(pythonModules) === JSON.stringify({ exclude: ["**/*.pyc"] })
    ) {
      delete output.python_modules;
    }
    fs.mkdirSync(outputDir, { recursive: true });
    const outputConfigPath = path.join(outputDir, "wrangler.json");
    fs.writeFileSync(outputConfigPath, `${JSON.stringify(output, null, 2)}\n`);
    written.push({ bundle, prepared, outputConfigPath });
  }
  writeDeployRedirects(written);
}

/** Config file names Wrangler discovers, in its search order. */
const wranglerDiscoveredNames = ["wrangler.json", "wrangler.jsonc", "wrangler.toml"];

const warnedRedirectDirs = new Set<string>();

function warnRedirectSkipped(key: string, message: string): void {
  if (warnedRedirectDirs.has(key)) return;
  warnedRedirectDirs.add(key);
  console.warn(`@jundle/cloudflare: ${message}`);
}

/**
 * Write `.wrangler/deploy/config.json` beside each input
 * Wrangler config, redirecting plain `wrangler dev` /
 * `wrangler deploy` (and `versions upload` / `pages deploy`)
 * to the generated output config — the mechanism Wrangler
 * defines for build tools that generate a config, and the
 * one the official Vite plugin uses. The redirect only
 * applies when it sits alongside the user config Wrangler
 * discovers in that directory, so there is one redirect per
 * config directory, claimed by the bundle whose config is
 * the discovered file (the entry Worker; auxiliary bundles
 * with custom config names in the same directory deploy via
 * `deployCloudflare` or `wrangler deploy -c <output>`). A
 * lone bundle with a custom config name still gets a
 * redirect, enabling plain `wrangler` from its config
 * directory. Runs on every buildEnd, watch rebuilds
 * included, so the redirect always names current output.
 */
function writeDeployRedirects(
  written: { bundle: string; prepared: PreparedBundle; outputConfigPath: string }[],
): void {
  const byConfigDir = new Map<string, typeof written>();
  for (const entry of written) {
    const group = byConfigDir.get(entry.prepared.configDir) ?? [];
    group.push(entry);
    byConfigDir.set(entry.prepared.configDir, group);
  }
  for (const [configDir, group] of byConfigDir) {
    const discovered = wranglerDiscoveredNames
      .map((name) => path.join(configDir, name))
      .find((candidate) => fs.existsSync(candidate) && fs.statSync(candidate).isFile());
    const discoveredReal = discovered ? fs.realpathSync(discovered) : undefined;
    const claimants = group.filter((entry) => entry.prepared.configPath === discoveredReal);
    let claimant: (typeof written)[number] | undefined;
    if (claimants.length > 1) {
      const outputs = new Set(claimants.map((entry) => entry.outputConfigPath));
      if (outputs.size > 1) {
        fail(
          `bundles ${claimants.map((entry) => `"${entry.bundle}"`).join(", ")} share the ` +
            `Wrangler config ${discoveredReal} but build different output configs; ` +
            "a single .wrangler/deploy/config.json redirect cannot name both — " +
            "give each bundle its own config directory, or deploy with deployCloudflare",
        );
      }
      claimant = claimants[0];
    } else if (claimants.length === 1) {
      claimant = claimants[0];
    } else if (!discovered && group.length === 1) {
      claimant = group[0];
    } else {
      warnRedirectSkipped(
        `${configDir}:${group.map((entry) => entry.bundle).join(",")}`,
        `no deploy redirect written in ${configDir}: ` +
          (discovered
            ? `plain wrangler there uses ${discovered}, which no cloudflare bundle builds`
            : `bundles ${group.map((entry) => `"${entry.bundle}"`).join(", ")} share the ` +
              "directory with custom config names, so plain wrangler cannot tell them apart") +
          "; deploy with deployCloudflare or `wrangler deploy -c <output wrangler.json>`",
      );
      continue;
    }
    const deployDir = path.join(configDir, ".wrangler", "deploy");
    fs.mkdirSync(deployDir, { recursive: true });
    fs.writeFileSync(
      path.join(deployDir, "config.json"),
      `${JSON.stringify(
        { configPath: relativePosix(deployDir, claimant.outputConfigPath) },
        null,
        2,
      )}\n`,
    );
  }
}

/**
 * Recover the cloudflareRunner state from a config and run
 * plugin config hooks (as build does) to resolve bundle
 * output directories. Preview/deploy take the same config
 * object the build took.
 */
/** Config as `defineConfig` returns it: object, promise, or factory. */
export type CloudflareConfigInput =
  | JundleConfig
  | Promise<JundleConfig>
  | (() => JundleConfig | Promise<JundleConfig>);

async function resolveCloudflareConfig(input: CloudflareConfigInput): Promise<{
  state: CloudflareState;
  resolved: JundleConfig;
  root: string;
}> {
  const config = await (typeof input === "function" ? input() : input);
  const pluginsOf = (cfg: JundleConfig) =>
    (cfg.plugins ?? []).filter(
      (plugin): plugin is JundlePlugin => typeof plugin === "object" && plugin !== null,
    );
  const plugin = pluginsOf(config).find(
    (candidate) => (candidate as Record<symbol, unknown>)[cloudflareState],
  );
  if (!plugin) {
    fail(
      "no cloudflareRunner plugin in the config; preview/deploy take the " +
        "same config object build() took, including cloudflareRunner(...)",
    );
  }
  const state = (plugin as Record<symbol, CloudflareState>)[cloudflareState];
  let resolved = config;
  const seen = new Set<JundlePlugin>();
  for (;;) {
    const next = pluginsOf(resolved).find((candidate) => !seen.has(candidate));
    if (!next) break;
    seen.add(next);
    resolved = (await next.config?.(resolved)) || resolved;
  }
  return { state, resolved, root: canonicalRoot(resolved) };
}

function outputConfigPath(config: JundleConfig, bundle: string): string {
  const configPath = path.join(bundleOutDir(config, bundle), "wrangler.json");
  if (!fs.existsSync(configPath)) {
    fail(
      `no generated output config for bundle "${bundle}" at ${configPath}; ` +
        "run build() with this config first",
    );
  }
  return configPath;
}

export type CloudflarePreviewOptions = {
  /** Bundle served at the preview URL. Defaults to the first configured. */
  bundle?: string;
  port?: number;
  host?: string;
  /**
   * Inspector for the preview instance. Enabled by default
   * on port 9229; `{ port, host }` overrides, `false`
   * disables.
   */
  inspector?: boolean | { port?: number; host?: string };
};

export type CloudflarePreview = {
  url: string;
  inspectorUrl?: string;
  close(): Promise<void>;
};

/**
 * Serve the built output (generated `wrangler.json` per
 * bundle, from a prior `build()` with the same config) in
 * Miniflare/workerd: every bundle is a Worker in one
 * instance so service bindings stay local, the primary
 * bundle answers at `url` with Workers Assets routing, and
 * the inspector is available unless disabled.
 */
export async function previewCloudflare(
  config: CloudflareConfigInput,
  options: CloudflarePreviewOptions = {},
): Promise<CloudflarePreview> {
  const { state, resolved, root } = await resolveCloudflareConfig(config);
  const bundleNames = [...state.bundles.keys()];
  const primary = options.bundle ?? bundleNames[0];
  if (!state.bundles.has(primary)) {
    fail(`preview bundle "${primary}" is not a cloudflareRunner bundle`);
  }
  const ordered = [primary, ...bundleNames.filter((name) => name !== primary)];
  const prepared = new Map<string, PreparedBundle>();
  for (const bundle of ordered) {
    prepared.set(
      bundle,
      await prepareBundle(root, bundle, state.bundles.get(bundle) as BundleOptions, state.cache),
    );
  }
  const inspectorEnabled = options.inspector !== false;
  const inspectorPort =
    typeof options.inspector === "object" ? (options.inspector.port ?? 9229) : 9229;
  const inspectorHost = typeof options.inspector === "object" ? options.inspector.host : undefined;
  const remote = new RemoteSessions();
  const workers: V4WorkerOptions[] = [];
  try {
    for (const bundle of ordered) {
      const bundlePrepared = prepared.get(bundle) as PreparedBundle;
      const configPath = outputConfigPath(resolved, bundle);
      const outputDir = path.dirname(configPath);
      let outputConfig: WranglerConfig;
      try {
        outputConfig = unstable_readConfig({ config: configPath }) as WranglerConfig;
      } catch (error) {
        fail(
          `failed to read generated output config for bundle "${bundle}" (${configPath}): ` +
            `${error instanceof Error ? error.message : String(error)}`,
        );
      }
      const connectionString = await remote.connectionString(bundlePrepared);
      let derived: ReturnType<typeof unstable_getMiniflareWorkerOptions>;
      try {
        derived = unstable_getMiniflareWorkerOptions(
          outputConfig as Unstable_Config,
          undefined,
          connectionString ? { remoteProxyConnectionString: connectionString as never } : undefined,
        );
      } catch (error) {
        fail(
          `failed to derive Miniflare options for preview bundle "${bundle}" (${configPath}): ` +
            `${error instanceof Error ? error.message : String(error)}`,
        );
      }
      const workerOptions = { ...derived.workerOptions } as Record<string, unknown>;
      delete workerOptions.modulesRules;
      // Vars/secrets from beside the input config, as in dev.
      try {
        const vars = unstable_getVarsForDev(
          bundlePrepared.configPath,
          undefined,
          bundlePrepared.config.vars as never,
          bundlePrepared.options.environment,
          true,
          bundlePrepared.config.secrets as never,
        );
        const bindings = { ...(workerOptions.bindings as Record<string, unknown>) };
        for (const [name, binding] of Object.entries(vars)) {
          bindings[name] = (binding as { value: unknown }).value;
        }
        workerOptions.bindings = bindings;
      } catch (error) {
        fail(
          `failed to load vars/secrets for preview bundle "${bundle}": ` +
            `${error instanceof Error ? error.message : String(error)}`,
        );
      }
      const assetsOptions = workerOptions.assets as Record<string, unknown> | undefined;
      if (!bundlePrepared.main && assetsOptions && !assetsOptions.binding) {
        assetsOptions.binding = "ASSETS";
      }
      const main = outputConfig.main ? path.resolve(outputDir, outputConfig.main) : undefined;
      // Preview is Miniflare, so the unsafe-eval binding is
      // available here exactly as in dev; a development-mode
      // build's `eval` define resolves against it, while a
      // production build never references it.
      const evalBinding = unsafeEvalBindingName(bundlePrepared.options);
      if (evalBinding && existingBindingNames(workerOptions).has(evalBinding)) {
        fail(
          `unsafeEvalBinding "${evalBinding}" for bundle "${bundle}" collides ` +
            "with a binding of the same name in its Wrangler config; " +
            "rename one of them",
        );
      }
      workers.push({
        ...workerOptions,
        name: bundlePrepared.workerName,
        modules: main ? builtModules(outputDir, main) : true,
        modulesRoot: outputDir,
        ...(main ? {} : { script: "export default {};\n" }),
        ...(inspectorEnabled ? { unsafeInspectorProxy: true } : {}),
        ...(evalBinding ? { unsafeEvalBinding: evalBinding } : {}),
      } as V4WorkerOptions);
    }
    const persist = persistPath(prepared, root);
    const logRequests = [...state.bundles.values()].some(
      (bundleOptions) => bundleOptions.logRequests,
    );
    const miniflare = new Miniflare(
      convertV4MiniflareOptions({
        workers,
        host: options.host ?? "127.0.0.1",
        port: options.port ?? 4173,
        ...(inspectorEnabled ? { inspectorPort, inspectorHost } : {}),
        unsafeObservability: [...prepared.values()].some((p) => p.observability),
        handleStructuredLogs: printStructuredLog,
        ...(logRequests ? { logRequests: true, log: new Log(LogLevel.INFO) } : {}),
        ...(persist === false ? {} : { resourcePersistencePath: path.join(persist, "v3") }),
      } as V4MiniflareOptions),
    );
    const readyAt = Date.now();
    try {
      const url = await miniflare.ready;
      const inspectorUrl = inspectorEnabled ? (await miniflare.getInspectorURL()).href : undefined;
      let closed = false;
      return {
        url: url.href.replace(/\/$/, ""),
        inspectorUrl,
        async close() {
          if (closed) return;
          closed = true;
          await disposeMiniflare(miniflare, inspectorEnabled, readyAt).catch(() => {});
          await remote.close();
        },
      };
    } catch (error) {
      await disposeMiniflare(miniflare, inspectorEnabled, readyAt).catch(() => {});
      throw error;
    }
  } catch (error) {
    await remote.close().catch(() => {});
    if (error instanceof Error && error.message.startsWith("@jundle/cloudflare:")) throw error;
    fail(`preview failed to start: ${error instanceof Error ? error.message : String(error)}`);
  }
}

/** Built JS/WASM modules in an output directory, entry first. */
function builtModules(
  outputDir: string,
  main: string,
): { type: "ESModule" | "CompiledWasm"; path: string }[] {
  const modules: { type: "ESModule" | "CompiledWasm"; path: string }[] = [];
  const walk = (dir: string) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(file);
      else if (/\.m?js$/.test(entry.name)) modules.push({ type: "ESModule", path: file });
      else if (entry.name.endsWith(".wasm")) {
        modules.push({ type: "CompiledWasm", path: file });
      }
    }
  };
  walk(outputDir);
  modules.sort((a, b) =>
    a.path === main ? -1 : b.path === main ? 1 : a.path.localeCompare(b.path),
  );
  if (!modules.some((module) => module.path === main)) {
    fail(`built entry chunk does not exist: ${main}; run build() first`);
  }
  return modules;
}

export type CloudflareDeployOptions = {
  /** Pass `--dry-run` to wrangler: compile and check, upload nothing. */
  dryRun?: boolean;
  /** Extra arguments appended to every `wrangler deploy` invocation. */
  args?: string[];
};

export type CloudflareDeployResult = {
  bundle: string;
  workerName: string;
  configPath: string;
  command: string[];
  stdout: string;
  stderr: string;
};

/**
 * Deploy the built output: `wrangler deploy --config
 * <output wrangler.json>` per bundle, service-binding (and
 * Durable Object script) dependencies first so bindings
 * resolve against already-deployed Workers. The wrangler
 * binary is resolved from the project root (peer
 * dependency); missing wrangler is a loud error. Output is
 * echoed to the host console and returned per bundle.
 */
export async function deployCloudflare(
  config: CloudflareConfigInput,
  options: CloudflareDeployOptions = {},
): Promise<CloudflareDeployResult[]> {
  const { state, resolved, root } = await resolveCloudflareConfig(config);
  const wranglerBin = resolveWranglerBin(root);
  type Target = {
    bundle: string;
    workerName: string;
    configPath: string;
    dependencies: Set<string>;
  };
  const targets = new Map<string, Target>();
  const workerToBundle = new Map<string, string>();
  for (const [bundle, bundleOptions] of state.bundles) {
    const prepared = await prepareBundle(root, bundle, bundleOptions, state.cache);
    targets.set(bundle, {
      bundle,
      workerName: prepared.workerName,
      configPath: outputConfigPath(resolved, bundle),
      dependencies: new Set(),
    });
    workerToBundle.set(prepared.workerName, bundle);
  }
  for (const [bundle, bundleOptions] of state.bundles) {
    const prepared = await prepareBundle(root, bundle, bundleOptions, state.cache);
    const target = targets.get(bundle) as Target;
    const services = prepared.config.services ?? [];
    const scriptNames = (prepared.config.durable_objects?.bindings ?? [])
      .map((binding) => binding.script_name)
      .filter((name): name is string => Boolean(name));
    for (const dependencyName of [
      ...services.map((service) => service.service).filter(Boolean),
      ...scriptNames,
    ] as string[]) {
      const dependency = workerToBundle.get(dependencyName);
      if (dependency && dependency !== bundle) target.dependencies.add(dependency);
    }
  }
  // Dependencies first; a cycle is a loud error, not an
  // arbitrary order.
  const ordered: Target[] = [];
  const visiting = new Set<string>();
  const visited = new Set<string>();
  const visit = (bundle: string, trail: string[]) => {
    if (visited.has(bundle)) return;
    if (visiting.has(bundle)) {
      fail(`service-binding dependency cycle: ${[...trail, bundle].join(" -> ")}`);
    }
    visiting.add(bundle);
    const target = targets.get(bundle) as Target;
    for (const dependency of target.dependencies) visit(dependency, [...trail, bundle]);
    visiting.delete(bundle);
    visited.add(bundle);
    ordered.push(target);
  };
  for (const bundle of targets.keys()) visit(bundle, []);

  const results: CloudflareDeployResult[] = [];
  for (const target of ordered) {
    const command = [
      process.execPath,
      wranglerBin,
      "deploy",
      "--config",
      target.configPath,
      ...(options.dryRun ? ["--dry-run"] : []),
      ...(options.args ?? []),
    ];
    const { stdout, stderr, code } = await runCommand(command, root);
    if (stdout) process.stdout.write(stdout);
    if (stderr) process.stderr.write(stderr);
    if (code !== 0) {
      fail(
        `wrangler deploy for bundle "${target.bundle}" (${target.workerName}) ` +
          `exited with code ${code}: ${command.join(" ")}`,
      );
    }
    results.push({ ...target, command, stdout, stderr });
  }
  return results;
}

/** Wrangler bin resolved from the project root (peer dependency). */
function resolveWranglerBin(root: string): string {
  try {
    const require = createRequire(path.join(root, "package.json"));
    const packageJson = require.resolve("wrangler/package.json");
    const bin = path.join(path.dirname(packageJson), "bin", "wrangler.js");
    if (fs.existsSync(bin)) return bin;
  } catch {
    // fall through to the direct path check
  }
  const direct = path.join(root, "node_modules", "wrangler", "bin", "wrangler.js");
  if (fs.existsSync(direct)) return direct;
  fail(
    `wrangler is not installed in the project root (${root}); ` +
      "@jundle/cloudflare declares wrangler as a peer dependency — " +
      "install it (e.g. `pnpm add -D wrangler`) to deploy",
  );
}

function runCommand(
  command: string[],
  cwd: string,
): Promise<{ stdout: string; stderr: string; code: number | null }> {
  return new Promise((resolve, reject) => {
    const child = spawn(command[0], command.slice(1), {
      cwd,
      env: process.env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout?.on("data", (chunk: Buffer) => (stdout += chunk.toString()));
    child.stderr?.on("data", (chunk: Buffer) => (stderr += chunk.toString()));
    child.on("error", reject);
    child.on("exit", (code) => resolve({ stdout, stderr, code }));
  });
}

export function cloudflareRunner(options: CloudflareRunnerOptions): JundlePlugin {
  const bundles = normalizeOptions(options);
  const cache: PreparedCache = new Map();
  let runners: CloudflareRunners | undefined;
  // Miniflare exposes the unsafe-eval binding on `env` (an
  // UnsafeEval object), not as a global, so the development
  // `eval` define's target identifier needs a module-scope
  // binding: modules that reference it get one imported from
  // `cloudflare:workers`. The define fold runs in core before
  // plugin transforms, so the identifier is already present
  // in the content this hook sees. The hook is only installed
  // when a binding is configured and the mode is development
  // (see the config hook), so production builds and projects
  // without the option pay no per-module transform RPC for it.
  const evalBindings = new Map<string, string>();
  for (const [bundle, bundleOptions] of bundles) {
    const name = unsafeEvalBindingName(bundleOptions);
    if (name) evalBindings.set(bundle, name);
  }
  const evalTransform: NonNullable<JundlePlugin["transform"]> = (
    moduleType,
    content,
    _id,
    _environment,
    bundleName,
  ) => {
    const name = evalBindings.get(bundleName);
    if (!name || moduleType !== "module" || typeof content !== "string") return null;
    if (!new RegExp(`\\b${name}\\b`).test(content)) return null;
    if (content.includes("__jundle_unsafe_eval_env__")) return null;
    // A module that declares the name itself shadows the
    // binding; leave it alone.
    if (new RegExp(`\\b(?:const|let|var|function|class)\\s+${name}\\b`).test(content)) {
      return null;
    }
    const shim =
      `import { env as __jundle_unsafe_eval_env__ } from "cloudflare:workers"; ` +
      `const ${name} = __jundle_unsafe_eval_env__.${name} ` +
      `? (...args) => __jundle_unsafe_eval_env__.${name}.eval(...args) ` +
      `: globalThis.eval; `;
    return { content: shim + content, moduleType };
  };
  const plugin: JundlePlugin = {
    name: "jundle:cloudflare-runner",
    config: async (userConfig) => {
      const resolved = await applyConfig(bundles, userConfig, cache);
      if (evalBindings.size > 0 && userConfig.mode === "development") {
        plugin.transform = evalTransform;
      } else {
        delete plugin.transform;
      }
      return resolved;
    },
    buildEnd: (result, config) => writeOutputConfigs(bundles, cache, result, config),
    configureServer: async (server) => {
      if (!runners) {
        fail("configureServer ran before createRunners; no cloudflare runners exist");
      }
      await runners.configureServer(server);
    },
    // No resolve hook: cloudflare:* (and Node builtins under
    // nodejs_compat) are external through the configured
    // bundles' resolution regexes (mergeResolution), so core
    // resolution keeps its cache instead of round-tripping to
    // the host for every specifier. Importing cloudflare:*
    // from a bundle that is not a Workers bundle is a loud
    // resolution error, as it should be.
    watchFiles: async (config) => {
      const unresolvedRoot = path.resolve(config.root ?? process.cwd());
      const root = fs.existsSync(unresolvedRoot) ? fs.realpathSync(unresolvedRoot) : unresolvedRoot;
      const files: string[] = [];
      for (const [bundle, bundleOptions] of bundles) {
        let configPath: string;
        try {
          configPath = resolveConfigPath(root, bundle, bundleOptions);
        } catch {
          // No config yet: watch the default candidates (and
          // env files beside them) so creating one invalidates.
          for (const name of defaultConfigNames) files.push(path.join(root, name));
          for (const name of envFileNames(bundleOptions.environment)) {
            files.push(path.join(root, name));
          }
          continue;
        }
        files.push(configPath);
        const configDir = path.dirname(configPath);
        for (const name of envFileNames(bundleOptions.environment)) {
          files.push(path.join(configDir, name));
        }
        try {
          const prepared = await prepareBundle(root, bundle, bundleOptions, cache);
          const routing = prepared.assetsRouting;
          if (routing) {
            // Directory creation/deletion, plus the routing
            // files Miniflare snapshots into its manifest.
            // Asset content edits are read live; new files
            // serve through the host fallback.
            files.push(
              routing.directory,
              path.join(routing.directory, "_headers"),
              path.join(routing.directory, "_redirects"),
              path.join(routing.directory, ".assetsignore"),
            );
          }
        } catch {
          // Config errors surface through the config hook on
          // invalidation; the basic paths above stay watched
          // so fixing the config re-triggers.
        }
      }
      return { files };
    },
    createRunners(service) {
      for (const bundle of bundles.keys()) {
        if (!service.config.bundles?.[bundle]) {
          fail(
            `bundle "${bundle}" is configured for cloudflareRunner but does not ` +
              "exist in the jundle config",
          );
        }
      }
      runners = new CloudflareRunners(service, bundles, cache);
      const created = runners;
      return Object.fromEntries(
        [...bundles.keys()].map((bundle) => [bundle, created.runner(bundle)]),
      );
    },
  };
  (plugin as Record<symbol, CloudflareState>)[cloudflareState] = { bundles, cache };
  return plugin;
}

export default cloudflareRunner;
