// In-isolate source-map support for dev workers.
//
// Adapts the approach of Vite's module runner
// (`sourcemapInterceptor: "prepareStackTrace"`): an
// `Error.prepareStackTrace` hook remaps every error stack
// to source positions at the point the stack is read, so
// every consumer — the worker console, Miniflare's error
// revival, React's flight error serialization, the
// inspector — sees the mapped stack. The alternative (rewriting
// stack strings on the host after the fact) can only fix the
// terminal, because the stack is already a string by then.
//
// Modules register their source maps in
// `globalThis.__jundleSourceMaps` as they evaluate (the
// module fallback appends the registration to each served
// module); the hook looks each callsite's script up in that
// registry. A frame whose module has no map is still
// decoded (an encoded canonical id becomes readable);
// every other frame is formatted exactly like V8's default.
//
// Self-contained: no imports, runs in workerd and in Node
// (for tests). Installed on import; the synthetic main
// imports this module first, before the entry module.

export const STACK_INTERCEPTOR_ID = "jundle:stack-interceptor";
export const SOURCE_MAP_REGISTRY = "__jundleSourceMaps";

export type SourcePosition = {
  /** Source path as recorded in the map. */
  source: string;
  /** 0-based line and column in the source. */
  line: number;
  column: number;
};

export type SourceMapper = (line: number, column: number) => SourcePosition | null;

const base64Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const base64Values = new Map([...base64Alphabet].map((char, index) => [char, index]));

/** Decode one VLQ value starting at `index`; returns the value and the next index. */
function decodeVlq(text: string, index: number): { value: number; next: number } {
  let result = 0;
  let shift = 0;
  let digit = 0;
  do {
    if (index >= text.length) throw new Error("truncated VLQ value in source map");
    digit = base64Values.get(text[index++]) ?? -1;
    if (digit < 0) throw new Error(`invalid base64 digit in source map: ${text[index - 1]}`);
    result |= (digit & 31) << shift;
    shift += 5;
  } while (digit & 32);
  const negative = result & 1;
  result >>= 1;
  return { value: negative ? -result : result, next: index };
}

type Segment = { column: number; source: number; line: number; columnInSource: number };

/**
 * Parse a v3 `mappings` string into per-line segments with
 * absolute positions. Segments without a source (a single
 * generated-column field) are unmapped and dropped. Throws
 * on malformed input; callers treat that as "no map".
 */
export function parseMappings(mappings: string): Segment[][] {
  const lines: Segment[][] = [];
  let sourceIndex = 0;
  let sourceLine = 0;
  let sourceColumn = 0;
  for (const lineText of mappings.split(";")) {
    const segments: Segment[] = [];
    let generatedColumn = 0;
    if (lineText) {
      for (const segmentText of lineText.split(",")) {
        let index = 0;
        const read = (): number => {
          const decoded = decodeVlq(segmentText, index);
          index = decoded.next;
          return decoded.value;
        };
        generatedColumn += read();
        const fields: number[] = [generatedColumn];
        // A segment has 1, 4, or 5 fields; anything else
        // is malformed.
        while (index < segmentText.length) fields.push(read());
        if (fields.length !== 1 && fields.length !== 4 && fields.length !== 5) {
          throw new Error(`malformed source map segment: ${segmentText}`);
        }
        if (fields.length >= 4) {
          sourceIndex += fields[1];
          sourceLine += fields[2];
          sourceColumn += fields[3];
          segments.push({
            column: fields[0],
            source: sourceIndex,
            line: sourceLine,
            columnInSource: sourceColumn,
          });
        }
      }
    }
    lines.push(segments);
  }
  return lines;
}

/**
 * Build a mapper from a source-map JSON string. Returns null
 * when the map is missing, malformed, or has no sources.
 * Lines and columns are 0-based on both sides.
 */
export function createMapper(mapJson: string): SourceMapper | null {
  let map: { sources?: unknown; mappings?: unknown };
  try {
    map = JSON.parse(mapJson) as { sources?: unknown; mappings?: unknown };
  } catch {
    return null;
  }
  if (!Array.isArray(map.sources) || typeof map.mappings !== "string") return null;
  const sources = map.sources as unknown[];
  let lines: Segment[][];
  try {
    lines = parseMappings(map.mappings);
  } catch {
    return null;
  }
  return (line: number, column: number): SourcePosition | null => {
    const segments = lines[line];
    if (!segments || segments.length === 0) return null;
    // Last segment starting at or before the column; a
    // position before the first segment has no mapping.
    let found: Segment | null = null;
    for (const segment of segments) {
      if (segment.column > column) break;
      found = segment;
    }
    if (!found) return null;
    const source = sources[found.source];
    if (typeof source !== "string") return null;
    return { source, line: found.line, column: found.columnInSource };
  };
}

// Minimal structural type for a V8 CallSite; only the
// methods the formatter uses.
export type CallSite = {
  getFunctionName(): string | null;
  getMethodName(): string | null | undefined;
  getTypeName(): string | null;
  getFileName(): string | null;
  getScriptNameOrSourceURL(): string | null;
  getLineNumber(): number | null;
  getColumnNumber(): number | null;
  getEvalOrigin(): string | undefined;
  isToplevel(): boolean;
  isEval(): boolean;
  isNative(): boolean;
  isConstructor(): boolean;
  isAsync?(): boolean;
};

