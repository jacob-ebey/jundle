import { existsSync, readdirSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join, relative, resolve } from "node:path";

import type { JundlePlugin } from "jundle";

export type AngularOptions = {
  /**
   * Angular dev mode (`ngDevMode`). Defaults to the jundle
   * `mode` (development mode keeps Angular's dev checks);
   * set explicitly to override.
   */
  dev?: boolean;
  /**
   * Inject required assets (client entry scripts, preloads,
   * styles) into "use server-entry" modules. Defaults to
   * true; set false to handle assets yourself.
   */
  injectAssets?: boolean;
};

// The Angular compiler (ngtsc) and linker load lazily on
// first transform; their types target TypeScript 6, which
// the plugin carries as its own dependency.
const require = createRequire(import.meta.url);

/**
 * Angular support as a jundle plugin, AOT-compiled with
 * ngtsc (`@angular/compiler-cli`):
 *
 * - Project TypeScript compiles through a whole-program
 *   ngtsc compilation (full compilation mode, resources
 *   inlined), so components emit `ɵcmp` definitions and no
 *   `@angular/compiler` ships to the browser or server.
 * - Partially compiled libraries in node_modules run
 *   through the Angular linker, converting
 *   `ɵɵngDeclare*` declarations to their definitions.
 * - `ngDevMode` follows the jundle mode (overrideable via
 *   `dev`); `ngJitMode` is defined false.
 * - Asset injection is declared per transform result on
 *   Angular server entries (see `@jundle/angular/server`).
 */
