//! CSS text processing for the graph core: @import scanning,
//! CSS-module class extraction/scoping, and url() rewriting.
//!
//! This is a scanner, not a full CSS parser. It understands
//! comments, strings, parentheses/brackets, and rule preludes
//! well enough to find class selectors, top-level @import
//! statements, and url() references without rewriting text
//! inside strings or comments. Anything it does not recognize
//! is passed through unchanged.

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

fn shortHash(value: []const u8) [6]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &hash, .{});
    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{hash}) catch unreachable;
    return hex[0..6].*;
}

/// Deterministic scoped name: same file + class always yields
/// the same name in every bundle/graph, so the server copy of
/// a CSS module exports exactly what the client asset uses.
pub fn scopedName(alloc: Allocator, file: []const u8, class: []const u8) Allocator.Error![]const u8 {
    const key = try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ file, class });
    const short = shortHash(key);
    return std.fmt.allocPrint(alloc, "{s}_{s}", .{ class, &short });
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '-' or c >= 0x80;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c >= 0x80;
}

/// A class name exportable as a JS named export.
pub fn isJsIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (!(std.ascii.isAlphabetic(first) or first == '_' or first == '$' or first >= 0x80))
        return false;
    for (name[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80))
            return false;
    }
    return true;
}

/// Skip a comment or string starting at `i`; returns the index
/// just past it, or null when neither starts there.
fn skipCommentOrString(css: []const u8, i: usize) ?usize {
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
    var i = start;
    while (i < css.len) {
        if (std.ascii.isWhitespace(css[i])) {
            i += 1;
        } else if (i + 1 < css.len and css[i] == '/' and css[i + 1] == '*') {
            i = skipCommentOrString(css, i).?;
        } else break;
    }
    return i;
}

/// Read a quoted string at `i` (css[i] is the quote); returns
/// the unquoted contents and the index past the closing quote.
fn readString(css: []const u8, i: usize) struct { value: []const u8, end: usize } {
    const quote = css[i];
    var j = i + 1;
    while (j < css.len) : (j += 1) {
        if (css[j] == '\\') {
            j += 1;
        } else if (css[j] == quote) {
            return .{ .value = css[i + 1 .. j], .end = j + 1 };
        }
    }
    return .{ .value = css[i + 1 ..], .end = css.len };
}

