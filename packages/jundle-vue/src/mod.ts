import { createHash } from "node:crypto";

import {
  compileScript,
  compileStyle,
  compileTemplate,
  parse,
  type SFCDescriptor,
} from "@vue/compiler-sfc";
import type { JundlePlugin } from "jundle";

export type VueOptions = {
  /**
   * Production mode for the SFC compiler (hashed CSS vars, no
   * dev warnings). Defaults to the jundle `mode` (development
   * mode compiles non-production); set explicitly to override.
   */
  isProd?: boolean;
  /**
   * Vue compile-time feature flags, injected as defines on
   * every bundle (a bundle `define` for the flag wins):
   * `__VUE_OPTIONS_API__` (default true),
   * `__VUE_PROD_DEVTOOLS__` (default false), and
   * `__VUE_PROD_HYDRATION_MISMATCH_DETAILS__` (default false).
   */
  featureFlags?: {
    optionsApi?: boolean;
    prodDevtools?: boolean;
    prodHydrationMismatchDetails?: boolean;
  };
};

const STYLE_QUERY = "?vue&type=style&index=";

function scopeIdFor(id: string): string {
  return createHash("sha256").update(id).digest("hex").slice(0, 8);
}

function fail(id: string, error: unknown): never {
  const message = error instanceof Error ? error.message : String(error);
  throw new Error(`Vue SFC compilation failed for ${id}: ${message}`);
}

function compileSfc(
  id: string,
  source: string,
  isProd: boolean,
  styles: Map<string, string>,
  ssr: boolean | undefined,
  hmr: boolean,
): string {
  let descriptor: SFCDescriptor;
  try {
    const result = parse(source, { filename: id, sourceMap: false });
    if (result.errors.length > 0) throw result.errors[0];
    descriptor = result.descriptor;
  } catch (error) {
    fail(id, error);
  }

  for (const block of [
    descriptor.script,
    descriptor.scriptSetup,
    descriptor.template,
    ...descriptor.styles,
  ]) {
    if (block?.src) {
      throw new Error(
        `Vue SFC compilation failed for ${id}: external src blocks are not supported`,
      );
    }
  }

  const scopeId = scopeIdFor(id);
  const hasScoped = descriptor.styles.some((style) => style.scoped);
  const parts: string[] = [];

  // Styles first: virtual CSS modules resolved/loaded by this
  // plugin, so core CSS asset linking applies unchanged.
  descriptor.styles.forEach((style, index) => {
    let code: string;
    try {
      const result = compileStyle({
        source: style.content,
        filename: id,
        id: `data-v-${scopeId}`,
        scoped: style.scoped,
        isProd,
        preprocessLang: style.lang as never,
      });
      if (result.errors.length > 0) throw result.errors[0];
      code = result.code;
    } catch (error) {
      fail(id, error);
    }
    const virtualId = `${id}${STYLE_QUERY}${index}&lang.css`;
    styles.set(virtualId, code!);
    parts.push(`import ${JSON.stringify(virtualId)};`);
  });

  let bindings;
  let cssVars: string[] = [];
  if (descriptor.script || descriptor.scriptSetup) {
    try {
      const script = compileScript(descriptor, {
        id: scopeId,
        isProd,
        genDefaultAs: "__sfc_main",
        inlineTemplate: false,
        sourceMap: false,
      });
      bindings = script.bindings;
      cssVars = descriptor.cssVars;
      parts.push(script.content);
    } catch (error) {
      fail(id, error);
    }
  } else {
    parts.push("const __sfc_main = {};");
  }

  if (descriptor.template) {
    for (const ssrPass of ssr === undefined ? [false, true] : [ssr]) {
      try {
        const result = compileTemplate({
          source: descriptor.template.content,
          filename: id,
          id: scopeId,
          scoped: hasScoped,
          slotted: descriptor.slotted,
          isProd,
          ssr: ssrPass,
          ssrCssVars: cssVars,
          compilerOptions: { bindingMetadata: bindings },
        });
        if (result.errors.length > 0) throw result.errors[0];
        parts.push(
          result.code.replace(
            ssrPass ? "export function ssrRender" : "export function render",
            ssrPass ? "function __sfc_ssrRender" : "function __sfc_render",
          ),
        );
      } catch (error) {
        fail(id, error);
      }
    }
    if (ssr !== true) parts.push("__sfc_main.render = __sfc_render;");
    if (ssr !== false) parts.push("__sfc_main.ssrRender = __sfc_ssrRender;");
  }

  if (hasScoped) {
    parts.push(`__sfc_main.__scopeId = "data-v-${scopeId}";`);
  }
  if (hmr) {
    // Vue HMR: register the component with Vue's HMR runtime
    // under a stable id and self-accept updates, swapping the
    // definition in place so instances (and their state)
    // survive. The module is a hot boundary (declared in the
    // transform result), so edits stop here instead of
    // propagating to importers or reloading the page.
    parts.push(`__sfc_main.__hmrId = ${JSON.stringify(scopeId)};`);
    // Template-only edits rerender in place (state
    // survives); script/style edits reload the definition.
    const scriptHash = createHash("sha256")
      .update(descriptor.script?.content ?? "")
      .update(descriptor.scriptSetup?.content ?? "")
      .update(descriptor.styles.map((style) => style.content).join("\0"))
      .digest("hex")
      .slice(0, 16);
    parts.push(`__sfc_main.__hmrScriptHash = ${JSON.stringify(scriptHash)};`);
    parts.push(
      `if (typeof __VUE_HMR_RUNTIME__ !== "undefined") ` +
        `__VUE_HMR_RUNTIME__.createRecord(${JSON.stringify(scopeId)}, __sfc_main);`,
    );
    parts.push(
      `if (import.meta.hot) {\n` +
        `  import.meta.hot.accept((mod) => {\n` +
        `    if (!mod) return;\n` +
        `    const runtime = globalThis.__VUE_HMR_RUNTIME__;\n` +
        `    if (!runtime) { import.meta.hot.invalidate(); return; }\n` +
        `    if (mod.default.__hmrScriptHash === __sfc_main.__hmrScriptHash && mod.default.render) {\n` +
        `      runtime.rerender(${JSON.stringify(scopeId)}, mod.default.render);\n` +
        `    } else {\n` +
        `      runtime.reload(${JSON.stringify(scopeId)}, mod.default);\n` +
        `    }\n` +
        `  });\n` +
        `}`,
    );
  }
  parts.push("export default __sfc_main;");
  return dedupeImports(parts.join("\n"));
}

