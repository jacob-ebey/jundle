// Public API types, matching jundle-js. Graph/chunk internals live
// in the Zig core; these are the shapes crossing the host boundary.
export type SourceFile = unknown;
export type ModuleKey = string;
export type ExportRef = { name: string | null; kind: string; local: string | null };
export type UnifiedGraph = unknown;

export type ResolutionConfig = {
  conditions?: string[];
  externals?: (string | RegExp)[];
  /**
   * Extensions probed, in order, for extensionless file requests.
   * Defaults to `[".js", ".json", ".node", ".css"]`.
   */
  extensions?: string[];
  /**
   * package.json fields consulted, in order, for a directory's
   * entry point. Defaults to `["browser", "module", "main"]`
   * on the browser platform and `["main"]` elsewhere.
   * Non-string field values are skipped as main fields; a
   * `browser` object map instead remaps modules on the
   * browser platform (bare keys from the importer's package
   * scope, relative keys against the owning package, `false`
   * for an empty module) and is ignored on other platforms.
   */
  mainFields?: string[];
  /**
   * Request aliases, matched before resolution. A key with a
   * trailing `$` matches the exact request only (e.g.
   * `"react-dom/client$": "react-dom/profiling"` rewrites
   * `react-dom/client` but leaves `react-dom` and
   * `react-dom/server` unchanged); any other key matches the
   * whole request or as a prefix at a `/` boundary. An exact
   * match wins over a prefix match regardless of key order;
   * within each kind, the first match in key order wins. A
   * relative target (`./...`) resolves against the root; a bare
   * target re-resolves as a specifier; `false` externalizes the
   * request.
   */
  alias?: Record<string, string | false>;
  /**
   * The resolution context(s) this scope belongs to, e.g.
   * "react-server", "react-client", or several at once
   * (`["react-server", "vue-server"]`) when one graph serves
   * multiple frameworks. Contexts are a set: matching is by
   * membership/intersection, duplicates are dropped, and an
   * empty array explicitly means no contexts. The root
   * graph's contexts come from the bundle's `resolution`; an
   * environment's from its own entry (inheriting the
   * bundle's when absent). Directives route modules between
   * contexts: a "use client" module imported from a graph
   * sharing no context with the client bundle's root graph
   * is built in a matching client-context subgraph, and vice
   * versa for "use server".
   */
  context?: string | string[];
};

export type GraphConfig = {
  environments?: Record<string, ResolutionConfig>;
  resolution?: ResolutionConfig;
};

export type EntryConfig = {
  request: string;
  environment?: string;
};

type Platform = "browser" | "neutral" | "node";

export type BundleConfig = {
  entries?: (EntryConfig | string)[];
  graph?: GraphConfig;
  platform?: Platform;
  /**
   * Inline define replacements for this bundle, e.g.
   * `{ "process.env.NODE_ENV": '"production"' }`. Values are
   * expressions. `process.env.NODE_ENV` defaults to the root
   * `mode` unless provided here.
   */
  define?: Record<string, string>;
  /** Output directory for this bundle's chunks. Overrides `output.dir`. */
  outDir?: string;
  /**
   * Source maps for this bundle. Overrides `output.sourceMaps`.
   * Defaults to on in development mode for all platforms; in
   * production, off for browser-platform bundles and on otherwise.
   */
  sourceMaps?: boolean | "inline";
  /**
   * Minify this bundle's output: identifier mangling, safe
   * compress transforms, and CSS minification. Defaults to
   * on in production mode and off in development mode; set
   * explicitly to override the mode default. Export, facade,
   * global, and property names are never renamed either way.
   */
  minify?: boolean;
  /**
   * Fingerprint entry chunk file names with a content hash
   * (`index-<hash>.js`), so a changed entry is a new URL.
   * Defaults to `true` for the browser platform and `false`
   * otherwise, where entries are referenced by stable path
   * (e.g. `node dist/node/server.js`, a wrangler `main`).
   * Split/shared chunks, CSS, and url assets are always
   * fingerprinted; this governs entry chunks only, which
   * includes `type: "assets"` import roots. Dev module
   * URLs are unaffected.
   */
  fingerprintEntries?: boolean;
};