/// Top-level @import statements. Per CSS, @import must precede
/// all other rules except @charset and @layer statements; the
/// scan stops at the first other construct, so a late @import
/// is left in the output untouched (browsers ignore it there).
pub fn scanImports(alloc: Allocator, css: []const u8) Allocator.Error![]const Import {
    var imports: std.ArrayList(Import) = .empty;
    var i = skipWsAndComments(css, 0);
    while (i < css.len) {
        if (!std.mem.startsWith(u8, css[i..], "@")) break;
        // At-rule name.
        var name_end = i + 1;
        while (name_end < css.len and isIdentChar(css[name_end])) name_end += 1;
        const name = css[i + 1 .. name_end];
        if (std.ascii.eqlIgnoreCase(name, "charset") or
            std.ascii.eqlIgnoreCase(name, "layer"))
        {
            // Statement forms end at ';'; a @layer block ends
            // the import region.
            const semi = std.mem.indexOfScalarPos(u8, css, name_end, ';');
            const brace = std.mem.indexOfScalarPos(u8, css, name_end, '{');
            if (semi == null or (brace != null and brace.? < semi.?)) break;
            i = skipWsAndComments(css, semi.? + 1);
            continue;
        }
        if (!std.ascii.eqlIgnoreCase(name, "import")) break;
        var j = skipWsAndComments(css, name_end);
        var spec: []const u8 = "";
        if (j < css.len and (css[j] == '"' or css[j] == '\'')) {
            const read = readString(css, j);
            spec = read.value;
            j = read.end;
        } else if (std.ascii.startsWithIgnoreCase(css[j..], "url(")) {
            j = skipWsAndComments(css, j + 4);
            if (j < css.len and (css[j] == '"' or css[j] == '\'')) {
                const read = readString(css, j);
                spec = read.value;
                j = skipWsAndComments(css, read.end);
            } else {
                const close = std.mem.indexOfScalarPos(u8, css, j, ')') orelse css.len;
                spec = std.mem.trim(u8, css[j..close], " \t\r\n");
                j = close;
            }
            if (j < css.len and css[j] == ')') j += 1;
        } else break;
        // Condition runs to the terminating ';' at paren depth 0.
        const cond_start = j;
        var depth: usize = 0;
        while (j < css.len) : (j += 1) {
            if (skipCommentOrString(css, j)) |past| {
                j = past - 1;
                continue;
            }
            switch (css[j]) {
                '(' => depth += 1,
                ')' => depth -|= 1,
                ';' => if (depth == 0) break,
                '{' => if (depth == 0) break,
                else => {},
            }
        }
        if (j >= css.len or css[j] != ';') break;
        const condition = std.mem.trim(u8, css[cond_start..j], " \t\r\n");
        try imports.append(alloc, .{
            .spec = spec,
            .condition = condition,
            .start = i,
            .end = j + 1,
        });
        i = skipWsAndComments(css, j + 1);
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

const PreludeAction = enum { collect, rewrite };

/// Walk rule preludes -- the segment before each '{' -- and
/// invoke `visit` on each class selector found. Segments
/// ending at ';' or '}' are declarations and are never
/// scanned, so url(foo.png) or margin:.5em cannot produce
/// phantom classes. At-rule preludes (@media, @keyframes,
/// ...) contain no class selectors of their own; nested
/// rules inside them have their own preludes.
fn walkClasses(
    alloc: Allocator,
    css: []const u8,
    comptime action: PreludeAction,
    ctx: anytype,
    comptime visit: fn (@TypeOf(ctx), []const u8) Allocator.Error!?[]const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var segment_start: usize = 0;
    var i: usize = 0;
    while (i < css.len) {
        if (skipCommentOrString(css, i)) |past| {
            i = past;
            continue;
        }
        switch (css[i]) {
            '{' => {
                const segment = css[segment_start..i];
                const trimmed = std.mem.trimStart(u8, segment, " \t\r\n");
                if (trimmed.len == 0 or trimmed[0] != '@') {
                    var j: usize = 0;
                    while (j < segment.len) {
                        if (skipCommentOrString(segment, j)) |past| {
                            j = past;
                            continue;
                        }
                        if (segment[j] != '.' or j + 1 >= segment.len or
                            !isIdentStart(segment[j + 1]) or
                            (segment[j + 1] == '-' and
                                (j + 2 >= segment.len or !isIdentStart(segment[j + 2]))))
                        {
                            j += 1;
                            continue;
                        }
                        if (enclosingPseudo(segment, 0, j)) |pseudo| {
                            if (std.mem.eql(u8, pseudo, "global")) {
                                j += 1;
                                continue;
                            }
                        }
                        var end = j + 1;
                        while (end < segment.len and isIdentChar(segment[end])) end += 1;
                        const class = segment[j + 1 .. end];
                        if (try visit(ctx, class)) |replacement| {
                            if (action == .rewrite) {
                                try out.appendSlice(alloc, css[copied .. segment_start + j + 1]);
                                try out.appendSlice(alloc, replacement);
                                copied = segment_start + end;
                            }
                        }
                        j = end;
                    }
                }
                segment_start = i + 1;
                i += 1;
            },
            '}', ';' => {
                segment_start = i + 1;
                i += 1;
            },
            else => i += 1,
        }
    }
    if (action == .collect) return css;
    try out.appendSlice(alloc, css[copied..]);
    return out.items;
}

/// The pseudo-class name whose '(' encloses position `at`
/// within [start, at), e.g. "global" for :global(.a). Null
/// when not inside parens or the parens are not a pseudo's.
fn enclosingPseudo(css: []const u8, start: usize, at: usize) ?[]const u8 {
    var depth: usize = 0;
    var i = at;
    while (i > start) {
        i -= 1;
        switch (css[i]) {
            ')' => depth += 1,
            '(' => {
                if (depth == 0) {
                    // Name immediately before '('.
                    var name_start = i;
                    while (name_start > start and isIdentChar(css[name_start - 1]))
                        name_start -= 1;
                    if (name_start == i) return null;
                    return css[name_start..i];
                }
                depth -= 1;
            },
            '{', '}', ';' => return null,
            else => {},
        }
    }
    return null;
}

/// Classes defined by a CSS module, in first-appearance order,
/// restricted to names exportable as JS identifiers.
pub fn extractClasses(
    alloc: Allocator,
    css: []const u8,
    file: []const u8,
) Allocator.Error![]const Class {
    const Ctx = struct {
        alloc: Allocator,
        file: []const u8,
        classes: std.ArrayList(Class) = .empty,
        fn visit(self: *@This(), class: []const u8) Allocator.Error!?[]const u8 {
            if (!isJsIdentifier(class)) return null;
            for (self.classes.items) |existing| {
                if (std.mem.eql(u8, existing.name, class)) return null;
            }
            try self.classes.append(self.alloc, .{
                .name = class,
                .scoped = try scopedName(self.alloc, self.file, class),
            });
            return null;
        }
    };
    var ctx = Ctx{ .alloc = alloc, .file = file };
    _ = try walkClasses(alloc, css, .collect, &ctx, Ctx.visit);
    return ctx.classes.items;
}

/// Rewrite class selectors to their scoped names. Classes
/// that are not JS identifiers are still scoped (they just
/// have no export), matching CSS-module behavior.
pub fn scopeClasses(
    alloc: Allocator,
    css: []const u8,
    file: []const u8,
) Allocator.Error![]const u8 {
    const Ctx = struct {
        alloc: Allocator,
        file: []const u8,
        fn visit(self: *@This(), class: []const u8) Allocator.Error!?[]const u8 {
            return try scopedName(self.alloc, self.file, class);
        }
    };
    var ctx = Ctx{ .alloc = alloc, .file = file };
    return walkClasses(alloc, css, .rewrite, &ctx, Ctx.visit);
}

/// Rewrite url(...) references. `resolve` returns the
/// replacement URL text for a specifier, or null to leave the
/// reference untouched (external URLs, data:, fragments).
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
        if ((css[i] == 'u' or css[i] == 'U') and
            std.ascii.startsWithIgnoreCase(css[i..], "url(") and
            (i == 0 or !isIdentChar(css[i - 1])))
        {
            var j = skipWsAndComments(css, i + 4);
            var spec: []const u8 = "";
            var quoted = false;
            if (j < css.len and (css[j] == '"' or css[j] == '\'')) {
                const read = readString(css, j);
                spec = read.value;
                quoted = true;
                j = skipWsAndComments(css, read.end);
            } else {
                const close = std.mem.indexOfScalarPos(u8, css, j, ')') orelse css.len;
                spec = std.mem.trim(u8, css[j..close], " \t\r\n");
                j = close;
            }
            if (j < css.len and css[j] == ')') {
                if (try resolve(ctx, spec)) |replacement| {
                    try out.appendSlice(alloc, css[copied..i]);
                    try out.appendSlice(alloc, "url(\"");
                    try out.appendSlice(alloc, replacement);
                    try out.appendSlice(alloc, "\")");
                    copied = j + 1;
                }
                i = j + 1;
                continue;
            }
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