/**
 * Script, render, and ssrRender code each import their helpers
 * from "vue"; merge duplicate named imports per source so the
 * module declares each binding once.
 */
function dedupeImports(code: string): string {
  const bySource = new Map<string, Set<string>>();
  const pattern = /^import\s*\{([^}]*)\}\s*from\s*(["'][^"']+["']);?$/gm;
  const stripped = code.replace(pattern, (_match, names: string, source: string) => {
    const set = bySource.get(source) ?? new Set<string>();
    for (const name of names.split(",")) {
      const trimmed = name.trim();
      if (trimmed) set.add(trimmed);
    }
    bySource.set(source, set);
    return "";
  });
  const imports = [...bySource].map(
    ([source, names]) => `import { ${[...names].join(", ")} } from ${source};`,
  );
  return [...imports, stripped].join("\n");
}

/** Normalize a resolution `context` (string or array) to its set. */
function contextsOf(context: string | string[] | undefined): string[] {
  if (context === undefined) return [];
  return Array.isArray(context) ? [...new Set(context)] : [context];
}

/**
 * Vue single-file component support as a jundle plugin. `.vue`
 * modules arrive with moduleType "unknown" (or "module") and
 * compile via `@vue/compiler-sfc`: script setup and normal
 * scripts (TypeScript included), client `render` or
 * `ssrRender` for `vue/server-renderer` depending on the
 * graph context (the client bundle's context compiles for
 * the client, the server bundle's for SSR, so server-only
 * setup like `onServerPrefetch` runs only there; without
 * contexts both are emitted), and styles as virtual
 * CSS modules so core asset linking, fingerprinting, and
 * minification apply. Custom blocks are ignored.
 */
export function vue(options: VueOptions = {}): JundlePlugin {
  let isProd = options.isProd ?? true;
  const styles = new Map<string, string>();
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
    name: "@jundle/vue",
    resolve(request) {
      if (styles.has(request)) {
        return { external: false, id: request, moduleType: "css" };
      }
      return null;
    },
    async load(id) {
      const css = styles.get(id);
      if (css !== undefined) {
        return { content: css, moduleType: "css" };
      }
      return null;
    },
    config(userConfig) {
      if (options.isProd === undefined) {
        isProd = userConfig.mode !== "development";
      }
      const vueAliases = {
        vue$: "vue/dist/vue.runtime.esm-bundler.js",
        "@vue/runtime-dom$": "@vue/runtime-dom/dist/runtime-dom.esm-bundler.js",
        "@vue/runtime-core$": "@vue/runtime-core/dist/runtime-core.esm-bundler.js",
        "@vue/reactivity$": "@vue/reactivity/dist/reactivity.esm-bundler.js",
        "@vue/shared$": "@vue/shared/dist/shared.esm-bundler.js",
        "@vue/server-renderer$": "@vue/server-renderer/dist/server-renderer.esm-bundler.js",
      };
      // Vue's node import entry re-exports its CJS build;
      // bundle the ESM runtime instead, like Vite does.
      const featureFlags = {
        __VUE_OPTIONS_API__: String(options.featureFlags?.optionsApi ?? true),
        __VUE_PROD_DEVTOOLS__: String(options.featureFlags?.prodDevtools ?? false),
        __VUE_PROD_HYDRATION_MISMATCH_DETAILS__: String(
          options.featureFlags?.prodHydrationMismatchDetails ?? false,
        ),
      };
      for (const [name, bundle] of Object.entries(userConfig.bundles ?? {})) {
        bundle.define = { ...featureFlags, ...bundle.define };
        const rootContexts = contextsOf(bundle.graph?.resolution?.context);
        bundleContexts.set(name, rootContexts);
        for (const [env, scope] of Object.entries(bundle.graph?.environments ?? {})) {
          bundleContexts.set(
            `${name}:${env}`,
            scope.context === undefined ? rootContexts : contextsOf(scope.context),
          );
        }
        const scopes = [
          bundle.graph?.resolution,
          ...Object.values(bundle.graph?.environments ?? {}),
        ];
        for (const scope of scopes) {
          if (!scope) continue;
          scope.alias = { ...vueAliases, ...scope.alias };
        }
        if (!bundle.graph?.resolution) {
          bundle.graph = {
            ...bundle.graph,
            resolution: { alias: { ...vueAliases } },
          };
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
      if (typeof content !== "string") return null;
      if (!cleanId.endsWith(".vue")) {
        return null;
      }
      if ((moduleType as string) !== "unknown" && moduleType !== "module") {
        return null;
      }
      const ssr = ssrFor(bundleName, environment);
      // Client copies in development are HMR boundaries;
      // server copies re-render from the new generation.
      const hmr = !isProd && ssr !== true;
      return {
        content: compileSfc(cleanId, content, isProd, styles, ssr, hmr),
        moduleType: "module",
        ...(hmr ? { hot: { boundary: true } } : {}),
      };
    },
  };
}

export default vue;
