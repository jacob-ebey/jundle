import fs from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";

import type { JundlePlugin } from "../types.ts";

export type ReactPluginOptions = {
  serverDom?: string;
  /**
   * React Refresh in dev: edited client components preserve
   * their state. Defaults to true; set false to fall back to
   * remount-on-edit.
   */
  refresh?: boolean;
};

const require = createRequire(import.meta.url);

const RUNTIME_ID = "jundle:react-refresh-runtime";

/**
 * The react-refresh runtime as a self-contained ESM virtual
 * module. The runtime file ships with this package's
 * react-refresh dependency, so user projects need no extra
 * install; the CJS source is wrapped with a module/exports
 * shim and installs the global hook on evaluation, which
 * must happen before react-dom loads (the transform below
 * imports this module first in client entries).
 */
function runtimeModuleCode(): string {
  const pkg = require.resolve("react-refresh/package.json");
  const file = path.join(path.dirname(pkg), "cjs", "react-refresh-runtime.development.js");
  const source = fs.readFileSync(file, "utf8");
  return (
    `const module = { exports: {} };\n` +
    `const exports = module.exports;\n` +
    `const process = { env: { NODE_ENV: "development" } };\n` +
    `${source}\n` +
    `const runtime = module.exports;\n` +
    `runtime.injectIntoGlobalHook(window);\n` +
    // Fallbacks for signature calls that run after a module
    // evaluation restored the globals (e.g. inside a plain
    // function): registration becomes a no-op instead of a
    // ReferenceError. Per-module wrappers swap in the real
    // implementations during evaluation.
    `window.$RefreshReg$ ??= () => {};\n` +
    `window.$RefreshSig$ ??= () => (type) => type;\n` +
    `export default runtime;\n`
  );
}

/**
 * React support. Cross-context reference generation runs
 * natively in the Zig core (this plugin crosses by name +
 * options); the host hooks here exist only for React
 * Refresh in dev, and the host only advertises them to the
 * core for dev sessions so production builds keep the
 * no-plugin-hooks fast path.
 */
export function react(options: ReactPluginOptions = {}): JundlePlugin {
  let clientBundle = "browser";
  const refresh = options.refresh ?? true;
  return {
    name: "jundle:react",
    ...({ options } as object),
    config(userConfig) {
      clientBundle = userConfig.clientBundle ?? "browser";
      return null;
    },
    resolve(request) {
      if (refresh && request === RUNTIME_ID) {
        return { external: false, id: RUNTIME_ID, moduleType: "module" };
      }
      return null;
    },
    async load(id) {
      if (refresh && id === RUNTIME_ID) {
        return { content: runtimeModuleCode(), moduleType: "module" };
      }
      return null;
    },
    transform(moduleType, content, id, _environment, bundleName) {
      // Core only calls this in dev for the client bundle;
      // the checks here keep the hook honest if that changes.
      if (!refresh || moduleType !== "module" || typeof content !== "string") {
        return null;
      }
      if (bundleName !== clientBundle) return null;
      const cleanId = id.split("?")[0];
      if (cleanId.includes("/node_modules/")) return null;
      if (!/\.(jsx|tsx|js|ts|mjs)$/.test(cleanId)) return null;
      if (/^\s*(["'])use server\1/m.test(content)) return null;

      const isClientEntry = /^\s*(["'])use client-entry\1/m.test(content);
      const importsReactDom =
        /from\s*["']react-dom(?:\/client)?["']/.test(content) ||
        /import\s*["']react-dom(?:\/client)?["']/.test(content);
      // Cheap prefilter: only modules that can declare
      // components or hooks go through Babel. Everything
      // else propagates updates to its importers, where a
      // refresh boundary (or the RSC flight refetch) decides.
      const componentLike =
        /<[A-Z][\w.]*[\s/>]/.test(content) ||
        /\bfunction\s+[A-Z]\w*\s*\(/.test(content) ||
        /\b(?:const|let|var)\s+[A-Z]\w*\s*=\s*(?:async\s*)?\(/.test(content) ||
        /export\s+default\s+(?:function|class)\b/.test(content);

      let code = content;
      let map: string | undefined;
      let registered = false;
      if (componentLike) {
        const babel = require("@babel/core") as {
          transformSync: (
            source: string,
            opts: Record<string, unknown>,
          ) => { code: string; map?: unknown } | null;
        };
        const refreshPlugin = require("react-refresh/babel") as unknown;
        const result = babel.transformSync(content, {
          filename: cleanId,
          configFile: false,
          babelrc: false,
          sourceType: "module",
          parserOpts: { plugins: ["jsx", "typescript"] },
          plugins: [[refreshPlugin, { skipEnvCheck: true }]],
          sourceMaps: true,
          retainLines: true,
        });
        if (!result) return null;
        code = result.code;
        map = result.map ? JSON.stringify(result.map) : undefined;
        registered = code.includes("$RefreshReg$") || code.includes("$RefreshSig$");
      }

      if (!registered && !isClientEntry && !importsReactDom) return null;

      const preamble = `import __jundle_refresh_runtime from ${JSON.stringify(RUNTIME_ID)};\n`;
      if (!registered) {
        // Client entry / react-dom importer: evaluating the
        // runtime first installs the global hook before
        // react-dom registers its renderer.
        return { content: preamble + code, moduleType: "module", map };
      }
      const wrapped =
        preamble +
        `const __jundle_prevRefreshReg = window.$RefreshReg$;\n` +
        `const __jundle_prevRefreshSig = window.$RefreshSig$;\n` +
        `window.$RefreshReg$ = (type, id) =>\n` +
        `  __jundle_refresh_runtime.register(type, ${JSON.stringify(cleanId)} + " " + id);\n` +
        `window.$RefreshSig$ = __jundle_refresh_runtime.createSignatureFunctionForTransform;\n` +
        code +
        `\nwindow.$RefreshReg$ = __jundle_prevRefreshReg;\n` +
        `window.$RefreshSig$ = __jundle_prevRefreshSig;\n` +
        `if (import.meta.hot) {\n` +
        `  import.meta.hot.accept((mod) => {\n` +
        `    if (!mod) return;\n` +
        `    const boundary = Object.values(mod).every(\n` +
        `      (value) =>\n` +
        `        value == null ||\n` +
        `        __jundle_refresh_runtime.isLikelyComponentType(value),\n` +
        `    );\n` +
        `    if (!boundary) {\n` +
        `      import.meta.hot.invalidate();\n` +
        `      return;\n` +
        `    }\n` +
        `    __jundle_refresh_runtime.performReactRefresh();\n` +
        `  });\n` +
        `}\n`;
      return {
        content: wrapped,
        moduleType: "module",
        map,
        hot: { boundary: true },
      };
    },
  } as JundlePlugin;
}
