import { createRequire } from "node:module";
import path from "node:path";

import { compile, optimize } from "@tailwindcss/node";
import { Scanner } from "@tailwindcss/oxide";
import type { JundlePlugin } from "jundle";

export type TailwindcssOptions = {
  /**
   * Project root for automatic source detection (candidate
   * scanning). Defaults to the jundle `root` config, then the
   * process working directory. `@source` directives and
   * `source(...)` import options still apply on top of this.
   */
  base?: string;
  /**
   * Run Tailwind's Lightning CSS optimizer over the generated
   * CSS (syntax lowering and prefixing). Off by default;
   * jundle's own CSS minification applies either way unless the
   * bundle sets `minify: false`.
   */
  optimize?: boolean;
};

// A CSS entry is Tailwind's when it imports the framework
// (including subpaths like "tailwindcss/theme.css" and layer /
// source() variants) or uses a Tailwind directive. Detection
// runs on comment- and string-stripped text for directives so
// prose mentioning "@apply" does not trigger compilation; the
// import check needs the specifier string, so it runs on
// comment-stripped text only.
const TAILWIND_IMPORT = /@import\s+(?:url\(\s*)?["']tailwindcss(?:\/[^"'\s)]*)?["']/;
const TAILWIND_DIRECTIVE =
  /@(tailwind|apply|theme|utility|custom-variant|source|reference|config|plugin)(?![\w-])/;

function stripComments(css: string): string {
  return css.replace(/\/\*[\s\S]*?\*\//g, "");
}

function stripStrings(css: string): string {
  return css.replace(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/g, '""');
}

function isTailwindCss(css: string): boolean {
  const withoutComments = stripComments(css);
  return (
    TAILWIND_IMPORT.test(withoutComments) || TAILWIND_DIRECTIVE.test(stripStrings(withoutComments))
  );
}

const pluginRequire = createRequire(import.meta.url);

/**
 * Resolve `tailwindcss` imports against the user's project
 * first (their installed version wins), falling back to the
 * copy bundled with this plugin so `@import "tailwindcss"`
 * works without a separate install. Other specifiers return
 * undefined and keep Tailwind's default resolution, which
 * inlines relative `@import`s during compilation — before
 * jundle core's own `@import` handling sees the result.
 */
async function resolveTailwindCss(id: string, base: string): Promise<string | undefined> {
  if (id !== "tailwindcss" && !id.startsWith("tailwindcss/")) {
    return undefined;
  }
  const specifier =
    id === "tailwindcss" ? "tailwindcss/index.css" : path.extname(id) ? id : `${id}.css`;
  try {
    return createRequire(path.join(base, "noop.js")).resolve(specifier);
  } catch {
    try {
      return pluginRequire.resolve(specifier);
    } catch {
      return undefined;
    }
  }
}

/**
 * Tailwind CSS v4 support as a jundle plugin. CSS entries that
 * import Tailwind or use its directives are compiled with
 * `@tailwindcss/node`; utility candidates come from the oxide
 * scanner (automatic source detection plus `@source`
 * directives). The generated CSS returns as moduleType "css",
 * so core asset linking, fingerprinting, manifest entries,
 * style preinit, `url()` rewriting, and minification apply
 * unchanged. Non-Tailwind CSS is left untouched.
 */
export function tailwindcss(options: TailwindcssOptions = {}): JundlePlugin {
  let root = options.base ? path.resolve(options.base) : undefined;
  // The same stylesheet is transformed once per bundle /
  // environment that reaches it; compile each distinct
  // (id, content) once per plugin instance.
  const cache = new Map<string, Promise<string>>();
  const dependencies = new Map<string, string[]>();

  async function compileCss(id: string, css: string): Promise<string> {
    const base = path.dirname(id);
    const scanRoot = root ?? process.cwd();
    const deps: string[] = [];
    dependencies.set(id, deps);
    const compileOptions = {
      base,
      from: id,
      onDependency: (file: string) => deps.push(file),
      customCssResolver: resolveTailwindCss,
    };
    let compiler;
    try {
      compiler = await compile(css, compileOptions);
    } catch (error) {
      // Directive-only CSS (e.g. a plain stylesheet using
      // `@apply` with no Tailwind import) has no design system
      // to resolve utilities against. Retry once with an
      // implicit `@reference`, matching how CSS modules opt
      // in, before giving up.
      const message = error instanceof Error ? error.message : String(error);
      if (
        !/missing `@reference`|unknown utility/i.test(message) ||
        TAILWIND_IMPORT.test(stripComments(css))
      ) {
        throw error;
      }
      compiler = await compile(`@reference "tailwindcss";\n${css}`, compileOptions);
    }
    const rootSources =
      compiler.root === "none"
        ? []
        : compiler.root === null
          ? [{ base: scanRoot, pattern: "**/*", negated: false }]
          : [{ ...compiler.root, negated: false }];
    const candidates = new Scanner({
      sources: rootSources.concat(compiler.sources),
    }).scan();
    const generated = compiler.build(candidates);
    return options.optimize ? optimize(generated, { file: id }).code : generated;
  }

  return {
    name: "@jundle/tailwindcss",
    config(userConfig) {
      if (!root && userConfig.root) {
        root = path.resolve(userConfig.root);
      }
      return null;
    },
    watchChange() {
      // Utility candidates come from scanning source files;
      // any change may add/remove candidates.
      cache.clear();
    },
    async transform(moduleType, content, id) {
      if (moduleType !== "css" || typeof content !== "string") return null;
      if (!isTailwindCss(content)) return null;
      const key = `${id}\0${content}`;
      let pending = cache.get(key);
      if (!pending) {
        pending = compileCss(id, content).catch((error: unknown) => {
          cache.delete(key);
          const message = error instanceof Error ? error.message : String(error);
          throw new Error(`Tailwind CSS compilation failed for ${id}: ${message}`);
        });
        cache.set(key, pending);
      }
      return {
        content: await pending,
        moduleType: "css",
        dependencies: dependencies.get(id) ?? [],
      };
    },
  };
}

export default tailwindcss;