type GlobalRegistry = Map<string, string>;

function registry(): GlobalRegistry {
  const existing = (globalThis as Record<string, unknown>)[SOURCE_MAP_REGISTRY];
  if (existing instanceof Map) return existing as GlobalRegistry;
  const created: GlobalRegistry = new Map();
  (globalThis as Record<string, unknown>)[SOURCE_MAP_REGISTRY] = created;
  return created;
}

const mapperCache = new Map<string, SourceMapper | null>();

function mapperFor(scriptName: string): SourceMapper | null {
  if (!mapperCache.has(scriptName)) {
    const mapJson = registry().get(scriptName);
    mapperCache.set(scriptName, mapJson === undefined ? null : createMapper(mapJson));
  }
  return mapperCache.get(scriptName) ?? null;
}

/** A decoded canonical id looks like `bundle::path` or `bundle:env::path`. */
function isCanonicalId(id: string): boolean {
  return id.includes("::");
}

function safeDecode(text: string): string {
  try {
    return decodeURIComponent(text);
  } catch {
    return text;
  }
}

// A mapped position, 1-based, or the decoded id with the
// original numbers when there is no map to remap through.
type DisplayLocation = { file: string; line: number | null; column: number | null };

function displayLocation(
  scriptName: string,
  line: number | null,
  column: number | null,
): DisplayLocation {
  const mapper = mapperFor(scriptName);
  if (mapper && line !== null && column !== null) {
    const mapped = mapper(line - 1, column - 1);
    if (mapped) {
      return { file: mapped.source, line: mapped.line + 1, column: mapped.column + 1 };
    }
  }
  const decoded = safeDecode(scriptName);
  if (isCanonicalId(decoded)) {
    return { file: decoded, line, column };
  }
  return { file: scriptName, line, column };
}

function mapEvalOrigin(origin: string): string {
  const match = /^eval at ([^(]+) \((.+):(\d+):(\d+)\)$/.exec(origin);
  if (match) {
    const location = displayLocation(match[2], Number(match[3]), Number(match[4]));
    return `eval at ${match[1]} (${location.file}:${location.line}:${location.column})`;
  }
  const nested = /^eval at ([^(]+) \((.+)\)$/.exec(origin);
  if (nested) return `eval at ${nested[1]} (${mapEvalOrigin(nested[2])})`;
  return origin;
}

// Format one callsite the way V8's default stack format
// does, with the file position remapped. Adapted from
// Vite's module-runner CallSiteToString, plus the `async`
// prefix V8's default format carries.
function formatCallSite(frame: CallSite): string {
  let fileLocation = "";
  if (frame.isNative()) {
    fileLocation = "native";
  } else {
    const scriptName = frame.getScriptNameOrSourceURL();
    const fileName = frame.getFileName();
    if (!scriptName && !fileName && frame.isEval()) {
      fileLocation = frame.getEvalOrigin() ?? "";
      if (fileLocation) fileLocation = `${mapEvalOrigin(fileLocation)}, `;
    }
    const source = scriptName ?? fileName ?? "<anonymous>";
    const location = displayLocation(source, frame.getLineNumber(), frame.getColumnNumber());
    fileLocation += location.file;
    if (location.line !== null) {
      fileLocation += `:${location.line}`;
      if (location.column !== null) fileLocation += `:${location.column}`;
    }
  }
  const asyncPrefix = typeof frame.isAsync === "function" && frame.isAsync() ? "async " : "";
  let line = "";
  const functionName = frame.getFunctionName();
  const isConstructor = frame.isConstructor();
  if (frame.isToplevel() || isConstructor) {
    if (isConstructor) {
      line += `new ${functionName || "<anonymous>"}`;
    } else if (functionName) {
      line += functionName;
    } else {
      line += fileLocation;
      return `${asyncPrefix}${line}`;
    }
  } else {
    let typeName = frame.getTypeName();
    if (typeName === "[object Object]") typeName = "null";
    const methodName = frame.getMethodName();
    if (functionName) {
      if (typeName && !functionName.startsWith(typeName)) line += `${typeName}.`;
      line += functionName;
      if (
        methodName &&
        functionName.indexOf(`.${methodName}`) !== functionName.length - methodName.length - 1
      ) {
        line += ` [as ${methodName}]`;
      }
    } else {
      line += `${typeName ?? "<anonymous>"}.${methodName || "<anonymous>"}`;
    }
  }
  return `${asyncPrefix}${line} (${fileLocation})`;
}

function prepareStackTrace(error: Error, stack: CallSite[]): string {
  const header = `${error.name || "Error"}: ${error.message || ""}`;
  const frames = stack.map((frame) => `    at ${formatCallSite(frame)}`);
  return [header, ...frames].join("\n");
}

let installed = false;
let previousPrepare: unknown;

export function installStackInterceptor(): void {
  if (installed) return;
  previousPrepare = (Error as unknown as Record<string, unknown>).prepareStackTrace;
  (Error as unknown as Record<string, unknown>).prepareStackTrace = prepareStackTrace;
  installed = true;
}

export function uninstallStackInterceptor(): void {
  if (!installed) return;
  (Error as unknown as Record<string, unknown>).prepareStackTrace = previousPrepare;
  installed = false;
}

// Installed on import: the synthetic main imports this
// module first, so the hook is in place before any user
// module evaluates.
installStackInterceptor();
