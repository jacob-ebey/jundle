import { relative, resolve } from "node:path";

import { transform as solidTransform, transformRefresh } from "@solidjs/compiler";
import type { JundlePlugin } from "jundle";

export type SolidOptions = {
  /**
   * Solid compiler dev mode (hydration walk helpers).
   * Defaults to the jundle `mode` (development mode compiles
   * with dev checks); set explicitly to override.
   */
  dev?: boolean;
  /**
   * Inject required assets (client entry scripts, preloads,
   * styles) into "use server-entry" modules, and the
   * `$$moduleUrl` export Solid's lazy() needs to preload
   * server-rendered lazy components on server copies.
   * Defaults to true; set false to handle assets yourself.
   */
  injectAssets?: boolean;
  /**
   * Solid Refresh HMR in dev (client copies only): edited
   * components swap in place via `solid-js/refresh` instead
   * of reloading. Defaults to true in development mode;
   * set false to disable, or `{ granular: false }` to always
   * remount edited components.
   */
  refresh?: boolean | { granular?: boolean };
};

/** Normalize a resolution `context` (string or array) to its set. */
function contextsOf(context: string | string[] | undefined): string[] {
  if (context === undefined) return [];
  return Array.isArray(context) ? [...new Set(context)] : [context];
}

/**
 * SolidJS support as a jundle plugin. `.jsx` / `.tsx` (and
 * `.tsrx`) modules compile via `@solidjs/compiler`:
 * `generate: "ssr"` in the server bundle's graph context,
 * `"dom"` in the client bundle's, both hydratable, so the
 * two contexts must be configured (a loud error otherwise —
 * Solid cannot emit both in one module).
 */
