//! CSS text processing for the graph core: @import scanning,
//! CSS-module class/keyframe extraction and scoping, and
//! url() rewriting.
//!
//! This is a scanner, not a full CSS parser. It walks rule
//! preludes and declaration blocks with a forward state
//! machine that understands comments, strings, attribute
//! brackets, parentheses, and escapes, so class-like text in
//! strings/comments/attribute values never produces phantom
//! classes and `:global`/`:local` handling never depends on
//! scanning backwards. Anything it does not recognize is
//! passed through unchanged.
//!
//! CSS-module semantics:
//! - `:global(...)` / `:local(...)` wrappers are stripped;
//!   classes inside are global/local respectively, inheriting
//!   through nested pseudos (`:global(:not(.a))`,
//!   `:not(:global(.a))`, `:global(:local(.a))`).
//! - Bare `:global` / `:local` switch the mode for the rest
//!   of the complex selector (reset at a top-level comma);
//!   `:global { ... }` / `:local { ... }` blocks switch the
//!   mode for everything nested inside. Pseudo names are
//!   ASCII case-insensitive. A nested rule inherits the
//!   mode its parent selector ended in (single complex
//!   selector only), and a whole-selector wrapper
//!   (`:global(.a) { ... }`) puts its block in that mode.
//! - `@keyframes` names (including vendor-prefixed at-rules)
//!   are scoped and exported like classes; `animation` /
//!   `animation-name` references to locally defined
//!   keyframes are rewritten. Keyframes defined in a global
//!   context stay global and are not exported.
//! - Every local class/keyframe name is exported, including
//!   kebab-case and reserved words (the graph synthesizes
//!   string-named exports for those). The one exception is
//!   `default`: exporting it would be a default export, and
//!   CSS modules have none, so `.default` / `@keyframes
//!   default` are scoped in the asset but not exported.
//! - CSS escapes in class/keyframe identifiers and in
//!   @import/url() specifiers are decoded (hex and literal
//!   escapes); the scoped name sanitizes characters that
//!   cannot appear in a plain identifier.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Class = struct {
    name: []const u8,
    scoped: []const u8,
};

pub const Import = struct {
    spec: []const u8,
    /// Everything after the specifier, trimmed: layer /
    /// supports(...) / media conditions, verbatim.
    condition: []const u8,
    start: usize,
    end: usize, // one past the terminating ';'
};

pub fn isModuleCss(file: []const u8) bool {
    return std.mem.endsWith(u8, file, ".module.css");
}

/// Drop a leading UTF-8 BOM, if present.
pub fn stripBom(css: []const u8) []const u8 {
    if (std.mem.startsWith(u8, css, "\xef\xbb\xbf")) return css[3..];
    return css;
}

fn shortHash(value: []const u8) [6]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &hash, .{});
    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{hash}) catch unreachable;
    return hex[0..6].*;
}

/// Deterministic scoped name: same file + name always yields
/// the same name in every bundle/graph, so the server copy of
/// a CSS module exports exactly what the client asset uses.
/// Characters that cannot appear in a plain CSS identifier
/// (from decoded escapes, e.g. `.foo\:bar`) become `-`, and a
/// leading digit gets a `_` prefix, so the scoped name is
/// always a valid identifier in the emitted asset.
pub fn scopedName(alloc: Allocator, file: []const u8, class: []const u8) Allocator.Error![]const u8 {
    const key = try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ file, class });
    const short = shortHash(key);
    var base: std.ArrayList(u8) = .empty;
    for (class) |c| {
        const keep = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c >= 0x80;
        try base.append(alloc, if (keep) c else '-');
    }
    const needs_prefix = base.items.len == 0 or
        std.ascii.isDigit(base.items[0]) or
        (base.items.len > 1 and base.items[0] == '-' and
            std.ascii.isDigit(base.items[1]));
    return std.fmt.allocPrint(alloc, "{s}{s}_{s}", .{
        if (needs_prefix) "_" else "",
        base.items,
        &short,
    });
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c >= 0x80;
}

/// Skip a comment or string starting at `i`; returns the index
/// just past it, or null when neither starts there.
fn skipCommentOrString(css: []const u8, i: usize) ?usize {
    if (i >= css.len) return null;
    if (i + 1 < css.len and css[i] == '/' and css[i + 1] == '*') {
        const end = std.mem.indexOfPos(u8, css, i + 2, "*/") orelse return css.len;
        return end + 2;
    }
    if (css[i] == '"' or css[i] == '\'') {
        const quote = css[i];
        var j = i + 1;
        while (j < css.len) : (j += 1) {
            if (css[j] == '\\') {
                j += 1;
            } else if (css[j] == quote) {
                return j + 1;
            }
        }
        return css.len;
    }
    return null;
}

fn skipWsAndComments(css: []const u8, start: usize) usize {
    return skipWsAndCommentsIn(css, start, css.len);
}

fn skipWsAndCommentsIn(css: []const u8, start: usize, end: usize) usize {
    var i = start;
    while (i < end) {
        if (std.ascii.isWhitespace(css[i])) {
            i += 1;
        } else if (i + 1 < end and css[i] == '/' and css[i + 1] == '*') {
            i = @min(skipCommentOrString(css, i).?, end);
        } else break;
    }
    return i;
}

fn trimRange(css: []const u8, start: usize, end: usize) struct { start: usize, end: usize } {
    var s = skipWsAndCommentsIn(css, start, end);
    var e = end;
    while (e > s and std.ascii.isWhitespace(css[e - 1])) e -= 1;
    // A trailing comment is not part of the trimmed text.
    if (e >= s + 2 and std.mem.endsWith(u8, css[s..e], "*/")) {
        if (std.mem.lastIndexOf(u8, css[s..e], "/*")) |at| {
            e = s + at;
            while (e > s and std.ascii.isWhitespace(css[e - 1])) e -= 1;
        }
    }
    _ = &s;
    return .{ .start = s, .end = e };
}