export type TreeshakeConfig = {
  /**
   * Whether modules have side effects. A boolean applies to every module;
   * a function decides per module id. Overrides the `moduleSideEffects`
   * plugin hook and `package.json` "sideEffects". Defaults to AST analysis
   * (+ `package.json` "sideEffects").
   */
  moduleSideEffects?: boolean | ((id: string) => boolean);
};

export type OutputConfig = {
  /** Output directory. Defaults to "dist" (relative to `root`). */
  dir?: string;
  /** ESM only, ever. CJS is converted to ESM by a plugin before the core. */
  format?: "esm";
  /**
   * Source maps: `true` writes an external `.map` file per chunk,
   * `"inline"` embeds the map, `false` disables them. On by default
   * in development mode for all platforms; in production,
   * browser-platform bundles default to off. A bundle's own
   * `sourceMaps` overrides this.
   */
  sourceMaps?: boolean | "inline";
  /** Override a chunk's file name. Defaults to entry/module/owner naming. */
  chunkFileNames?: (chunk: Chunk) => string;
};

export type JundleConfig = {
  /**
   * Build mode. Defines `process.env.NODE_ENV` as the mode
   * (unless a bundle `define` overrides it), sets the
   * per-bundle `minify` default (on for production, off for
   * development), prints pretty code in development, and
   * enables source maps by default on all platforms in
   * development. Defaults to `"production"`. The CLI
   * `--mode` flag overrides this value.
   */
  mode?: "development" | "production";
  bundles?: Record<string, BundleConfig>;
  clientBundle?: string;
  /** The bundle whose root graph is the server context. Defaults to "node". */
  serverBundle?: string;
  plugins?: (JundlePlugin | false | null | undefined)[];
  root?: string;
  /** Tree-shaking. On by default in build mode; `false` disables it. */
  treeshake?: boolean | TreeshakeConfig;
  /**
   * Include the per-module graph and emitted module sizes in
   * the build manifest, for `createSondaReport`. Off by
   * default: serializing it costs time on large graphs. The
   * CLI `--report` flag enables it automatically.
   */
  sonda?: boolean;
  output?: OutputConfig;
  /**
   * Dev server hook, also available as a plugin hook. Handlers
   * registered in the hook body run before internal asset/module
   * serving; return a function and register handlers there to run
   * after internal serving (the normal place to dispatch to a
   * runner, so assets are handled before app code executes).
   * There are no default server-bundle handlers: only asset and
   * module serving happen by default.
   */
  configureServer?: ConfigureServerHook;
  /**
   * Directory of static files served by the dev server at the
   * root path (relative to `root` unless absolute). Dev only
   * for now; production builds do not copy or serve it.
   */
  publicDir?: string;
  /** Dev server listen options. */
  server?: { port?: number; host?: string };
};

export type DevHandler = (
  request: Request,
  next: () => Promise<Response>,
) => Response | Promise<Response>;

/** A module runner for one bundle, containing all its graphs. */
export type ModuleRunner = {
  bundle: string;
  /**
   * Dispatch a fetch request to an entry's default fetch
   * export. The entry is a module id/request string, or an
   * EntryConfig object naming the request and environment.
   * There is deliberately no runner.import(): runners are
   * fetch dispatchers, not cross-boundary module namespaces.
   */
  fetch(entry: string | EntryConfig, request: Request): Promise<Response>;
  close?(): Promise<void>;
};

export type DevServer = {
  /** Register a fetch handler in the current before/after phase. */
  use(handler: DevHandler): void;
  /** Runners registered by runner plugins, keyed by bundle name. */
  runners: Record<string, ModuleRunner>;
  /** Origin the dev server is listening on, once started. */
  url?: string;
  close(): Promise<void>;
};

export type ConfigureServerHook = (
  server: DevServer,
) => void | (() => void) | Promise<void | (() => void)>;

