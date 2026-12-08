import { compile, compileModule } from "svelte/compiler";
import type { JundlePlugin } from "jundle";

export type SvelteOptions = {
  /**
   * Svelte compiler dev mode (runtime checks). Defaults to
   * the jundle `mode` (development mode compiles with dev
   * checks); set explicitly to override.
   */
  dev?: boolean;
  /**
   * Inject required assets (client entry scripts, preloads,
   * styles) into "use server-entry" modules. Defaults to
   * true; set false to handle assets yourself.
   */
  injectAssets?: boolean;
};

const STYLE_QUERY = "?svelte&type=style&lang.css";

/**
 * Svelte component support as a jundle plugin. `.svelte`
 * modules arrive with moduleType "unknown" and compile via
 * `svelte/compiler`: `generate: "server"` in the server
 * bundle's graph context, `"client"` in the client bundle's,
 * so the two contexts must be configured (a loud error
 * otherwise — Svelte cannot emit both in one module).
 * Component styles are emitted as virtual CSS modules so
 * core CSS asset linking, fingerprinting, and minification
 * apply. `.svelte.js` / `.svelte.ts` rune modules compile
 * via `compileModule`.
 */
export function svelte(options: SvelteOptions = {}): JundlePlugin {
  let dev = options.dev ?? false;
  const styles = new Map<string, string>();
  // Graph context -> SSR or not, learned in the config hook
  // from the client/server bundles' resolution contexts.
  const contextSsr = new Map<string, boolean>();
  // Bundle name (+ environment) -> graph context.
  const bundleContexts = new Map<string, string | undefined>();

  return {
    name: "@jundle/svelte",
    resolve(request) {
      if (styles.has(request)) {
        return { external: false, id: request, moduleType: "css" };
      }
      return null;
    },
    async load(id) {
      const css = styles.get(id);
      if (css !== undefined) {
        // The virtual style module is derived from the
        // component file: declare it, so watch/dev know a
        // component edit can change this stylesheet.
        return { content: css, moduleType: "css", dependencies: [id.split("?")[0]] };
      }
      return null;
    },
    config(userConfig) {
      if (options.dev === undefined) {
        dev = userConfig.mode === "development";
      }
      for (const [name, bundle] of Object.entries(userConfig.bundles ?? {})) {
        if (name === userConfig.clientBundle) {
          // Svelte's package exports select the client runtime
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
      if (typeof content !== "string") return null;
      // Declare asset injection on Svelte server entries
      // (per transform result, so frameworks can mix).
      const assets =
        (options.injectAssets ?? true) &&
        /^\s*(["'])use server-entry\1/m.test(content) &&
        /from\s*["'](?:svelte(?:\/|["'])|@jundle\/svelte\/server["'])/.test(content)
          ? { register: "@jundle/svelte/server" }
          : undefined;
      const context = bundleContexts.get(environment ? `${bundleName}:${environment}` : bundleName);
      const ssr = contextSsr.get(context ?? "");
      if (/\.svelte\.(js|ts)$/.test(cleanId)) {
        if (moduleType !== "module") return null;
        try {
          const result = compileModule(content, {
            filename: cleanId,
            dev,
            generate: ssr ? "server" : "client",
          });
          return { content: result.js.code, moduleType: "module" };
        } catch (error) {
          throw new Error(
            `Svelte compilation failed for ${cleanId}: ${(error as Error).message ?? error}`,
          );
        }
      }
      if (!cleanId.endsWith(".svelte")) {
        return assets ? { content, moduleType: "module", assets } : null;
      }
      if ((moduleType as string) !== "unknown" && moduleType !== "module") {
        return null;
      }
      if (ssr === undefined) {
        throw new Error(
          `Svelte compilation failed for ${cleanId}: cannot tell whether to compile for the client or the server. ` +
            `Configure graph resolution contexts on the client and server bundles (e.g. context: "svelte-client" and context: "svelte-server").`,
        );
      }
      try {
        // Client copies in development compile with Svelte's
        // HMR support: the compiler emits an import.meta.hot
        // accept that swaps the component implementation.
        // Svelte's HMR runtime destroys and recreates the
        // edited component, so its local state resets (parent
        // state survives); that is Svelte's design, not a
        // boundary we can widen. Declared as a hot boundary
        // so edits stop at the component. A <style>-only edit
        // leaves the compiled JS unchanged (the scope class
        // is filename-derived), so only the virtual CSS
        // module's version bumps and dev swaps the stylesheet
        // without re-evaluating the component — local state
        // survives, matching vite-plugin-svelte's split.
        const hmr = dev && !ssr;
        const result = compile(content, {
          filename: cleanId,
          dev,
          generate: ssr ? "server" : "client",
          css: "external",
          hmr,
        });
        let code = result.js.code;
        // In dev HMR the style module is imported even when
        // empty, so removing a <style> block swaps the
        // stylesheet to empty instead of leaving the stale
        // <link> behind. Production emits no empty assets.
        if (result.css?.code || hmr) {
          const virtualId = `${cleanId}${STYLE_QUERY}`;
          styles.set(virtualId, result.css?.code ?? "");
          code = `import ${JSON.stringify(virtualId)};\n${code}`;
        }
        return {
          content: code,
          moduleType: "module",
          assets,
          ...(hmr ? { hot: { boundary: true } } : {}),
        };
      } catch (error) {
        throw new Error(
          `Svelte compilation failed for ${cleanId}: ${(error as Error).message ?? error}`,
        );
      }
    },
  };
}

export default svelte;