/// Decode CSS escapes in `raw`: `\XX` hex escapes (1-6 digits
/// plus one optional whitespace terminator) become the code
/// point, `\<char>` is the char itself, and in strings a
/// backslash-newline is a line continuation (removed).
/// Invalid code points become U+FFFD.
fn decodeEscapes(alloc: Allocator, raw: []const u8, string_mode: bool) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '\\') {
            try out.append(alloc, raw[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= raw.len) {
            try out.appendSlice(alloc, "\u{fffd}");
            break;
        }
        const c = raw[i];
        if (c == '\n' or c == '\r' or c == 0x0c) {
            // Line continuation in strings; an invalid escape
            // elsewhere. Either way it contributes nothing.
            if (c == '\r' and i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
            i += 1;
            _ = string_mode;
            continue;
        }
        if (std.ascii.isHex(c)) {
            var value: u32 = 0;
            var digits: usize = 0;
            while (i < raw.len and digits < 6 and std.ascii.isHex(raw[i])) : (digits += 1) {
                value = value * 16 + (std.fmt.charToDigit(raw[i], 16) catch unreachable);
                i += 1;
            }
            // One whitespace terminator is part of the escape.
            if (i < raw.len and std.ascii.isWhitespace(raw[i])) {
                if (raw[i] == '\r' and i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
                i += 1;
            }
            const codepoint: u21 = if (value == 0 or value > 0x10ffff or
                (value >= 0xd800 and value <= 0xdfff))
                0xfffd
            else
                @intCast(value);
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(codepoint, &buf) catch unreachable;
            try out.appendSlice(alloc, buf[0..len]);
            continue;
        }
        try out.append(alloc, c);
        i += 1;
    }
    return out.items;
}

const IdentToken = struct {
    start: usize,
    end: usize, // one past the token
};

/// Parse a CSS identifier token at `start` (within `end`):
/// ident-start, `-` followed by ident-start/`-`/escape, or an
/// escape, then ident chars and escapes. Null when no valid
/// identifier starts there (e.g. a digit).
fn parseIdent(css: []const u8, start: usize, end: usize) ?IdentToken {
    if (start >= end) return null;
    var i = start;
    if (css[i] == '-') {
        i += 1;
        if (i >= end) return null;
        if (!isIdentStart(css[i]) and css[i] != '-' and css[i] != '\\') return null;
    } else if (!isIdentStart(css[i]) and css[i] != '\\') {
        return null;
    }
    while (i < end) {
        const c = css[i];
        if (isIdentChar(c)) {
            i += 1;
        } else if (c == '\\') {
            if (i + 1 >= end) return null;
            const next = css[i + 1];
            if (next == '\n' or next == '\r' or next == 0x0c) return null;
            i += 2;
            if (std.ascii.isHex(next)) {
                var digits: usize = 1;
                while (i < end and digits < 6 and std.ascii.isHex(css[i])) : (digits += 1) {
                    i += 1;
                }
                if (i < end and std.ascii.isWhitespace(css[i])) {
                    if (css[i] == '\r' and i + 1 < end and css[i + 1] == '\n') i += 1;
                    i += 1;
                }
            }
        } else break;
    }
    if (i == start) return null;
    return .{ .start = start, .end = i };
}

fn decodeIdent(alloc: Allocator, css: []const u8, token: IdentToken) Allocator.Error![]const u8 {
    return decodeEscapes(alloc, css[token.start..token.end], false);
}

fn lowerAscii(alloc: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const copy = try alloc.dupe(u8, text);
    for (copy) |*c| c.* = std.ascii.toLower(c.*);
    return copy;
}

/// Read a quoted string at `i` (css[i] is the quote): raw
/// content range and the index past the closing quote.
fn readString(css: []const u8, i: usize) struct {
    content_start: usize,
    content_end: usize,
    end: usize,
} {
    const quote = css[i];
    var j = i + 1;
    while (j < css.len) : (j += 1) {
        if (css[j] == '\\') {
            j += 1;
        } else if (css[j] == quote) {
            return .{ .content_start = i + 1, .content_end = j, .end = j + 1 };
        }
    }
    return .{ .content_start = i + 1, .content_end = css.len, .end = css.len };
}

/// Parse a `url(...)` function at `i` (an identifier token
/// decoding to `url` immediately followed by `(`). Returns
/// the decoded specifier and the index past `)`.
fn parseUrlFunction(
    alloc: Allocator,
    css: []const u8,
    i: usize,
) Allocator.Error!?struct { spec: []const u8, end: usize } {
    const token = parseIdent(css, i, css.len) orelse return null;
    const name = try decodeIdent(alloc, css, token);
    if (!std.ascii.eqlIgnoreCase(name, "url")) return null;
    if (token.end >= css.len or css[token.end] != '(') return null;
    var j = skipWsAndComments(css, token.end + 1);
    var spec: []const u8 = "";
    if (j < css.len and (css[j] == '"' or css[j] == '\'')) {
        const read = readString(css, j);
        spec = try decodeEscapes(alloc, css[read.content_start..read.content_end], true);
        j = skipWsAndComments(css, read.end);
    } else {
        const start = j;
        while (j < css.len and css[j] != ')') {
            if (css[j] == '\\' and j + 1 < css.len) {
                j += 2;
            } else {
                j += 1;
            }
        }
        const raw = std.mem.trim(u8, css[start..j], " \t\r\n\x0c");
        spec = try decodeEscapes(alloc, raw, false);
    }
    if (j >= css.len or css[j] != ')') return null;
    return .{ .spec = spec, .end = j + 1 };
}

/// One segment of a rule list / declaration block: text up to
/// the next top-level `{`, `;`, or `}` (paren/bracket depth
/// zero, strings/comments/escapes skipped).
const Segment = struct {
    end: usize,
    terminator: ?u8,
};

fn readSegment(css: []const u8, start: usize) Segment {
    var i = start;
    var paren: usize = 0;
    var bracket: usize = 0;
    while (i < css.len) {
        if (skipCommentOrString(css, i)) |past| {
            i = past;
            continue;
        }
        const c = css[i];
        if (c == '\\') {
            i = @min(i + 2, css.len);
            continue;
        }
        switch (c) {
            '(' => paren += 1,
            ')' => paren -|= 1,
            '[' => bracket += 1,
            ']' => bracket -|= 1,
            '{', ';', '}' => if (paren == 0 and bracket == 0) {
                return .{ .end = i, .terminator = c };
            },
            else => {},
        }
        i += 1;
    }
    return .{ .end = css.len, .terminator = null };
}

/// Top-level @import statements. Per CSS, @import must precede
/// all other rules except @charset and @layer statements; the
/// scan stops at the first other construct, so a late @import
/// is left in the output untouched (browsers ignore it there).
/// A leading BOM is skipped.
pub fn scanImports(alloc: Allocator, css: []const u8) Allocator.Error![]const Import {
    var imports: std.ArrayList(Import) = .empty;
    var i = skipWsAndComments(css, css.len - stripBom(css).len);
    while (i < css.len) {
        if (css[i] == ';') {
            i = skipWsAndComments(css, i + 1);
            continue;
        }
        if (css[i] != '@') break;
        const token = parseIdent(css, i + 1, css.len) orelse break;
        const name = try lowerAscii(alloc, try decodeIdent(alloc, css, token));
        if (std.mem.eql(u8, name, "charset") or std.mem.eql(u8, name, "layer")) {
            // Statement forms end at ';'; a @layer block ends
            // the import region.
            const segment = readSegment(css, token.end);
            if (segment.terminator == null or segment.terminator.? != ';') break;
            i = skipWsAndComments(css, segment.end + 1);
            continue;
        }
        if (!std.mem.eql(u8, name, "import")) break;
        var j = skipWsAndComments(css, token.end);
        var spec: []const u8 = "";
        if (j < css.len and (css[j] == '"' or css[j] == '\'')) {
            const read = readString(css, j);
            spec = try decodeEscapes(alloc, css[read.content_start..read.content_end], true);
            j = read.end;
        } else if (try parseUrlFunction(alloc, css, j)) |url| {
            spec = url.spec;
            j = url.end;
        } else break;
        const segment = readSegment(css, j);
        if (segment.terminator == null or segment.terminator.? != ';') break;
        const condition = std.mem.trim(u8, css[j..segment.end], " \t\r\n\x0c");
        try imports.append(alloc, .{
            .spec = spec,
            .condition = condition,
            .start = i,
            .end = segment.end + 1,
        });
        i = skipWsAndComments(css, segment.end + 1);
    }
    return imports.items;
}

/// Remove the given @import statements (ranges from
/// scanImports on the same text), preserving everything else.
pub fn stripImports(
    alloc: Allocator,
    css: []const u8,
    imports: []const Import,
) Allocator.Error![]const u8 {
    if (imports.len == 0) return css;
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (imports) |import| {
        try out.appendSlice(alloc, css[at..import.start]);
        at = import.end;
    }
    try out.appendSlice(alloc, css[at..]);
    return out.items;
}

/// Parsed @import condition: an optional cascade layer, an
/// optional supports condition (the text inside
/// `supports(...)`), and the remaining media query list.
/// Accepts `layer`, `layer(<name>)`, legacy `layer <name>`,
/// and `supports(...)` in either order, case-insensitively.
pub const ImportCondition = struct {
    layer_present: bool = false,
    layer_name: ?[]const u8 = null,
    supports: ?[]const u8 = null,
    media: []const u8 = "",
};

fn captureParens(css: []const u8, open: usize) ?struct { start: usize, end: usize, past: usize } {
    var depth: usize = 0;
    var i = open;
    while (i < css.len) {
        if (skipCommentOrString(css, i)) |past| {
            i = past;
            continue;
        }
        switch (css[i]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) {
                    return .{ .start = open + 1, .end = i, .past = i + 1 };
                }
            },
            '\\' => i += 1,
            else => {},
        }
        i += 1;
    }
    return null;
}