/** One transformed module served by the dev module service. */
export type DevModule = {
  /** Stable module identity: bundle + environment + root-relative file. */
  id: string;
  bundle: string;
  environment?: string;
  /** Root-relative file (or virtual id). */
  file: string;
  code: string;
  /** Source map JSON for `code`, when available. */
  map?: string;
  /** Import specifiers in the transformed code, with resolutions. */
  imports: { specifier: string; resolvedId: string | null; external: boolean }[];
  /** Files this module's transform depends on (absolute paths). */
  dependencies: string[];
};

/** HMR update computed after a dev invalidation. */
export type DevHmrUpdate =
  | { type: "update"; updates: { id: string; acceptedId: string; version: number }[] }
  | { type: "full-reload" }
  | { type: "error"; error: string };

/**
 * The service runner plugins use to fetch transformed modules
 * on request. No dependency pre-bundling: every resolved file,
 * including node_modules files, is its own module with a stable
 * identity, so discovering a new subpath import never
 * invalidates existing modules.
 *
 * Generations: every edit starts a new generation (a fresh
 * core session). The current generation and the one it
 * superseded stay alive unpinned; older generations live only
 * while pinned by in-flight work. Runner plugins pin the
 * generation a request binds to, serve that generation's
 * module code for the request's whole lifetime, and dispose
 * per-generation runtime state from `onDisposeGeneration`,
 * which fires once a generation is neither current, retained,
 * nor pinned.
 */
export type DevModuleService = {
  root: string;
  config: JundleConfig;
  /** The current generation id. */
  readonly generation: number;
  /** Transform one module for a bundle/environment. */
  transform(
    bundle: string,
    environment: string | undefined,
    id: string,
    generation?: number,
  ): Promise<DevModule>;
  /** Resolve a specifier from an importer, without transforming. */
  resolve(
    bundle: string,
    environment: string | undefined,
    specifier: string,
    importer: string,
    generation?: number,
  ): Promise<{ id: string; external: boolean }>;
  /** Subscribe to file invalidations (absolute paths). */
  onInvalidate(listener: (files: string[]) => void): void;
  /**
   * Pin a generation for in-flight work: the current one by
   * default, or a specific retained generation by id. The
   * generation stays alive until every pin drains. Pinning a
   * generation that is already gone is a loud error, never a
   * silent fall-back to the current generation.
   */
  pinGeneration(generation?: number): { generation: number; release: () => void };
  /**
   * Canonical id for an entry (request string or EntryConfig),
   * transforming that entry shallowly in the given generation.
   */
  entryId(
    bundle: string,
    environment: string | undefined,
    entry: string | EntryConfig,
    generation?: number,
  ): Promise<string>;
  /** Graph metadata for a discovered module, if known. */
  module(id: string, generation?: number): DevGraph["modules"][number] | undefined;
  /**
   * Emitted code for one module with tokenized import
   * specifiers, transforming it shallowly on first request.
   */
  moduleCode(id: string, generation?: number): Promise<DevModuleCode>;
  /**
   * Finalize tokenized code for a consumer: browser module
   * URLs, or runner canonical ids (externals keep their exact
   * specifier either way).
   */
  finalize(code: DevModuleCode, consumer: "browser" | "runner", generation?: number): string;
  /** Content version of a module; bumps when its code changes. */
  version(id: string): number;
  /** Subscribe to HMR updates (a new generation becoming current). */
  onUpdate(listener: (update: DevHmrUpdate) => void): void;
  /**
   * Subscribe to generation disposal: the generation is gone
   * (not current, not retained, no pins left) and `ids` are
   * the module ids it knew.
   */
  onDisposeGeneration(listener: (generation: number, ids: string[]) => void): void;
};

/**
 * Runner plugins implement this factory (as the
 * `createRunners` plugin hook) to register runners for the
 * bundles they were configured with. Runners are explicit:
 * no runner exists for a bundle unless a runner plugin lists it.
 */