export function solid(options: SolidOptions = {}): JundlePlugin {
  let dev = options.dev ?? false;
  let modeDev = false;
  let root = process.cwd();
  // Client/server context sets, learned in the config hook
  // from the client/server bundles' root resolution contexts.
  // A graph may carry several contexts (one per framework);
  // membership decides the compile variant.
  let clientContexts = new Set<string>();
  let serverContexts = new Set<string>();
  // Bundle name (+ environment) -> graph context set. An
  // environment without its own context inherits the bundle's.
  const bundleContexts = new Map<string, string[]>();
  const ssrFor = (bundleName: string, environment: string | undefined) => {
    const contexts =
      bundleContexts.get(environment ? `${bundleName}:${environment}` : bundleName) ?? [];
    const client = contexts.some((context) => clientContexts.has(context));
    const server = contexts.some((context) => serverContexts.has(context));
    // Both (or neither) is ambiguous: undefined, and the
    // caller decides (emit both, or a loud error).
    return client === server ? undefined : server;
  };

  return {
    name: "@jundle/solid",
    config(userConfig) {
      root = resolve(userConfig.root ?? process.cwd());
      modeDev = userConfig.mode === "development";
      if (options.dev === undefined) {
        dev = modeDev;
      }
      for (const [name, bundle] of Object.entries(userConfig.bundles ?? {})) {
        if (name === userConfig.clientBundle) {
          // Solid's package exports select the client runtime
          // via the "browser" condition.
          bundle.graph ??= {};
          bundle.graph.resolution ??= {};
          const conditions = bundle.graph.resolution.conditions ?? ["..."];
          if (!conditions.includes("browser")) {
            bundle.graph.resolution.conditions = ["browser", ...conditions];
          }
        }
        const rootContexts = contextsOf(bundle.graph?.resolution?.context);
        bundleContexts.set(name, rootContexts);
        for (const [env, scope] of Object.entries(bundle.graph?.environments ?? {})) {
          bundleContexts.set(
            `${name}:${env}`,
            scope.context === undefined ? rootContexts : contextsOf(scope.context),
          );
        }
      }
      clientContexts = new Set(
        contextsOf(userConfig.bundles?.[userConfig.clientBundle ?? ""]?.graph?.resolution?.context),
      );
      serverContexts = new Set(
        contextsOf(userConfig.bundles?.[userConfig.serverBundle ?? ""]?.graph?.resolution?.context),
      );
      return null;
    },
    transform(moduleType, content, id, environment, bundleName) {
      const cleanId = id.split("?")[0];
      if (moduleType !== "module" || typeof content !== "string") return null;
      // Declare asset injection on Solid server entries
      // (per transform result, so frameworks can mix).
      const assets =
        (options.injectAssets ?? true) &&
        /^\s*(["'])use server-entry\1/m.test(content) &&
        /from\s*["'](?:solid-js["']|@solidjs\/|@jundle\/solid\/server["'])/.test(content)
          ? { register: "@jundle/solid/server" }
          : undefined;
      const ssr = ssrFor(bundleName, environment);
      // Solid's lazy() resolves a server-rendered component's
      // client assets through the loaded module's
      // `$$moduleUrl` export (or an explicit moduleUrl
      // argument): without it the chunk is not preloaded,
      // hydration reads it asynchronously outside a Loading
      // boundary, and the server-rendered nodes go
      // unclaimed. Inject it on server copies as a jundle
      // client-module-url placeholder, which core expands to
      // the client chunk URL (production) or dev module URL
      // for this file; `lazyAssetManifest` from
      // `@jundle/solid/server` is the matching resolver.
      // Client copies need no export: hydration looks the
      // preloaded module up by hydration id.
      const moduleUrlExport =
        (options.injectAssets ?? true) &&
        ssr === true &&
        !cleanId.includes("/node_modules/") &&
        !/\$\$moduleUrl/.test(content)
          ? `\nexport const $$moduleUrl = ${JSON.stringify(
              `jundle:client-module-url:${bundleName}${environment ? `:${environment}` : ""}::${relative(root, cleanId).split("\\").join("/")}`,
            )};\n`
          : "";
      if (!/\.(jsx|tsx|tsrx)$/.test(cleanId)) {
        if (!moduleUrlExport || !/\.(js|mjs|ts|mts)$/.test(cleanId) || cleanId.endsWith(".d.ts")) {
          return assets ? { content, moduleType: "module", assets } : null;
        }
        return { content: content + moduleUrlExport, moduleType: "module", assets };
      }
      if (ssr === undefined) {
        throw new Error(
          `Solid compilation failed for ${cleanId}: cannot tell whether to compile for the client or the server. ` +
            `Configure graph resolution contexts on the client and server bundles (e.g. context: "solid-client" and context: "solid-server").`,
        );
      }
      try {
        // Solid Refresh (dev, client copies only): the
        // compiler's native refresh pass wraps components
        // with the `solid-js/refresh` runtime, whose proxy
        // memo is transparent to the hydration id scheme —
        // unlike a hand-rolled signal/memo proxy, which
        // shifts hydration keys against the unproxied
        // server tree. The refresh pass runs before the JSX
        // transform so signature/dependencies are computed
        // from source, not lowered DOM code. Server copies
        // stay unproxied.
        const refresh =
          modeDev &&
          dev &&
          !ssr &&
          options.refresh !== false &&
          !cleanId.includes("/node_modules/");
        const refreshOptions = {
          filename: cleanId,
          bundler: "vite" as const,
          importSource: "solid-js/refresh",
          granular: typeof options.refresh === "object" ? (options.refresh.granular ?? true) : true,
        };
        let source = content;
        if (refresh && !cleanId.endsWith(".tsrx")) {
          source = transformRefresh(content, refreshOptions).code;
        }
        const result = solidTransform(source, {
          filename: cleanId,
          generate: ssr ? "ssr" : "dom",
          hydratable: true,
          dev,
        });
        let code = result.code + moduleUrlExport;
        if (refresh && cleanId.endsWith(".tsrx")) {
          // transformRefresh cannot parse raw TSRX; refresh
          // the lowered DOM output instead.
          code = transformRefresh(code, refreshOptions).code;
        }
        return {
          content: code,
          moduleType: "module",
          assets,
          ...(/import\.meta\.hot\.accept\s*\(/.test(code) ? { hot: { boundary: true } } : {}),
        };
      } catch (error) {
        throw new Error(
          `Solid compilation failed for ${cleanId}: ${(error as Error).message ?? error}`,
        );
      }
    },
  };
}

export default solid;