pub fn parseImportCondition(
    alloc: Allocator,
    condition: []const u8,
) Allocator.Error!ImportCondition {
    var result: ImportCondition = .{};
    var i: usize = 0;
    while (true) {
        i = skipWsAndComments(condition, i);
        const token = parseIdent(condition, i, condition.len) orelse break;
        const name = try lowerAscii(alloc, try decodeIdent(alloc, condition, token));
        if (std.mem.eql(u8, name, "layer")) {
            const present = result.layer_present;
            result.layer_present = true;
            const j = skipWsAndComments(condition, token.end);
            if (j < condition.len and condition[j] == '(') {
                const captured = captureParens(condition, j) orelse break;
                if (!present) {
                    const inner = trimRange(condition, captured.start, captured.end);
                    result.layer_name = condition[inner.start..inner.end];
                }
                i = captured.past;
                continue;
            }
            // Legacy `layer <name>`: the next identifier is
            // the name unless it starts the supports/media
            // part (`layer supports(...)`, `layer screen`).
            if (parseIdent(condition, j, condition.len)) |name_token| {
                const candidate = try lowerAscii(
                    alloc,
                    try decodeIdent(alloc, condition, name_token),
                );
                const media_starts = [_][]const u8{
                    "supports", "layer",  "all", "screen",
                    "print",    "speech", "not", "only",
                    "and",      "or",
                };
                var is_media = false;
                for (media_starts) |word| {
                    if (std.mem.eql(u8, candidate, word)) is_media = true;
                }
                if (!is_media) {
                    var name_end = name_token.end;
                    // Dotted layer names: foo.bar.baz.
                    while (name_end < condition.len and condition[name_end] == '.') {
                        const part = parseIdent(condition, name_end + 1, condition.len) orelse break;
                        name_end = part.end;
                    }
                    if (!present) result.layer_name = condition[j..name_end];
                    i = name_end;
                    continue;
                }
            }
            i = j;
            continue;
        }
        if (std.mem.eql(u8, name, "supports")) {
            const j = skipWsAndComments(condition, token.end);
            if (j >= condition.len or condition[j] != '(') break;
            const captured = captureParens(condition, j) orelse break;
            const inner = trimRange(condition, captured.start, captured.end);
            const text = condition[inner.start..inner.end];
            if (result.supports) |existing| {
                result.supports = try std.fmt.allocPrint(
                    alloc,
                    "({s}) and ({s})",
                    .{ existing, text },
                );
            } else {
                result.supports = text;
            }
            i = captured.past;
            continue;
        }
        break;
    }
    const rest = trimRange(condition, i, condition.len);
    result.media = condition[rest.start..rest.end];
    return result;
}

/// Canonical form of an @import condition for duplicate
/// detection: layer/supports/media parsed (so `layer(base)`
/// and `layer base` agree), whitespace collapsed and spaces
/// around punctuation dropped outside strings.
pub fn canonicalImportCondition(
    alloc: Allocator,
    condition: []const u8,
) Allocator.Error![]const u8 {
    const parsed = try parseImportCondition(alloc, condition);
    const layer = if (!parsed.layer_present)
        "-"
    else
        parsed.layer_name orelse "";
    return std.fmt.allocPrint(alloc, "{s}\x00{s}\x00{s}", .{
        layer,
        try canonicalConditionText(alloc, parsed.supports orelse ""),
        try canonicalConditionText(alloc, parsed.media),
    });
}

fn canonicalConditionText(alloc: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var pending_space = false;
    while (i < text.len) {
        if (text[i] == '"' or text[i] == '\'') {
            if (pending_space and out.items.len > 0) try out.append(alloc, ' ');
            pending_space = false;
            const past = skipCommentOrString(text, i).?;
            try out.appendSlice(alloc, text[i..past]);
            i = past;
            continue;
        }
        if (i + 1 < text.len and text[i] == '/' and text[i + 1] == '*') {
            pending_space = true;
            i = skipCommentOrString(text, i).?;
            continue;
        }
        const c = text[i];
        if (std.ascii.isWhitespace(c)) {
            pending_space = true;
            i += 1;
            continue;
        }
        const tight = c == '(' or c == ')' or c == ':' or c == ',';
        if (pending_space and out.items.len > 0 and !tight and
            out.items[out.items.len - 1] != '(' and
            out.items[out.items.len - 1] != ':' and
            out.items[out.items.len - 1] != ',')
        {
            try out.append(alloc, ' ');
        }
        pending_space = false;
        try out.append(alloc, c);
        i += 1;
    }
    return out.items;
}

