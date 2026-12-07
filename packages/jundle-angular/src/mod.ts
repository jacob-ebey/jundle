import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";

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

/**
 * Angular support as a jundle plugin, JIT-compiled (import
 * `@angular/compiler` in the browser and server entries):
 *
 * - Class decorators (`@Component`, `@Directive`, `@Pipe`,
 *   `@Injectable`, `@NgModule`) compile to plain decorator
 *   calls after the class — no runtime supports decorator
 *   syntax yet. Member/parameter decorators are a loud
 *   error; use `input()` / `inject()` instead.
 * - `templateUrl` / `styleUrl` / `styleUrls` resources are
 *   inlined from disk relative to the component file.
 * - `ngDevMode` follows the jundle mode (overrideable via
 *   `dev`); `ngJitMode` is defined true.
 * - Every module importing `@angular/*` gets
 *   `import "@angular/compiler"` prepended: partially
 *   compiled Angular libraries need the JIT compiler facade
 *   registered before their static initializers run, and
 *   chunk concatenation does not preserve the entry's
 *   import order.
 */
export function angular(options: AngularOptions = {}): JundlePlugin {
  let dev = options.dev ?? false;
  return {
    name: "@jundle/angular",
    config(userConfig) {
      if (options.dev === undefined) {
        dev = userConfig.mode === "development";
      }
      for (const bundle of Object.values(userConfig.bundles ?? {})) {
        bundle.define ??= {};
        bundle.define["ngDevMode"] ??= dev ? "true" : "false";
        bundle.define["ngJitMode"] ??= "true";
        bundle.define["ngI18nClosureMode"] ??= "false";
      }
      return null;
    },
    transform(moduleType, content, id) {
      if (moduleType !== "module" || typeof content !== "string") return null;
      // Declare asset injection on Angular server entries
      // (per transform result, so frameworks can mix).
      const assets =
        (options.injectAssets ?? true) &&
        /^\s*(["'])use server-entry\1/m.test(content) &&
        /from\s*["'](?:@angular\/|@jundle\/angular\/server["'])/.test(content)
          ? { register: "@jundle/angular/server" }
          : undefined;
      const withCompiler =
        /from\s*["']@angular\//.test(content) &&
        !/import\s*["']@angular\/compiler["']/.test(content)
          ? `import "@angular/compiler";\n${content}`
          : content;
      if (!/@(Component|Directive|Pipe|Injectable|NgModule)\b/.test(content)) {
        return assets || withCompiler !== content
          ? { content: withCompiler, moduleType: "module", assets }
          : null;
      }
      const cleanId = id.split("?")[0];
      try {
        return { content: transformAngular(withCompiler, cleanId), moduleType: "module", assets };
      } catch (error) {
        throw new Error(
          `Angular compilation failed for ${cleanId}: ${(error as Error).message ?? error}`,
        );
      }
    },
  };
}

export default angular;

function transformAngular(source: string, id: string): string {
  const compiled = compileClassDecorators(inlineResources(source, id), id);
  if (findDecorator(compiled, 0, true) !== -1) {
    throw new Error(
      "only class decorators are supported; use input()/output()/inject() " +
        "instead of member or parameter decorators",
    );
  }
  return compiled;
}

/** Inline templateUrl/styleUrl/styleUrls resource files. */
function inlineResources(source: string, id: string): string {
  const dir = dirname(id);
  const read = (spec: string) => readFileSync(resolve(dir, spec), "utf8");
  let out = source.replace(
    /\btemplateUrl\s*:\s*(["'])([^"']+)\1/g,
    (_match, _quote, spec: string) => `template: ${JSON.stringify(read(spec))}`,
  );
  out = out.replace(/\bstyleUrls\s*:\s*\[([^\]]*)\]/g, (_match, list: string) => {
    const specs = [...list.matchAll(/(["'])([^"']+)\1/g)].map((m) => m[2]);
    return `styles: [${specs.map((spec) => JSON.stringify(read(spec))).join(", ")}]`;
  });
  out = out.replace(
    /\bstyleUrl\s*:\s*(["'])([^"']+)\1/g,
    (_match, _quote, spec: string) => `styles: [${JSON.stringify(read(spec))}]`,
  );
  return out;
}

/**
 * `@Component({...}) export class Foo {}` becomes
 * `export class Foo {} Foo = Component({...})(Foo) || Foo;`
 * for each stacked decorator, innermost first.
 */
function compileClassDecorators(source: string, id: string): string {
  let out = "";
  let index = 0;
  while (index < source.length) {
    const at = findDecorator(source, index);
    if (at === -1) {
      out += source.slice(index);
      break;
    }
    out += source.slice(index, at);
    const decorators: string[] = [];
    let cursor = at;
    while (source[cursor] === "@") {
      const end = decoratorEnd(source, cursor);
      decorators.push(source.slice(cursor + 1, end));
      cursor = skipWhitespace(source, end);
    }
    const classMatch =
      /^(export\s+default\s+|export\s+)?(abstract\s+)?class\s+([A-Za-z_$][\w$]*)/.exec(
        source.slice(cursor),
      );
    if (!classMatch) {
      throw new Error(
        "only class decorators are supported; use input()/output()/inject() " +
          "instead of member or parameter decorators",
      );
    }
    const name = classMatch[3];
    const bodyStart = source.indexOf("{", cursor + classMatch[0].length);
    if (bodyStart === -1) throw new Error(`class ${name} has no body`);
    const bodyEnd = matchingBrace(source, bodyStart);
    out += source.slice(cursor, bodyEnd + 1);
    for (const decorator of decorators.reverse()) {
      out += `\n${name} = ${decorator}(${name}) || ${name};`;
    }
    index = bodyEnd + 1;
  }
  void id;
  return out;
}

/** Next `@` starting a decorator at statement position. */
function findDecorator(source: string, from: number, anyPosition = false): number {
  let index = from;
  while (index < source.length) {
    const char = source[index];
    if (char === '"' || char === "'" || char === "`") {
      index = skipString(source, index);
    } else if (char === "/" && source[index + 1] === "/") {
      const newline = source.indexOf("\n", index);
      index = newline === -1 ? source.length : newline;
    } else if (char === "/" && source[index + 1] === "*") {
      const close = source.indexOf("*/", index + 2);
      index = close === -1 ? source.length : close + 2;
    } else if (char === "@" && /[A-Za-z_$]/.test(source[index + 1] ?? "")) {
      // Statement position: previous non-whitespace is a
      // statement boundary or start of file. Member and
      // parameter decorators sit inside the class body and
      // are caught when their class is compiled only if
      // they precede it; bare ones are left for the loud
      // error in the class-decorator scan below.
      let prev = index - 1;
      while (prev >= 0 && /\s/.test(source[prev])) prev--;
      if (anyPosition || prev < 0 || ";{}".includes(source[prev])) return index;
      index++;
    } else {
      index++;
    }
  }
  return -1;
}

/** End index (exclusive) of the decorator expression at `@`. */
function decoratorEnd(source: string, at: number): number {
  let index = at + 1;
  while (/[\w$.]/.test(source[index] ?? "")) index++;
  index = skipWhitespace(source, index);
  if (source[index] !== "(") return index;
  let depth = 0;
  while (index < source.length) {
    const char = source[index];
    if (char === '"' || char === "'" || char === "`") {
      index = skipString(source, index);
      continue;
    }
    if (char === "(" || char === "[" || char === "{") depth++;
    if (char === ")" || char === "]" || char === "}") {
      depth--;
      if (depth === 0) return index + 1;
    }
    index++;
  }
  throw new Error("unterminated decorator expression");
}

function matchingBrace(source: string, open: number): number {
  let depth = 0;
  let index = open;
  while (index < source.length) {
    const char = source[index];
    if (char === '"' || char === "'" || char === "`") {
      index = skipString(source, index);
      continue;
    }
    if (char === "/" && source[index + 1] === "/") {
      const newline = source.indexOf("\n", index);
      index = newline === -1 ? source.length : newline;
      continue;
    }
    if (char === "/" && source[index + 1] === "*") {
      const close = source.indexOf("*/", index + 2);
      index = close === -1 ? source.length : close + 2;
      continue;
    }
    if (char === "{") depth++;
    if (char === "}") {
      depth--;
      if (depth === 0) return index;
    }
    index++;
  }
  throw new Error("unterminated class body");
}

function skipString(source: string, start: number): number {
  const quote = source[start];
  let index = start + 1;
  while (index < source.length) {
    const char = source[index];
    if (char === "\\") {
      index += 2;
      continue;
    }
    if (quote === "`" && char === "$" && source[index + 1] === "{") {
      index = matchingBrace(source, index + 1) + 1;
      continue;
    }
    if (char === quote) return index + 1;
    index++;
  }
  return index;
}

function skipWhitespace(source: string, index: number): number {
  while (/\s/.test(source[index] ?? "")) index++;
  return index;
}