export type CreateRunnersHook = (
  service: DevModuleService,
) => Record<string, ModuleRunner> | Promise<Record<string, ModuleRunner>>;

/**
 * Cross-bundle entry assets, the default export of
 * `import client from "./client.ts" with { type: "assets" }`
 * (optional `bundle` attribute, defaulting to the client
 * bundle). The target becomes an entry in that bundle;
 * data only — rendering tags is the importer's job.
 * Production: the entry script chunk (fingerprinted per
 * the bundle's `fingerprintEntries`), its static-dep
 * preload closure, and extracted styles. Dev: the dev
 * module URL, no preloads, style URLs. A CSS target is
 * styles-only (scripts/preloads empty).
 */
export type EntryAssets = {
  scripts: { src: string }[];
  preloads: { href: string }[];
  styles: { href: string }[];
};

/** Dev graph metadata returned by the core dev load. */
export type DevGraph = {
  bundles: Record<string, { platform: string; entries: string[]; serverEntries: string[] }>;
  modules: {
    id: string;
    bundle: string | null;
    environment: string | null;
    file: string;
    variant: string | null;
    kind: string;
    loaded: boolean;
    client: boolean;
    server: boolean;
    serverEntry: boolean;
    splitPoint: boolean;
    css: boolean;
    hotBoundary: boolean;
    referenceTarget: string | null;
    /** type: "assets" synthetic module: its target entry id. */
    assetsTarget: string | null;
    imports: {
      specifier: string;
      target: string;
      external: boolean;
      kind: string;
      bindings: { imported: string; local: string; typeOnly: boolean }[];
    }[];
    cssImports: { target: string; order: number }[];
    clientEntryImports: string[];
    exports: string[];
  }[];
  references: { target: string; file: string; isClient: boolean; exports: string[] }[];
  assets: { file: string; source: string; bundle: string }[];
  cssAssets: { id: string; file: string }[];
  watchFiles: string[];
  watchDirs: string[];
};

/** One emitted dev module with tokenized import specifiers. */
export type DevModuleCode = {
  id: string;
  code: string;
  map?: string;
  /** Graph metadata discovered by transforming this module. */
  graph?: DevGraph;
  imports: {
    specifier: string;
    token: string;
    target: string;
    external: boolean;
    kind: string;
    bindings: { imported: string; local: string; typeOnly: boolean }[];
  }[];
};

export type WatchOptions = {
  /** Called after every build attempt, including the first. */
  onBuild?: (error: Error | null, result: { manifest: BuildManifest } | null) => void;
  /** Aborting stops watching and closes the core session. */
  signal?: AbortSignal;
};

export type DevOptions = {
  port?: number;
  host?: string;
  signal?: AbortSignal;
};

/**
 * Input to a cross-context transform hook. `target` is the split point:
 * the real module, built in the matching-context subgraph. `exports` are
 * the real module's exports, which the generated reference must provide.
 * `fromContext` is the importing graph's context(s), `toContext` the
 * canonical (client/server bundle root) graph's context(s). A graph
 * with one context reports it as a string, as before; a graph with
 * several reports the array.
 */
export type CrossContextTransformArgs = {
  id: string;
  target: ModuleKey;
  exports: ExportRef[];
  /** The importing graph's context(s). Undefined when it has none. */
  fromContext: string | string[] | undefined;
  toContext: string | string[];
  bundleName: string;
};

/**
 * Input to the server-module transform hook. `key` is the module's own
 * key (its canonical identity); `content` is its source after the
 * regular plugin transforms; `exports` are its exports — exported name,
 * kind, the local binding each comes from (null for re-exports and
 * anonymous defaults), and whether it is type-only — from the parsed
 * AST (not yet linked, so re-exports have no `from` here).
 */
export type ServerModuleTransformArgs = {
  id: string;
  key: ModuleKey;
  content: string | Uint8Array;
  exports: {
    name: string | null;
    kind: string;
    local: string | null;
    typeOnly: boolean;
  }[];
  /** The graph's context(s): a string for one, the array for several. */
  context: string | string[];
  bundleName: string;
};