const Mode = enum { local, global };

const Edit = struct {
    start: usize,
    end: usize,
    replacement: []const u8,
};

const Keyframe = struct {
    name: []const u8,
    scoped: []const u8,
};

const Scanner = struct {
    alloc: Allocator,
    css: []const u8,
    file: []const u8,
    /// False for plain CSS: wrappers/switches are stripped
    /// but nothing is scoped or collected.
    scope_locals: bool,
    exports: std.ArrayList(Class) = .empty,
    keyframes: std.ArrayList(Keyframe) = .empty,
    /// Keyframes known before this pass (rewrite pass), for
    /// animation references preceding their definition.
    known_keyframes: []const Keyframe = &.{},
    edits: std.ArrayList(Edit) = .empty,

    fn effectiveLocal(self: *Scanner, mode: Mode) bool {
        return self.scope_locals and mode == .local;
    }

    fn addEdit(self: *Scanner, start: usize, end: usize, replacement: []const u8) Allocator.Error!void {
        try self.edits.append(self.alloc, .{
            .start = start,
            .end = end,
            .replacement = replacement,
        });
    }

    /// Scoped name for a local class/keyframe, recording the
    /// export (first-appearance order, deduped by name).
    /// `default` is scoped but never exported.
    fn addExport(self: *Scanner, name: []const u8) Allocator.Error![]const u8 {
        for (self.exports.items) |existing| {
            if (std.mem.eql(u8, existing.name, name)) return existing.scoped;
        }
        const scoped = try scopedName(self.alloc, self.file, name);
        if (!std.mem.eql(u8, name, "default")) {
            try self.exports.append(self.alloc, .{ .name = name, .scoped = scoped });
        }
        return scoped;
    }

    fn addKeyframe(self: *Scanner, name: []const u8) Allocator.Error![]const u8 {
        for (self.keyframes.items) |existing| {
            if (std.mem.eql(u8, existing.name, name)) return existing.scoped;
        }
        const scoped = try self.addExport(name);
        try self.keyframes.append(self.alloc, .{ .name = name, .scoped = scoped });
        return scoped;
    }

    fn keyframeScoped(self: *Scanner, name: []const u8) ?[]const u8 {
        for (self.known_keyframes) |existing| {
            if (std.mem.eql(u8, existing.name, name)) return existing.scoped;
        }
        for (self.keyframes.items) |existing| {
            if (std.mem.eql(u8, existing.name, name)) return existing.scoped;
        }
        return null;
    }

    const BlockKind = enum { stylesheet, block, keyframes };

    /// Parse a rule/declaration list starting at `start`;
    /// returns the index just past the matching `}` (or the
    /// end of input).
    fn parseBlock(
        self: *Scanner,
        start: usize,
        mode: Mode,
        kind: BlockKind,
    ) Allocator.Error!usize {
        var i = start;
        while (i < self.css.len) {
            const segment = readSegment(self.css, i);
            const terminator = segment.terminator orelse {
                if (kind == .block) {
                    try self.processDeclaration(i, segment.end, mode);
                }
                return self.css.len;
            };
            switch (terminator) {
                '{' => {
                    i = try self.parseRuleBlock(i, segment.end, mode, kind);
                },
                ';' => {
                    if (kind == .block) {
                        try self.processDeclaration(i, segment.end, mode);
                    }
                    i = segment.end + 1;
                },
                '}' => {
                    if (kind == .block) {
                        try self.processDeclaration(i, segment.end, mode);
                    }
                    return segment.end + 1;
                },
                else => unreachable,
            }
        }
        return self.css.len;
    }

    /// Handle one `prelude { ... }` construct; `brace` is the
    /// index of `{`. Returns the index past the block.
    fn parseRuleBlock(
        self: *Scanner,
        start: usize,
        brace: usize,
        mode: Mode,
        kind: BlockKind,
    ) Allocator.Error!usize {
        const css = self.css;
        // `:global { ... }` / `:local { ... }` block switch.
        if (try self.blockSwitch(start, brace)) |switch_mode| {
            try self.addEdit(switch_mode.token_start, brace + 1, "");
            const past = try self.parseBlock(brace + 1, switch_mode.mode, .block);
            if (past > brace + 1 and past <= css.len and css[past - 1] == '}') {
                try self.addEdit(past - 1, past, "");
            }
            return past;
        }
        const trimmed = trimRange(css, start, brace);
        if (trimmed.start < brace and css[trimmed.start] == '@') {
            const block_kind = try self.processAtRulePrelude(trimmed.start, brace, mode);
            return self.parseBlock(brace + 1, mode, block_kind);
        }
        if (kind == .keyframes) {
            // Keyframe selector (from/to/percentages): no
            // class selectors; declarations inside.
            return self.parseBlock(brace + 1, mode, .block);
        }
        if (self.isCustomPropertyDeclaration(start, brace)) {
            return self.skipBalancedBlock(brace);
        }
        const selector = try self.processSelector(start, brace, mode);
        // The block inherits the mode the selector ended in,
        // or the wrapper mode when the whole selector is one
        // `:global(...)` / `:local(...)` (its declarations
        // and nested rules are in that context).
        const block_mode = if (selector.top_comma)
            mode
        else if (try self.wholeWrapperMode(start, brace)) |wrapper_mode|
            wrapper_mode
        else
            selector.final_mode;
        return self.parseBlock(brace + 1, block_mode, .block);
    }

    /// A prelude that is exactly `:global` / `:local` (or the
    /// empty functional form): a block switch.
    fn blockSwitch(
        self: *Scanner,
        start: usize,
        end: usize,
    ) Allocator.Error!?struct { mode: Mode, token_start: usize } {
        const css = self.css;
        const trimmed = trimRange(css, start, end);
        var i = trimmed.start;
        if (i >= trimmed.end or css[i] != ':') return null;
        if (i + 1 < trimmed.end and css[i + 1] == ':') return null;
        const token = parseIdent(css, i + 1, trimmed.end) orelse return null;
        const name = try lowerAscii(self.alloc, try decodeIdent(self.alloc, css, token));
        const mode: Mode = if (std.mem.eql(u8, name, "global"))
            .global
        else if (std.mem.eql(u8, name, "local"))
            .local
        else
            return null;
        i = skipWsAndCommentsIn(css, token.end, trimmed.end);
        if (i < trimmed.end and css[i] == '(') {
            i = skipWsAndCommentsIn(css, i + 1, trimmed.end);
            if (i >= trimmed.end or css[i] != ')') return null;
            i = skipWsAndCommentsIn(css, i + 1, trimmed.end);
        }
        if (i != trimmed.end) return null;
        return .{ .mode = mode, .token_start = trimmed.start };
    }

    /// At-rule prelude: scope/collect a @keyframes name, scan
    /// @scope preludes and @supports selector() arguments for
    /// classes, and report the block kind. Other at-rule
    /// preludes (@media, @layer, ...) contain no class
    /// selectors and are left alone.
    fn processAtRulePrelude(
        self: *Scanner,
        start: usize,
        end: usize,
        mode: Mode,
    ) Allocator.Error!BlockKind {
        const css = self.css;
        const token = parseIdent(css, start + 1, end) orelse return .block;
        const name = try lowerAscii(self.alloc, try decodeIdent(self.alloc, css, token));
        if (isKeyframesName(name)) {
            const name_start = skipWsAndCommentsIn(css, token.end, end);
            if (name_start < end and (css[name_start] == '"' or css[name_start] == '\'')) {
                const read = readString(css, name_start);
                const decoded = try decodeEscapes(
                    self.alloc,
                    css[read.content_start..@min(read.content_end, end)],
                    true,
                );
                if (self.effectiveLocal(mode) and !isReservedKeyframeName(decoded)) {
                    const scoped = try self.addKeyframe(decoded);
                    try self.addEdit(name_start, @min(read.end, end), scoped);
                }
            } else if (parseIdent(css, name_start, end)) |name_token| {
                const decoded = try decodeIdent(self.alloc, css, name_token);
                if (self.effectiveLocal(mode) and !isReservedKeyframeName(decoded)) {
                    const scoped = try self.addKeyframe(decoded);
                    try self.addEdit(name_token.start, name_token.end, scoped);
                }
            }
            return .keyframes;
        }
        if (std.mem.eql(u8, name, "scope")) {
            _ = try self.processSelector(token.end, end, mode);
        } else if (std.mem.eql(u8, name, "supports")) {
            try self.processSupportsSelectorArgs(token.end, end, mode);
        }
        return .block;
    }

    fn isKeyframesName(name: []const u8) bool {
        if (std.mem.eql(u8, name, "keyframes")) return true;
        const prefixes = [_][]const u8{ "-webkit-", "-moz-", "-o-", "-ms-" };
        for (prefixes) |prefix| {
            if (std.mem.startsWith(u8, name, prefix) and
                std.mem.eql(u8, name[prefix.len..], "keyframes"))
            {
                return true;
            }
        }
        return false;
    }

    fn isReservedKeyframeName(name: []const u8) bool {
        const reserved = [_][]const u8{
            "none",   "initial",      "inherit", "unset",
            "revert", "revert-layer",
        };
        for (reserved) |word| {
            if (std.ascii.eqlIgnoreCase(name, word)) return true;
        }
        return false;
    }

    /// Classes inside `@supports selector(...)` arguments.
    fn processSupportsSelectorArgs(
        self: *Scanner,
        start: usize,
        end: usize,
        mode: Mode,
    ) Allocator.Error!void {
        const css = self.css;
        var i = start;
        while (i < end) {
            if (skipCommentOrString(css, i)) |past| {
                i = @min(past, end);
                continue;
            }
            if (parseIdent(css, i, end)) |token| {
                const name = try decodeIdent(self.alloc, css, token);
                if (std.ascii.eqlIgnoreCase(name, "selector") and
                    token.end < end and css[token.end] == '(')
                {
                    if (captureParens(css, token.end)) |captured| {
                        _ = try self.processSelector(
                            captured.start,
                            @min(captured.end, end),
                            mode,
                        );
                        i = @min(captured.past, end);
                        continue;
                    }
                }
                i = token.end;
                continue;
            }
            i += 1;
        }
    }

    /// The wrapper mode when the trimmed selector is
    /// exactly one `:global(...)` / `:local(...)`.
    fn wholeWrapperMode(
        self: *Scanner,
        start: usize,
        end: usize,
    ) Allocator.Error!?Mode {
        const css = self.css;
        const trimmed = trimRange(css, start, end);
        if (trimmed.start >= trimmed.end or css[trimmed.start] != ':') {
            return null;
        }
        if (trimmed.start + 1 < trimmed.end and css[trimmed.start + 1] == ':') {
            return null;
        }
        const token = parseIdent(css, trimmed.start + 1, trimmed.end) orelse
            return null;
        const name = try decodeIdent(self.alloc, css, token);
        const wrapper_mode: Mode = if (std.ascii.eqlIgnoreCase(name, "global"))
            .global
        else if (std.ascii.eqlIgnoreCase(name, "local"))
            .local
        else
            return null;
        if (token.end >= trimmed.end or css[token.end] != '(') return null;
        const captured = captureParens(css, token.end) orelse return null;
        if (captured.past != trimmed.end) return null;
        return wrapper_mode;
    }

    fn isCustomPropertyDeclaration(self: *Scanner, start: usize, end: usize) bool {
        const css = self.css;
        const i = skipWsAndCommentsIn(css, start, end);
        if (!std.mem.startsWith(u8, css[i..end], "--")) return false;
        const token = parseIdent(css, i, end) orelse return false;
        const j = skipWsAndCommentsIn(css, token.end, end);
        return j < end and css[j] == ':';
    }

    fn skipBalancedBlock(self: *Scanner, brace: usize) usize {
        const css = self.css;
        var depth: usize = 0;
        var i = brace;
        while (i < css.len) {
            if (skipCommentOrString(css, i)) |past| {
                i = past;
                continue;
            }
            switch (css[i]) {
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) return i + 1;
                },
                '\\' => i += 1,
                else => {},
            }
            i += 1;
        }
        return css.len;
    }

    const SelectorResult = struct {
        final_mode: Mode,
        top_comma: bool,
    };

    /// Scan a selector list: strip :global/:local wrappers
    /// and bare switches, scope/collect local classes.
    /// Strings, comments, and attribute brackets are skipped
    /// wholesale; functional pseudos push a mode frame, so
    /// global/local inherits through nesting and a bare
    /// switch resets at the comma ending its complex
    /// selector.
    fn processSelector(
        self: *Scanner,
        start: usize,
        end: usize,
        base_mode: Mode,
    ) Allocator.Error!SelectorResult {
        const css = self.css;
        const Frame = struct {
            base: Mode,
            current: Mode,
            wrapper: bool,
        };
        var frames: std.ArrayList(Frame) = .empty;
        try frames.append(self.alloc, .{
            .base = base_mode,
            .current = base_mode,
            .wrapper = false,
        });
        var top_comma = false;
        var i = start;
        while (i < end) {
            if (skipCommentOrString(css, i)) |past| {
                i = @min(past, end);
                continue;
            }
            const c = css[i];
            switch (c) {
                '[' => {
                    i = self.skipBracket(i, end);
                },
                '(' => {
                    const current = frames.items[frames.items.len - 1].current;
                    try frames.append(self.alloc, .{
                        .base = current,
                        .current = current,
                        .wrapper = false,
                    });
                    i += 1;
                },
                ')' => {
                    if (frames.items.len > 1) {
                        const frame = frames.pop().?;
                        if (frame.wrapper) try self.addEdit(i, i + 1, "");
                    }
                    i += 1;
                },
                ',' => {
                    const frame = &frames.items[frames.items.len - 1];
                    frame.current = frame.base;
                    if (frames.items.len == 1) top_comma = true;
                    i += 1;
                },
                ':' => {
                    i = try self.processPseudo(&frames, i, end);
                },
                '.' => {
                    if (parseIdent(css, i + 1, end)) |token| {
                        const current = frames.items[frames.items.len - 1].current;
                        if (self.effectiveLocal(current)) {
                            const decoded = try decodeIdent(self.alloc, css, token);
                            const scoped = try self.addExport(decoded);
                            try self.addEdit(token.start, token.end, scoped);
                        }
                        i = token.end;
                    } else {
                        i += 1;
                    }
                },
                else => {
                    if (parseIdent(css, i, end)) |token| {
                        i = token.end;
                    } else {
                        i += 1;
                    }
                },
            }
        }
        return .{
            .final_mode = frames.items[0].current,
            .top_comma = top_comma,
        };
    }

    fn skipBracket(self: *Scanner, start: usize, end: usize) usize {
        const css = self.css;
        var i = start + 1;
        while (i < end) {
            if (skipCommentOrString(css, i)) |past| {
                i = @min(past, end);
                continue;
            }
            if (css[i] == ']') return i + 1;
            if (css[i] == '\\') i += 1;
            i += 1;
        }
        return end;
    }

    /// Handle a pseudo at `i` (css[i] == ':') inside a
    /// selector; returns the next scan index. Frames is the
    /// selector mode stack (see processSelector).
    fn processPseudo(
        self: *Scanner,
        frames: anytype,
        i: usize,
        end: usize,
    ) Allocator.Error!usize {
        const css = self.css;
        var j = i + 1;
        var double_colon = false;
        if (j < end and css[j] == ':') {
            double_colon = true;
            j += 1;
        }
        const token = parseIdent(css, j, end) orelse return i + 1;
        if (!double_colon) {
            const name = try lowerAscii(
                self.alloc,
                try decodeIdent(self.alloc, css, token),
            );
            const switch_mode: ?Mode = if (std.mem.eql(u8, name, "global"))
                .global
            else if (std.mem.eql(u8, name, "local"))
                .local
            else
                null;
            if (switch_mode) |mode| {
                const k = skipWsAndCommentsIn(css, token.end, end);
                if (k < end and css[k] == '(') {
                    // Functional wrapper: strip `:global(` and
                    // the matching `)` (on frame pop).
                    try self.addEdit(i, k + 1, "");
                    try frames.append(self.alloc, .{
                        .base = mode,
                        .current = mode,
                        .wrapper = true,
                    });
                    return k + 1;
                }
                // Bare switch: strip the pseudo, switch the
                // current frame until its complex selector
                // ends (comma reset in processSelector).
                try self.addEdit(i, token.end, "");
                frames.items[frames.items.len - 1].current = mode;
                return token.end;
            }
        }
        return token.end;
    }

    /// Rewrite animation/animation-name references to
    /// locally defined keyframes in one declaration segment.
    fn processDeclaration(
        self: *Scanner,
        start: usize,
        end: usize,
        mode: Mode,
    ) Allocator.Error!void {
        if (!self.effectiveLocal(mode)) return;
        const css = self.css;
        const i = skipWsAndCommentsIn(css, start, end);
        const token = parseIdent(css, i, end) orelse return;
        const property = try lowerAscii(
            self.alloc,
            try decodeIdent(self.alloc, css, token),
        );
        const base_property = stripVendorPrefix(property);
        const is_animation = std.mem.eql(u8, base_property, "animation");
        const is_animation_name = std.mem.eql(u8, base_property, "animation-name");
        if (!is_animation and !is_animation_name) return;
        const colon = skipWsAndCommentsIn(css, token.end, end);
        if (colon >= end or css[colon] != ':') return;

        var j = colon + 1;
        var prev_significant: u8 = ':';
        while (j < end) {
            if (j + 1 < end and css[j] == '/' and css[j + 1] == '*') {
                j = @min(skipCommentOrString(css, j).?, end);
                continue;
            }
            const c = css[j];
            if (c == '"' or c == '\'') {
                const read = readString(css, j);
                const content_end = @min(read.content_end, end);
                const decoded = try decodeEscapes(
                    self.alloc,
                    css[read.content_start..content_end],
                    true,
                );
                if (self.keyframeScoped(decoded)) |scoped| {
                    if (!isReservedKeyframeName(decoded)) {
                        try self.addEdit(read.content_start, content_end, scoped);
                    }
                }
                prev_significant = c;
                j = @min(read.end, end);
                continue;
            }
            if (c == '(') {
                // Function contents (var(), cubic-bezier(),
                // steps(), ...) never name a keyframe here.
                if (captureParens(css, j)) |captured| {
                    j = @min(captured.past, end);
                } else {
                    j = end;
                }
                prev_significant = ')';
                continue;
            }
            if (parseIdent(css, j, end)) |ident| {
                const decoded = try decodeIdent(self.alloc, css, ident);
                if (prev_significant != '!') {
                    if (self.keyframeScoped(decoded)) |scoped| {
                        const keyword = if (is_animation_name)
                            isReservedKeyframeName(decoded)
                        else
                            isAnimationShorthandKeyword(decoded);
                        if (!keyword) {
                            try self.addEdit(ident.start, ident.end, scoped);
                        }
                    }
                }
                prev_significant = 'a';
                j = ident.end;
                continue;
            }
            if (!std.ascii.isWhitespace(c)) prev_significant = c;
            j += 1;
        }
    }

    fn stripVendorPrefix(property: []const u8) []const u8 {
        const prefixes = [_][]const u8{ "-webkit-", "-moz-", "-o-", "-ms-" };
        for (prefixes) |prefix| {
            if (std.mem.startsWith(u8, property, prefix)) {
                return property[prefix.len..];
            }
        }
        return property;
    }

    fn isAnimationShorthandKeyword(name: []const u8) bool {
        const keywords = [_][]const u8{
            "ease",       "linear",            "ease-in",      "ease-out", "ease-in-out",
            "step-start", "step-end",          "infinite",     "normal",   "reverse",
            "alternate",  "alternate-reverse", "none",         "forwards", "backwards",
            "both",       "running",           "paused",       "initial",  "inherit",
            "unset",      "revert",            "revert-layer",
        };
        for (keywords) |word| {
            if (std.ascii.eqlIgnoreCase(name, word)) return true;
        }
        return false;
    }

    fn applyEdits(self: *Scanner) Allocator.Error![]const u8 {
        if (self.edits.items.len == 0) return self.css;
        var out: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        for (self.edits.items) |edit| {
            if (edit.start < at) continue; // defensive; edits are ordered
            try out.appendSlice(self.alloc, self.css[at..edit.start]);
            try out.appendSlice(self.alloc, edit.replacement);
            at = edit.end;
        }
        try out.appendSlice(self.alloc, self.css[at..]);
        return out.items;
    }
};

