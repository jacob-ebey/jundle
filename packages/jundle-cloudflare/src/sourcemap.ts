// Source-map stack remapping for dev worker stacks.
//
// V8 reports stack frames against the transformed module
// code it executed: the file is the module's script URL
// (an encoded canonical id like
// `worker%3A%3Asrc%2Froutes%2Fabout.tsx`) and the line:col
// is a position in the transformed output, not the source.
// The served modules carry inline source maps, so the host
// can rewrite those frames to the real source positions
// before printing them.
//
// No new dependency: the v3 `mappings` format is a small
// VLQ encoding, decoded here directly.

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
  let map: { sources?: unknown; mappings?: unknown; names?: unknown };
  try {
    map = JSON.parse(mapJson) as { sources?: unknown; mappings?: unknown; names?: unknown };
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

// A V8 stack frame: `at <fn> (<url>:<line>:<col>)` or
// `at <url>:<line>:<col>`. The url is captured greedily so
// `file:///…` and `worker%3A%3A…` forms both work; the
// trailing :line:col is the generated position. The url
// excludes parens so the frame's opening `(` stays in the
// head (a `(` in a file name would only cost that one
// frame its remap, not a misparse).
const framePattern = /^(\s*at\s+.*?\(?)([^()\s]+):(\d+):(\d+)(\)?)$/;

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

/**
 * Rewrite the jundle-module frames in a stack (or any
 * multi-line log message) to readable source positions.
 * `getMap` returns the source-map JSON for a canonical
 * module id, or null when the module has none. Frames
 * whose module is known but unmapped are still decoded
 * (the id becomes readable); every other line passes
 * through unchanged.
 */
export async function remapStackText(
  text: string,
  getMap: (id: string) => Promise<string | null>,
): Promise<string> {
  const mappers = new Map<string, SourceMapper | null>();
  const mapperFor = async (id: string): Promise<SourceMapper | null> => {
    if (!mappers.has(id)) {
      const mapJson = await getMap(id);
      mappers.set(id, mapJson === null ? null : createMapper(mapJson));
    }
    return mappers.get(id) ?? null;
  };
  const rewritten: string[] = [];
  for (const line of text.split("\n")) {
    const match = framePattern.exec(line);
    if (!match) {
      rewritten.push(line);
      continue;
    }
    const [, head, url, lineText, columnText, tail] = match;
    const id = safeDecode(url.startsWith("/") ? url.slice(1) : url);
    if (!isCanonicalId(id)) {
      rewritten.push(line);
      continue;
    }
    const generatedLine = Number(lineText) - 1;
    const generatedColumn = Number(columnText) - 1;
    let mapped: SourcePosition | null = null;
    try {
      const mapper = await mapperFor(id);
      mapped = mapper?.(generatedLine, generatedColumn) ?? null;
    } catch {
      mapped = null;
    }
    if (mapped) {
      rewritten.push(
        `${head}${mapped.source}:${mapped.line + 1}:${mapped.column + 1}${tail}`,
      );
    } else {
      rewritten.push(`${head}${id}:${lineText}:${columnText}${tail}`);
    }
  }
  return rewritten.join("\n");
}
