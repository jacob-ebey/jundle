import { transform as solidTransform } from "@solidjs/compiler";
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
   * styles) into "use server-entry" modules. Defaults to
   * true; set false to handle assets yourself.
   */
  injectAssets?: boolean;
};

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
  // Graph context -> SSR or not, learned in the config hook
  // from the client/server bundles' resolution contexts.
  const contextSsr = new Map<string, boolean>();
  // Bundle name (+ environment) -> graph context.
  const bundleContexts = new Map<string, string | undefined>();

  return {
    name: "@jundle/solid",
    ...({ options: { injectAssets: options.injectAssets ?? true } } as object),
    config(userConfig) {
      if (options.dev === undefined) {
        dev = userConfig.mode === "development";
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
        bundleContexts.set(name, bundle.graph?.resolution?.context);
        for (const [env, scope] of Object.entries(bundle.graph?.environments ?? {})) {
          bundleContexts.set(`${name}:${env}`, scope.context);
        }
      }
      const clientContext =
        userConfig.bundles?.[userConfig.clientBundle ?? ""]?.graph?.resolution?.context;
      const serverContext =
        userConfig.bundles?.[userConfig.serverBundle ?? ""]?.graph?.resolution?.context;
      if (clientContext) contextSsr.set(clientContext, false);
      if (serverContext) contextSsr.set(serverContext, true);
      return null;
    },
    transform(moduleType, content, id, environment, bundleName) {
      const cleanId = id.split("?")[0];
      if (!/\.(jsx|tsx|tsrx)$/.test(cleanId)) return null;
      if (moduleType !== "module" || typeof content !== "string") return null;
      const context = bundleContexts.get(
        environment ? `${bundleName}:${environment}` : bundleName,
      );
      const ssr = contextSsr.get(context ?? "");
      if (ssr === undefined) {
        throw new Error(
          `Solid compilation failed for ${cleanId}: cannot tell whether to compile for the client or the server. ` +
            `Configure graph resolution contexts on the client and server bundles (e.g. context: "solid-client" and context: "solid-server").`,
        );
      }
      try {
        const result = solidTransform(content, {
          filename: cleanId,
          generate: ssr ? "ssr" : "dom",
          hydratable: true,
          dev,
        });
        return { content: result.code, moduleType: "module" };
      } catch (error) {
        throw new Error(
          `Solid compilation failed for ${cleanId}: ${(error as Error).message ?? error}`,
        );
      }
    },
  };
}

export default solid;