export type JundlePlugin = {
  name: string;
  config?(
    userConfig: JundleConfig,
  ): JundleConfig | null | undefined | Promise<JundleConfig | null | undefined>;
  resolve?(
    request: string,
    importer?: string,
    attributes?: Record<string, unknown>,
  ): ResolveResult | null | undefined | Promise<ResolveResult | null | undefined>;
  load?(id: string, moduleType: ModuleType | undefined): Promise<LoadResult | null | undefined>;
  /**
   * Transform a module. Content arrives as source text (CSS
   * modules arrive as CSS text with moduleType "css";
   * unknown-extension modules arrive as raw text with
   * moduleType "unknown" pre-parse and must be claimed by a
   * plugin returning a known module type; url
   * asset imports arrive as raw bytes with moduleType "url"
   * and bundleName naming the target bundle — return the
   * transformed bytes with moduleType "url"); return
   * source text or a SourceFile. Returning moduleType "css"
   * continues to CSS extraction/scoping; returning "module"
   * takes over the module entirely. A returned SourceFile may
   * have a stale semantic model — core reanalyzes once before
   * linking.
   */
  transform?(
    moduleType: ModuleType,
    content: string | Uint8Array | SourceFile,
    id: string,
    environment: string | undefined,
    bundleName: string,
  ): TransformResult | null | undefined | Promise<TransformResult | null | undefined>;
  /**
   * Generate the module the importing (server-context) graph gets for a
   * "use client" module. The real module lives at `target` (a code split
   * point); the generated reference is what the server graph imports.
   * Return null to leave a bare reference node instead.
   */
  transformClientModuleForServerGraph?: (
    args: CrossContextTransformArgs,
  ) => TransformResult | null | undefined | Promise<TransformResult | null | undefined>;
  /**
   * Generate the module the importing (client-context) graph gets for a
   * "use server" module. Symmetric to transformClientModuleForServerGraph.
   */
  transformServerModuleForClientGraph?: (
    args: CrossContextTransformArgs,
  ) => TransformResult | null | undefined | Promise<TransformResult | null | undefined>;
  /**
   * Transform a "use server" module built in a server-context graph, in
   * place: the module stays in the server graph, under the same key, but
   * its content is replaced by the hook's result. This is where a
   * framework registers the module's exports as server references, so
   * they can be called from a client graph. Fires only when the graph's
   * context is the server context; without any contexts configured it
   * never fires. Return null to leave the module untransformed.
   */
  transformServerModuleForServerGraph?: (
    args: ServerModuleTransformArgs,
  ) => TransformResult | null | undefined | Promise<TransformResult | null | undefined>;
  /**
   * Whether a module has side effects. The first plugin to return a
   * non-null value decides. Config `treeshake.moduleSideEffects` takes
   * precedence over this hook; `package.json` "sideEffects" and AST
   * analysis are the fallbacks. Return null to defer to the next plugin.
   */
  moduleSideEffects?: (
    id: string,
  ) => boolean | null | undefined | Promise<boolean | null | undefined>;
  /**
   * Dev server hook. Handlers registered in the body run before
   * internal serving; handlers registered in a returned function
   * run after it. Plugin hooks run in plugin order; the root
   * config's hook runs last.
   */
  configureServer?: ConfigureServerHook;
  /** Register module runners for configured bundles (dev only). */
  createRunners?: CreateRunnersHook;
  /**
   * A bundle build finished and its output is on disk: the
   * manifest describes every bundle's chunks and output
   * directory, and `config` is the resolved config (after
   * config hooks, root canonicalized). Runs after every
   * successful `build()` and every watch rebuild, in plugin
   * order; a throwing hook fails the build. This is where a
   * plugin writes generated files derived from the build
   * output (e.g. a deploy config pointing at the built entry
   * chunk). Not called in dev, which serves modules on
   * request instead of building.
   */
  buildEnd?: (result: { manifest: BuildManifest }, config: JundleConfig) => void | Promise<void>;
  /**
   * A watched file changed (absolute path). Plugin state that
   * depends on files outside transform results should
   * invalidate here; declared transform dependencies are
   * invalidated automatically.
   */
  watchChange?: (id: string) => void | Promise<void>;
  /**
   * Files and directories outside the module graph whose
   * changes must invalidate dev/watch (a plugin's own config
   * files, env files, ...). Paths are absolute or relative to
   * the config root; files need not exist yet (creation is
   * watched through the parent directory), directories are
   * watched recursively. Called with the config (root
   * canonicalized) when watching starts and again after every
   * invalidation/rebuild, so the set may change as config
   * files appear or move. A throwing hook is logged loudly
   * and contributes no paths that round.
   */
  watchFiles?: (
    config: JundleConfig,
  ) => WatchFilesResult | null | undefined | Promise<WatchFilesResult | null | undefined>;
};

