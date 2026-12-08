// Workers Assets routing, host-side.
//
// Miniflare applies assets routing (run_worker_first,
// html_handling canonicalization, _redirects, _headers) only
// on dispatchFetch, which routes to the first Worker in the
// instance. A runner dispatch names a bundle, and several
// bundles share one instance, so routing is reproduced here
// per dispatched bundle and the asset bytes are served
// through the Worker's own ASSETS binding (or an internal
// helper Worker's binding when the config declares no
// binding), which keeps _headers, ETag/conditional, range,
// and content-type behavior Miniflare's.
//
// Semantics mirror Miniflare's dispatch (probed against
// miniflare 5.20261203.0-beta):
// - run_worker_first true: every request runs the Worker.
// - run_worker_first patterns: "!/x/*" (asset_worker) forces
//   assets (a miss is a bare 404, the Worker never runs);
//   "/x/*" (user_worker) forces the Worker. Asset patterns
//   win when both match. "*" matches any characters
//   including "/", and a trailing "/*" also matches the bare
//   prefix ("/api/*" matches "/api").
// - Otherwise an asset hit serves, a miss runs the Worker.
//   not_found_handling does not apply on dispatch when a
//   user Worker exists; it applies through the ASSETS
//   binding, which Miniflare serves.
// - _redirects rules win over existing files, apply to every
//   method, default to 302, support :placeholder segments,
//   "*" splats, 200 rewrites, and preserve the query string
//   when the target has none. They do not apply through the
//   ASSETS binding.
// - html_handling canonicalizes with 307 redirects (see
//   resolveAssetPath). A non-GET/HEAD request to an existing
//   asset (including a canonicalization source) is a bare
//   405; to a miss it runs the Worker.
// - _headers, _redirects, .assetsignore, and .assetsignore'd
//   files are never served.
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";

export type AssetsRouting = {
  /** Absolute assets directory. */
  directory: string;
  /** Configured ASSETS binding name, if any. */
  binding?: string;
  routerConfig?: {
    has_user_worker?: boolean;
    invoke_user_worker_ahead_of_assets?: boolean;
    static_routing?: {
      asset_worker?: string[];
      user_worker?: string[];
    };
  };
  assetConfig?: {
    html_handling?: string;
    not_found_handling?: string;
  };
};

export type AssetResolution =
  | { kind: "worker" }
  | { kind: "response"; response: Response }
  | {
      kind: "serve";
      /** Canonical pathname to fetch through the binding. */
      pathname: string;
      /** Absolute file on disk (host-serve fallback). */
      file: string;
    };

function patternToRegExp(pattern: string): RegExp {
  let source = "";
  for (let i = 0; i < pattern.length; i++) {
    const char = pattern[i];
    if (char === "*") {
      source += ".*";
    } else {
      source += char.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    }
  }
  // A trailing "/*" also matches the bare prefix.
  if (pattern.endsWith("/*")) {
    source = `${source.slice(0, -"/.*".length)}(?:/.*)?`;
  }
  return new RegExp(`^${source}$`);
}

const patternCache = new Map<string, RegExp>();
function matchesPattern(pattern: string, pathname: string): boolean {
  let regexp = patternCache.get(pattern);
  if (!regexp) {
    regexp = patternToRegExp(pattern);
    patternCache.set(pattern, regexp);
  }
  return regexp.test(pathname);
}

/** "asset" / "worker" when static routing decides, else null. */
export function staticRoutingDecision(
  routing: AssetsRouting,
  pathname: string,
): "asset" | "worker" | null {
  const router = routing.routerConfig;
  if (router?.invoke_user_worker_ahead_of_assets) return "worker";
  const staticRouting = router?.static_routing;
  if (!staticRouting) return null;
  for (const pattern of staticRouting.asset_worker ?? []) {
    if (matchesPattern(pattern, pathname)) return "asset";
  }
  for (const pattern of staticRouting.user_worker ?? []) {
    if (matchesPattern(pattern, pathname)) return "worker";
  }
  return null;
}