fn scanCss(
    alloc: Allocator,
    css: []const u8,
    file: []const u8,
    scope_locals: bool,
    known_keyframes: []const Keyframe,
) Allocator.Error!Scanner {
    var scanner = Scanner{
        .alloc = alloc,
        .css = css,
        .file = file,
        .scope_locals = scope_locals,
        .known_keyframes = known_keyframes,
    };
    _ = try scanner.parseBlock(0, .local, .stylesheet);
    return scanner;
}

/// Local class and keyframe names defined by a CSS module,
/// in first-appearance order. Kebab-case and reserved names
/// are included (string-named exports); `default` is not.
pub fn extractClasses(
    alloc: Allocator,
    css: []const u8,
    file: []const u8,
) Allocator.Error![]const Class {
    const scanner = try scanCss(alloc, css, file, true, &.{});
    return scanner.exports.items;
}

/// Rewrite a CSS module: strip :global/:local wrappers and
/// switches, scope local class selectors and @keyframes
/// names, and rewrite animation references to them.
pub fn scopeClasses(
    alloc: Allocator,
    css: []const u8,
    file: []const u8,
) Allocator.Error![]const u8 {
    // First pass collects keyframes so animation references
    // preceding their definition still rewrite.
    const collected = try scanCss(alloc, css, file, true, &.{});
    var scanner = try scanCss(alloc, css, file, true, collected.keyframes.items);
    return scanner.applyEdits();
}