export function angular(options: AngularOptions = {}): JundlePlugin {
  let dev = options.dev ?? false;
  let root = process.cwd();
  let emitted: Map<string, string> | null = null;
  // Previous ngtsc program, reused across watchChange so
  // recompilation is incremental instead of whole-program
  // from scratch on every edit.
  let oldProgram: unknown = undefined;
  let lastEmitted: Map<string, string> | null = null;
  // Content-keyed SourceFile cache: ngtsc incremental
  // change detection is SourceFile identity, so unchanged
  // files must return the identical SourceFile across
  // programs or every edit recompiles whole-program.
  const sourceFileCache = new Map<string, { text: string; sourceFile: unknown }>();
  const modifiedResourceFiles = new Set<string>();
  let resourceDependencies: string[] = [];
  let clientBundle: string | undefined;
  let programFiles: string[] = [];

  function compileProgram(): Map<string, string> {
    if (emitted) return emitted;
    const ngc = require("@angular/compiler-cli");
    const ts = require("typescript");
    const files: string[] = [];
    const walk = (dir: string) => {
      for (const entry of readdirSync(dir, { withFileTypes: true })) {
        if (entry.name === "node_modules" || entry.name === "dist") continue;
        if (entry.name.startsWith(".")) continue;
        const path = join(dir, entry.name);
        if (entry.isDirectory()) walk(path);
        else if (/\.tsx?$/.test(entry.name) && !entry.name.endsWith(".d.ts")) {
          files.push(path);
        }
      }
    };
    walk(root);
    const compilerOptions = {
      target: ts.ScriptTarget.ES2022,
      module: ts.ModuleKind.ESNext,
      moduleResolution: ts.ModuleResolutionKind.Bundler,
      experimentalDecorators: true,
      allowImportingTsExtensions: true,
      noEmit: false,
      declaration: false,
      sourceMap: false,
      skipLibCheck: true,
      strict: false,
      lib: ["lib.dom.d.ts", "lib.dom.iterable.d.ts", "lib.es2022.d.ts"],
      enableResourceInlining: true,
      compilationMode: "full",
    };
    // Incremental emit only writes changed files; start
    // from the previous emit map so unchanged modules keep
    // their compiled output. Capturing via host.writeFile
    // (not emitCallback) lets ngtsc record successful emits
    // and skip unchanged files.
    const out = lastEmitted ? new Map(lastEmitted) : new Map<string, string>();
    const host = ngc.createCompilerHost({ options: compilerOptions });
    host.writeFile = (fileName: string, data: string) => {
      out.set(fileName.replace(/\.js$/, ".ts"), data);
    };
    const delegateGetSourceFile = host.getSourceFile.bind(host);
    host.getSourceFile = (
      fileName: string,
      languageVersion: unknown,
      onError: unknown,
      shouldCreateNewSourceFile?: boolean,
    ) => {
      if (shouldCreateNewSourceFile) {
        return delegateGetSourceFile(fileName, languageVersion, onError, shouldCreateNewSourceFile);
      }
      const text = host.readFile(fileName);
      if (text === undefined) return undefined;
      const hit = sourceFileCache.get(fileName);
      if (hit && hit.text === text) return hit.sourceFile;
      const sourceFile = ts.createSourceFile(fileName, text, languageVersion, true);
      sourceFileCache.set(fileName, { text, sourceFile });
      return sourceFile;
    };
    const result = ngc.performCompilation({
      rootNames: files,
      options: compilerOptions,
      host,
      forceEmit: false,
      oldProgram,
      modifiedResourceFiles,
      emitFlags: ngc.EmitFlags.JS,
      // Angular semantic diagnostics only: the default
      // gather short-circuits on TS option diagnostics
      // (allowImportingTsExtensions) and never reaches
      // template diagnostics; plain TS diagnostics are the
      // project's own tsc gate.
      gatherDiagnostics: (program: { getNgSemanticDiagnostics: () => unknown[] }) =>
        program.getNgSemanticDiagnostics(),
    });
    modifiedResourceFiles.clear();
    if (result.diagnostics.length > 0) {
      throw new Error(
        `Angular AOT compilation failed:\n${ngc.formatDiagnostics(result.diagnostics)}`,
      );
    }
    // Resource files (templateUrl/styleUrls) are transform
    // dependencies so they enter the dev watch set.
    resourceDependencies = [];
    const compiler = result.program?.compiler;
    if (compiler?.getResourceDependencies) {
      for (const sourceFile of result.program.getTsProgram().getSourceFiles()) {
        resourceDependencies.push(...compiler.getResourceDependencies(sourceFile));
      }
    }
    emitted = out;
    lastEmitted = out;
    oldProgram = result.program;
    programFiles = files;
    return out;
  }

  function link(content: string, id: string): string {
    const babel = require("@babel/core");
    const { createEs2015LinkerPlugin } = require("@angular/compiler-cli/linker/babel");
    const result = babel.transformSync(content, {
      filename: id,
      configFile: false,
      babelrc: false,
      plugins: [
        createEs2015LinkerPlugin({
          fileSystem: {
            resolve: (...paths: string[]) => resolve(...paths),
            exists: existsSync,
            dirname,
            relative,
            readFile: () => "",
          },
          logger: {
            level: 1,
            debug: () => {},
            info: () => {},
            warn: console.warn,
            error: console.error,
          },
          sourceMapping: false,
          linkerJitMode: false,
        }),
      ],
    });
    return result.code;
  }

  return {
    name: "@jundle/angular",
    config(userConfig) {
      if (options.dev === undefined) {
        dev = userConfig.mode === "development";
      }
      root = resolve(userConfig.root ?? process.cwd());
      clientBundle = userConfig.clientBundle;
      for (const bundle of Object.values(userConfig.bundles ?? {})) {
        bundle.define ??= {};
        bundle.define["ngDevMode"] ??= dev ? "true" : "false";
        bundle.define["ngJitMode"] ??= "false";
        bundle.define["ngI18nClosureMode"] ??= "false";
      }
      return null;
    },
    watchChange(id: string) {
      // Whole-program compilation: any change may affect any
      // emitted module. Declared dependencies below make the
      // session drop cached transforms; this drops the emit
      // map but keeps the program, SourceFile cache, and
      // last emit for incremental reuse. Non-TS changes are
      // resource files (templates/styles) ngtsc must treat
      // as logically changing their owning components.
      emitted = null;
      if (!/\.tsx?$/.test(id)) modifiedResourceFiles.add(id);
    },
    transform(moduleType, content, id, _environment, bundleName) {
      if (moduleType !== "module" || typeof content !== "string") return null;
      const cleanId = id.split("?")[0];
      // Partially compiled Angular libraries: link
      // ɵɵngDeclare* declarations to definitions.
      if (cleanId.includes("/node_modules/")) {
        if (!content.includes("ɵɵngDeclare")) return null;
        return { content: link(content, cleanId), moduleType: "module" };
      }
      if (!/\.tsx?$/.test(cleanId)) return null;
      // Declare asset injection on Angular server entries
      // (per transform result, so frameworks can mix).
      const assets =
        (options.injectAssets ?? true) &&
        /^\s*(["'])use server-entry\1/m.test(content) &&
        /from\s*["'](?:@angular\/|@jundle\/angular\/server["'])/.test(content)
          ? { register: "@jundle/angular/server" }
          : undefined;
      const compiled = compileProgram().get(cleanId);
      if (compiled === undefined) {
        if (/@(Component|Directive|Pipe|Injectable|NgModule)\b/.test(content)) {
          throw new Error(
            `Angular AOT compilation did not emit ${cleanId}; ` +
              `is it under the project root (${root})?`,
          );
        }
        return assets ? { content, moduleType: "module", assets } : null;
      }
      // ngtsc output bypasses core's define fold (plugin
      // transforms run after it); fold import.meta.env here.
      const folded = compiled
        .replace(/import\.meta\.env\.PROD/g, dev ? "false" : "true")
        .replace(/import\.meta\.env\.DEV/g, dev ? "true" : "false")
        .replace(/import\.meta\.env\.MODE/g, JSON.stringify(dev ? "development" : "production"))
        // ngtsc emits bare ngDevMode references (signal
        // debug names) that core's define fold never sees.
        .replace(/(?<![\w$.])ngDevMode(?![\w$])/g, dev ? "true" : "false")
        .replace(/(?<![\w$.])ngJitMode(?![\w$])/g, "false");
      // Client component modules in development are HMR
      // boundaries: self-accept and hand Angular's runtime
      // the new component definition via ɵɵreplaceMetadata,
      // which recreates matching views around the existing
      // instances (state preserved). ɵɵreplaceMetadata is
      // component-only (asserts a component def); directive
      // and pipe edits hot-apply indirectly when importers
      // reach a component boundary, whose new ɵcmp
      // references the new directive/pipe classes. Server
      // copies re-render from the new generation.
      const componentClasses =
        dev && bundleName === clientBundle
          ? [...content.matchAll(/export\s+(default\s+)?class\s+(\w+)/g)].flatMap((match) => {
              const before = content.slice(0, match.index);
              const decorators = [
                ...before.matchAll(/@(Component|Directive|Pipe|Injectable|Service)\b/g),
              ];
              return decorators.at(-1)?.[1] === "Component"
                ? [{ name: match[2], isDefault: Boolean(match[1]) }]
                : [];
            })
          : [];
      // Injectable/service edits cannot hot-apply: existing
      // instances keep the old service and new injections
      // would split the singleton. Force a full reload
      // instead of silently serving stale services.
      const injectable =
        dev &&
        bundleName === clientBundle &&
        componentClasses.length === 0 &&
        /@(Injectable|Service)\b/.test(content);
      let code = folded;
      if (componentClasses.length > 0) {
        const swaps = componentClasses
          .map(
            ({ name, isDefault }) =>
              `if (${name}.\u0275cmp && mod.${isDefault ? "default" : name}?.\u0275cmp) ` +
              `__jundle_replaceMetadata(${name}, (type) => { type.\u0275cmp = mod.${isDefault ? "default" : name}.\u0275cmp; }, [], []);`,
          )
          .join("\n    ");
        code +=
          `\nimport { \u0275\u0275replaceMetadata as __jundle_replaceMetadata } from "@angular/core";\n` +
          `if (import.meta.hot) {\n  import.meta.hot.accept((mod) => {\n    if (!mod) return;\n    ${swaps}\n  });\n}\n`;
      } else if (injectable) {
        code += `\nif (import.meta.hot) {\n  import.meta.hot.accept(() => import.meta.hot.invalidate());\n}\n`;
      }
      return {
        content: code,
        moduleType: "module",
        assets,
        dependencies: [...programFiles, ...resourceDependencies],
        ...(componentClasses.length > 0 || injectable ? { hot: { boundary: true } } : {}),
      };
    },
  };
}

export default angular;
