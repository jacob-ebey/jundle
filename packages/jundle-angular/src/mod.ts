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
    const out = new Map<string, string>();
    const result = ngc.performCompilation({
      rootNames: files,
      options: compilerOptions,
      host: ngc.createCompilerHost({ options: compilerOptions }),
      forceEmit: true,
      emitFlags: ngc.EmitFlags.JS,
      // Angular diagnostics are errors; plain TypeScript
      // diagnostics are the project's own tsc gate.
      gatherDiagnostics: (program: unknown) =>
        ngc
          .defaultGatherDiagnostics(program)
          .filter((diagnostic: { source?: string }) => diagnostic.source === "angular"),
      emitCallback: (args: {
        program: {
          emit: (
            target: unknown,
            writeFile: (fileName: string, data: string) => void,
            cancellationToken: unknown,
            emitOnlyDtsFiles: unknown,
            customTransformers: unknown,
          ) => unknown;
        };
        targetSourceFile?: unknown;
        cancellationToken?: unknown;
        emitOnlyDtsFiles?: unknown;
        customTransformers?: unknown;
      }) =>
        args.program.emit(
          args.targetSourceFile,
          (fileName: string, data: string) => {
            out.set(fileName.replace(/\.js$/, ".ts"), data);
          },
          args.cancellationToken,
          args.emitOnlyDtsFiles,
          args.customTransformers,
        ),
    });
    if (result.diagnostics.length > 0) {
      throw new Error(
        `Angular AOT compilation failed:\n${ngc.formatDiagnostics(result.diagnostics)}`,
      );
    }
    emitted = out;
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
      for (const bundle of Object.values(userConfig.bundles ?? {})) {
        bundle.define ??= {};
        bundle.define["ngDevMode"] ??= dev ? "true" : "false";
        bundle.define["ngJitMode"] ??= "false";
        bundle.define["ngI18nClosureMode"] ??= "false";
      }
      return null;
    },
    watchChange() {
      // Whole-program compilation: any change may affect any
      // emitted module. Declared dependencies below make the
      // session drop cached transforms; this drops ngtsc state.
      emitted = null;
    },
    transform(moduleType, content, id) {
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
      return { content: folded, moduleType: "module", assets, dependencies: programFiles };
    },
  };
}

export default angular;