/// Plain CSS: strip :global/:local wrappers and switches
/// without scoping anything.
pub fn stripGlobalLocal(
    alloc: Allocator,
    css: []const u8,
) Allocator.Error![]const u8 {
    var scanner = try scanCss(alloc, css, "", false, &.{});
    return scanner.applyEdits();
}

/// Rewrite url(...) references. `resolve` returns the
/// replacement URL text for a specifier, or null to leave the
/// reference untouched (external URLs, data:, fragments).
/// Specifiers are escape-decoded before resolving.
pub fn rewriteUrls(
    alloc: Allocator,
    css: []const u8,
    ctx: anytype,
    comptime resolve: fn (@TypeOf(ctx), []const u8) anyerror!?[]const u8,
) anyerror![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var i: usize = 0;
    while (i < css.len) {
        if (skipCommentOrString(css, i)) |past| {
            i = past;
            continue;
        }
        if (parseIdent(css, i, css.len)) |token| {
            const prev_ok = i == 0 or (!isIdentChar(css[i - 1]) and css[i - 1] != '\\');
            if (prev_ok) {
                if (try parseUrlFunction(alloc, css, i)) |url| {
                    if (try resolve(ctx, url.spec)) |replacement| {
                        try out.appendSlice(alloc, css[copied..i]);
                        try out.appendSlice(alloc, "url(\"");
                        try out.appendSlice(alloc, replacement);
                        try out.appendSlice(alloc, "\")");
                        copied = url.end;
                    }
                    i = url.end;
                    continue;
                }
            }
            i = token.end;
            continue;
        }
        i += 1;
    }
    try out.appendSlice(alloc, css[copied..]);
    return out.items;
}