/** Extra watch paths declared by a plugin's `watchFiles` hook. */
export type WatchFilesResult = {
  files?: string[];
  dirs?: string[];
};

export type ModuleType =
  | "module"
  | "commonjs"
  | "json"
  | "wasm"
  | "addon"
  | "text"
  | "css"
  | "url"
  | "external"
  | "unknown";

export type ResolveResult = {
  external: boolean;
  /** Files consulted to resolve (watch/dev invalidation). */
  dependencies?: string[];
  id: string;
  moduleType: ModuleType;
};

export type LoadResult = {
  content: string | Uint8Array;
  moduleType: ModuleType;
  /** Files this loaded module depends on (watch/dev invalidation). */
  dependencies?: string[];
};

/** A version 3 source map, as an object or JSON string. */
export type SourceMap =
  | string
  | {
      version: 3;
      file?: string;
      sourceRoot?: string | null;
      sources: string[];
      sourcesContent?: (string | null)[];
      names: string[];
      mappings: string;
    };

export type TransformResult = {
  /**
   * Transformed content: source text, or a parsed yuku SourceFile.
   * An AST result skips the print/reparse round trip through source.
   * A transform may return a mutated SourceFile without reanalyzing
   * it: the graph builder reanalyzes once, after all transforms,
   * before linking. A transform that needs a current semantic model
   * of an earlier transform's output reanalyzes it itself.
   */
  content: string | Uint8Array | SourceFile;
  moduleType: ModuleType;
  /**
   * Declare server-entry asset injection for this module
   * copy (per bundle/graph): core generates a helper in
   * "use server-entry" modules importing `registerAssets`
   * from `register` and calling it with the client-entry
   * scripts, preload deps, and styles this module reaches.
   * Declared per transform result, so multiple framework
   * plugins can mix in one graph — each declares on the
   * server entries it owns, and a server entry may collect
   * several registrars.
   */
  assets?: { register: string };
  /**
   * Files this transform result depends on, beyond the module
   * itself (absolute or root-relative paths). In watch/dev, the
   * cached transform is invalidated when any of them changes,
   * and they are added to the watch set.
   */
  dependencies?: string[];
  /**
   * Source map from the returned content back to the content
   * the hook received. Composed with later transforms and
   * code generation so dev/build maps reach original sources.
   */
  map?: SourceMap;
  /**
   * HMR behavior for this module copy: `boundary: true` means
   * updates to this module are accepted here (the transform
   * is responsible for injecting the runtime accept/rerender
   * code); without it, updates propagate to importers.
   */
  hot?: { boundary?: boolean };
};

export type ResolvedBundle = {
  entries: EntryConfig[];
  graph: GraphConfig;
  platform: Platform;
  define: Record<string, string>;
  sourceMaps: boolean | "inline";
  minify: boolean;
  fingerprintEntries: boolean;
  /** Resolved output directory for this bundle, when `outDir` is set. */
  outDir?: string;
};

/** Options for `import.meta.glob(pattern, options)`. */
export type ImportGlobOptions = {
  eager?: boolean;
  import?: string;
  query?: string | Record<string, string | number | boolean>;
  as?: string;
  base?: string;
  exhaustive?: boolean;
  caseSensitive?: boolean;
  /** Per-import environment, same as the `env` import attribute. */
  env?: string;
};

