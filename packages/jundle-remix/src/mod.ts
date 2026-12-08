import { createRequire } from "node:module";
import { join, relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";

import type { JundlePlugin } from "jundle";

export type RemixOptions = {
  /**
   * Inject required assets (client entry scripts, preloads,
   * styles) into "use server-entry" modules. Defaults to
   * true; set false to handle assets yourself.
   */
  injectAssets?: boolean;
};

type ComponentHmrTransform = (
  source: string,
  options: { importSource: string; moduleUrl: string; sourceMap?: boolean },
) => { code: string; componentNames: string[]; map: string | null; transformed: boolean };

type ComponentHmr = {
  transformComponentsForBrowser: ComponentHmrTransform;
  transformComponentsForServer: ComponentHmrTransform;
};

/**
 * Remix v3 support as a jundle plugin, replacing
 * `remix/assets`:
 *
 * - JSX compiles against `remix/component/jsx-runtime`
 *   (core emits the React automatic runtime import; the
 *   plugin aliases it).
 * - `clientEntry(import.meta.url, ...)` becomes
 *   `clientEntry("file:" + new URL("./<file>", import.meta.url).pathname, ...)`,
 *   so the entry ID names the built client chunk and the
 *   render middleware resolves it through the `assets`
 *   function from `@jundle/remix/server`, emitting
 *   modulepreload tags that flatten the load waterfall.
 * - In development mode, component modules run through
 *   Remix's official `remix/component-hmr` transforms
 *   (resolved from the project, so the user's Remix version
 *   provides them): browser copies self-accept and swap
 *   component implementations in place, preserving state,
 *   and are declared hot boundaries; server copies register
 *   their implementations so re-rendered pages use the new
 *   code. Production builds are untouched.
 */
export function remix(options: RemixOptions = {}): JundlePlugin {
  let dev = false;
  let root = process.cwd();
  let clientBundle: string | undefined;
  let serverBundle: string | undefined;
  let componentHmr: Promise<ComponentHmr> | null = null;

  function loadComponentHmr(): Promise<ComponentHmr> {
    componentHmr ??= (async () => {
      // Resolve from the project root: the plugin carries no
      // Remix dependency of its own, and the transforms must
      // match the Remix version the project runs.
      const require = createRequire(join(root, "package.json"));
      let entry: string;
      try {
        entry = require.resolve("remix/component-hmr");
      } catch {
        throw new Error(
          `@jundle/remix: cannot resolve "remix/component-hmr" from ${root}; ` +
            `is remix installed in the project?`,
        );
      }
      return (await import(pathToFileURL(entry).href)) as ComponentHmr;
    })();
    return componentHmr;
  }

  return {
    name: "@jundle/remix",
    config(userConfig) {
      dev = userConfig.mode === "development";
      root = resolve(userConfig.root ?? process.cwd());
      clientBundle = userConfig.clientBundle;
      serverBundle = userConfig.serverBundle ?? "node";
      for (const bundle of Object.values(userConfig.bundles ?? {})) {
        bundle.graph ??= {};
        bundle.graph.resolution ??= {};
        const alias = bundle.graph.resolution.alias ?? {};
        alias["react/jsx-runtime$"] ??= "remix/component/jsx-runtime";
        alias["react/jsx-dev-runtime$"] ??= "remix/component/jsx-dev-runtime";
        bundle.graph.resolution.alias = alias;
      }
      return null;
    },
    async transform(moduleType, content, id, _environment, bundleName) {
      if (moduleType !== "module" || typeof content !== "string") return null;
      // Declare asset injection on Remix server entries
      // (per transform result, so frameworks can mix).
      const assets =
        (options.injectAssets ?? true) &&
        /^\s*(["'])use server-entry\1/m.test(content) &&
        /from\s*["'](?:remix(?:\/|["'])|@jundle\/remix\/server["'])/.test(content)
          ? { register: "@jundle/remix/server" }
          : undefined;
      const cleanId = id.split("?")[0];
      const file = cleanId.split("/").at(-1);
      let transformed = content.replace(
        /clientEntry\(\s*import\.meta\.url\s*,/g,
        `clientEntry("file:" + new URL("./${file}", import.meta.url).pathname,`,
      );
      let map: string | undefined;
      let boundary = false;
      const isClient = bundleName === clientBundle;
      const isServer = bundleName === serverBundle;
      if (
        dev &&
        (isClient || isServer) &&
        /\.(tsx|jsx)$/.test(cleanId) &&
        !cleanId.includes("/node_modules/")
      ) {
        const hmr = await loadComponentHmr();
        const relativeId = relative(root, cleanId).split("\\").join("/");
        const result = isClient
          ? hmr.transformComponentsForBrowser(transformed, {
              importSource: "remix",
              moduleUrl: `/${relativeId}`,
              sourceMap: true,
            })
          : hmr.transformComponentsForServer(transformed, {
              importSource: "remix",
              moduleUrl: pathToFileURL(cleanId).href,
              sourceMap: true,
            });
        if (result.transformed) {
          transformed = result.code;
          map = result.map ?? undefined;
          boundary = isClient;
        }
      }
      if (transformed === content && !assets) return null;
      return {
        content: transformed,
        moduleType: "module",
        assets,
        ...(map ? { map } : {}),
        ...(boundary ? { hot: { boundary: true } } : {}),
      };
    },
  };
}

export default remix;