/// External URL test for @import/url() specifiers: absolute
/// URLs, protocol-relative, data:, and fragment-only refs are
/// left untouched; everything else resolves.
pub fn isExternalUrl(spec: []const u8) bool {
    if (spec.len == 0) return true;
    if (spec[0] == '#' or spec[0] == '/') return true;
    if (std.mem.indexOf(u8, spec, "://") != null) return true;
    const lower_prefixes = [_][]const u8{ "data:", "blob:", "about:" };
    for (lower_prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(spec, prefix)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------
// Minification
//
// Whitespace/comment removal only: no value rewriting (colors,
// zero units, numbers stay as written), so the correctness
// argument is token separation. Strings and url(...) spans are
// verbatim; custom-property values and var() interiors keep
// single spaces where whitespace existed (their token streams
// are substituted later); binary +/- inside math functions
// keep surrounding spaces; a descendant combinator space is
// never dropped; comments drop without merging tokens, except
// /*! license comments, kept verbatim.
// ---------------------------------------------------------------------

const MinifyToken = enum { ident, at_keyword, hash, number, string, url, punct };

fn isMathFunction(name: []const u8) bool {
    const names = [_][]const u8{
        "calc", "min",  "max",   "clamp", "round", "mod",  "rem",
        "sin",  "cos",  "tan",   "asin",  "acos",  "atan", "atan2",
        "pow",  "sqrt", "hypot", "log",   "exp",   "abs",  "sign",
    };
    for (names) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return true;
    }
    return false;
}

pub fn minifyCss(alloc: Allocator, css_in: []const u8) Allocator.Error![]const u8 {
    const css = stripBom(css_in);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var pending_space = false;
    var prev_kind: ?MinifyToken = null;
    var prev_text: []const u8 = "";
    // Paren stack: function name (lowercased) or "" for plain.
    var parens: std.ArrayList([]const u8) = .empty;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;
    // Inside a custom-property value (token stream): keep
    // single spaces, tighten nothing. Ends at ; or } at the
    // depth where it started.
    var custom_value: ?struct { brace: usize, paren: usize } = null;
    // Segment-start tracking for custom-property detection:
    // the last ident seen at segment start, and whether a
    // colon followed it.
    var segment_ident: ?[]const u8 = null;
    var segment_has_colon = false;

    const inMath = struct {
        fn run(stack: []const []const u8) bool {
            for (stack) |name| {
                if (isMathFunction(name)) return true;
            }
            return false;
        }
    }.run;
    const inVar = struct {
        fn run(stack: []const []const u8) bool {
            for (stack) |name| {
                if (std.mem.eql(u8, name, "var")) return true;
            }
            return false;
        }
    }.run;

    while (i < css.len) {
        const c = css[i];
        if (std.ascii.isWhitespace(c)) {
            pending_space = true;
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < css.len and css[i + 1] == '*') {
            const end = skipCommentOrString(css, i).?;
            if (i + 2 < css.len and css[i + 2] == '!') {
                // License comment: verbatim, separated.
                if (out.items.len > 0 and pending_space) {
                    try out.append(alloc, ' ');
                }
                try out.appendSlice(alloc, css[i..end]);
                prev_kind = .punct;
                prev_text = "*/";
                pending_space = true;
            } else {
                // Comment removal must not merge tokens, but
                // must not invent a descendant combinator:
                // only a merge-risk separator.
                if (prev_kind != null and end < css.len) {
                    const next = css[end];
                    const prev_merges = prev_kind.? == .ident or
                        prev_kind.? == .at_keyword or prev_kind.? == .hash or
                        prev_kind.? == .number or prev_kind.? == .string or
                        prev_kind.? == .url;
                    const next_merges = isIdentStart(next) or next == '-' or
                        next == '(' or next == '"' or next == '\'' or
                        std.ascii.isDigit(next) or next == '#';
                    if (prev_merges and next_merges) pending_space = true;
                }
                if (custom_value != null) pending_space = true;
            }
            i = end;
            continue;
        }

        // Tokenize one token.
        var kind: MinifyToken = .punct;
        var end = i + 1;
        if (c == '"' or c == '\'') {
            kind = .string;
            end = skipCommentOrString(css, i).?;
        } else if (c == '@' and parseIdent(css, i + 1, css.len) != null) {
            kind = .at_keyword;
            end = parseIdent(css, i + 1, css.len).?.end;
        } else if (c == '#' and parseIdent(css, i + 1, css.len) != null) {
            kind = .hash;
            end = parseIdent(css, i + 1, css.len).?.end;
        } else if (std.ascii.isDigit(c) or
            (c == '.' and i + 1 < css.len and std.ascii.isDigit(css[i + 1])))
        {
            kind = .number;
            var j = i;
            while (j < css.len and (std.ascii.isDigit(css[j]) or css[j] == '.')) j += 1;
            if (j < css.len and (css[j] == 'e' or css[j] == 'E')) {
                var k = j + 1;
                if (k < css.len and (css[k] == '+' or css[k] == '-')) k += 1;
                if (k < css.len and std.ascii.isDigit(css[k])) {
                    j = k;
                    while (j < css.len and std.ascii.isDigit(css[j])) j += 1;
                }
            }
            if (j < css.len and css[j] == '%') {
                j += 1;
            } else if (parseIdent(css, j, css.len)) |unit| {
                j = unit.end;
            }
            end = j;
        } else if (parseIdent(css, i, css.len)) |token| {
            // url(...) verbatim as one token.
            const prev_ok = i == 0 or (!isIdentChar(css[i - 1]) and css[i - 1] != '\\');
            if (prev_ok) {
                if (try parseUrlFunction(alloc, css, i)) |url| {
                    kind = .url;
                    end = url.end;
                } else {
                    kind = .ident;
                    end = token.end;
                }
            } else {
                kind = .ident;
                end = token.end;
            }
        }
        const text = css[i..end];

        // Drop `;` immediately before `}` or another `;`.
        if (kind == .punct and c == ';' and custom_value == null) {
            const next = skipWsAndComments(css, end);
            if (next < css.len and (css[next] == '}' or css[next] == ';')) {
                i = end;
                continue;
            }
        }

        // Spacing decision.
        var space = false;
        if (pending_space and prev_kind != null) {
            space = true;
            const prev = prev_text;
            if (custom_value != null or inVar(parens.items)) {
                // Token-stream contexts: keep the space,
                // except at the very start of the value.
                if (std.mem.eql(u8, prev, ":")) space = false;
            } else if (prev_kind.? == .punct and
                (prev[prev.len - 1] == '}' or prev[prev.len - 1] == '{' or
                    prev[prev.len - 1] == ';' or prev[prev.len - 1] == ','))
            {
                space = false;
            } else if (kind == .punct) {
                switch (c) {
                    '}', ';', ',', ')', ']', '>', '~', '=', '|', '/', '!', '{' => space = false,
                    '+' => {
                        // Combinator outside math; binary plus
                        // inside math keeps its spaces.
                        if (!inMath(parens.items)) space = false;
                    },
                    '-' => {
                        if (!inMath(parens.items) and prev_kind.? != .number and
                            prev_kind.? != .ident)
                        {
                            space = false;
                        }
                    },
                    '(' => {
                        // Function-token risk after a name:
                        // `and (` must not become `and(`.
                        if (prev_kind.? == .punct) space = false;
                    },
                    '<' => {
                        if (parens.items.len == 0) space = false;
                    },
                    else => {},
                }
                if (bracket_depth > 0 and (c == '=' or c == '~' or c == '|' or
                    c == '^' or c == '$' or c == '*'))
                {
                    space = false;
                }
            } else if (prev_kind.? == .punct) {
                const p = prev[prev.len - 1];
                switch (p) {
                    '{', ';', ',', '(', '[', '>', '~', '=', '|', '/', '!', ':', '.', '#' => space = false,
                    '+' => {
                        if (!inMath(parens.items)) space = false;
                    },
                    '-' => {
                        if (!inMath(parens.items)) space = false;
                    },
                    '}' => space = false,
                    else => {},
                }
                if (bracket_depth > 0 and (p == '=' or p == '~' or p == '|' or
                    p == '^' or p == '$' or p == '*'))
                {
                    space = false;
                }
            }
        }
        if (space) try out.append(alloc, ' ');
        try out.appendSlice(alloc, text);
        pending_space = false;

        // Context tracking.
        if (kind == .punct) {
            switch (c) {
                '(' => {
                    const name = if (prev_kind == .ident)
                        try lowerAscii(alloc, try decodeEscapes(alloc, prev_text, false))
                    else
                        "";
                    try parens.append(alloc, name);
                },
                ')' => {
                    if (parens.items.len > 0) _ = parens.pop();
                },
                '[' => bracket_depth += 1,
                ']' => bracket_depth -|= 1,
                '{' => {
                    brace_depth += 1;
                    segment_ident = null;
                    segment_has_colon = false;
                },
                '}' => {
                    brace_depth -|= 1;
                    if (custom_value) |cv| {
                        if (brace_depth < cv.brace) custom_value = null;
                    }
                    segment_ident = null;
                    segment_has_colon = false;
                },
                ';' => {
                    if (custom_value) |cv| {
                        if (brace_depth == cv.brace and parens.items.len == cv.paren) {
                            custom_value = null;
                        }
                    }
                    segment_ident = null;
                    segment_has_colon = false;
                },
                ':' => {
                    if (parens.items.len == 0 and bracket_depth == 0 and
                        !segment_has_colon)
                    {
                        segment_has_colon = true;
                        if (segment_ident) |ident| {
                            if (std.mem.startsWith(u8, ident, "--")) {
                                custom_value = .{
                                    .brace = brace_depth,
                                    .paren = parens.items.len,
                                };
                            }
                        }
                    }
                },
                else => {},
            }
        } else if (segment_ident == null and !segment_has_colon and
            parens.items.len == 0 and bracket_depth == 0)
        {
            segment_ident = text;
        }
        prev_kind = kind;
        prev_text = text;
        i = end;
    }
    return out.items;
}