export type ResolvedTreeshake = {
  enabled: boolean;
  moduleSideEffects?: boolean | ((id: string) => boolean);
};

export type ResolvedOutput = {
  dir: string;
  sourceMaps: boolean | "inline";
  chunkFileNames?: (chunk: Chunk) => string;
};

export type ResolvedConfig = {
  bundles: Record<string, ResolvedBundle>;
  clientBundle: string;
  serverBundle: string;
  plugins: JundlePlugin[];
  root: string;
  treeshake: ResolvedTreeshake;
  output: ResolvedOutput;
};

/**
 * One emitted chunk. `staticDeps` / `dynamicDeps` are chunk ids; the
 * chunk graph is a DAG over static deps (cycles share a chunk, so no
 * static cycle can exist between chunks).
 */
export type Chunk = {
  id: string;
  name: string;
  bundle: string;
  modules: ModuleKey[];
  staticDeps: string[];
  dynamicDeps: string[];
  isEntry: boolean;
  isSplitPoint: boolean;
  /**
   * The server entries (canonical module keys) this chunk serves, when
   * it is client-side: the split points it contains or shares are members
   * of those server entries' client entry points.
   */
  clientEntryPoints: string[];
};

export type ChunkManifestEntry = {
  id: string;
  name: string;
  /** Output path, relative to the bundle's output directory. */
  file: string;
  /** External `.map` file, relative to the bundle's output directory. */
  mapFile: string | null;
  /** Canonical module keys in the chunk, in emission order. */
  modules: string[];
  /** Emitted byte size per module, aligned with `modules`. */
  moduleSizes: number[];
  staticDeps: string[];
  dynamicDeps: string[];
  isEntry: boolean;
  isSplitPoint: boolean;
  clientEntryPoints: string[];
};

export type CssAssetManifestEntry = {
  /** Canonical module key of the CSS module. */
  id: string;
  /** Fingerprinted output path, relative to the bundle's output directory. */
  file: string;
  /** Emitted byte size of the asset. */
  size: number;
  /** Canonical module keys whose CSS is inlined into this asset (@import closure). */
  modules: string[];
};

export type ModuleManifestEntry = {
  /** Canonical module key. */
  key: string;
  /** Source byte size of the module as loaded/transformed. */
  sourceSize: number;
  imports: {
    /** Canonical module key of the import target. */
    target: string;
    kind: "static" | "dynamic";
    /** Original import specifier. */
    specifier: string;
  }[];
};

export type BundleManifest = {
  outDir: string;
  chunks: ChunkManifestEntry[];
  /** Every module in the bundle's graphs, with import edges. */
  modules: ModuleManifestEntry[];
  /** Extracted CSS assets emitted into this bundle, in module order. */
  cssAssets: CssAssetManifestEntry[];
  /**
   * Entry (canonical module key) -> CSS asset ids that entry
   * needs, in DFS import order, deduped. Covers bundle entries
   * and server entries.
   */
  cssAssetsByEntry: Record<string, string[]>;
  /** Server entry (canonical module key) -> CSS asset ids, same order. */
  cssAssetsByServerEntry: Record<string, string[]>;
  /**
   * Server entry (canonical module key) -> the client chunk ids that
   * page needs loaded, in load order (entry-point chunks first).
   */
  clientChunksByServerEntry: Record<string, string[]>;
  /**
   * Fingerprinted asset files emitted into this bundle
   * (url imports and CSS url() references).
   */
  assets: { file: string; source: string; size: number }[];
};

export type BuildManifest = {
  bundles: Record<string, BundleManifest>;
  /** Watch/dev sessions: root-relative files the graph read. */
  watchFiles?: string[];
  /** Watch/dev sessions: root-relative glob directories walked. */
  watchDirs?: string[];
};

export type BuildResult = {
  graph: UnifiedGraph;
  chunks: Chunk[];
  manifest: BuildManifest;
};