type RedirectRule = {
  /** Path segments; ":name" placeholder, "*" splat (last). */
  segments: string[];
  target: string;
  status: number;
};

type CachedFile<T> = { stamp: string; value: T };
const redirectsCache = new Map<string, CachedFile<RedirectRule[]>>();
const ignoreCache = new Map<string, CachedFile<string[]>>();

function readCached<T>(
  cache: Map<string, CachedFile<T>>,
  file: string,
  parse: (text: string) => T,
  empty: T,
): T {
  let stamp: string;
  try {
    const stat = fs.statSync(file);
    stamp = `${stat.mtimeMs}:${stat.size}`;
  } catch {
    cache.delete(file);
    return empty;
  }
  const cached = cache.get(file);
  if (cached && cached.stamp === stamp) return cached.value;
  let value: T;
  try {
    value = parse(fs.readFileSync(file, "utf8"));
  } catch {
    value = empty;
  }
  cache.set(file, { stamp, value });
  return value;
}

function parseRedirects(text: string): RedirectRule[] {
  const rules: RedirectRule[] = [];
  for (const line of text.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const parts = trimmed.split(/\s+/);
    if (parts.length < 2) continue;
    const [from, target, statusText] = parts;
    if (!from.startsWith("/")) continue;
    const status = statusText ? Number(statusText) : 302;
    if (!Number.isInteger(status) || status < 200 || status > 399) continue;
    rules.push({
      segments: from.split("/").filter(Boolean),
      target,
      status,
    });
  }
  return rules;
}

function matchRedirect(
  rules: RedirectRule[],
  pathname: string,
): { rule: RedirectRule; target: string } | null {
  const segments = pathname.split("/").filter(Boolean);
  for (const rule of rules) {
    const captures = new Map<string, string>();
    let splat: string | null = null;
    let matched = true;
    for (let i = 0; i < rule.segments.length; i++) {
      const segment = rule.segments[i];
      if (segment === "*") {
        splat = segments.slice(i).join("/");
        break;
      }
      if (i >= segments.length) {
        matched = false;
        break;
      }
      if (segment.startsWith(":")) {
        captures.set(segment.slice(1), segments[i]);
      } else if (segment !== segments[i]) {
        matched = false;
        break;
      }
    }
    if (!matched) continue;
    if (splat === null && segments.length !== rule.segments.length) continue;
    let target = rule.target;
    for (const [name, value] of captures) {
      target = target.split(`:${name}`).join(value);
    }
    if (splat !== null) target = target.split(":splat").join(splat);
    return { rule, target };
  }
  return null;
}

function parseAssetsIgnore(text: string): string[] {
  return text
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line && !line.startsWith("#"));
}

/**
 * .assetsignore matching (gitignore-shaped subset): "!"
 * negates, a trailing "/" matches a directory prefix, a
 * pattern with a slash is anchored at the assets root, a
 * pattern without one matches any path segment, "*" and "?"
 * do not cross "/", "**" crosses.
 */
function isIgnored(patterns: string[], relative: string): boolean {
  let ignored = false;
  for (const rawPattern of patterns) {
    let pattern = rawPattern;
    let negate = false;
    if (pattern.startsWith("!")) {
      negate = true;
      pattern = pattern.slice(1);
    }
    const directoryOnly = pattern.endsWith("/");
    if (directoryOnly) pattern = pattern.slice(0, -1);
    if (pattern.startsWith("/")) pattern = pattern.slice(1);
    if (!pattern) continue;
    const anchored = pattern.includes("/");
    const source = pattern
      .split("/")
      .map((segment) =>
        segment === "**"
          ? ".*"
          : segment
              .replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
              .replace(/\\\*/g, "[^/]*")
              .replace(/\\\?/g, "[^/]"),
      )
      .join("/");
    const regexp = anchored
      ? new RegExp(`^${source}(?:/.*)?$`)
      : new RegExp(`(?:^|/)${source}(?:/.*)?$`);
    if (regexp.test(relative)) {
      if (directoryOnly && !relative.includes("/")) {
        // A bare file name cannot be a directory match unless
        // the pattern names a parent segment, which the
        // (?:/.*)? suffix already requires a slash for.
        if (!relative.startsWith(`${pattern}/`)) continue;
      }
      ignored = !negate;
    }
  }
  return ignored;
}

