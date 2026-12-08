import { createHash } from "node:crypto";
import { existsSync, readdirSync, statSync } from "node:fs";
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
 * Fingerprint of a component module's emitted code with
 * everything `ɵɵreplaceMetadata` can hot-swap removed:
 * imports (a template `imports:` edit adds/removes them),
 * the `ɵcmp`/`ɵdir`/`ɵpipe` definitions (template, styles,
 * host bindings, inputs/outputs, dependencies), and the
 * class-metadata/debug-info registrations (which embed the
 * decorator, template included). What remains is the class
 * bodies and other top-level code — logic the existing
 * instances keep running after a metadata replace. When
 * the fingerprint changes, the HMR boundary invalidates
 * (full reload) instead of silently serving stale logic.
 * Node ranges come from the TypeScript parser, so strings
 * and template literals cannot confuse the stripping.
 */
function logicFingerprint(emittedCode: string): string {
  const ts = require("typescript");
  const sourceFile = ts.createSourceFile("component.js", emittedCode, ts.ScriptTarget.ES2022, true);
  const removals: [number, number][] = [];
  const isMetadataCall = (node: { expression?: unknown }): boolean => {
    const expr = node.expression as { kind?: unknown; name?: { text?: string } } | undefined;
    return (
      expr !== undefined &&
      expr.kind === ts.SyntaxKind.PropertyAccessExpression &&
      (expr.name?.text === "ɵsetClassMetadata" || expr.name?.text === "ɵsetClassDebugInfo")
    );
  };
  const visit = (node: {
    kind: unknown;
    name?: { text?: string };
    expression?: unknown;
    body?: unknown;
    forEachChild: (cb: (child: never) => void) => void;
    getStart: (sf: unknown) => number;
    getEnd: () => number;
  }) => {
    if (node.kind === ts.SyntaxKind.ImportDeclaration) {
      removals.push([node.getStart(sourceFile), node.getEnd()]);
      return;
    }
    if (
      node.kind === ts.SyntaxKind.PropertyDeclaration &&
      (node.name?.text === "ɵcmp" || node.name?.text === "ɵdir" || node.name?.text === "ɵpipe")
    ) {
      removals.push([node.getStart(sourceFile), node.getEnd()]);
      return;
    }
    if (node.kind === ts.SyntaxKind.CallExpression && isMetadataCall(node)) {
      removals.push([node.getStart(sourceFile), node.getEnd()]);
      return;
    }
    node.forEachChild(visit as (child: never) => void);
  };
  visit(sourceFile);
  let fingerprint = "";
  let cursor = 0;
  for (const [start, end] of removals.sort((a, b) => a[0] - b[0])) {
    if (start < cursor) continue;
    fingerprint += emittedCode.slice(cursor, start);
    cursor = end;
  }
  fingerprint += emittedCode.slice(cursor);
  return createHash("sha256").update(fingerprint).digest("hex").slice(0, 16);
}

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
  // Stat-keyed SourceFile cache: ngtsc incremental change
  // detection is SourceFile identity, so unchanged files
  // must return the identical SourceFile across programs or
  // every edit recompiles whole-program. Keying on
  // (mtimeNs, size) avoids re-reading and re-comparing
  // every lib/@angular .d.ts on every edit.
  const sourceFileCache = new Map<string, { mtimeNs: bigint; size: bigint; sourceFile: unknown }>();
  const modifiedResourceFiles = new Set<string>();
  let resourceDependencies: string[] = [];
  let clientBundle: string | undefined;
  let programFiles: string[] = [];
  // Project file list, re-walked only when watchChange
  // reports a TypeScript file outside the list (created)
  // or a listed file that no longer exists (deleted).
  let programFileList: string[] | null = null;
  // Linked node_modules output by content hash. The host
  // drops this plugin's transform cache on any file change
  // (watchChange plugins manage their own state), so
  // without this every edit re-runs the Babel linker over
  // every partially compiled Angular fesm file.
  const linkCache = new Map<string, string>();
  let linkerPlugin: unknown = null;
  // Per-module transform results keyed by source+emit
  // identity: unchanged modules skip the define folds and
  // fingerprint hashing on every edit.
  const transformCache = new Map<
    string,
    { source: string; emitted: string; code: string; assets: unknown; hot: boolean }
  >();

  function compileProgram(): Map<string, string> {
    if (emitted) return emitted;
    const ngc = require("@angular/compiler-cli");
    const ts = require("typescript");
    if (!programFileList) {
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
      programFileList = files;
    }
    const files = programFileList;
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
      let stat: { mtimeNs: bigint; size: bigint } | undefined;
      try {
        stat = statSync(fileName, { bigint: true });
      } catch {
        stat = undefined;
      }
      const hit = sourceFileCache.get(fileName);
      if (stat && hit && hit.mtimeNs === stat.mtimeNs && hit.size === stat.size) {
        return hit.sourceFile;
      }
      const text = host.readFile(fileName);
      if (text === undefined) return undefined;
      const sourceFile = ts.createSourceFile(fileName, text, languageVersion, true);
      if (stat) {
        sourceFileCache.set(fileName, { mtimeNs: stat.mtimeNs, size: stat.size, sourceFile });
      }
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
      // Only project files own resources; iterating every
      // SourceFile (libs, @angular .d.ts) is wasted work.
      const tsProgram = result.program.getTsProgram();
      for (const file of files) {
        const sourceFile = tsProgram.getSourceFile(file);
        if (sourceFile) {
          resourceDependencies.push(...compiler.getResourceDependencies(sourceFile));
        }
      }
    }
    emitted = out;
    lastEmitted = out;
    oldProgram = result.program;
    programFiles = files;
    return out;
  }

  function link(content: string, id: string): string {
    const cacheKey = `${id}\0${createHash("sha256").update(content).digest("hex")}`;
    const cached = linkCache.get(cacheKey);
    if (cached !== undefined) return cached;
    const babel = require("@babel/core");
    if (!linkerPlugin) {
      const { createEs2015LinkerPlugin } = require("@angular/compiler-cli/linker/babel");
      linkerPlugin = createEs2015LinkerPlugin({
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
      });
    }
    const result = babel.transformSync(content, {
      filename: id,
      configFile: false,
      babelrc: false,
      plugins: [linkerPlugin],
    });
    linkCache.set(cacheKey, result.code);
    return result.code;
  }

  return {
    name: "@jundle/angular",
    config(userConfig) {
      if (options.dev === undefined) {
        dev = userConfig.mode === "development";
      }
      root = resolve(userConfig.root ?? process.cwd());
      programFileList = null;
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
      else if (programFileList && (!programFileList.includes(id) || !existsSync(id))) {
        programFileList = null;
      }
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
      const cacheKey = `${dev}\0${bundleName}\0${cleanId}`;
      const cached = transformCache.get(cacheKey);
      if (cached && cached.emitted === compiled && cached.source === content) {
        return {
          content: cached.code,
          moduleType: "module",
          assets: cached.assets as typeof assets,
          dependencies: [...programFiles, ...resourceDependencies],
          ...(cached.hot ? { hot: { boundary: true } } : {}),
        };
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
        // Swap metadata on the live (first-evaluation) type
        // from the registry, not this evaluation's class:
        // after the first replace, later evaluations' classes
        // were never instantiated, so replaceMetadata on
        // them finds no tView and recreates nothing.
        const swaps = componentClasses
          .map(
            ({ name, isDefault }) =>
              `{ const live = globalThis.__jundleAngularComponentTypes?.get(${JSON.stringify(`${cleanId}#${name}`)}); ` +
              `if (live?.\u0275cmp && mod.${isDefault ? "default" : name}?.\u0275cmp) ` +
              `__jundle_replaceMetadata(live, (type) => { type.\u0275cmp = mod.${isDefault ? "default" : name}.\u0275cmp; }, [], []); }`,
          )
          .join("\n    ");
        // Logic guard: replaceMetadata only swaps the
        // component definition; existing instances keep the
        // old class body. If anything outside the metadata
        // changed (methods, fields, factory, top-level
        // code), invalidate for a full reload instead of
        // silently running stale logic. The fingerprint
        // rides on the module so the previous evaluation's
        // accept callback can compare against the new one.
        const logic = logicFingerprint(folded);
        // NG0912 guard: re-evaluating this module creates a
        // new class object, and ɵɵdefineComponent generates
        // the same component ID for it, warning about a
        // collision with the previous generation's type.
        // Angular's own HMR applies new metadata to the
        // existing type (mergeWithExistingDefinition keeps
        // it regardless), so define the replacement against
        // the previous type object for this file+class.
        code = code.replace(
          /static \u0275cmp = (?:\/\*@__PURE__\*\/ )?([\w$]+)\.\u0275\u0275defineComponent\(/g,
          "static \u0275cmp = __jundle_defineComponent($1.\u0275\u0275defineComponent, ",
        );
        code +=
          `\nexport const __jundle_angular_logic__ = ${JSON.stringify(logic)};\n` +
          `import { \u0275\u0275replaceMetadata as __jundle_replaceMetadata } from "@angular/core";\n` +
          `function __jundle_defineComponent(define, def) {\n` +
          `  const registry = (globalThis.__jundleAngularComponentTypes ??= new Map());\n` +
          `  const key = ${JSON.stringify(cleanId)} + "#" + def.type.name;\n` +
          `  const previous = registry.get(key);\n` +
          `  if (previous && previous !== def.type) return define({ ...def, type: previous });\n` +
          `  registry.set(key, def.type);\n` +
          `  return define(def);\n` +
          `}\n` +
          `if (import.meta.hot) {\n  import.meta.hot.accept((mod) => {\n    if (!mod) return;\n` +
          `    if (mod.__jundle_angular_logic__ !== ${JSON.stringify(logic)}) {\n` +
          `      import.meta.hot.invalidate();\n      return;\n    }\n    ${swaps}\n  });\n}\n`;
      } else if (injectable) {
        code += `\nif (import.meta.hot) {\n  import.meta.hot.accept(() => import.meta.hot.invalidate());\n}\n`;
      }
      const hot = componentClasses.length > 0 || injectable;
      transformCache.set(cacheKey, { source: content, emitted: compiled, code, assets, hot });
      return {
        content: code,
        moduleType: "module",
        assets,
        dependencies: [...programFiles, ...resourceDependencies],
        ...(hot ? { hot: { boundary: true } } : {}),
      };
    },
  };
}

export default angular;
