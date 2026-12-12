// Dev mode: Vite-like true shallow transform-on-request
// serving, no dependency pre-bundling. The core resolves entry
// placeholders only; requesting a module transforms that one
// module and links its edges to placeholders. This host owns
// generations (one core session per generation, retained
// while pinned by in-flight work), versions, HMR propagation,
// and the fetch-based dev server. Runners are explicit
// plugins (nodeRunner, cloudflare); there are no
// default server-bundle handlers, only asset/module/public
// serving.
import { createHash } from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { Readable } from "node:stream";

import { canonicalPath, CoreSession, pluginWatchFiles, type CoreSessionShared } from "./build.ts";
import type {
  DevGraph,
  DevHandler,
  DevHmrUpdate,
  DevModule,
  DevModuleCode,
  DevModuleService,
  DevOptions,
  DevServer,
  EntryConfig,
  JundleConfig,
  ModuleRunner,
} from "./types.ts";

export function serverModuleId(file: string): string {
  const hash = createHash("sha256").update(file).digest();
  const base62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
  let out = "";
  for (let i = 0; i < 8; i++) out += base62[hash[i] % 62];
  return out;
}

type GraphModule = DevGraph["modules"][number];

// ---------------------------------------------------------------------------
// Dev URL grammar (module / CSS / asset URLs)
//
//   /@<bundle>/[<context>/]<path>[?v=<version>][&type=<variant>][&import]
//   /@<bundle>/[<context>/]@fs/<absolute path, no leading slash>
//   /@<bundle>/[<context>/]@virtual/<virtual id, see below>
//
// <path> is workspace-root-relative for every module in every
// bundle: one consistent base, so a file's URL never depends
// on which bundle or importer referenced it and identity is
// stable as new imports are discovered. The workspace root
// is discovered upward from the config root (pnpm-workspace
// .yaml, package.json "workspaces", or .git; first marker
// wins, else the config root itself). A canonical id's
// root-relative file (e.g. ../../packages/x.js from
// templates/react) is resolved absolute first, so no dot
// segments ever appear (browsers normalize them away).
// Files outside the workspace use the @fs form.
//
// <context> is the environment name, present only when the
// graph holds multiple copies of the same bundle+file+
// variant differing by environment; the root-environment
// copy keeps the plain path. Minted paths are memoized per
// canonical id and registered path -> id, so a URL minted
// while a file had one copy keeps resolving to that exact
// copy after another copy is discovered (and a later copy
// whose plain path would collide gets an explicit context
// segment, @root for the root environment). A path whose
// first segment could be mistaken for a context or @fs /
// @virtual marker is escaped by percent-encoding its first
// character(s), so parsing is never ambiguous.
//
// A query-derived file (a component <style> block:
// App.svelte?svelte&type=style&lang.css, App.vue?vue&type=
// style&index=0&lang.css) maps to the base path plus a
// derived extension — the lang.* parameter's extension,
// else the type parameter — with an index parameter kept
// as a numeric segment suffix: /@browser/src/App.svelte.css,
// /@browser/src/App.vue.0.css. No %3F query encoding in
// the path; the minted-path registry round-trips it to the
// exact derived module, and a collision with a real file
// of that name falls back to a +<query> suffix.
//
// Virtual ids: jundle:<name> is /@virtual/<name>
// (jundle:react-refresh-runtime ->
// /@browser/@virtual/react-refresh-runtime), another scheme
// is /@virtual/<scheme>/<rest> (virtual:thing ->
// /@virtual/virtual/thing), and a \0-prefixed id is
// /@virtual/@0/<rest>. A multi-segment jundle: rest escapes
// its first segment so it cannot be read as a scheme form.
//
// The plain path serves the file's own representation: the
// stylesheet for a CSS module, the bytes for a url asset,
// otherwise the JS module. A JS module whose plain path
// would serve CSS/asset bytes instead carries &import
// (/@browser/src/styles.css?v=1&import); ?css / ?asset
// select those representations explicitly when the plain
// path was already minted as a module. ?v= is the content
// version, ?type= the import-attribute variant
// (json/text/empty/url:<bundle>/assets:<bundle>), ?g= pins a generation.
//
// Internal infrastructure stays under /__jundle/ (ping,
// client.js HMR runtime, empty.js, hmr websocket): it is
// not a module in any bundle, so it gets no @<bundle> path.
// ---------------------------------------------------------------------------

/** Percent-encode one path segment: RFC 3986 pchar minus
 * pct-encoded stays raw (so `:` and `@` in file names are
 * readable); space, ?, #, %, ", <, >, \, ^, `, {, |, } and
 * controls encode. Non-ASCII stays raw; URL parsers encode
 * it as UTF-8 and decoding restores it. Dot segments get a
 * marker spelling because browsers normalize `.`/`..` (and
 * their %2e spellings) out of the path entirely. */