const unservableRootFiles = new Set(["_headers", "_redirects", ".assetsignore"]);

function assetFile(routing: AssetsRouting, relative: string): string | null {
  if (!relative || relative.split("/").includes("..")) return null;
  if (unservableRootFiles.has(relative)) return null;
  const ignorePatterns = readCached(
    ignoreCache,
    path.join(routing.directory, ".assetsignore"),
    parseAssetsIgnore,
    [],
  );
  if (isIgnored(ignorePatterns, relative)) return null;
  const file = path.join(routing.directory, ...relative.split("/"));
  try {
    return fs.statSync(file).isFile() ? file : null;
  } catch {
    return null;
  }
}

type PathResolution =
  | { kind: "serve"; pathname: string; file: string }
  | { kind: "redirect"; pathname: string }
  | { kind: "miss" };

/**
 * Resolve a pathname to an asset file under html_handling,
 * canonicalizing with redirects the way Miniflare dispatch
 * does:
 * - auto-trailing-slash (default): "/about" serves
 *   about.html, "/about.html" and "/about/" redirect to
 *   "/about"; "/docs/" serves docs/index.html, "/docs" and
 *   "/docs/index.html" redirect to "/docs/".
 * - drop-trailing-slash: like auto, but directory indexes
 *   canonicalize without the slash ("/docs").
 * - force-trailing-slash: like auto, but page files
 *   canonicalize with the slash ("/about/").
 * - none: exact files only ("/" does not serve index.html).
 */
function resolveAssetPath(routing: AssetsRouting, pathname: string): PathResolution {
  const htmlHandling = routing.assetConfig?.html_handling ?? "auto-trailing-slash";
  let decoded: string;
  try {
    decoded = decodeURIComponent(pathname);
  } catch {
    decoded = pathname;
  }
  const relative = decoded.replace(/^\/+/, "");
  if (htmlHandling === "none") {
    const file = assetFile(routing, relative);
    return file ? { kind: "serve", pathname, file } : { kind: "miss" };
  }
  if (relative === "") {
    const file = assetFile(routing, "index.html");
    return file ? { kind: "serve", pathname: "/", file } : { kind: "miss" };
  }
  const directoryIndex = (dir: string) =>
    assetFile(routing, dir ? `${dir}/index.html` : "index.html");
  const pageFile = (page: string) => assetFile(routing, `${page}.html`);

  if (relative.endsWith(".html")) {
    const file = assetFile(routing, relative);
    if (!file) return { kind: "miss" };
    const base = relative.slice(0, -".html".length);
    if (base === "index") return { kind: "redirect", pathname: "/" };
    if (base.endsWith("/index")) {
      const dir = base.slice(0, -"/index".length);
      return {
        kind: "redirect",
        pathname: htmlHandling === "drop-trailing-slash" ? `/${dir}` : `/${dir}/`,
      };
    }
    return {
      kind: "redirect",
      pathname: htmlHandling === "force-trailing-slash" ? `/${base}/` : `/${base}`,
    };
  }
  if (relative.endsWith("/")) {
    const dir = relative.slice(0, -1);
    const index = directoryIndex(dir);
    if (index) {
      return htmlHandling === "drop-trailing-slash"
        ? { kind: "redirect", pathname: `/${dir}` }
        : { kind: "serve", pathname, file: index };
    }
    const page = pageFile(dir);
    if (page) {
      return htmlHandling === "force-trailing-slash"
        ? { kind: "serve", pathname, file: page }
        : { kind: "redirect", pathname: `/${dir}` };
    }
    return { kind: "miss" };
  }
  const exact = assetFile(routing, relative);
  if (exact) return { kind: "serve", pathname, file: exact };
  const page = pageFile(relative);
  const index = directoryIndex(relative);
  if (htmlHandling === "force-trailing-slash") {
    if (page || index) return { kind: "redirect", pathname: `/${relative}/` };
  } else if (page) {
    return { kind: "serve", pathname, file: page };
  } else if (index) {
    return htmlHandling === "drop-trailing-slash"
      ? { kind: "serve", pathname, file: index }
      : { kind: "redirect", pathname: `/${relative}/` };
  }
  return { kind: "miss" };
}

