import type { JundlePlugin } from "jundle";

export type RemixOptions = {
  /**
   * Inject required assets (client entry scripts, preloads,
   * styles) into "use server-entry" modules. Defaults to
   * true; set false to handle assets yourself.
   */
  injectAssets?: boolean;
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
 */
export function remix(options: RemixOptions = {}): JundlePlugin {
  return {
    name: "@jundle/remix",
    config(userConfig) {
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
    transform(moduleType, content, id) {
      if (moduleType !== "module" || typeof content !== "string") return null;
      // Declare asset injection on Remix server entries
      // (per transform result, so frameworks can mix).
      const assets =
        (options.injectAssets ?? true) &&
        /^\s*(["'])use server-entry\1/m.test(content) &&
        /from\s*["'](?:remix(?:\/|["'])|@jundle\/remix\/server["'])/.test(content)
          ? { register: "@jundle/remix/server" }
          : undefined;
      const file = id.split("?")[0].split("/").at(-1);
      const transformed = content.replace(
        /clientEntry\(\s*import\.meta\.url\s*,/g,
        `clientEntry("file:" + new URL("./${file}", import.meta.url).pathname,`,
      );
      if (transformed === content && !assets) return null;
      return { content: transformed, moduleType: "module", assets };
    },
  };
}

export default remix;