function encodeSegment(segment: string): string {
  if (segment === ".") return "@dot";
  if (segment === "..") return "@dotdot";
  if (segment === "@dot" || segment === "@dotdot") return `%40${segment.slice(1)}`;
  let out = "";
  for (const char of segment) {
    if (/^[A-Za-z0-9\-._~!$&'()*+,;=:@]$/.test(char)) {
      out += char;
    } else if (char.codePointAt(0)! < 0x80) {
      out += `%${char.charCodeAt(0).toString(16).toUpperCase().padStart(2, "0")}`;
    } else {
      out += char;
    }
  }
  return out;
}

function decodeSegment(raw: string): string {
  if (raw === "@dot") return ".";
  if (raw === "@dotdot") return "..";
  return decodeURIComponent(raw);
}

/** Percent-encode the first `count` characters of a segment
 * (the rest normally): the escape that marks a literal path
 * segment which would otherwise read as a context/marker. */
function encodeSegmentPrefix(segment: string, count: number): string {
  const chars = [...segment];
  const head = chars
    .slice(0, count)
    .map((char) =>
      [...Buffer.from(char, "utf8")]
        .map((byte) => `%${byte.toString(16).toUpperCase().padStart(2, "0")}`)
        .join(""),
    )
    .join("");
  return head + encodeSegment(chars.slice(count).join(""));
}

/** Escape a literal first path segment that could be read
 * as a context or marker segment. A leading @ escapes two
 * characters so the result also differs from a context
 * segment spelled %40<name> (environment "@fs" etc.). */
function escapeFirstSegment(segment: string): string {
  return encodeSegmentPrefix(segment, segment.startsWith("@") && segment.length > 1 ? 2 : 1);
}

/** The canonical spelling of a context (environment)
 * segment. Marker names escape the @ so @fs/@virtual/@root
 * in context position always mean the marker. */
function contextSegment(environment: string): string {
  if (environment === "@fs" || environment === "@virtual" || environment === "@root") {
    return `%40${environment.slice(1)}`;
  }
  return encodeSegment(environment);
}

/** Registry key for a minted/requested path: decoded
 * segments, with a flag for a leading percent-escape so an
 * escaped literal segment never keys the same as the
 * context/marker spelling it escapes. Unicode minted raw
 * and requested UTF-8-encoded key identically. */
function normalizeUrlPath(pathname: string): string {
  return pathname
    .split("/")
    .map((raw) => {
      if (!raw) return "";
      let decoded = raw;
      try {
        decoded = decodeURIComponent(raw);
      } catch {
        // keep raw; it will not match a minted path
      }
      return `${raw.startsWith("%") ? "E" : "R"}${decoded}`;
    })
    .join("\0");
}

/** Display path for a query-derived file (see grammar):
 * App.svelte?svelte&type=style&lang.css -> App.svelte.css,
 * App.vue?vue&type=style&index=0&lang.css -> App.vue.0.css.
 * Files without a query pass through unchanged. */
function displayFile(file: string): string {
  const queryAt = file.indexOf("?");
  if (queryAt === -1) return file;
  const base = file.slice(0, queryAt);
  const params = new URLSearchParams(file.slice(queryAt + 1));
  // The lang marker is a bare key (lang.css), not lang=css.
  let ext: string | null = null;
  for (const key of params.keys()) {
    if (key.startsWith("lang.")) ext = key.slice("lang.".length);
  }
  ext ??= params.get("lang") ?? params.get("type");
  const index = params.get("index");
  return `${base}${index !== null ? `.${index}` : ""}.${ext ?? "query"}`;
}

function isVirtualFile(file: string): boolean {
  if (file.startsWith("\0")) return true;
  return /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(file) && !/^[a-zA-Z]:[\\/]/.test(file);
}

type CanonicalParts = {
  bundle: string | null;
  environment: string | null;
  file: string;
  variant: string | null;
};

/** Parse a canonical id bundle[:env]::file[?type=variant].
 * The graph module's fields win when known; this fallback
 * only strips a trailing variant it recognizes, so a
 * derived-CSS file query (?type=style&lang.css) stays in
 * the file part. */
function parseCanonicalId(id: string): CanonicalParts | null {
  if (id.startsWith("external:")) {
    return { bundle: null, environment: null, file: id.slice("external:".length), variant: null };
  }
  const match = /^([^:]+)(?::([^:]+))?::([\s\S]+)$/.exec(id);
  if (!match) return null;
  let file = match[3];
  let variant: string | null = null;
  const variantMatch = /\?type=(json|text|empty|url:[^?#]+|assets:[^?#]+)$/.exec(file);
  if (variantMatch) {
    variant = variantMatch[1];
    file = file.slice(0, variantMatch.index);
  }
  return { bundle: match[1], environment: match[2] ?? null, file, variant };
}

function canonicalId(parts: CanonicalParts): string {
  return (
    `${parts.bundle}${parts.environment ? `:${parts.environment}` : ""}::${parts.file}` +
    (parts.variant ? `?type=${parts.variant}` : "")
  );
}

/** Workspace root for dev URLs: walk up from the config
 * root; the first directory carrying a workspace marker
 * (pnpm-workspace.yaml, package.json "workspaces") or a
 * .git entry is the root. No marker anywhere: the config
 * root itself, so URLs are config-root-relative. */
function discoverWorkspaceRoot(root: string): string {
  let dir = root;
  for (;;) {
    if (
      fs.existsSync(path.join(dir, "pnpm-workspace.yaml")) ||
      fs.existsSync(path.join(dir, "pnpm-workspace.yml"))
    ) {
      return canonicalPath(dir);
    }
    try {
      const pkg = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8")) as {
        workspaces?: unknown;
      };
      const workspaces = pkg.workspaces as { packages?: unknown } | unknown[] | undefined;
      if (Array.isArray(workspaces) || Array.isArray(workspaces?.packages)) {
        return canonicalPath(dir);
      }
    } catch {
      // no (readable) package.json here; keep walking
    }
    if (fs.existsSync(path.join(dir, ".git"))) return canonicalPath(dir);
    const parent = path.dirname(dir);
    if (parent === dir) return root;
    dir = parent;
  }
}

type Generation = {
  id: number;
  session: CoreSession;
  graph: DevGraph;
  modules: Map<string, GraphModule>;
  /** Positions in graph.modules/references/assets/cssAssets
   * by identity key, so merging a graph delta updates the
   * arrays in place instead of rebuilding them (and the
   * merge maps) from the whole graph on every module. */
  moduleIndex: Map<string, number>;
  referenceIndex: Map<string, number>;
  assetIndex: Map<string, number>;
  cssAssetIndex: Map<string, number>;
  watchFileSet: Set<string>;
  watchDirSet: Set<string>;
  code: Map<string, DevModuleCode>;
  codeLoading: Map<string, Promise<DevModuleCode>>;
  refcount: number;
  disposed: boolean;
  /** Module ids whose metadata was seeded from the previous
   * generation (structural gating): known to the host graph
   * but not yet loaded in this generation's core session. */
  seeded: Set<string>;
};

export type HmrUpdate = DevHmrUpdate;

export class ModuleService implements DevModuleService {
  readonly root: string;
  /** Base for dev URL paths (see the URL grammar above). */
  readonly workspaceRoot: string;
  readonly config: JundleConfig;
  private shared: CoreSessionShared = {
    transformCache: new Map(),
    transformDependencies: new Set(),
  };
  private generations = new Map<number, Generation>();
  private currentId = 0;
  /**
   * The one superseded generation kept alive unpinned.
   * Asset URLs carry an explicit ?g= and a page rendered by
   * the previous generation may still reference its assets
   * (and CSS by explicit g) after an edit lands, so the
   * previous generation must keep serving until it is itself
   * superseded. Retaining exactly one bounds the cost: each
   * generation is a native core process, so unpinned
   * retention beyond current+previous would leak processes
   * across a long editing session. Older generations live
   * only while pinned by in-flight work and are disposed
   * (listeners fired) once their last pin drains.
   */
  private retainedId: number | null = null;
  private versions = new Map<string, number>();
  private hashes = new Map<string, string>();
  /** Hash of the stylesheet text last served for a CSS
   * module id. A CSS module's JS is only a link stub, so
   * its text is tracked separately: a stylesheet fetched
   * through its <link> (never imported as JS) still gets a
   * baseline to compare the next generation against. */
  private cssHashes = new Map<string, string>();
  private listeners: ((files: string[]) => void)[] = [];
  private updateListeners: ((update: HmrUpdate) => void)[] = [];
  private discoverListeners: (() => void)[] = [];
  private disposeListeners: ((generation: number, ids: string[]) => void)[] = [];
  private invalidating: Promise<HmrUpdate> | null = null;
  /** Content hash of each file as last processed by an
   * invalidation. The watcher and an API caller can both
   * report the same edit (the watcher's debounce fires
   * while a manual invalidate is still running, or just
   * after it): without this, the second report creates a
   * redundant generation, bumps no version, and broadcasts
   * a spurious full-reload — and the extra generation
   * churns retention, disposing generations pages still
   * reference. A report whose files all match their last
   * processed content is a no-op. */
  private processedFileHashes = new Map<string, string | null>();
  /** Minted dev URL paths, memoized per canonical id so a
   * module's URL is stable for the whole session even as
   * other copies of its file are discovered. */
  private urlPathById = new Map<string, string>();
  /** Normalized minted path + variant -> canonical id, so
   * a request round-trips to the exact copy it was minted
   * for regardless of later graph discovery. */
  private urlOwnerByPath = new Map<string, string>();
  /** Which representation a plain (markerless) path was
   * first minted as; a conflicting later mint carries an
   * explicit ?import / ?css / ?asset marker instead. */
  private plainPathKind = new Map<string, "module" | "css" | "asset">();
  private graphIndexCache: {
    generationId: number;
    moduleCount: number;
    assetCount: number;
    copies: Map<string, Set<string | null>>;
    assetsBySource: Map<string, DevGraph["assets"]>;
    environmentsByBundle: Map<string, Set<string>>;
  } | null = null;
  closed = false;

  constructor(config: JundleConfig) {
    this.config = config;
    this.root = canonicalPath(config.root ?? process.cwd());
    this.workspaceRoot = discoverWorkspaceRoot(this.root);
  }

  get generation(): number {
    return this.currentId;
  }

  get graph(): DevGraph {
    return this.current().graph;
  }

  /** Current generation's core session (internal routes). */
  get session(): CoreSession {
    return this.current().session;
  }

  get transformDependencies(): Set<string> {
    return this.shared.transformDependencies;
  }

  private current(): Generation {
    const generation = this.generations.get(this.currentId);
    if (!generation) throw new Error("dev module service not loaded");
    return generation;
  }

  private generationById(id?: number): Generation {
    if (id === undefined) return this.current();
    const generation = this.generations.get(id);
    if (!generation || generation.disposed) {
      throw new Error(`dev generation ${id} is no longer available`);
    }
    return generation;
  }

  async load(): Promise<DevGraph> {
    const generation = await this.createGeneration(1);
    this.generations.set(1, generation);
    this.currentId = 1;
    return generation.graph;
  }

  private async createGeneration(id: number): Promise<Generation> {
    const session = new CoreSession(this.shared);
    try {
      const graph = await session.devLoad(this.config);
      const generation: Generation = {
        id,
        session,
        graph: {
          bundles: graph.bundles,
          modules: [],
          references: [],
          assets: [],
          cssAssets: [],
          watchFiles: [],
          watchDirs: [],
        },
        modules: new Map(),
        moduleIndex: new Map(),
        referenceIndex: new Map(),
        assetIndex: new Map(),
        cssAssetIndex: new Map(),
        watchFileSet: new Set(),
        watchDirSet: new Set(),
        code: new Map(),
        codeLoading: new Map(),
        refcount: 0,
        disposed: false,
        seeded: new Set(),
      };
      this.mergeGraph(generation, graph);
      return generation;
    } catch (error) {
      session.close();
      throw error;
    }
  }

  /**
   * Merge a graph snapshot or delta into a generation. The
   * core sends the full graph on devLoad and only changed
   * metadata afterwards; merging is additive and in place
   * (identity-keyed positions), so a one-module delta costs
   * O(delta), not O(graph).
   */
  private mergeGraph(generation: Generation, graph: DevGraph) {
    generation.graph.bundles = graph.bundles;
    for (const mod of graph.modules) {
      const existing = generation.modules.get(mod.id);
      // Loaded state is monotonic within a generation; a
      // stale snapshot merging late must not regress it.
      if (existing?.loaded && !mod.loaded) continue;
      generation.modules.set(mod.id, mod);
      const position = generation.moduleIndex.get(mod.id);
      if (position === undefined) {
        generation.moduleIndex.set(mod.id, generation.graph.modules.length);
        generation.graph.modules.push(mod);
      } else {
        generation.graph.modules[position] = mod;
      }
    }
    for (const ref of graph.references) {
      const key = `${ref.target}\0${ref.isClient}`;
      const position = generation.referenceIndex.get(key);
      if (position === undefined) {
        generation.referenceIndex.set(key, generation.graph.references.length);
        generation.graph.references.push(ref);
      } else {
        generation.graph.references[position] = ref;
      }
    }
    for (const asset of graph.assets) {
      const position = generation.assetIndex.get(asset.file);
      if (position === undefined) {
        generation.assetIndex.set(asset.file, generation.graph.assets.length);
        generation.graph.assets.push(asset);
      } else {
        generation.graph.assets[position] = asset;
      }
    }
    for (const asset of graph.cssAssets) {
      const position = generation.cssAssetIndex.get(asset.id);
      if (position === undefined) {
        generation.cssAssetIndex.set(asset.id, generation.graph.cssAssets.length);
        generation.graph.cssAssets.push(asset);
      } else {
        generation.graph.cssAssets[position] = asset;
      }
    }
    for (const file of graph.watchFiles) {
      if (generation.watchFileSet.has(file)) continue;
      generation.watchFileSet.add(file);
      generation.graph.watchFiles.push(file);
    }
    for (const dir of graph.watchDirs) {
      if (generation.watchDirSet.has(dir)) continue;
      generation.watchDirSet.add(dir);
      generation.graph.watchDirs.push(dir);
    }
    for (const listener of this.discoverListeners) listener();
  }

  /** Rebuild merge indexes after code that rewrites
   * generation.graph directly (structural seeding). */
  private rebuildGraphIndexes(generation: Generation) {
    generation.moduleIndex = new Map(generation.graph.modules.map((mod, i) => [mod.id, i]));
    generation.referenceIndex = new Map(
      generation.graph.references.map((ref, i) => [`${ref.target}\0${ref.isClient}`, i]),
    );
    generation.assetIndex = new Map(generation.graph.assets.map((asset, i) => [asset.file, i]));
    generation.cssAssetIndex = new Map(generation.graph.cssAssets.map((asset, i) => [asset.id, i]));
    generation.watchFileSet = new Set(generation.graph.watchFiles);
    generation.watchDirSet = new Set(generation.graph.watchDirs);
  }

  onInvalidate(listener: (files: string[]) => void) {
    this.listeners.push(listener);
  }

  onUpdate(listener: (update: HmrUpdate) => void) {
    this.updateListeners.push(listener);
  }

  onDiscover(listener: () => void) {
    this.discoverListeners.push(listener);
  }

  onDisposeGeneration(listener: (generation: number, ids: string[]) => void) {
    this.disposeListeners.push(listener);
  }

  module(id: string, generation?: number): GraphModule | undefined {
    return this.generationById(generation).modules.get(id);
  }

  version(id: string): number {
    return this.versions.get(id) ?? 1;
  }

  /** Copies/assets/environments index for one generation,
   * rebuilt when its graph grows. Finalize mints a URL per
   * import, so copy determination must not scan the graph
   * per mint. */
  private graphIndex(generation: Generation) {
    const cached = this.graphIndexCache;
    if (
      cached &&
      cached.generationId === generation.id &&
      cached.moduleCount === generation.modules.size &&
      cached.assetCount === generation.graph.assets.length
    ) {
      return cached;
    }
    const copies = new Map<string, Set<string | null>>();
    const environmentsByBundle = new Map<string, Set<string>>();
    for (const [name, bundle] of Object.entries(this.config.bundles ?? {})) {
      environmentsByBundle.set(name, new Set(Object.keys(bundle.graph?.environments ?? {})));
    }
    for (const mod of generation.modules.values()) {
      if (!mod.bundle) continue;
      const key = `${mod.bundle}\0${mod.file}\0${mod.variant ?? ""}`;
      let envs = copies.get(key);
      if (!envs) copies.set(key, (envs = new Set()));
      envs.add(mod.environment);
      if (mod.environment) {
        let names = environmentsByBundle.get(mod.bundle);
        if (!names) environmentsByBundle.set(mod.bundle, (names = new Set()));
        names.add(mod.environment);
      }
    }
    const assetsBySource = new Map<string, DevGraph["assets"]>();
    for (const asset of generation.graph.assets) {
      const list = assetsBySource.get(asset.source) ?? [];
      list.push(asset);
      assetsBySource.set(asset.source, list);
    }
    const index = {
      generationId: generation.id,
      moduleCount: generation.modules.size,
      assetCount: generation.graph.assets.length,
      copies,
      assetsBySource,
      environmentsByBundle,
    };
    this.graphIndexCache = index;
    return index;
  }

  /** URL path segments for a file (or virtual id) in a
   * bundle/environment, per the grammar above. With
   * forceContext the context segment is always present
   * (@root for the root environment): the collision
   * fallback when the plain path was minted for another
   * copy first. */
  private urlPathFor(
    parts: CanonicalParts & { bundle: string },
    generation: Generation,
    forceContext = false,
  ): string {
    const index = this.graphIndex(generation);
    const copies = new Set(
      index.copies.get(`${parts.bundle}\0${parts.file}\0${parts.variant ?? ""}`) ?? [],
    );
    copies.add(parts.environment);
    const segments = [`@${encodeSegment(parts.bundle)}`];
    let hasContext = false;
    if (forceContext || copies.size > 1) {
      if (parts.environment) {
        segments.push(contextSegment(parts.environment));
        hasContext = true;
      } else if (forceContext) {
        segments.push("@root");
        hasContext = true;
      }
    }
    const environmentNames = index.environmentsByBundle.get(parts.bundle) ?? new Set<string>();
    // A literal first path segment that could be read as a
    // context/marker segment is escaped. After a context
    // segment only the @fs/@virtual markers are ambiguous.
    const pushPathSegments = (pathSegments: string[]) => {
      pathSegments.forEach((segment, i) => {
        if (i === 0) {
          const ambiguous = hasContext
            ? segment === "@fs" || segment === "@virtual"
            : segment === "@fs" ||
              segment === "@virtual" ||
              segment === "@root" ||
              environmentNames.has(segment);
          segments.push(ambiguous ? escapeFirstSegment(segment) : encodeSegment(segment));
        } else {
          segments.push(encodeSegment(segment));
        }
      });
    };
    if (isVirtualFile(parts.file)) {
      segments.push("@virtual", ...this.virtualSegments(parts.file));
    } else {
      const display = displayFile(parts.file);
      const absolute = canonicalPath(
        path.isAbsolute(display) ? display : path.resolve(this.root, display),
      );
      const relative = path.relative(this.workspaceRoot, absolute);
      if (relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) {
        segments.push("@fs");
        for (const segment of absolute.split(path.sep).filter(Boolean)) {
          segments.push(encodeSegment(segment));
        }
      } else {
        pushPathSegments(relative.split(path.sep).filter(Boolean));
      }
    }
    return `/${segments.join("/")}`;
  }

  /** Segments after @virtual for a virtual id (grammar above). */
  private virtualSegments(file: string): string[] {
    if (file.startsWith("\0")) {
      return ["@0", ...file.slice(1).split("/").map(encodeSegment)];
    }
    const colon = file.indexOf(":");
    const scheme = file.slice(0, colon);
    const rest = file.slice(colon + 1);
    const restSegments = rest.split("/");
    if (scheme !== "jundle") {
      return [encodeSegment(scheme), ...restSegments.map(encodeSegment)];
    }
    const first = restSegments[0];
    const plainFirst = first !== "" && !first.startsWith("@") && first !== "." && first !== "..";
    if (restSegments.length === 1 && plainFirst) return [encodeSegment(rest)];
    if (restSegments.length > 1 && plainFirst) {
      // Escape the first segment so the path cannot be read
      // as the <scheme>/<rest> form.
      return [encodeSegmentPrefix(first, 1), ...restSegments.slice(1).map(encodeSegment)];
    }
    return ["@jundle", ...restSegments.map(encodeSegment)];
  }

  /** Minted URL path for a canonical id, memoized and
   * registered so requests round-trip to this exact id. */
  private modulePath(id: string, generation: Generation): string {
    const memoized = this.urlPathById.get(id);
    if (memoized) return memoized;
    const mod = generation.modules.get(id);
    const parts: CanonicalParts | null =
      mod && mod.bundle
        ? {
            bundle: mod.bundle,
            environment: mod.environment,
            file: mod.file,
            variant: mod.variant,
          }
        : parseCanonicalId(id);
    if (!parts || !parts.bundle) {
      // External (or unparseable) id: finalize computes a
      // replacement for it but the token never appears in
      // code (externals keep their specifier), so the exact
      // string is unobservable. Keep the specifier.
      return parts?.file ?? id;
    }
    const withBundle = parts as CanonicalParts & { bundle: string };
    let urlPath = this.urlPathFor(withBundle, generation);
    let ownerKey = `${normalizeUrlPath(urlPath)}\0${parts.variant ?? ""}`;
    const owner = this.urlOwnerByPath.get(ownerKey);
    if (owner !== undefined && owner !== id) {
      // The plain path was minted for another copy before
      // this copy was discovered; name the context
      // explicitly so both URLs stay exact.
      urlPath = this.urlPathFor(withBundle, generation, true);
      ownerKey = `${normalizeUrlPath(urlPath)}\0${parts.variant ?? ""}`;
      const forcedOwner = this.urlOwnerByPath.get(ownerKey);
      if (forcedOwner !== undefined && forcedOwner !== id) {
        // A query-derived display path can collide with a
        // real file of the derived name (App.svelte.css);
        // suffix the sanitized query so both stay exact.
        const queryAt = parts.file.indexOf("?");
        if (queryAt === -1) {
          throw new Error(`dev URL ${urlPath} is ambiguous between "${forcedOwner}" and "${id}"`);
        }
        const suffix = parts.file
          .slice(queryAt + 1)
          .replace(/[^A-Za-z0-9]+/g, "-")
          .replace(/^-|-$/g, "");
        urlPath = `${urlPath}+${suffix}`;
        ownerKey = `${normalizeUrlPath(urlPath)}\0${parts.variant ?? ""}`;
        const suffixedOwner = this.urlOwnerByPath.get(ownerKey);
        if (suffixedOwner !== undefined && suffixedOwner !== id) {
          throw new Error(`dev URL ${urlPath} is ambiguous between "${suffixedOwner}" and "${id}"`);
        }
      }
    }
    this.urlOwnerByPath.set(ownerKey, id);
    this.urlPathById.set(id, urlPath);
    return urlPath;
  }

  /** Browser URL for a module: /@<bundle>/[<context>/]<path>?v=<version>. */
  moduleUrl(id: string, generationId?: number): string {
    const generation = this.generationById(generationId);
    const urlPath = this.modulePath(id, generation);
    if (!urlPath.startsWith("/@")) return urlPath;
    const mod = generation.modules.get(id);
    const parts = mod
      ? { bundle: mod.bundle, file: mod.file, variant: mod.variant, css: mod.css }
      : { bundle: null, file: "", variant: null, ...parseCanonicalId(id), css: false };
    const params = [`v=${this.version(id)}`];
    if (parts.variant) {
      params.push(`type=${encodeURIComponent(parts.variant).replace(/%3A/g, ":")}`);
    } else {
      const plainKey = normalizeUrlPath(urlPath);
      const plainKind = this.plainPathKind.get(plainKey);
      const assetKnown =
        parts.bundle !== null &&
        (this.graphIndex(generation).assetsBySource.get(parts.file) ?? []).some(
          (asset) => asset.bundle === parts.bundle,
        );
      if (plainKind === "module") {
        // Plain path already minted as this module; it keeps
        // serving the module even if an asset registers later.
      } else if (
        plainKind !== undefined ||
        parts.css ||
        parts.file.endsWith(".css") ||
        assetKnown
      ) {
        // The plain path serves the stylesheet/asset bytes;
        // the JS module needs the explicit marker.
        params.push("import");
      } else {
        this.plainPathKind.set(plainKey, "module");
      }
    }
    return `${urlPath}?${params.join("&")}`;
  }

  /** Browser URL for a CSS module's stylesheet text. The
   * version, when passed, busts the client's stylesheet
   * link: HMR updates and the finalized stylesheet hints
   * pass the module's current version so a reload that
   * changed the generated CSS re-fetches it instead of
   * deduping against the existing link. */
  cssUrl(id: string, version?: number, generationId?: number): string {
    const generation = this.generationById(generationId);
    const urlPath = this.modulePath(id, generation);
    const params: string[] = [];
    const plainKey = normalizeUrlPath(urlPath);
    const plainKind = this.plainPathKind.get(plainKey);
    if (plainKind === undefined) this.plainPathKind.set(plainKey, "css");
    else if (plainKind !== "css") params.push("css");
    if (version !== undefined) params.push(`v=${version}`);
    return params.length ? `${urlPath}?${params.join("&")}` : urlPath;
  }

  /** Browser URL for a url asset's bytes: stable source
   * path under its bundle, no version/generation (ETag
   * revalidation reuses unchanged bytes). */
  assetUrl(file: string, bundle?: string, generationId?: number): string {
    const generation = this.generationById(generationId);
    const clientBundle = this.config.clientBundle ?? "browser";
    const assets = this.graphIndex(generation).assetsBySource.get(file) ?? [];
    const assetBundle =
      bundle ??
      assets.find((asset) => asset.bundle === clientBundle)?.bundle ??
      assets[0]?.bundle ??
      clientBundle;
    const urlPath = this.urlPathFor(
      { bundle: assetBundle, environment: null, file, variant: null },
      generation,
    );
    const plainKey = normalizeUrlPath(urlPath);
    const plainKind = this.plainPathKind.get(plainKey);
    if (plainKind === undefined) {
      this.plainPathKind.set(plainKey, "asset");
      return urlPath;
    }
    return plainKind === "asset" ? urlPath : `${urlPath}?asset`;
  }

  /**
   * Parse a dev URL pathname back to its bundle/file and,
   * for module/CSS representations, the exact canonical
   * id. Returns null when the first segment is not a known
   * bundle (not a dev URL: publicDir/app routes keep it).
   */
  parseDevUrl(
    pathname: string,
    searchParams: URLSearchParams,
    generationId?: number,
  ):
    | { bundle: string; file: string; variant: string | null; id: string }
    | { error: string }
    | null {
    const generation = this.generationById(generationId);
    const rawSegments = pathname.split("/").slice(1);
    if (rawSegments.length < 2 || !rawSegments[0].startsWith("@")) return null;
    if (rawSegments.slice(1).every((segment) => segment === "")) return null;
    let bundle: string;
    try {
      bundle = decodeSegment(rawSegments[0].slice(1));
    } catch {
      return null;
    }
    const knownBundles = new Set([
      ...Object.keys(this.config.bundles ?? {}),
      ...Object.keys(generation.graph.bundles),
    ]);
    if (!knownBundles.has(bundle)) return null;
    const variant = searchParams.get("type");
    // A minted path round-trips exactly, even if discovery
    // has since made its plain spelling ambiguous.
    const owner = this.urlOwnerByPath.get(`${normalizeUrlPath(pathname)}\0${variant ?? ""}`);
    if (owner !== undefined) {
      const parts = parseCanonicalId(owner);
      return { bundle, file: parts?.file ?? "", variant, id: owner };
    }
    const index = this.graphIndex(generation);
    const environmentNames = index.environmentsByBundle.get(bundle) ?? new Set<string>();
    let segments = rawSegments.slice(1);
    let environment: string | null | undefined;
    try {
      const first = segments[0];
      if (first === "@root") {
        environment = null;
        segments = segments.slice(1);
      } else if (first !== "@fs" && first !== "@virtual") {
        const decoded = decodeSegment(first);
        if (environmentNames.has(decoded) && first === contextSegment(decoded)) {
          environment = decoded;
          segments = segments.slice(1);
        }
      }
      if (segments.length === 0) return { error: `dev URL ${pathname} names no module` };
      let file: string;
      if (segments[0] === "@fs") {
        const absolute = `/${segments.slice(1).map(decodeSegment).join("/")}`;
        file = path.relative(this.root, absolute).split(path.sep).join("/");
      } else if (segments[0] === "@virtual") {
        file = this.virtualFile(segments.slice(1));
      } else {
        const absolute = path.join(this.workspaceRoot, ...segments.map(decodeSegment));
        file = path.relative(this.root, absolute).split(path.sep).join("/");
      }
      if (environment !== undefined) {
        return {
          bundle,
          file,
          variant,
          id: canonicalId({ bundle, environment, file, variant }),
        };
      }
      // A query-derived module's display path (App.svelte.css)
      // is not its file; resolve an unminted one by display
      // name against the graph.
      if (!index.copies.has(`${bundle}\0${file}\0${variant ?? ""}`)) {
        const derived = [...generation.modules.values()].filter(
          (mod) =>
            mod.bundle === bundle &&
            (mod.variant ?? null) === variant &&
            mod.file.includes("?") &&
            displayFile(mod.file) === file,
        );
        if (derived.length > 0) file = derived[0].file;
      }
      // No context segment: the sole copy, else the
      // root-environment copy (the one minted plain).
      const copies = index.copies.get(`${bundle}\0${file}\0${variant ?? ""}`) ?? new Set();
      if (copies.size === 1) {
        const [only] = copies;
        return {
          bundle,
          file,
          variant,
          id: canonicalId({ bundle, environment: only, file, variant }),
        };
      }
      if (copies.size === 0 || copies.has(null)) {
        return {
          bundle,
          file,
          variant,
          id: canonicalId({ bundle, environment: null, file, variant }),
        };
      }
      return {
        error:
          `dev URL ${pathname} is ambiguous: ${file} has copies in environments ` +
          `${[...copies].join(", ")} of bundle "${bundle}"; name one in the path`,
      };
    } catch (error) {
      return { error: error instanceof Error ? error.message : String(error) };
    }
  }

  /** Inverse of virtualSegments. */
  private virtualFile(segments: string[]): string {
    if (segments.length === 0) throw new Error("dev URL @virtual names no module");
    const [first, ...rest] = segments;
    if (first === "@0") return `\0${rest.map(decodeSegment).join("/")}`;
    if (first.startsWith("@")) {
      return `${decodeSegment(first.slice(1))}:${rest.map(decodeSegment).join("/")}`;
    }
    if (segments.length === 1) return `jundle:${decodeSegment(first)}`;
    if (first.startsWith("%")) {
      return `jundle:${segments.map(decodeSegment).join("/")}`;
    }
    return `${decodeSegment(first)}:${rest.map(decodeSegment).join("/")}`;
  }

  /** Which representation a plain dev URL path was minted
   * as, if it was minted at all. */
  plainDevUrlKind(pathname: string): "module" | "css" | "asset" | undefined {
    return this.plainPathKind.get(normalizeUrlPath(pathname));
  }

  /** Whether a url asset is registered for bundle+source. */
  hasAsset(bundle: string, file: string, generationId?: number): boolean {
    const generation = this.generationById(generationId);
    return (this.graphIndex(generation).assetsBySource.get(file) ?? []).some(
      (asset) => asset.bundle === bundle,
    );
  }

  /**
   * Pin a generation for in-flight work: the current one by
   * default, or a specific retained generation by id (e.g.
   * an asset/CSS request carrying an explicit ?g=). The
   * generation's core session and module code stay alive
   * until every pin drains; dispose listeners fire only
   * after that drain. Pinning a generation that is already
   * gone is a loud error, never a silent fall-back to the
   * current generation (which would serve wrong content).
   */
  pinGeneration(generationId?: number): { generation: number; release: () => void } {
    const generation = this.generationById(generationId);
    generation.refcount++;
    let released = false;
    return {
      generation: generation.id,
      release: () => {
        if (released) return;
        released = true;
        generation.refcount--;
        this.maybeDispose(generation);
      },
    };
  }

  /** Rewrite the core's dev asset references in CSS text
   * (url() targets, emitted as /__jundle/asset/<source>)
   * to beautified asset URLs. Known assets replace exactly
   * (sources may contain spaces); a remaining reference is
   * an asset the core registered during this render, which
   * the host graph has not merged yet. */
  private rewriteCssAssets(text: string, generation: Generation, bundle?: string): string {
    let out = text;
    const assets = [...generation.graph.assets].sort((a, b) => b.source.length - a.source.length);
    for (const asset of assets) {
      out = out
        .split(`/__jundle/asset/${asset.source}`)
        .join(this.assetUrl(asset.source, asset.bundle, generation.id));
    }
    return out.replace(/\/__jundle\/asset\/([^\s"'()]+)/g, (_match, rest: string) => {
      const suffixAt = rest.search(/[?#]/);
      const source = suffixAt === -1 ? rest : rest.slice(0, suffixAt);
      const suffix = suffixAt === -1 ? "" : rest.slice(suffixAt);
      return `${this.assetUrl(source, bundle, generation.id)}${suffix}`;
    });
  }

  /** CSS text for a module, from the requested generation's session. */
  async css(id: string, generationId?: number): Promise<string> {
    const generation = this.generationById(generationId);
    // Rediscover an undiscovered copy named by its URL;
    // devCss reports the real error if it does not exist.
    await this.ensureCoreModule(id, generation).catch(() => null);
    const bundle = generation.modules.get(id)?.bundle ?? undefined;
    const text = this.rewriteCssAssets(await generation.session.devCss(id), generation, bundle);
    // Record the baseline for change detection, but only
    // from the current generation: an explicit ?g= request
    // for a retained older generation must not rewind it.
    if (generation.id === this.currentId) {
      this.cssHashes.set(id, createHash("sha256").update(text).digest("hex"));
    }
    return text;
  }

  /** Asset bytes, from the requested generation's session. */
  async asset(file: string, generationId?: number): Promise<Buffer> {
    return this.generationById(generationId).session.devAsset(file);
  }

  private maybeDispose(generation: Generation) {
    if (
      generation.id === this.currentId ||
      generation.id === this.retainedId ||
      generation.refcount > 0 ||
      generation.disposed
    ) {
      return;
    }
    generation.disposed = true;
    const ids = [...generation.modules.keys()];
    generation.session.close();
    this.generations.delete(generation.id);
    for (const listener of this.disposeListeners) listener(generation.id, ids);
  }

  async resolve(
    bundle: string,
    environment: string | undefined,
    specifier: string,
    importer: string,
    generationId?: number,
  ): Promise<{ id: string; external: boolean }> {
    const generation = this.generationById(generationId);
    const importerFile = generation.modules.get(importer)?.file ?? importer;
    const resolved = await generation.session.devResolve({
      bundle,
      environment,
      specifier,
      importer: importerFile,
    });
    this.mergeGraph(generation, resolved.graph);
    return { id: resolved.id, external: resolved.external };
  }

  /** Canonical id for an entry, transforming that entry shallowly. */
  async entryId(
    bundle: string,
    environment: string | undefined,
    entry: string | EntryConfig,
    generationId?: number,
  ): Promise<string> {
    const generation = this.generationById(generationId);
    const request = typeof entry === "string" ? entry : entry.request;
    const env = typeof entry === "string" ? environment : (entry.environment ?? environment);
    const existing = generation.modules.get(request);
    if (existing?.loaded) return request;
    const { id, graph } = await generation.session.devLoadRoot({
      bundle,
      environment: env,
      request,
    });
    this.mergeGraph(generation, graph);
    return id;
  }

  /** Transform one discovered module shallowly if needed. */
  async ensureModule(id: string, generationId?: number): Promise<GraphModule> {
    const generation = this.generationById(generationId);
    let mod = generation.modules.get(id);
    if (!mod) {
      // A canonical id for a copy that has not been
      // discovered yet (e.g. the client-bundle copy of a
      // client component, first requested by the browser
      // through the flight manifest): rediscover it from
      // its bundle/environment/file parts.
      const parsed = /^([^:]+)(?::([^:]+))?::(.+)$/.exec(id);
      if (parsed) {
        const { graph } = await generation.session.devLoadRoot({
          bundle: parsed[1],
          environment: parsed[2],
          // A virtual file has no path to resolve; the
          // canonical id itself names its placeholder.
          request: isVirtualFile(parsed[3])
            ? id
            : parsed[3].startsWith(".")
              ? parsed[3]
              : `./${parsed[3]}`,
        });
        this.mergeGraph(generation, graph);
        mod = generation.modules.get(id);
      }
    }
    if (!mod) throw new Error(`unknown dev module "${id}"`);
    if (mod.loaded) return mod;
    const { graph } = await generation.session.devLoadRoot({
      bundle: mod.bundle ?? this.config.serverBundle ?? "node",
      environment: mod.environment ?? undefined,
      request: id,
    });
    this.mergeGraph(generation, graph);
    mod = generation.modules.get(id);
    if (!mod) throw new Error(`unknown dev module "${id}"`);
    return mod;
  }

  /**
   * Like ensureModule, but also loads the module in this
   * generation's core session when its metadata was seeded
   * from the previous generation. Metadata traversal
   * (closure expansion) uses ensureModule and stays cheap;
   * code/CSS requests need the core to know the module.
   */
  private async ensureCoreModule(id: string, generation: Generation): Promise<GraphModule> {
    const mod = await this.ensureModule(id, generation.id);
    if (!generation.seeded.has(id)) return mod;
    const { graph } = await generation.session.devLoadRoot({
      bundle: mod.bundle ?? this.config.serverBundle ?? "node",
      environment: mod.environment ?? undefined,
      request: id,
    });
    this.mergeGraph(generation, graph);
    generation.seeded.delete(id);
    return generation.modules.get(id) ?? mod;
  }

  async moduleCode(id: string, generationId?: number): Promise<DevModuleCode> {
    const generation = this.generationById(generationId);
    const mod = await this.ensureCoreModule(id, generation);
    const manifestSignature =
      mod.file === "jundle:ssr-manifest" || mod.file === "jundle:server-functions-manifest"
        ? JSON.stringify([
            generation.graph.references,
            this.manifestTargets(generation, mod.file).map((target) => target.id),
          ])
        : "";
    const cacheKey = `${id}\0${manifestSignature}`;
    const cached = generation.code.get(cacheKey);
    if (cached) return cached;
    // Concurrent requests share one expansion; otherwise
    // closure-token expansion can race graph discovery and
    // cache different code for the same module.
    let loading = generation.codeLoading.get(cacheKey);
    if (!loading) {
      loading = this.moduleCodeUncached(generation, mod, id, manifestSignature, cacheKey).finally(
        () => generation.codeLoading.delete(cacheKey),
      );
      generation.codeLoading.set(cacheKey, loading);
    }
    return loading;
  }

  private async moduleCodeUncached(
    generation: Generation,
    mod: GraphModule,
    id: string,
    manifestSignature: string,
    cacheKey: string,
  ): Promise<DevModuleCode> {
    let code: DevModuleCode;
    if (manifestSignature) {
      await this.crawlManifestClosure(generation);
      const targets = this.manifestTargets(generation, mod.file);
      const imports = targets.map((target, i) => ({
        specifier: target.id,
        token: `__JUNDLE_DEV_IMPORT_${i}__`,
        target: target.target,
        external: false,
        kind: "dynamic",
        bindings: [],
      }));
      code = { id, code: this.manifestCode(generation, mod.file, imports), imports };
    } else {
      code = await generation.session.devModule(id);
      if (code.graph) {
        this.mergeGraph(generation, code.graph);
        // The graph delta is merged; retaining it on every
        // cached module would keep a graph copy per module.
        delete code.graph;
      }
      code = { ...code, code: await this.expandClosureTokens(generation, code.code) };
    }
    generation.code.set(cacheKey, code);
    // A CSS module's JS is only a link stub; the stylesheet
    // text is its real content, so hash that too. Without
    // it a style-only edit — an external .css file, or a
    // component <style> block whose compiled JS is
    // unchanged — bumps no version, computes no HMR update,
    // and the browser keeps the stale stylesheet.
    let cssHash: string | undefined;
    if (mod.css) {
      // Hash the served text (asset URLs rewritten), the
      // same text css() baselines from a <link> fetch.
      const text = this.rewriteCssAssets(
        await generation.session.devCss(id),
        generation,
        mod.bundle ?? undefined,
      );
      cssHash = createHash("sha256").update(text).digest("hex");
    }
    const hash = createHash("sha256")
      .update(cssHash ? `${code.code}\0${cssHash}` : code.code)
      .digest("hex");
    const previousHash = this.hashes.get(id);
    const previousCssHash = this.cssHashes.get(id);
    if (
      (previousHash !== undefined && previousHash !== hash) ||
      // The module was only ever fetched as a stylesheet
      // <link>, never as JS: compare against the served
      // text baseline instead.
      (previousHash === undefined &&
        cssHash !== undefined &&
        previousCssHash !== undefined &&
        previousCssHash !== cssHash)
    ) {
      this.versions.set(id, this.version(id) + 1);
    }
    this.hashes.set(id, hash);
    if (cssHash !== undefined && generation.id >= this.currentId) {
      this.cssHashes.set(id, cssHash);
    }
    return code;
  }

  private manifestTargets(generation: Generation, file: string) {
    const isSsr = file === "jundle:ssr-manifest";
    const clientBundle = this.config.clientBundle ?? "browser";
    return generation.graph.references
      .filter((ref) => ref.isClient === isSsr)
      .map((ref) => {
        if (!ref.isClient) {
          return { id: serverModuleId(ref.file), target: ref.target, exports: ref.exports };
        }
        // The client reference id is what the browser loads,
        // mirroring production's client chunk URL: the dev
        // module URL of the client-bundle copy. The loader
        // still imports the SSR copy for server rendering.
        const clientCopy =
          [...generation.modules.values()].find(
            (mod) => mod.file === ref.file && mod.bundle === clientBundle,
          )?.id ?? `${clientBundle}::${ref.file}`;
        return {
          id: this.moduleUrl(clientCopy, generation.id),
          target: ref.target,
          exports: ref.exports,
        };
      });
  }

  private manifestCode(
    generation: Generation,
    file: string,
    imports: DevModuleCode["imports"],
  ): string {
    const targets = this.manifestTargets(generation, file);
    const loaders = targets
      .map(
        (target, i) =>
          `${JSON.stringify(target.id)}: () => import(${JSON.stringify(imports[i]?.token ?? target.target)})`,
      )
      .join(", ");
    const referenceExports = Object.fromEntries(
      targets.map((target) => [target.id, target.exports]),
    );
    let code =
      `export default {${loaders}};\n` +
      `export const referenceExports = ${JSON.stringify(referenceExports)};\n`;
    if (file === "jundle:ssr-manifest") {
      const serverExports = Object.fromEntries(
        generation.graph.references
          .filter((ref) => !ref.isClient)
          .map((ref) => [serverModuleId(ref.file), ref.exports]),
      );
      code += `export const serverReferenceExports = ${JSON.stringify(serverExports)};\n`;
    }
    return code;
  }

  /**
   * A manifest module's content is the reference registry, so
   * requesting it crawls the discovered entry closure
   * (transforming each module shallowly) to register every
   * reachable client/server reference.
   */
  private async crawlManifestClosure(generation: Generation) {
    const roots = new Set<string>();
    for (const bundle of Object.values(generation.graph.bundles)) {
      for (const entry of bundle.entries) roots.add(entry);
      for (const entry of bundle.serverEntries) roots.add(entry);
    }
    for (const mod of generation.modules.values()) {
      if (mod.loaded) roots.add(mod.id);
    }
    const seen = new Set<string>();
    const visit = async (id: string): Promise<void> => {
      if (seen.has(id)) return;
      seen.add(id);
      const mod = generation.modules.get(id);
      if (!mod || mod.kind === "external") return;
      const loaded = await this.ensureModule(id, generation.id);
      if (loaded.referenceTarget) await visit(loaded.referenceTarget);
      for (const imp of loaded.imports) {
        if (!imp.external) await visit(imp.target);
      }
      for (const css of loaded.cssImports) await visit(css.target);
      for (const entry of loaded.clientEntryImports) await visit(entry);
    };
    for (const root of roots) await visit(root);
  }

  private async expandClosureTokens(generation: Generation, code: string): Promise<string> {
    let out = code;
    for (const match of out.matchAll(/"__JUNDLE_DEV_CLIENT_ENTRIES__:([^"]+)"/g)) {
      const entries = await this.clientEntries(generation, match[1]);
      out = out.replace(
        match[0],
        entries.map((id) => JSON.stringify(`__JUNDLE_DEV_MODULE__:${id}`)).join(", "),
      );
    }
    for (const match of out.matchAll(/"__JUNDLE_DEV_CSS_ASSETS__:([^"]+)"/g)) {
      const assets = await this.cssAssets(generation, match[1]);
      out = out.replace(
        match[0],
        assets.map((id) => JSON.stringify(`__JUNDLE_DEV_CSS__:${id}`)).join(", "),
      );
    }
    // type: "assets" imports: the script is the target
    // entry's dev module URL (no preloads in dev); styles
    // are the CSS closure the entry reaches.
    for (const match of out.matchAll(/"__JUNDLE_DEV_ASSETS_SCRIPTS__:([^"]+)"/g)) {
      const target = await this.assetsScriptTarget(generation, match[1]);
      out = out.replace(match[0], target ? JSON.stringify(`__JUNDLE_DEV_MODULE__:${target}`) : "");
    }
    for (const match of out.matchAll(/"__JUNDLE_DEV_ASSETS_STYLES__:([^"]+)"/g)) {
      const assets = await this.assetsStyles(generation, match[1]);
      out = out.replace(
        match[0],
        assets.map((id) => JSON.stringify(`__JUNDLE_DEV_CSS__:${id}`)).join(", "),
      );
    }
    return out;
  }

  private directImporters(generation: Generation, root: string): GraphModule[] {
    return [...generation.modules.values()].filter(
      (mod) => mod.loaded && mod.imports.some((imp) => imp.target === root),
    );
  }

  private async clientEntries(generation: Generation, root: string): Promise<string[]> {
    const result: string[] = [];
    const seen = new Set<string>();
    const visit = async (id: string): Promise<void> => {
      if (seen.has(id)) return;
      seen.add(id);
      let mod = generation.modules.get(id);
      if (!mod || mod.kind === "external") return;
      // A placeholder's kind is only known once transformed:
      // a "use client-entry" module imported from a server
      // graph becomes a client_entry reference node then.
      if (mod.kind !== "client_entry" && !mod.loaded) {
        mod = await this.ensureModule(id, generation.id);
      }
      if (mod.kind === "client_entry") {
        const target = mod.referenceTarget ?? id;
        if (!result.includes(target)) result.push(target);
        await visit(target);
        return;
      }
      const loaded = await this.ensureModule(id, generation.id);
      if (loaded.referenceTarget) await visit(loaded.referenceTarget);
      for (const entry of loaded.clientEntryImports) await visit(entry);
      for (const imp of loaded.imports) {
        if (!imp.external) await visit(imp.target);
      }
    };
    // Direct importers of a server entry contribute their
    // direct client-entry imports, mirroring production.
    for (const importer of this.directImporters(generation, root)) {
      for (const entry of importer.clientEntryImports) await visit(entry);
      for (const imp of importer.imports) {
        // Side-effect imports may be client entries whose
        // placeholder kind is not known until transformed.
        if (imp.bindings.length === 0) await visit(imp.target);
      }
    }
    await visit(root);
    return result;
  }

  private async cssAssets(generation: Generation, root: string): Promise<string[]> {
    const result: string[] = [];
    const seen = new Set<string>();
    const visit = async (id: string): Promise<void> => {
      if (seen.has(id)) return;
      seen.add(id);
      const mod = generation.modules.get(id);
      if (!mod || mod.kind === "external") return;
      if (mod.kind === "client_entry" || mod.kind === "server_entry") {
        if (mod.referenceTarget) await visit(mod.referenceTarget);
        return;
      }
      const loaded = await this.ensureModule(id, generation.id);
      if (loaded.css) {
        const clientBundle = this.config.clientBundle ?? "browser";
        if (loaded.bundle === clientBundle || loaded.bundle === null) {
          if (!result.includes(id)) result.push(id);
        }
        return;
      }
      if (loaded.referenceTarget) await visit(loaded.referenceTarget);
      for (const css of loaded.cssImports) await visit(css.target);
      for (const imp of loaded.imports) {
        if (!imp.external && imp.kind === "static") await visit(imp.target);
      }
      for (const entry of loaded.clientEntryImports) await visit(entry);
    };
    for (const importer of this.directImporters(generation, root)) {
      for (const css of importer.cssImports) await visit(css.target);
      for (const imp of importer.imports) {
        if (generation.modules.get(imp.target)?.css) await visit(imp.target);
      }
    }
    await visit(root);
    return result;
  }

  /** Dev script target for a type: "assets" entry: the
   * entry module itself (following a client-entry
   * reference), or null for a CSS-only entry. */
  private async assetsScriptTarget(generation: Generation, root: string): Promise<string | null> {
    let mod = generation.modules.get(root);
    if (!mod || mod.kind === "external") return null;
    if (mod.kind !== "client_entry" && mod.kind !== "server_entry" && !mod.loaded) {
      mod = await this.ensureModule(root, generation.id);
    }
    if (mod.kind === "client_entry" || mod.kind === "server_entry") {
      return mod.referenceTarget ?? root;
    }
    const loaded = await this.ensureModule(root, generation.id);
    return loaded.css ? null : root;
  }

  /** Styles for a type: "assets" entry: CSS closure in DFS
   * import order, copies in the entry's bundle or the
   * client bundle, deduped by file preferring the entry
   * bundle's copy. Mirrors production collectCssAssetsFor. */
  private async assetsStyles(generation: Generation, root: string): Promise<string[]> {
    const rootBundle = generation.modules.get(root)?.bundle ?? null;
    const clientBundle = this.config.clientBundle ?? "browser";
    const result: string[] = [];
    const seen = new Set<string>();
    const visit = async (id: string): Promise<void> => {
      if (seen.has(id)) return;
      seen.add(id);
      const mod = generation.modules.get(id);
      if (!mod || mod.kind === "external") return;
      if (mod.kind === "client_entry" || mod.kind === "server_entry") {
        if (mod.referenceTarget) await visit(mod.referenceTarget);
        return;
      }
      const loaded = await this.ensureModule(id, generation.id);
      if (loaded.css) {
        if (
          loaded.bundle === rootBundle ||
          loaded.bundle === clientBundle ||
          loaded.bundle === null
        ) {
          const existing = result.findIndex(
            (other) => generation.modules.get(other)?.file === loaded.file,
          );
          if (existing === -1) result.push(id);
          else if (loaded.bundle === rootBundle) result[existing] = id;
        }
        return;
      }
      // A type: "assets" synthetic module is data about
      // another entry: its target's styles are that
      // entry's, not this entry's CSS closure. Mirrors
      // production visitCssAssets.
      if (loaded.assetsTarget) return;
      if (loaded.referenceTarget) await visit(loaded.referenceTarget);
      for (const css of loaded.cssImports) await visit(css.target);
      for (const imp of loaded.imports) {
        if (!imp.external && imp.kind === "static") await visit(imp.target);
      }
      for (const entry of loaded.clientEntryImports) await visit(entry);
    };
    await visit(root);
    return result;
  }

  async transform(
    bundle: string,
    environment: string | undefined,
    id: string,
    generationId?: number,
  ): Promise<DevModule> {
    const generation = this.generationById(generationId);
    const canonical = generation.modules.has(id)
      ? id
      : await this.entryId(bundle, environment, id, generation.id);
    const mod = await this.ensureModule(canonical, generation.id);
    const code = await this.moduleCode(canonical, generation.id);
    return {
      id: canonical,
      bundle: mod.bundle ?? bundle,
      environment: mod.environment ?? environment,
      file: mod.file,
      code: code.code,
      map: code.map,
      imports: code.imports.map((imp) => ({
        specifier: imp.specifier,
        resolvedId: imp.target,
        external: imp.external,
      })),
      dependencies: [...this.shared.transformDependencies],
    };
  }

  /**
   * Finalize tokenized code for a consumer: browser URLs,
   * runner ids, or workerd module ids. Browser externals stay
   * exactly as written. Preloads never appear.
   */
  finalize(code: DevModuleCode, consumer: "browser" | "runner", generationId?: number): string {
    const generation = this.generationById(generationId);
    const importer = generation.modules.get(code.id);
    const clientBundle = this.config.clientBundle ?? "browser";
    let out = code.code;
    for (const imp of code.imports) {
      const target = generation.modules.get(imp.target);
      const erasedClientEntry =
        imp.bindings.length === 0 &&
        target?.kind === "client_entry" &&
        importer?.bundle !== clientBundle;
      const replacement = erasedClientEntry
        ? consumer === "browser"
          ? "/__jundle/empty.js"
          : "jundle:empty"
        : consumer === "browser"
          ? this.moduleUrl(imp.target, generation.id)
          : imp.target;
      out = out.split(JSON.stringify(imp.token)).join(JSON.stringify(replacement));
      out = out.split(`'${imp.token}'`).join(JSON.stringify(replacement));
    }
    // Client-entry asset hints are browser URLs no matter
    // which consumer evaluates the module: a server entry
    // passes them to preinitModule for the HTML response.
    out = out.replace(/"__JUNDLE_DEV_MODULE__:([^"]+)"/g, (_match, id: string) =>
      JSON.stringify(this.moduleUrl(id, generation.id)),
    );
    out = out.replace(
      /"__JUNDLE_DEV_REFERENCE__:([^"#]+)(#[^"]*)?"/g,
      (_match, id: string, suffix: string | undefined) =>
        JSON.stringify(`${this.moduleUrl(id, generation.id)}${suffix ?? ""}`),
    );
    // The stylesheet URL carries the CSS module's current
    // version, like the module URLs above: after a server
    // reload the flight payload's stylesheet hint must name
    // the new version or React's preinit dedupes against the
    // existing <link> and the browser never re-fetches the
    // CSS the edit changed.
    out = out.replace(/"__JUNDLE_DEV_CSS__:([^"]+)"/g, (_match, id: string) =>
      JSON.stringify(this.cssUrl(id, this.version(id), generation.id)),
    );
    // A url asset token names only the source; the asset's
    // bundle is the url:<bundle> variant of the synthetic
    // module carrying the token, else the registered
    // asset's bundle (assetUrl resolves it).
    const assetBundle = importer?.variant?.startsWith("url:")
      ? importer.variant.slice("url:".length)
      : undefined;
    out = out.replace(/"__JUNDLE_DEV_ASSET__:([^"]+)"/g, (_match, file: string) =>
      JSON.stringify(this.assetUrl(file, assetBundle, generation.id)),
    );
    return out;
  }

  /**
   * Files changed: start a new generation (fresh core
   * session, shallow rediscovery), retransform only changed
   * and closure-sensitive modules to compute the HMR update,
   * and keep the last good generation serving on error.
   * In-flight work stays pinned to its generation.
   */
  invalidate(files: string[]): Promise<HmrUpdate> {
    // A watcher debounce can fire after close (its timer
    // was already queued); invalidating a closed service is
    // a no-op, never an unhandled rejection.
    if (this.closed) return Promise.resolve({ type: "update", updates: [] });
    if (this.invalidating) {
      return this.invalidating.then(() => this.invalidate(files));
    }
    // Claim the in-flight slot synchronously: the dedupe
    // hash reads below are async, and two callers arriving
    // together must not both start a generation.
    const run = this.invalidateNow(files);
    const tracked: Promise<HmrUpdate> = run.finally(() => {
      if (this.invalidating === tracked) this.invalidating = null;
    });
    this.invalidating = tracked;
    return run;
  }

  private async invalidateNow(files: string[]): Promise<HmrUpdate> {
    // Dedupe reports of an edit already processed (see
    // processedFileHashes): hash the reported files and
    // drop the ones whose content is unchanged since the
    // last invalidation that processed them. Files never
    // processed, or changed again since, still invalidate.
    const hashes = new Map<string, string | null>();
    for (const file of files) {
      const key = canonicalPath(file);
      if (hashes.has(key)) continue;
      try {
        const bytes = await fs.promises.readFile(key);
        hashes.set(key, createHash("sha256").update(bytes).digest("hex"));
      } catch {
        hashes.set(key, null);
      }
    }
    const fresh = files.filter((file) => {
      const key = canonicalPath(file);
      return (
        !this.processedFileHashes.has(key) || this.processedFileHashes.get(key) !== hashes.get(key)
      );
    });
    if (fresh.length === 0 || this.closed) return { type: "update", updates: [] };
    files = fresh;
    for (const file of files) {
      const key = canonicalPath(file);
      this.processedFileHashes.set(key, hashes.get(key) ?? null);
    }
    const run = async (): Promise<HmrUpdate> => {
      const previous = this.current();
      try {
        await previous.session.invalidate(files);
      } catch (error) {
        if (this.closed) return { type: "update", updates: [] };
        throw error;
      }
      for (const listener of this.listeners) listener(files);
      let generation: Generation;
      try {
        generation = await this.createGeneration(previous.id + 1);
        if (this.closed) {
          generation.session.close();
          return { type: "update", updates: [] };
        }
        this.generations.set(generation.id, generation);
      } catch (error) {
        if (this.closed) return { type: "update", updates: [] };
        const update: HmrUpdate = {
          type: "error",
          error: error instanceof Error ? error.message : String(error),
        };
        for (const listener of this.updateListeners) listener(update);
        return update;
      }
      const changedFiles = new Set(
        files.map((file) => path.relative(this.root, canonicalPath(file))),
      );
      // A virtual CSS module derived from a source file by
      // query suffix (a component <style> block, e.g.
      // `counter.svelte?svelte&type=style&lang.css`) is not
      // itself the changed file, so matching modules by file
      // alone never retransforms it: a style-only edit would
      // compute no update at all. It is retransformed after
      // the changed file's own modules, so the plugin state
      // it loads from (the freshly compiled component) is
      // already refreshed. The component JS is unchanged by
      // a style-only edit, so only the CSS module's version
      // bumps and the update swaps the stylesheet without
      // re-evaluating (remounting) the component.
      const derivedCss = (mod: GraphModule) =>
        mod.css && [...changedFiles].some((file) => mod.file.startsWith(`${file}?`));
      const changed: string[] = [];
      try {
        // Rediscover entry roots first so closure-sensitive
        // retransforms (asset hints on server entries) see
        // their importers in the new generation instead of
        // expanding client-entry/CSS closures to nothing.
        for (const bundle of Object.values(previous.graph.bundles)) {
          for (const entry of [...bundle.entries, ...bundle.serverEntries]) {
            await this.ensureModule(entry, generation.id);
          }
        }
        // Structural gating: closure-sensitive retransforms
        // (server entries, manifests) expand client-entry/CSS
        // closures by crawling the reachable graph in the
        // fresh core, which retransforms essentially every
        // module on every edit. When the changed modules'
        // structural metadata (imports, exports, directives,
        // reference/CSS/client-entry edges) is unchanged, the
        // previous graph's metadata is still exact, so seed
        // it into the new generation and let closure
        // expansion traverse metadata instead of reloading
        // the graph. Any structural change, or a changed
        // file that is not a known module (config, plugin
        // dependency, new file), takes the full path.
        const structural = await this.seedIfStructurallyUnchanged(
          previous,
          generation,
          changedFiles,
        );
        const retransform = async (mod: GraphModule, report: boolean): Promise<boolean> => {
          // Rediscover the module in the new generation by
          // canonical id: resolving by file would recreate
          // reference nodes (client/server entries) as plain
          // modules and lose their kind.
          await this.ensureModule(mod.id, generation.id).catch(() => null);
          if (!generation.modules.has(mod.id)) {
            // Identity moved (resolution change): full reload.
            if (report) changed.push(mod.id);
            return true;
          }
          const beforeVersion = this.version(mod.id);
          await this.moduleCode(mod.id, generation.id);
          if (this.version(mod.id) !== beforeVersion) {
            if (report) changed.push(mod.id);
            return true;
          }
          return false;
        };
        if (structural) {
          // Only changed modules and modules whose emitted
          // code embeds a changed module's version can
          // change: direct importers (versioned specifiers),
          // manifests referencing it, and server entries
          // whose asset hints name it. Walk that frontier
          // instead of retransforming every closure-
          // sensitive module in the graph. CSS modules join
          // the queue unconditionally: a plugin-transformed
          // stylesheet (Tailwind candidate scanning) derives
          // its content from other files, so a source edit
          // can change the generated CSS while the CSS file
          // itself is untouched — retransforming it is what
          // bumps its version before the update broadcasts,
          // so the versioned stylesheet hint the client
          // refetches names the new CSS.
          const queue = [
            ...[...previous.modules.values()].filter(
              (mod) => mod.loaded && mod.kind !== "external" && changedFiles.has(mod.file),
            ),
            ...[...previous.modules.values()].filter(
              (mod) => mod.loaded && mod.kind !== "external" && derivedCss(mod),
            ),
            ...[...previous.modules.values()].filter(
              (mod) => mod.loaded && mod.kind !== "external" && mod.css,
            ),
          ];
          const processed = new Set<string>();
          while (queue.length > 0) {
            const mod = queue.shift()!;
            if (processed.has(mod.id)) continue;
            processed.add(mod.id);
            const report =
              changedFiles.has(mod.file) ||
              derivedCss(mod) ||
              mod.css ||
              mod.serverEntry ||
              mod.client ||
              mod.file === "jundle:ssr-manifest" ||
              mod.file === "jundle:server-functions-manifest";
            if (!(await retransform(mod, report))) continue;
            for (const importer of previous.modules.values()) {
              if (!importer.loaded || processed.has(importer.id)) continue;
              if (importer.imports.some((imp) => imp.target === mod.id)) {
                queue.push(importer);
              }
            }
            const referenced = previous.graph.references.some(
              (ref) => ref.target === mod.id || ref.file === mod.file,
            );
            if (referenced) {
              for (const manifest of previous.modules.values()) {
                if (
                  manifest.loaded &&
                  !processed.has(manifest.id) &&
                  (manifest.file === "jundle:ssr-manifest" ||
                    manifest.file === "jundle:server-functions-manifest")
                ) {
                  queue.push(manifest);
                }
              }
            }
            if (mod.css || mod.client || mod.kind === "client_entry") {
              for (const entry of previous.modules.values()) {
                if (entry.loaded && entry.serverEntry && !processed.has(entry.id)) {
                  queue.push(entry);
                }
              }
            }
          }
        } else {
          // Derived CSS modules go last, after the changed
          // file's own modules refresh the plugin state they
          // load from (see derivedCss above).
          const mods = [...previous.modules.values()]
            .filter(
              (mod) =>
                mod.kind !== "external" &&
                // A changed file's module is retransformed
                // even if it is only a placeholder in the
                // previous generation; skipping it would
                // silently drop the edit.
                (mod.loaded || changedFiles.has(mod.file) || derivedCss(mod)),
            )
            .sort((a, b) => Number(derivedCss(a)) - Number(derivedCss(b)));
          for (const mod of mods) {
            const fileChanged = changedFiles.has(mod.file);
            const closureSensitive =
              mod.serverEntry ||
              mod.client ||
              mod.file === "jundle:ssr-manifest" ||
              mod.file === "jundle:server-functions-manifest";
            // CSS modules retransform too (see the structural
            // path): their generated content can depend on
            // scanned sources, not just their own file.
            if (!fileChanged && !closureSensitive && !derivedCss(mod) && !mod.css) continue;
            await retransform(mod, true);
          }
        }
      } catch (error) {
        generation.disposed = true;
        generation.session.close();
        this.generations.delete(generation.id);
        if (this.closed) return { type: "update", updates: [] };
        const update: HmrUpdate = {
          type: "error",
          error: error instanceof Error ? error.message : String(error),
        };
        for (const listener of this.updateListeners) listener(update);
        return update;
      }
      // The new generation becomes current and the previous
      // one becomes the single retained generation (see
      // retainedId): explicit-?g= asset/CSS references from
      // pages it rendered keep serving. The generation it
      // displaces from retention is disposed now, or when
      // its last in-flight pin drains.
      const displaced =
        this.retainedId === null ? undefined : this.generations.get(this.retainedId);
      this.retainedId = previous.id;
      this.currentId = generation.id;
      if (displaced && displaced.id !== previous.id) this.maybeDispose(displaced);
      const update = await this.computeUpdate(previous, generation, changed, changedFiles);
      for (const listener of this.updateListeners) listener(update);
      return update;
    };
    return run();
  }

  private structuralSignature(mod: GraphModule): string {
    return JSON.stringify([
      mod.kind,
      mod.client,
      mod.server,
      mod.serverEntry,
      mod.splitPoint,
      mod.css,
      mod.hotBoundary,
      mod.referenceTarget,
      mod.exports,
      mod.imports.map((imp) => [imp.specifier, imp.target, imp.external, imp.kind, imp.bindings]),
      mod.cssImports,
      mod.clientEntryImports,
    ]);
  }

  /**
   * If every changed file is a known loaded module and each
   * such module's structural signature is unchanged in the
   * new generation, seed the previous graph's metadata for
   * the remaining modules (marked loaded; the core still
   * loads a module shallowly on first code request) and
   * return true. Otherwise return false and leave the new
   * generation to rediscover everything itself.
   */
  private async seedIfStructurallyUnchanged(
    previous: Generation,
    generation: Generation,
    changedFiles: Set<string>,
  ): Promise<boolean> {
    const changedModules = [...previous.modules.values()].filter(
      (mod) => mod.loaded && mod.kind !== "external" && changedFiles.has(mod.file),
    );
    const knownFiles = new Set(changedModules.map((mod) => mod.file));
    if ([...changedFiles].some((file) => !knownFiles.has(file))) return false;
    for (const mod of changedModules) {
      const fresh = await this.ensureModule(mod.id, generation.id).catch(() => null);
      if (!fresh || fresh.id !== mod.id) return false;
      if (this.structuralSignature(fresh) !== this.structuralSignature(mod)) {
        return false;
      }
    }
    for (const mod of previous.modules.values()) {
      const existing = generation.modules.get(mod.id);
      // Entry rediscovery leaves import targets as unloaded
      // placeholders. Seeding must replace those with the
      // previous loaded metadata, not just fill missing ids:
      // a placeholder left behind reads as "not loaded" to
      // the next invalidation, which then skips the module
      // entirely — a later edit to it computes an empty
      // update and the browser silently keeps stale content.
      if (!existing || (mod.loaded && !existing.loaded)) {
        generation.modules.set(mod.id, mod);
        generation.seeded.add(mod.id);
      }
    }
    const references = new Map(
      generation.graph.references.map((ref) => [`${ref.target}\0${ref.isClient}`, ref]),
    );
    for (const ref of previous.graph.references) {
      references.set(`${ref.target}\0${ref.isClient}`, ref);
    }
    const assets = new Map(generation.graph.assets.map((asset) => [asset.file, asset]));
    for (const asset of previous.graph.assets) assets.set(asset.file, asset);
    const cssAssets = new Map(generation.graph.cssAssets.map((asset) => [asset.id, asset]));
    for (const asset of previous.graph.cssAssets) cssAssets.set(asset.id, asset);
    generation.graph = {
      ...generation.graph,
      modules: [...generation.modules.values()],
      references: [...references.values()],
      assets: [...assets.values()],
      cssAssets: [...cssAssets.values()],
      watchFiles: [...new Set([...generation.graph.watchFiles, ...previous.graph.watchFiles])],
      watchDirs: [...new Set([...generation.graph.watchDirs, ...previous.graph.watchDirs])],
    };
    this.rebuildGraphIndexes(generation);
    return true;
  }

  private async computeUpdate(
    previous: Generation,
    generation: Generation,
    changed: string[],
    changedFiles: Set<string>,
  ): Promise<HmrUpdate> {
    // A changed file that bumped no module version must
    // never broadcast as an empty update: the browser would
    // silently keep stale content. Reload instead.
    if (changed.length === 0) {
      return changedFiles.size === 0 ? { type: "update", updates: [] } : { type: "full-reload" };
    }
    const clientBundle = this.config.clientBundle ?? "browser";
    const importers = new Map<string, string[]>();
    for (const gen of [previous, generation]) {
      for (const mod of gen.modules.values()) {
        for (const imp of mod.imports) {
          if (imp.external) continue;
          const list = importers.get(imp.target) ?? [];
          if (!list.includes(mod.id)) list.push(mod.id);
          importers.set(imp.target, list);
        }
      }
    }
    const updates: { id: string; acceptedId: string; version: number }[] = [];
    const visited = new Set<string>();
    const queue = [...changed];
    // A file built in both the client bundle and a server
    // bundle changes in both copies. The browser copy's
    // boundary/update handling decides the outcome; the
    // server copy propagating to a root must not force a
    // full reload on top of it. Server-only files (no
    // changed browser copy) still propagate and reload.
    const browserChangedFiles = new Set(
      changed
        .map((id) => generation.modules.get(id) ?? previous.modules.get(id))
        .filter((mod) => mod?.bundle === clientBundle)
        .map((mod) => mod!.file),
    );
    while (queue.length > 0) {
      const id = queue.shift()!;
      if (visited.has(id)) continue;
      visited.add(id);
      const mod = generation.modules.get(id) ?? previous.modules.get(id);
      const isBrowserModule = mod?.bundle === clientBundle;
      if (mod && !isBrowserModule && !mod.css && browserChangedFiles.has(mod.file)) {
        continue;
      }
      // Manifest and server-entry modules re-emit when a
      // client module they reference changes version. That
      // derived change must not force a full reload (flight
      // refetch) on top of the browser boundary update that
      // already swaps the component in place — the refetch
      // would remount it and lose the state the boundary
      // preserved. Direct edits to those files still reload
      // via the empty-updates path below.
      if (
        mod &&
        !isBrowserModule &&
        !changedFiles.has(mod.file) &&
        (mod.serverEntry ||
          mod.file === "jundle:ssr-manifest" ||
          mod.file === "jundle:server-functions-manifest")
      ) {
        continue;
      }
      if (mod?.css || mod?.hotBoundary || (await this.isSelfAccepting(generation, id))) {
        if (isBrowserModule || mod?.css) {
          updates.push({ id, acceptedId: id, version: this.version(id) });
          continue;
        }
      }
      const parents = (importers.get(id) ?? []).filter((parent) => parent !== id);
      if (parents.length === 0) return { type: "full-reload" };
      let accepted = false;
      for (const parent of parents) {
        const parentMod = generation.modules.get(parent) ?? previous.modules.get(parent);
        if (parentMod?.bundle !== clientBundle) continue;
        if (await this.acceptsDependency(generation, parent, id)) {
          updates.push({ id, acceptedId: parent, version: this.version(parent) });
          accepted = true;
        }
      }
      if (!accepted) queue.push(...parents);
    }
    // A server-only change with no browser boundary reloads
    // the page so it re-renders from the new generation.
    if (updates.length === 0) return { type: "full-reload" };
    return { type: "update", updates };
  }

  private async codeText(generation: Generation, id: string): Promise<string> {
    for (const [key, code] of generation.code) {
      if (key.startsWith(`${id}\0`)) return code.code;
    }
    try {
      return (await this.moduleCode(id, generation.id)).code;
    } catch {
      return "";
    }
  }

  private async isSelfAccepting(generation: Generation, id: string): Promise<boolean> {
    const code = await this.codeText(generation, id);
    return (
      /import\.meta\.hot\.accept\s*\(\s*\)/.test(code) ||
      /import\.meta\.hot\.accept\s*\(\s*(async\s*)?\(/.test(code) ||
      /import\.meta\.hot\.accept\s*\(\s*function/.test(code)
    );
  }

  private async acceptsDependency(
    generation: Generation,
    parent: string,
    dep: string,
  ): Promise<boolean> {
    const code = await this.codeText(generation, parent);
    const parentMod = generation.modules.get(parent);
    for (const match of code.matchAll(/import\.meta\.hot\.accept\s*\(([^)]*)\)/g)) {
      const arg = match[1];
      for (const imp of parentMod?.imports ?? []) {
        if (imp.target === dep && arg.includes(JSON.stringify(imp.specifier))) {
          return true;
        }
      }
    }
    return false;
  }

  close() {
    this.closed = true;
    for (const generation of this.generations.values()) {
      generation.disposed = true;
      generation.session.close();
    }
    this.generations.clear();
    this.retainedId = null;
  }
}

const devClientRuntime = `
// jundle dev client: HMR runtime + error overlay.
const contexts = new Map();
const listeners = new Map();
let socket;
function connect() {
  socket = new WebSocket(new URL("/__jundle/hmr", location.href).href.replace(/^http/, "ws"));
  socket.addEventListener("message", async (event) => {
    const payload = JSON.parse(event.data);
    if (payload.type === "full-reload") {
      // Frameworks may handle a server-side change without
      // a document reload (e.g. RSC flight refetch) by
      // returning true from a jundle:full-reload listener.
      let handled = false;
      for (const cb of listeners.get("jundle:full-reload") ?? []) {
        if (cb(payload) === true) handled = true;
      }
      if (!handled) location.reload();
    }
    else if (payload.type === "error") showOverlay(payload.error);
    else if (payload.type === "update") {
      hideOverlay();
      for (const update of payload.updates) await applyUpdate(update);
    } else if (payload.type === "custom") {
      for (const cb of listeners.get(payload.event) ?? []) cb(payload.data);
    }
  });
  socket.addEventListener("close", () => setTimeout(connect, 1000));
}
function cssLinkMatches(link, update) {
  if (link.getAttribute("data-jundle-css") === update.id) return true;
  // Stylesheets injected into the SSR document carry no
  // data attribute; their href is the CSS module's dev URL,
  // whose path the update's cssUrl repeats (version aside).
  // The client cannot derive a canonical id from the pretty
  // path, so the server sends both URLs with the update.
  try {
    return (
      new URL(link.href, location.href).pathname ===
      new URL(update.cssUrl, location.href).pathname
    );
  } catch {}
  return false;
}
async function applyUpdate(update) {
  // A stylesheet update swaps the <link> in place and
  // nothing else: importing the CSS module's JS stub would
  // only re-append a link, and no component re-evaluates,
  // so component state survives a style-only edit.
  if (update.id === update.acceptedId) {
    let swapped = false;
    for (const link of document.querySelectorAll('link[rel="stylesheet"]')) {
      if (cssLinkMatches(link, update)) {
        link.setAttribute("data-jundle-css", update.id);
        link.href = update.cssUrl;
        swapped = true;
      }
    }
    if (swapped) return;
  }
  const url = update.url;
  const context = contexts.get(update.acceptedId);
  const depContext = contexts.get(update.id);
  // Snapshot the accept callbacks registered by the
  // evaluations that are live now, before importing the new
  // module: evaluating it registers a fresh accept callback
  // on the same context (framework boundaries self-accept on
  // every evaluation), and that new callback must not fire
  // for its own arrival — only the previous evaluation's
  // callbacks receive the new module. A dependency-accepting
  // parent is not re-evaluated, so its snapshot is also its
  // registration for future updates.
  const acceptSnapshot = context ? [...context.acceptCallbacks] : [];
  const depAcceptSnapshot =
    depContext && depContext !== context ? [...depContext.acceptCallbacks] : [];
  for (const cb of depContext?.disposeCallbacks ?? []) cb(depContext.data);
  if (depContext) depContext.disposeCallbacks = [];
  let mod;
  try {
    mod = await import(url);
  } catch (error) {
    showOverlay(String(error && error.stack || error));
    return;
  }
  let handled = false;
  for (const entry of acceptSnapshot) {
    if (!entry.deps || entry.deps.includes(update.id)) { entry.cb(mod); handled = true; }
  }
  for (const entry of depAcceptSnapshot) {
    if (!entry.deps) { entry.cb(mod); handled = true; }
  }
  for (const link of document.querySelectorAll('link[rel="stylesheet"]')) {
    if (cssLinkMatches(link, update)) {
      link.setAttribute("data-jundle-css", update.id);
      link.href = update.cssUrl;
      handled = true;
    }
  }
  if (!handled && update.id === update.acceptedId) {
    // Self-accepting module re-evaluated above; nothing else
    // to do. A boundary with no callback still counts.
    handled = true;
  }
  if (!handled) location.reload();
}
function showOverlay(message) {
  let overlay = document.getElementById("__jundle_overlay");
  if (!overlay) {
    overlay = document.createElement("div");
    overlay.id = "__jundle_overlay";
    overlay.style.cssText = "position:fixed;inset:0;background:rgba(0,0,0,.85);color:#ff6b6b;font:14px monospace;padding:2rem;white-space:pre-wrap;z-index:99999;overflow:auto";
    document.body.appendChild(overlay);
  }
  overlay.textContent = message;
  overlay.style.display = "block";
}
function hideOverlay() {
  const overlay = document.getElementById("__jundle_overlay");
  if (overlay) overlay.style.display = "none";
}
export function createHotContext(id) {
  let context = contexts.get(id);
  if (!context) {
    context = { data: {}, acceptCallbacks: [], disposeCallbacks: [], pruneCallbacks: [], evaluation: 0 };
    contexts.set(id, context);
  }
  // Each evaluation of a module creates its hot context
  // afresh (the preamble runs per evaluation) and registers
  // its accept callbacks anew, so a new evaluation
  // supersedes the previous one's registrations instead of
  // accumulating alongside them. The evaluation counter
  // also drops late registrations from a stale evaluation's
  // hot object (e.g. an async accept registered after the
  // module was already replaced). A module that is not
  // re-evaluated — a dependency-accepting parent — never
  // re-enters here, so its callbacks persist across updates.
  context.evaluation++;
  const evaluation = context.evaluation;
  context.acceptCallbacks = [];
  return {
    get data() { return context.data; },
    accept(deps, cb) {
      if (context.evaluation !== evaluation) return;
      if (typeof deps === "function") context.acceptCallbacks.push({ deps: null, cb: deps });
      else if (deps === undefined) context.acceptCallbacks.push({ deps: null, cb: () => {} });
      else if (typeof cb === "function") {
        context.acceptCallbacks.push({ deps: Array.isArray(deps) ? deps : [deps], cb });
      }
    },
    dispose(cb) { context.disposeCallbacks.push(cb); },
    prune(cb) { context.pruneCallbacks.push(cb); },
    decline() { location.reload(); },
    invalidate() {
      if (socket && socket.readyState === 1) {
        socket.send(JSON.stringify({ type: "invalidate", id }));
      } else location.reload();
    },
    on(event, cb) {
      const list = listeners.get(event) ?? [];
      list.push(cb);
      listeners.set(event, list);
    },
    send(event, data) {
      socket?.send(JSON.stringify({ type: "custom", event, data }));
    },
  };
}
connect();
`;

/**
 * Dev responses carry a strong ETag (content hash) with
 * Cache-Control: no-cache, so browsers revalidate stable
 * dev URLs and reuse unchanged modules/assets between
 * generations instead of refetching bodies. A matching
 * If-None-Match answers 304 with no body.
 */
function etagResponse(
  request: Request,
  body: string | Uint8Array,
  contentTypeValue: string,
): Response {
  const etag = `"${createHash("sha256").update(body).digest("hex")}"`;
  const headers = {
    "content-type": contentTypeValue,
    "cache-control": "no-cache",
    etag,
  };
  const ifNoneMatch = request.headers.get("if-none-match");
  if (
    ifNoneMatch &&
    ifNoneMatch
      .split(",")
      .map((value) => value.trim().replace(/^W\//, ""))
      .includes(etag)
  ) {
    return new Response(null, { status: 304, headers });
  }
  return new Response(body as BodyInit, { headers });
}

function contentType(file: string): string {
  const ext = path.extname(file).toLowerCase();
  const types: Record<string, string> = {
    ".js": "text/javascript",
    ".mjs": "text/javascript",
    ".css": "text/css",
    ".json": "application/json",
    ".html": "text/html",
    ".txt": "text/plain",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".gif": "image/gif",
    ".svg": "image/svg+xml",
    ".webp": "image/webp",
    ".ico": "image/x-icon",
    ".woff": "font/woff",
    ".woff2": "font/woff2",
    ".wasm": "application/wasm",
  };
  return types[ext] ?? "application/octet-stream";
}

/** Inline a source map, shifting mappings down by preamble lines. */
export function inlineSourceMap(
  code: string,
  map: string | undefined,
  preambleLines: number,
): string {
  if (!map) return code;
  try {
    const parsed = JSON.parse(map) as { mappings?: string };
    if (typeof parsed.mappings === "string" && preambleLines > 0) {
      parsed.mappings = ";".repeat(preambleLines) + parsed.mappings;
    }
    const encoded = Buffer.from(JSON.stringify(parsed)).toString("base64");
    return `${code}\n//# sourceMappingURL=data:application/json;base64,${encoded}\n`;
  } catch {
    return code;
  }
}

export async function dev(
  config: JundleConfig,
  options: DevOptions = {},
): Promise<DevServer & { url: string; service: ModuleService }> {
  // dev() always forces development mode.
  const resolvedConfig: JundleConfig = { ...config, mode: "development" };
  const service = new ModuleService(resolvedConfig);
  await service.load();

  const plugins = (resolvedConfig.plugins ?? []).filter(
    (plugin): plugin is Exclude<typeof plugin, false | null | undefined> =>
      typeof plugin === "object" && plugin !== null,
  );
  const runners: Record<string, ModuleRunner> = {};
  // Startup failure (createRunners/configureServer/listen)
  // must not leak runners or the module service: they hold
  // ports and child processes the caller cannot reach once
  // dev() rejects.
  const closeOnStartupFailure = async () => {
    for (const runner of Object.values(runners)) {
      await runner.close?.().catch(() => {});
    }
    service.close();
  };
  try {
    for (const plugin of plugins) {
      if (plugin.createRunners) {
        Object.assign(runners, await plugin.createRunners(service));
      }
    }
  } catch (error) {
    await closeOnStartupFailure();
    throw error;
  }

  const before: DevHandler[] = [];
  const after: DevHandler[] = [];
  let phase: "before" | "after" = "before";
  let serverClosed = false;
  const server: DevServer & { url: string; service: ModuleService } = {
    use(handler) {
      (phase === "before" ? before : after).push(handler);
    },
    runners,
    url: "",
    service,
    async close() {
      serverClosed = true;
      for (const watcher of watchers.values()) watcher.close();
      for (const runner of Object.values(runners)) await runner.close?.();
      service.close();
      await new Promise<void>((resolve) => httpServer.close(() => resolve()));
    },
  };

  const publicDir = resolvedConfig.publicDir
    ? canonicalPath(path.resolve(service.root, resolvedConfig.publicDir))
    : null;

  const internal = async (request: Request): Promise<Response | null> => {
    const url = new URL(request.url);
    const pathname = url.pathname;
    const generationParam = url.searchParams.get("g");
    const generation = generationParam ? Number(generationParam) : undefined;
    if (pathname === "/__jundle/ping") return new Response("pong");
    if (pathname === "/__jundle/empty.js") {
      return new Response("export {};\n", {
        headers: { "content-type": "text/javascript" },
      });
    }
    if (pathname === "/__jundle/client.js") {
      return new Response(devClientRuntime, {
        headers: { "content-type": "text/javascript" },
      });
    }
    if (pathname.startsWith("/@")) {
      // Dev module/CSS/asset URLs: /@<bundle>/[<context>/]<path>
      // (grammar at the top of this file). An unknown bundle
      // is not a dev URL and falls through to publicDir/app
      // routes; a known bundle reserves its /@<bundle>/
      // namespace. Pin the requested generation for the
      // whole request so an invalidation landing
      // mid-transform cannot dispose the session this
      // request is reading from. Module/CSS/asset URLs are
      // version-only (no ?g=), so this normally pins the
      // current generation; an explicit g pins that retained
      // generation, and only a generation actually gone is
      // a 410.
      let pin: { generation: number; release: () => void };
      try {
        pin = service.pinGeneration(generation);
      } catch {
        // Still need to know whether this is a dev URL at
        // all before answering 410 for an app route.
        let parsed: ReturnType<ModuleService["parseDevUrl"]> = null;
        try {
          parsed = service.parseDevUrl(pathname, url.searchParams);
        } catch {
          parsed = null;
        }
        return parsed ? new Response("generation gone", { status: 410 }) : null;
      }
      try {
        const parsed = service.parseDevUrl(pathname, url.searchParams, pin.generation);
        if (!parsed) return null;
        if ("error" in parsed) {
          return new Response(`throw new Error(${JSON.stringify(parsed.error)});\n`, {
            status: 500,
            headers: { "content-type": "text/javascript" },
          });
        }
        const { bundle, file, variant, id } = parsed;
        // Representation: explicit markers win; the plain
        // path serves what it was minted as, else the
        // stylesheet for a CSS module, the bytes for a
        // registered url asset, else the JS module.
        const plainKind = service.plainDevUrlKind(pathname);
        const mod = service.module(id, pin.generation);
        const representation = url.searchParams.has("asset")
          ? "asset"
          : url.searchParams.has("css")
            ? "css"
            : url.searchParams.has("import") || variant !== null
              ? "module"
              : (plainKind ??
                (mod?.css
                  ? "css"
                  : service.hasAsset(bundle, file, pin.generation)
                    ? "asset"
                    : "module"));
        if (representation === "asset") {
          // Asset URLs are stable (source path, no
          // fingerprint or generation): serve the pinned
          // generation and let ETag revalidation reuse
          // unchanged bytes.
          try {
            const bytes = await service.asset(file, pin.generation);
            return etagResponse(request, new Uint8Array(bytes), contentType(file));
          } catch {
            return new Response("not found", { status: 404 });
          }
        }
        if (representation === "css") {
          try {
            const css = await service.css(id, pin.generation);
            return etagResponse(request, css, "text/css");
          } catch (error) {
            return new Response(String(error), { status: 404 });
          }
        }
        try {
          const code = await service.moduleCode(id, pin.generation);
          const loaded = service.module(id, pin.generation);
          let body = service.finalize(code, "browser", pin.generation);
          const preamble =
            `import { createHotContext as __jundle_createHotContext } from "/__jundle/client.js";\n` +
            `import.meta.hot = __jundle_createHotContext(${JSON.stringify(id)});\n`;
          body = preamble + body;
          if (loaded?.css) {
            // Adopt the SSR-injected link for this stylesheet
            // instead of appending a duplicate: SSR links
            // carry no data attribute, only the href, whose
            // pathname is this CSS module's dev URL (the
            // same match HMR updates use). Collapse any
            // duplicates already present to the first link.
            const cssUrl = service.cssUrl(id, service.version(id), pin.generation);
            body +=
              `\nconst __jundle_css_url = ${JSON.stringify(cssUrl)};\n` +
              `const __jundle_links = [...document.querySelectorAll('link[rel="stylesheet"]')].filter((link) => ` +
              `link.getAttribute("data-jundle-css") === ${JSON.stringify(id)} || ` +
              `new URL(link.href, location.href).pathname === ` +
              `new URL(__jundle_css_url, location.href).pathname);\n` +
              `const __jundle_link = __jundle_links[0] ?? ` +
              `Object.assign(document.createElement("link"), { rel: "stylesheet" });\n` +
              `for (const __jundle_extra of __jundle_links.slice(1)) __jundle_extra.remove();\n` +
              `__jundle_link.setAttribute("data-jundle-css", ${JSON.stringify(id)});\n` +
              `__jundle_link.href = __jundle_css_url;\n` +
              `if (!__jundle_link.isConnected) document.head.appendChild(__jundle_link);\n`;
          }
          body = inlineSourceMap(body, code.map, 2);
          return etagResponse(request, body, "text/javascript");
        } catch (error) {
          const message = error instanceof Error ? error.message : String(error);
          return new Response(`throw new Error(${JSON.stringify(message)});\n`, {
            status: 500,
            headers: { "content-type": "text/javascript" },
          });
        }
      } finally {
        pin.release();
      }
    }
    // publicDir: exact files at the root path, dev only.
    if (publicDir && (request.method === "GET" || request.method === "HEAD")) {
      const relative = decodeURIComponent(pathname).replace(/^\/+/, "");
      if (relative && !relative.split("/").includes("..")) {
        const file = canonicalPath(path.join(publicDir, relative));
        if (file.startsWith(publicDir + path.sep)) {
          try {
            const stat = await fs.promises.stat(file);
            if (stat.isFile()) {
              const bytes = await fs.promises.readFile(file);
              return new Response(request.method === "HEAD" ? null : new Uint8Array(bytes), {
                headers: { "content-type": contentType(file) },
              });
            }
          } catch {
            // fall through to app handlers
          }
        }
      }
    }
    return null;
  };

  const dispatch = async (request: Request): Promise<Response> => {
    const runChain = async (
      handlers: DevHandler[],
      fallback: () => Promise<Response>,
    ): Promise<Response> => {
      let index = -1;
      const next = async (): Promise<Response> => {
        index++;
        if (index < handlers.length) {
          const result = await handlers[index](request, next);
          if (!(result instanceof Response)) {
            throw new Error("dev handler must return a Response");
          }
          return result;
        }
        return fallback();
      };
      return next();
    };
    return runChain(before, async () => {
      const internalResponse = await internal(request);
      if (internalResponse) return internalResponse;
      return runChain(after, async () => new Response("not found", { status: 404 }));
    });
  };

  // configureServer hooks: plugins in order, root config last.
  // Body registrations are before-handlers; returned-function
  // registrations are after-handlers.
  const hooks = [
    ...plugins.map((plugin) => plugin.configureServer).filter(Boolean),
    ...(resolvedConfig.configureServer ? [resolvedConfig.configureServer] : []),
  ];
  const afterRegistrars: (() => void)[] = [];
  phase = "before";
  try {
    for (const hook of hooks) {
      const returned = await hook!(server);
      if (typeof returned === "function") afterRegistrars.push(returned);
    }
  } catch (error) {
    await closeOnStartupFailure();
    throw error;
  }
  phase = "after";
  for (const register of afterRegistrars) register();

  // HMR websocket clients.
  const wsClients = new Set<any>();
  const broadcast = (update: HmrUpdate | { type: "custom"; event: string; data: unknown }) => {
    // The HMR client cannot derive a pretty dev URL from a
    // canonical id (workspace root and copy context are
    // server-side knowledge), so updates carry the module
    // and stylesheet URLs to import/swap.
    const enriched =
      update.type === "update"
        ? {
            ...update,
            updates: update.updates.map((entry) => ({
              ...entry,
              url: service.moduleUrl(entry.acceptedId),
              cssUrl: service.cssUrl(entry.id, entry.version),
            })),
          }
        : update;
    const payload = JSON.stringify(enriched);
    for (const socket of wsClients) sendWsText(socket, payload);
  };
  service.onUpdate(broadcast);

  const httpServer = http.createServer(async (req, res) => {
    const abort = new AbortController();
    // IncomingMessage "close" also fires once the request body
    // has been consumed, which is not a client disconnect:
    // aborting then would cancel a runner dispatch whose
    // handler already read the body. Only an incomplete
    // request, or a response closing before it ended, is a
    // disconnect.
    req.on("close", () => {
      if (!req.complete) abort.abort();
    });
    res.on("close", () => {
      if (!res.writableEnded) abort.abort();
    });
    const url = `http://${req.headers.host ?? "localhost"}${req.url ?? "/"}`;
    const hasBody = req.method !== "GET" && req.method !== "HEAD";
    const request = new Request(url, {
      method: req.method,
      headers: req.headers as HeadersInit,
      body: hasBody ? (Readable.toWeb(req) as ReadableStream) : undefined,
      signal: abort.signal,
      // @ts-expect-error duplex required for streaming bodies
      duplex: hasBody ? "half" : undefined,
    });
    try {
      const response = await dispatch(request);
      res.writeHead(response.status, Object.fromEntries(response.headers));
      if (response.body) {
        const reader = response.body.getReader();
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          if (!res.write(value)) {
            await new Promise((resolve) => res.once("drain", resolve));
          }
        }
      }
      res.end();
    } catch (error) {
      if (!res.headersSent) res.writeHead(500, { "content-type": "text/plain" });
      res.end(error instanceof Error ? error.stack : String(error));
    }
  });
  httpServer.on("upgrade", (req, socket) => {
    // A client disconnecting abruptly — a page reload tears
    // the HMR socket down with ECONNRESET — must not crash
    // the dev server. The raw socket has no error handler
    // by default, and an unhandled 'error' event is fatal,
    // so attach one before anything else (it also covers a
    // handshake write to a client that went away first).
    socket.on("error", () => {
      wsClients.delete(socket);
      socket.destroy();
    });
    if (!req.url?.startsWith("/__jundle/hmr")) {
      socket.destroy();
      return;
    }
    const key = req.headers["sec-websocket-key"];
    if (!key) {
      socket.destroy();
      return;
    }
    const accept = createHash("sha1")
      .update(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
      .digest("base64");
    socket.write(
      "HTTP/1.1 101 Switching Protocols\r\n" +
        "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
        `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
    );
    wsClients.add(socket);
    socket.on("close", () => wsClients.delete(socket));
    socket.on("data", (data: Buffer) => {
      for (const frame of parseWsFrames(data)) {
        if (frame.opcode === 0x8) socket.end();
        else if (frame.opcode === 0x9) socket.write(Buffer.from([0x8a, 0x00]));
        else if (frame.opcode === 0x1) {
          try {
            const message = JSON.parse(frame.payload.toString());
            if (message.type === "invalidate") broadcast({ type: "full-reload" });
            else if (message.type === "custom") {
              broadcast({ type: "custom", event: message.event, data: message.data });
            }
          } catch {
            // ignore malformed client messages
          }
        }
      }
    });
  });

  // Watch discovered graph files + transform dependencies +
  // glob dirs + plugin-declared watch paths (watchFiles
  // hooks: plugin config/env files outside the module graph).
  // Discovery reinstalls watchers as new modules are
  // requested; plugin paths are re-collected after every
  // invalidation so config files that appear or move are
  // picked up.
  // Keyed by `${recursive}\0${dir}` so reinstalls diff
  // instead of recreating every watcher: closing and
  // re-arming fs.watch (notably macOS FSEvents) after each
  // invalidation can silently miss an edit made in the gap.
  const watchers = new Map<string, fs.FSWatcher>();
  let watchedFiles = new Set<string>();
  let watchedRecursiveDirs: string[] = [];
  let watchDebounce: NodeJS.Timeout | null = null;
  const watchChanged = new Set<string>();
  let reinstallTimer: NodeJS.Timeout | null = null;
  let pluginWatch = { files: new Set<string>(), dirs: new Set<string>() };
  const refreshPluginWatch = async (): Promise<boolean> => {
    const next = await pluginWatchFiles(resolvedConfig, service.root);
    const sameSet = (a: Set<string>, b: Set<string>) =>
      a.size === b.size && [...a].every((value) => b.has(value));
    const changed =
      !sameSet(next.files, pluginWatch.files) || !sameSet(next.dirs, pluginWatch.dirs);
    pluginWatch = next;
    return changed;
  };
  const installWatchers = () => {
    // serverClosed: close() may still be draining runners
    // while a reinstall timer fires; watchers installed
    // then would never be closed and would hang the process.
    if (service.closed || serverClosed) return;
    const graph = service.graph;
    watchedFiles = new Set([
      ...graph.watchFiles.map((file) => canonicalPath(path.resolve(service.root, file))),
      ...service.transformDependencies,
      ...pluginWatch.files,
      canonicalPath(path.join(service.root, "package.json")),
      canonicalPath(path.join(service.root, "tsconfig.json")),
    ]);
    watchedRecursiveDirs = [
      ...graph.watchDirs.map((dir) => canonicalPath(path.resolve(service.root, dir))),
      ...pluginWatch.dirs,
    ];
    const dirs = new Map<string, boolean>();
    for (const file of watchedFiles) {
      const dir = path.dirname(file);
      if (!dirs.has(dir)) dirs.set(dir, false);
    }
    for (const dir of watchedRecursiveDirs) {
      dirs.set(dir, true);
    }
    const desired = new Map<string, [string, boolean]>();
    for (const [dir, recursive] of dirs) {
      desired.set(`${recursive}\0${dir}`, [dir, recursive]);
    }
    const scheduleInvalidate = () => {
      if (watchDebounce) clearTimeout(watchDebounce);
      watchDebounce = setTimeout(async () => {
        watchDebounce = null;
        if (service.closed) return;
        const batch = [...watchChanged];
        watchChanged.clear();
        try {
          await service.invalidate(batch);
          await refreshPluginWatch();
        } catch (error) {
          // Invalidation failures are broadcast as error
          // updates; an unexpected throw here (e.g. close
          // racing the batch) must not become an
          // unhandled rejection.
          if (!service.closed) console.error(error);
          return;
        }
        installWatchers();
      }, 30);
    };
    // Add new watchers before closing removed ones so a
    // recursive upgrade never leaves the directory unwatched.
    for (const [key, [dir, recursive]] of desired) {
      if (watchers.has(key)) continue;
      try {
        const watcher = fs.watch(dir, { recursive }, (_event, filename) => {
          if (!filename) {
            // Coalesced event without a name: conservatively
            // report the watched files under this directory.
            for (const file of watchedFiles) {
              if (file.startsWith(dir + path.sep)) watchChanged.add(file);
            }
            scheduleInvalidate();
            return;
          }
          const file = canonicalPath(path.join(dir, filename.toString()));
          const inGlobDir = watchedRecursiveDirs.some(
            (globDir) => file === globDir || file.startsWith(globDir + path.sep),
          );
          if (!watchedFiles.has(file) && !inGlobDir) return;
          watchChanged.add(file);
          scheduleInvalidate();
        });
        watcher.on("error", () => {});
        watchers.set(key, watcher);
      } catch {
        // missing dir; reinstalled after next discovery
      }
    }
    for (const [key, watcher] of watchers) {
      if (!desired.has(key)) {
        watcher.close();
        watchers.delete(key);
      }
    }
    // Backstop for missed fs events (see watch.ts): diff a
    // snapshot of watched files shortly after installing, so
    // an edit landing before a new watcher delivers (macOS
    // FSEvents establishment) still invalidates.
    const statKey = (file: string): string => {
      try {
        const stat = fs.statSync(file);
        return `${stat.mtimeMs}:${stat.size}`;
      } catch {
        return "";
      }
    };
    const snapshot = new Map([...watchedFiles].map((file) => [file, statKey(file)]));
    for (const delay of [50, 250, 1000]) {
      setTimeout(() => {
        if (service.closed || serverClosed) return;
        let missed = false;
        for (const [file, key] of snapshot) {
          if (statKey(file) !== key) {
            watchChanged.add(file);
            missed = true;
          }
        }
        if (missed) scheduleInvalidate();
      }, delay).unref?.();
    }
  };
  service.onDiscover(() => {
    if (reinstallTimer) return;
    reinstallTimer = setTimeout(() => {
      reinstallTimer = null;
      installWatchers();
    }, 50);
  });
  // An invalidation that did not come through the watcher
  // (API call) may still have changed plugin config paths;
  // reinstall only when the set actually changed, so watcher
  // churn cannot race in-flight invalidations.
  service.onUpdate(() => {
    void refreshPluginWatch()
      .then((changed) => {
        if (changed) installWatchers();
      })
      .catch(() => {});
  });
  await refreshPluginWatch();
  installWatchers();

  const port = options.port ?? resolvedConfig.server?.port ?? 5173;
  const host = options.host ?? resolvedConfig.server?.host ?? "localhost";
  try {
    await new Promise<void>((resolve, reject) => {
      httpServer.once("error", reject);
      httpServer.listen(port, host, resolve);
    });
  } catch (error) {
    for (const watcher of watchers.values()) watcher.close();
    await closeOnStartupFailure();
    throw error;
  }
  const address = httpServer.address();
  const actualPort = typeof address === "object" && address ? address.port : port;
  server.url = `http://${host}:${actualPort}`;
  if (options.signal) {
    if (options.signal.aborted) await server.close();
    else
      options.signal.addEventListener("abort", () => void server.close(), {
        once: true,
      });
  }
  return server;
}

function parseWsFrames(data: Buffer): { opcode: number; payload: Buffer }[] {
  const frames: { opcode: number; payload: Buffer }[] = [];
  let offset = 0;
  while (offset + 2 <= data.length) {
    const opcode = data[offset] & 0x0f;
    const masked = (data[offset + 1] & 0x80) !== 0;
    let length = data[offset + 1] & 0x7f;
    offset += 2;
    if (length === 126) {
      if (offset + 2 > data.length) break;
      length = data.readUInt16BE(offset);
      offset += 2;
    } else if (length === 127) {
      if (offset + 8 > data.length) break;
      length = Number(data.readBigUInt64BE(offset));
      offset += 8;
    }
    let mask: Buffer | null = null;
    if (masked) {
      mask = data.subarray(offset, offset + 4);
      offset += 4;
    }
    if (offset + length > data.length) break;
    const payload = Buffer.from(data.subarray(offset, offset + length));
    if (mask) {
      for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
    }
    offset += length;
    frames.push({ opcode, payload });
  }
  return frames;
}

function sendWsText(socket: any, text: string) {
  if (socket.destroyed) return;
  const payload = Buffer.from(text);
  let header: Buffer;
  if (payload.length < 126) {
    header = Buffer.from([0x81, payload.length]);
  } else if (payload.length < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x81;
    header[1] = 126;
    header.writeUInt16BE(payload.length, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x81;
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(payload.length), 2);
  }
  socket.write(Buffer.concat([header, payload]));
}