/**
 * Decide one dispatched request against a bundle's assets
 * routing. Serving itself is the caller's job (through the
 * ASSETS binding); this returns "serve" with the canonical
 * pathname, a finished redirect/error response, or "worker".
 */
export async function resolveAssetsRequest(
  routing: AssetsRouting,
  request: Request,
): Promise<AssetResolution> {
  const url = new URL(request.url);
  const pathname = url.pathname;
  const decision = staticRoutingDecision(routing, pathname);
  if (decision === "worker") return { kind: "worker" };
  const forced = decision === "asset";

  const rules = readCached(
    redirectsCache,
    path.join(routing.directory, "_redirects"),
    parseRedirects,
    [],
  );
  const redirect = matchRedirect(rules, pathname);
  if (redirect) {
    const { rule, target } = redirect;
    if (rule.status === 200) {
      // Rewrite: serve the target asset at this URL.
      if (/^https?:\/\//.test(target)) {
        // External rewrite target: proxy it (the rule is
        // config-authored, as in Pages _redirects).
        const response = await fetch(target, {
          method: request.method,
          headers: request.headers,
        });
        return { kind: "response", response };
      }
      const targetPath = target.split("?")[0];
      const resolved = resolveAssetPath(routing, targetPath);
      if (resolved.kind === "serve") {
        return { kind: "serve", pathname: targetPath, file: resolved.file };
      }
      return { kind: "response", response: new Response(null, { status: 404 }) };
    }
    const location = target.includes("?") || !url.search ? target : target + url.search;
    return {
      kind: "response",
      response: new Response(null, {
        status: rule.status,
        headers: { location },
      }),
    };
  }

  const resolved = resolveAssetPath(routing, pathname);
  if (resolved.kind === "miss") {
    return forced
      ? { kind: "response", response: new Response(null, { status: 404 }) }
      : { kind: "worker" };
  }
  if (request.method !== "GET" && request.method !== "HEAD") {
    return { kind: "response", response: new Response(null, { status: 405 }) };
  }
  if (resolved.kind === "redirect") {
    return {
      kind: "response",
      response: new Response(null, {
        status: 307,
        headers: { location: resolved.pathname + url.search },
      }),
    };
  }
  return { kind: "serve", pathname: resolved.pathname, file: resolved.file };
}

const contentTypes: Record<string, string> = {
  ".html": "text/html; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".json": "application/json",
  ".txt": "text/plain; charset=utf-8",
  ".xml": "application/xml",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".gif": "image/gif",
  ".webp": "image/webp",
  ".avif": "image/avif",
  ".ico": "image/x-icon",
  ".woff": "font/woff",
  ".woff2": "font/woff2",
  ".ttf": "font/ttf",
  ".otf": "font/otf",
  ".wasm": "application/wasm",
  ".pdf": "application/pdf",
  ".md": "text/markdown; charset=utf-8",
};

/**
 * Host-serve one asset file. Only a fallback for files added
 * after the Miniflare instance's assets manifest snapshot
 * (the binding 404s those); _headers rules do not apply
 * until the next generation rebuilds the manifest.
 */
export function serveAssetFile(file: string, request: Request): Response {
  const bytes = fs.readFileSync(file);
  const etag = `"${createHash("md5").update(bytes).digest("hex")}"`;
  const headers: Record<string, string> = {
    "content-type": contentTypes[path.extname(file).toLowerCase()] ?? "application/octet-stream",
    "cache-control": "public, max-age=0, must-revalidate",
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
  return new Response(request.method === "HEAD" ? null : new Uint8Array(bytes), {
    headers,
  });
}
