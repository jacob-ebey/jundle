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
 *   `clientEntry(new URL("./<file>", import.meta.url).pathname, ...)`,
 *   so the entry ID is the built client chunk's URL and the
 *   browser runtime loads it directly — no asset server
 *   resolution needed.
 */
export function remix(options: RemixOptions = {}): JundlePlugin {
  return {
    name: "@jundle/remix",
    ...({ options: { injectAssets: options.injectAssets ?? true } } as object),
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
      if (!content.includes("clientEntry")) return null;
      const file = id.split("?")[0].split("/").at(-1);
      const transformed = content.replace(
        /clientEntry\(\s*import\.meta\.url\s*,/g,
        `clientEntry(new URL("./${file}", import.meta.url).pathname,`,
      );
      if (transformed === content) return null;
      return { content: transformed, moduleType: "module" };
    },
  };
}

export default remix;
