//! A small JS-RegExp-subset matcher for bundler `externals` specifier
//! matching (e.g. `/^node:/`, `/\.css$/`, `/^@scope\//`).
//!
//! Supported syntax:
//!   - literals, `.`, anchors `^` `$`, alternation `|`
//!   - quantifiers `*` `+` `?` `{n}` `{n,}` `{n,m}`, each with a lazy `?`
//!     variant
//!   - groups `(...)`, `(?:...)`, `(?<name>...)` (captures are not
//!     recorded; group names are validated for shape only, duplicates are
//!     allowed)
//!   - character classes `[...]` / `[^...]` with ranges and builtin
//!     classes inside; `[]` is the empty class (never matches) and `[^]`
//!     matches any byte, as in JS
//!   - escapes `\d \D \w \W \s \S \b \B`, escaped metacharacters (and, like
//!     non-unicode JS, other identity escapes such as `\a` meaning `a`),
//!     `\n \r \t \v \f \0`, `\cX` control escapes, `\xHH`, and
//!     `\uHHHH` / `\u{...}` (a surrogate pair in `\uHHHH\uHHHH` form is
//!     combined; lone surrogates are rejected)
//!   - flags `i` (ASCII case fold), `m` (`^`/`$` per line), `s` (dotAll)
//!
//! Flags `g`, `y`, `d`, and `u` are accepted and ignored: matching here is
//! a stateless unanchored search (like `RegExp.prototype.test` with
//! `lastIndex` 0), so global/sticky state, match indices, and unicode mode
//! have no effect on the boolean result. Note this means `y` does *not*
//! anchor the match. The `v` flag is rejected because its character-class
//! set notation would change class semantics, as are unknown or duplicate
//! flags.
//!
//! Rejected with a detailed `Diagnostic` (message + byte offset into the
//! pattern, or into the flags string for flag errors): lookahead
//! `(?=` `(?!`, lookbehind `(?<=` `(?<!`, backreferences `\1`-`\9` and
//! `\k<name>`, unicode property escapes `\p` `\P`, octal escapes, other
//! `(?...)` group constructs, quantifier ranges with min > max,
//! unterminated classes/groups, and quantifiers with nothing to repeat.
//! A `{` that does not form a well-formed quantifier is a literal, as are
//! stray `}` and `]`, matching legacy JS.
//!
//! Semantics and limits:
//!   - Unanchored search: `matches` is true if the pattern matches
//!     anywhere in the input. The empty pattern matches everything.
//!   - Byte-oriented matching: `.` and character classes operate on
//!     single bytes, except that `\u` escapes encode their code point as
//!     UTF-8 literal bytes (inside a class, each encoded byte becomes a
//!     class member; a multi-byte `\u` escape cannot be a range
//!     endpoint). Literal UTF-8 text in the pattern matches byte-wise.
//!     Case folding (`i`) folds ASCII letters only. `\w`/`\b` are ASCII
//!     word characters; `\s` is ASCII whitespace only (JS also includes
//!     unicode spaces). `.` excludes `\n` and `\r` unless `s` is set.
//!     Without `m`, `$` matches only at the very end of input (JS
//!     semantics, unlike Perl/Python). With `m`, `^`/`$` also match
//!     after/before `\n` or `\r`.
//!   - The engine is a backtracker (specifiers are short). A step budget
//!     (`Compiled.step_budget`, default `default_step_budget`) bounds the
//!     total work across all start positions, and a recursion-depth cap
//!     bounds stack use; exhausting either makes `matches` return false
//!     rather than hang or crash, so a pathological pattern can produce a
//!     false negative but never runs unbounded.
//!   - Arena-friendly: all allocations come from the allocator passed to
//!     `compile`. With an arena, simply drop the arena; otherwise call
//!     `Compiled.deinit`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Flags = struct {
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
};

pub const CompileError = error{
    Unsupported,
    InvalidPattern,
    OutOfMemory,
};

/// Details for a failed `compile`. `offset` is a byte offset into the
/// pattern, except for flag errors where it is a byte offset into the
/// flags string. `message` is a static string; it never needs freeing.
pub const Diagnostic = struct {
    message: []const u8 = "",
    offset: usize = 0,
};

pub const default_step_budget: usize = 1_000_000;
const max_match_depth: usize = 4096;
const max_quantifier_bound: u64 = 1_000_000_000;

// Internal representation. `Node`/`CharClass` are public only so that
// `Compiled` can hold them; they are not a stable API.
pub const Range = struct { lo: u8, hi: u8 };

pub const CharClass = struct {
    negated: bool = false,
    ranges: []const Range = &.{},
    digit: bool = false,
    not_digit: bool = false,
    word: bool = false,
    not_word: bool = false,
    space: bool = false,
    not_space: bool = false,
};

pub const Pair = struct { left: usize, right: usize };
pub const Repeat = struct { child: usize, min: u32, max: ?u32, greedy: bool };

pub const Node = union(enum) {
    empty,
    literal: u8,
    any_char,
    class: usize, // index into Compiled.classes
    anchor_start,
    anchor_end,
    word_boundary,
    not_word_boundary,
    seq: Pair,
    alt: Pair,
    repeat: Repeat,
};

pub const Compiled = struct {
    allocator: Allocator,
    /// The original pattern and flags strings (owned copies).
    pattern: []const u8,
    flags_str: []const u8,
    flags: Flags,
    /// Total backtracking steps allowed per `matches` call, across all
    /// start positions. Exhaustion returns false. May be tuned by caller.
    step_budget: usize = default_step_budget,
    root: usize,
    nodes: []const Node,
    classes: []const CharClass,

    /// Unanchored search, like `RegExp.prototype.test`.
    pub fn matches(self: *const Compiled, input: []const u8) bool {
        var matcher = Matcher{
            .compiled = self,
            .input = input,
            .steps = self.step_budget,
        };
        const accept = Cont{ .kind = .accept, .next = null };
        var start: usize = 0;
        while (start <= input.len) : (start += 1) {
            if (matcher.matchNode(self.root, start, &accept)) return true;
            if (matcher.exhausted) return false;
        }
        return false;
    }

    /// Frees everything `compile` allocated. Optional when the allocator
    /// is an arena that will be dropped wholesale.
    pub fn deinit(self: *Compiled) void {
        for (self.classes) |cls| self.allocator.free(cls.ranges);
        self.allocator.free(self.classes);
        self.allocator.free(self.nodes);
        self.allocator.free(self.pattern);
        self.allocator.free(self.flags_str);
        self.* = undefined;
    }
};

/// Compiles `pattern` with JS-style `flags_str` (e.g. `"i"`, `"ms"`).
/// On failure returns an error and fills `diag` with a message and offset.
pub fn compile(
    allocator: Allocator,
    pattern: []const u8,
    flags_str: []const u8,
    diag: *Diagnostic,
) CompileError!Compiled {
    diag.* = .{};
    const flags = try parseFlags(flags_str, diag);

    const pattern_copy = try allocator.dupe(u8, pattern);
    errdefer allocator.free(pattern_copy);
    const flags_copy = try allocator.dupe(u8, flags_str);
    errdefer allocator.free(flags_copy);

    var parser = Parser{
        .allocator = allocator,
        .pattern = pattern,
        .diag = diag,
    };
    errdefer parser.cleanup();

    const root = try parser.parseAlternation();
    if (parser.pos < pattern.len) {
        // parseAlternation only stops early at an unmatched ')'.
        diag.* = .{ .message = "unmatched ')'", .offset = parser.pos };
        return error.InvalidPattern;
    }

    const nodes = try parser.nodes.toOwnedSlice(allocator);
    errdefer allocator.free(nodes);
    const classes = try parser.classes.toOwnedSlice(allocator);
    errdefer {
        for (classes) |cls| allocator.free(cls.ranges);
        allocator.free(classes);
    }

    return .{
        .allocator = allocator,
        .pattern = pattern_copy,
        .flags_str = flags_copy,
        .flags = flags,
        .root = root,
        .nodes = nodes,
        .classes = classes,
    };
}

fn parseFlags(flags_str: []const u8, diag: *Diagnostic) CompileError!Flags {
    var flags = Flags{};
    var seen: [256]bool = @splat(false);
    for (flags_str, 0..) |c, i| {
        if (seen[c]) {
            diag.* = .{ .message = "duplicate flag", .offset = i };
            return error.InvalidPattern;
        }
        seen[c] = true;
        switch (c) {
            'i' => flags.ignore_case = true,
            'm' => flags.multiline = true,
            's' => flags.dot_all = true,
            // Accepted and ignored: matching is a stateless search, so
            // global/sticky/index/unicode modes do not affect the result.
            'g', 'y', 'd', 'u' => {},
            'v' => {
                diag.* = .{
                    .message = "the 'v' flag (unicode sets) is not supported",
                    .offset = i,
                };
                return error.Unsupported;
            },
            else => {
                diag.* = .{ .message = "unknown flag", .offset = i };
                return error.InvalidPattern;
            },
        }
    }
    return flags;
}

// ---------------------------------------------------------------------------
// Character predicates (ASCII / byte oriented)
// ---------------------------------------------------------------------------

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
fn isWord(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
        isDigit(c) or c == '_';
}
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0b or c == 0x0c or c == '\r';
}
fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}
fn foldCase(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + ('a' - 'A') else c;
}
fn swapCase(c: u8) u8 {
    if (c >= 'a' and c <= 'z') return c - ('a' - 'A');
    if (c >= 'A' and c <= 'Z') return c + ('a' - 'A');
    return c;
}
fn literalEq(a: u8, b: u8, ignore_case: bool) bool {
    return a == b or (ignore_case and foldCase(a) == foldCase(b));
}

fn classBaseMatches(cls: CharClass, c: u8) bool {
    for (cls.ranges) |r| {
        if (c >= r.lo and c <= r.hi) return true;
    }
    if (cls.digit and isDigit(c)) return true;
    if (cls.not_digit and !isDigit(c)) return true;
    if (cls.word and isWord(c)) return true;
    if (cls.not_word and !isWord(c)) return true;
    if (cls.space and isSpace(c)) return true;
    if (cls.not_space and !isSpace(c)) return true;
    return false;
}

fn classMatches(cls: CharClass, c: u8, ignore_case: bool) bool {
    var base = classBaseMatches(cls, c);
    if (!base and ignore_case and isAlpha(c)) {
        base = classBaseMatches(cls, swapCase(c));
    }
    return base != cls.negated;
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const Builtin = enum { digit, not_digit, word, not_word, space, not_space };

fn classForBuiltin(b: Builtin) CharClass {
    var cls = CharClass{};
    applyBuiltin(&cls, b);
    return cls;
}

fn applyBuiltin(cls: *CharClass, b: Builtin) void {
    switch (b) {
        .digit => cls.digit = true,
        .not_digit => cls.not_digit = true,
        .word => cls.word = true,
        .not_word => cls.not_word = true,
        .space => cls.space = true,
        .not_space => cls.not_space = true,
    }
}

const Quantifier = struct { min: u32, max: ?u32 };

const Parser = struct {
    allocator: Allocator,
    pattern: []const u8,
    diag: *Diagnostic,
    pos: usize = 0,
    nodes: std.ArrayList(Node) = .empty,
    classes: std.ArrayList(CharClass) = .empty,

    fn cleanup(self: *Parser) void {
        for (self.classes.items) |cls| self.allocator.free(cls.ranges);
        self.classes.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
    }

    fn fail(self: *Parser, err: CompileError, message: []const u8, offset: usize) CompileError {
        self.diag.* = .{ .message = message, .offset = offset };
        return err;
    }

    fn peek(self: *const Parser) ?u8 {
        return if (self.pos < self.pattern.len) self.pattern[self.pos] else null;
    }

    fn peekAt(self: *const Parser, ahead: usize) ?u8 {
        const i = self.pos + ahead;
        return if (i < self.pattern.len) self.pattern[i] else null;
    }

    fn addNode(self: *Parser, node: Node) CompileError!usize {
        const idx = self.nodes.items.len;
        try self.nodes.append(self.allocator, node);
        return idx;
    }

    /// Registers a class (taking ownership of `ranges` contents) and
    /// returns a node index matching it.
    fn addClassNode(
        self: *Parser,
        template: CharClass,
        ranges: *std.ArrayList(Range),
    ) CompileError!usize {
        try self.classes.ensureUnusedCapacity(self.allocator, 1);
        try self.nodes.ensureUnusedCapacity(self.allocator, 1);
        const slice = try ranges.toOwnedSlice(self.allocator);
        var cls = template;
        cls.ranges = slice;
        const class_idx = self.classes.items.len;
        self.classes.appendAssumeCapacity(cls);
        const node_idx = self.nodes.items.len;
        self.nodes.appendAssumeCapacity(.{ .class = class_idx });
        return node_idx;
    }

    fn addBuiltinNode(self: *Parser, b: Builtin) CompileError!usize {
        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(self.allocator);
        return self.addClassNode(classForBuiltin(b), &ranges);
    }

    /// Builds a (possibly empty) sequence node from literal bytes.
    fn addLiteralBytes(self: *Parser, bytes: []const u8) CompileError!usize {
        if (bytes.len == 0) return self.addNode(.empty);
        var result = try self.addNode(.{ .literal = bytes[bytes.len - 1] });
        var i = bytes.len - 1;
        while (i > 0) {
            i -= 1;
            const left = try self.addNode(.{ .literal = bytes[i] });
            result = try self.addNode(.{ .seq = .{ .left = left, .right = result } });
        }
        return result;
    }

    fn parseAlternation(self: *Parser) CompileError!usize {
        var branches: std.ArrayList(usize) = .empty;
        defer branches.deinit(self.allocator);
        while (true) {
            const branch = try self.parseConcat();
            try branches.append(self.allocator, branch);
            if (self.peek() == '|') {
                self.pos += 1;
                continue;
            }
            break;
        }
        var result = branches.items[branches.items.len - 1];
        var i = branches.items.len - 1;
        while (i > 0) {
            i -= 1;
            result = try self.addNode(.{ .alt = .{
                .left = branches.items[i],
                .right = result,
            } });
        }
        return result;
    }

    fn parseConcat(self: *Parser) CompileError!usize {
        var items: std.ArrayList(usize) = .empty;
        defer items.deinit(self.allocator);
        while (self.peek()) |c| {
            if (c == '|' or c == ')') break;
            const item = try self.parseRepeatable();
            try items.append(self.allocator, item);
        }
        if (items.items.len == 0) return self.addNode(.empty);
        var result = items.items[items.items.len - 1];
        var i = items.items.len - 1;
        while (i > 0) {
            i -= 1;
            result = try self.addNode(.{ .seq = .{
                .left = items.items[i],
                .right = result,
            } });
        }
        return result;
    }

    fn parseRepeatable(self: *Parser) CompileError!usize {
        const atom = try self.parseAtom();
        const quant = (try self.parseQuantifier()) orelse return atom;
        var greedy = true;
        if (self.peek() == '?') {
            greedy = false;
            self.pos += 1;
        }
        return self.addNode(.{ .repeat = .{
            .child = atom,
            .min = quant.min,
            .max = quant.max,
            .greedy = greedy,
        } });
    }

    /// Scans a well-formed `{n}` / `{n,}` / `{n,m}` at `start` without
    /// consuming it. Returns null if the text is not quantifier-shaped
    /// (in which case `{` is a literal, as in legacy JS).
    fn scanBraceQuantifier(self: *const Parser, start: usize) ?struct {
        min_text: []const u8,
        max_text: ?[]const u8, // null: no comma; "": open-ended
        end: usize,
    } {
        const p = self.pattern;
        if (start >= p.len or p[start] != '{') return null;
        var i = start + 1;
        const min_start = i;
        while (i < p.len and isDigit(p[i])) i += 1;
        if (i == min_start) return null;
        const min_text = p[min_start..i];
        var max_text: ?[]const u8 = null;
        if (i < p.len and p[i] == ',') {
            i += 1;
            const max_start = i;
            while (i < p.len and isDigit(p[i])) i += 1;
            max_text = p[max_start..i];
        }
        if (i >= p.len or p[i] != '}') return null;
        return .{ .min_text = min_text, .max_text = max_text, .end = i + 1 };
    }

    fn parseBound(self: *Parser, text: []const u8, offset: usize) CompileError!u32 {
        var value: u64 = 0;
        for (text) |c| {
            value = value * 10 + (c - '0');
            if (value > max_quantifier_bound) {
                return self.fail(
                    error.InvalidPattern,
                    "quantifier bound is too large",
                    offset,
                );
            }
        }
        return @intCast(value);
    }

    fn parseQuantifier(self: *Parser) CompileError!?Quantifier {
        const c = self.peek() orelse return null;
        switch (c) {
            '*' => {
                self.pos += 1;
                return .{ .min = 0, .max = null };
            },
            '+' => {
                self.pos += 1;
                return .{ .min = 1, .max = null };
            },
            '?' => {
                self.pos += 1;
                return .{ .min = 0, .max = 1 };
            },
            '{' => {
                const scanned = self.scanBraceQuantifier(self.pos) orelse return null;
                const offset = self.pos;
                const min = try self.parseBound(scanned.min_text, offset);
                var max: ?u32 = min;
                if (scanned.max_text) |max_text| {
                    max = if (max_text.len == 0)
                        null
                    else
                        try self.parseBound(max_text, offset);
                }
                if (max) |m| {
                    if (m < min) {
                        return self.fail(
                            error.InvalidPattern,
                            "quantifier range is out of order (min greater than max)",
                            offset,
                        );
                    }
                }
                self.pos = scanned.end;
                return .{ .min = min, .max = max };
            },
            else => return null,
        }
    }

    fn parseAtom(self: *Parser) CompileError!usize {
        const start = self.pos;
        const c = self.pattern[self.pos];
        switch (c) {
            '.' => {
                self.pos += 1;
                return self.addNode(.any_char);
            },
            '^' => {
                self.pos += 1;
                return self.addNode(.anchor_start);
            },
            '$' => {
                self.pos += 1;
                return self.addNode(.anchor_end);
            },
            '(' => return self.parseGroup(),
            '[' => return self.parseClass(),
            '\\' => return self.parseEscape(),
            '*', '+', '?' => return self.fail(
                error.InvalidPattern,
                "quantifier has nothing to repeat",
                start,
            ),
            '{' => {
                if (self.scanBraceQuantifier(start) != null) {
                    return self.fail(
                        error.InvalidPattern,
                        "quantifier has nothing to repeat",
                        start,
                    );
                }
                self.pos += 1;
                return self.addNode(.{ .literal = '{' });
            },
            else => {
                self.pos += 1;
                return self.addNode(.{ .literal = c });
            },
        }
    }

    fn parseGroup(self: *Parser) CompileError!usize {
        const start = self.pos;
        self.pos += 1; // '('
        if (self.peek() == '?') {
            const kind = self.peekAt(1) orelse return self.fail(
                error.InvalidPattern,
                "unterminated group",
                start,
            );
            switch (kind) {
                ':' => self.pos += 2,
                '=', '!' => return self.fail(
                    error.Unsupported,
                    "lookahead is not supported",
                    start,
                ),
                '<' => {
                    const after = self.peekAt(2);
                    if (after == '=' or after == '!') {
                        return self.fail(
                            error.Unsupported,
                            "lookbehind is not supported",
                            start,
                        );
                    }
                    // Named capture group (?<name>...); name is checked
                    // for shape only and otherwise ignored.
                    var i = self.pos + 2;
                    const name_start = i;
                    while (i < self.pattern.len and self.pattern[i] != '>') i += 1;
                    if (i >= self.pattern.len or !isValidGroupName(self.pattern[name_start..i])) {
                        return self.fail(
                            error.InvalidPattern,
                            "invalid capture group name",
                            start,
                        );
                    }
                    self.pos = i + 1;
                },
                else => return self.fail(
                    error.Unsupported,
                    "unsupported group construct",
                    start,
                ),
            }
        }
        const inner = try self.parseAlternation();
        if (self.peek() != ')') {
            return self.fail(error.InvalidPattern, "unterminated group", start);
        }
        self.pos += 1;
        return inner;
    }

    fn parseEscape(self: *Parser) CompileError!usize {
        const start = self.pos;
        self.pos += 1; // '\'
        const c = self.peek() orelse return self.fail(
            error.InvalidPattern,
            "trailing backslash at end of pattern",
            start,
        );
        self.pos += 1;
        switch (c) {
            'd' => return self.addBuiltinNode(.digit),
            'D' => return self.addBuiltinNode(.not_digit),
            'w' => return self.addBuiltinNode(.word),
            'W' => return self.addBuiltinNode(.not_word),
            's' => return self.addBuiltinNode(.space),
            'S' => return self.addBuiltinNode(.not_space),
            'b' => return self.addNode(.word_boundary),
            'B' => return self.addNode(.not_word_boundary),
            'n' => return self.addNode(.{ .literal = '\n' }),
            'r' => return self.addNode(.{ .literal = '\r' }),
            't' => return self.addNode(.{ .literal = '\t' }),
            'v' => return self.addNode(.{ .literal = 0x0b }),
            'f' => return self.addNode(.{ .literal = 0x0c }),
            '0' => {
                if (self.peek()) |next| {
                    if (isDigit(next)) {
                        return self.fail(
                            error.Unsupported,
                            "octal escapes are not supported",
                            start,
                        );
                    }
                }
                return self.addNode(.{ .literal = 0 });
            },
            '1'...'9' => return self.fail(
                error.Unsupported,
                "backreferences and octal escapes are not supported",
                start,
            ),
            'p', 'P' => return self.fail(
                error.Unsupported,
                "unicode property escapes are not supported",
                start,
            ),
            'k' => {
                if (self.peek() == '<') {
                    return self.fail(
                        error.Unsupported,
                        "backreferences are not supported",
                        start,
                    );
                }
                return self.addNode(.{ .literal = 'k' });
            },
            'x' => {
                const byte = try self.parseHexByte(start);
                return self.addNode(.{ .literal = byte });
            },
            'u' => {
                const cp = try self.parseUnicodeCodepoint(start);
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                return self.addLiteralBytes(buf[0..len]);
            },
            'c' => {
                if (self.peek()) |next| {
                    if (isAlpha(next)) {
                        self.pos += 1;
                        return self.addNode(.{ .literal = swapCase(next) & 0x1f });
                    }
                }
                return self.addNode(.{ .literal = 'c' });
            },
            // Escaped metacharacters and other identity escapes.
            else => return self.addNode(.{ .literal = c }),
        }
    }

    fn parseHexByte(self: *Parser, escape_start: usize) CompileError!u8 {
        const hi = self.peekAt(0);
        const lo = self.peekAt(1);
        if (hi == null or lo == null or
            hexValue(hi.?) == null or hexValue(lo.?) == null)
        {
            return self.fail(
                error.InvalidPattern,
                "invalid \\x escape (expected two hex digits)",
                escape_start,
            );
        }
        self.pos += 2;
        return hexValue(hi.?).? * 16 + hexValue(lo.?).?;
    }

    /// Parses the part after `\u`: `{...}` or exactly four hex digits,
    /// combining a surrogate pair written as two `\uHHHH` escapes.
    fn parseUnicodeCodepoint(self: *Parser, escape_start: usize) CompileError!u21 {
        if (self.peek() == '{') {
            self.pos += 1;
            var value: u32 = 0;
            var digits: usize = 0;
            while (self.peek()) |c| {
                const v = hexValue(c) orelse break;
                value = value * 16 + v;
                digits += 1;
                self.pos += 1;
                if (value > 0x10ffff) {
                    return self.fail(
                        error.InvalidPattern,
                        "unicode code point is out of range",
                        escape_start,
                    );
                }
            }
            if (digits == 0 or self.peek() != '}') {
                return self.fail(
                    error.InvalidPattern,
                    "invalid \\u{...} escape",
                    escape_start,
                );
            }
            self.pos += 1;
            if (value >= 0xd800 and value <= 0xdfff) {
                return self.fail(
                    error.InvalidPattern,
                    "lone surrogate in \\u escape is not supported",
                    escape_start,
                );
            }
            return @intCast(value);
        }
        const first = self.readHex4() orelse return self.fail(
            error.InvalidPattern,
            "invalid \\u escape (expected four hex digits)",
            escape_start,
        );
        if (first >= 0xd800 and first <= 0xdbff) {
            // High surrogate: require a following \uDC00-\uDFFF.
            if (self.peek() == '\\' and self.peekAt(1) == 'u') {
                const save = self.pos;
                self.pos += 2;
                if (self.readHex4()) |second| {
                    if (second >= 0xdc00 and second <= 0xdfff) {
                        const cp: u32 = 0x10000 +
                            (@as(u32, first - 0xd800) << 10) +
                            @as(u32, second - 0xdc00);
                        return @intCast(cp);
                    }
                }
                self.pos = save;
            }
            return self.fail(
                error.InvalidPattern,
                "lone surrogate in \\u escape is not supported",
                escape_start,
            );
        }
        if (first >= 0xdc00 and first <= 0xdfff) {
            return self.fail(
                error.InvalidPattern,
                "lone surrogate in \\u escape is not supported",
                escape_start,
            );
        }
        return first;
    }

    fn readHex4(self: *Parser) ?u16 {
        var value: u16 = 0;
        var i: usize = 0;
        while (i < 4) : (i += 1) {
            const c = self.peekAt(i) orelse return null;
            const v = hexValue(c) orelse return null;
            value = value * 16 + v;
        }
        self.pos += 4;
        return value;
    }

    const ClassItem = union(enum) {
        byte: u8,
        builtin: Builtin,
        bytes: struct { buf: [4]u8, len: u8 },
    };

    fn parseClass(self: *Parser) CompileError!usize {
        const start = self.pos;
        self.pos += 1; // '['
        var cls = CharClass{};
        if (self.peek() == '^') {
            cls.negated = true;
            self.pos += 1;
        }
        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(self.allocator);

        // JS semantics: ']' immediately after '[' or '[^' closes the
        // class ([] never matches, [^] matches any byte).
        if (self.peek() == ']') {
            self.pos += 1;
            return self.addClassNode(cls, &ranges);
        }

        while (true) {
            const c = self.peek() orelse return self.fail(
                error.InvalidPattern,
                "unterminated character class",
                start,
            );
            if (c == ']') {
                self.pos += 1;
                break;
            }
            const item = try self.parseClassItem();
            switch (item) {
                .builtin => |b| applyBuiltin(&cls, b),
                .bytes => |bytes| {
                    // Multi-byte \u escape: each UTF-8 byte is a member.
                    if (self.peek() == '-' and
                        self.peekAt(1) != null and self.peekAt(1) != ']')
                    {
                        return self.fail(
                            error.InvalidPattern,
                            "character class range endpoint must be a single character",
                            self.pos,
                        );
                    }
                    for (bytes.buf[0..bytes.len]) |b| {
                        try ranges.append(self.allocator, .{ .lo = b, .hi = b });
                    }
                },
                .byte => |lo| {
                    const is_range = self.peek() == '-' and
                        self.peekAt(1) != null and self.peekAt(1) != ']' and
                        !self.isBuiltinEscapeAt(self.pos + 1);
                    if (!is_range) {
                        try ranges.append(self.allocator, .{ .lo = lo, .hi = lo });
                        continue;
                    }
                    const dash = self.pos;
                    self.pos += 1; // '-'
                    const hi_item = try self.parseClassItem();
                    switch (hi_item) {
                        .byte => |hi| {
                            if (hi < lo) {
                                return self.fail(
                                    error.InvalidPattern,
                                    "character class range is out of order",
                                    dash,
                                );
                            }
                            try ranges.append(self.allocator, .{ .lo = lo, .hi = hi });
                        },
                        .builtin => |b| {
                            // Unreachable given the lookahead above, but
                            // keep JS legacy behavior if it ever happens:
                            // [a-\d] is 'a', '-', and a digit.
                            try ranges.append(self.allocator, .{ .lo = lo, .hi = lo });
                            try ranges.append(self.allocator, .{ .lo = '-', .hi = '-' });
                            applyBuiltin(&cls, b);
                        },
                        .bytes => return self.fail(
                            error.InvalidPattern,
                            "character class range endpoint must be a single character",
                            dash,
                        ),
                    }
                },
            }
        }
        return self.addClassNode(cls, &ranges);
    }

    /// True if pattern[i..] is `\d`, `\D`, `\w`, `\W`, `\s`, or `\S`.
    fn isBuiltinEscapeAt(self: *const Parser, i: usize) bool {
        if (i + 1 >= self.pattern.len) return false;
        if (self.pattern[i] != '\\') return false;
        return switch (self.pattern[i + 1]) {
            'd', 'D', 'w', 'W', 's', 'S' => true,
            else => false,
        };
    }

    fn parseClassItem(self: *Parser) CompileError!ClassItem {
        const start = self.pos;
        const c = self.pattern[self.pos];
        if (c != '\\') {
            self.pos += 1;
            return .{ .byte = c };
        }
        self.pos += 1; // '\'
        const e = self.peek() orelse return self.fail(
            error.InvalidPattern,
            "trailing backslash at end of pattern",
            start,
        );
        self.pos += 1;
        switch (e) {
            'd' => return .{ .builtin = .digit },
            'D' => return .{ .builtin = .not_digit },
            'w' => return .{ .builtin = .word },
            'W' => return .{ .builtin = .not_word },
            's' => return .{ .builtin = .space },
            'S' => return .{ .builtin = .not_space },
            'b' => return .{ .byte = 0x08 }, // backspace inside a class
            'B' => return .{ .byte = 'B' },
            'n' => return .{ .byte = '\n' },
            'r' => return .{ .byte = '\r' },
            't' => return .{ .byte = '\t' },
            'v' => return .{ .byte = 0x0b },
            'f' => return .{ .byte = 0x0c },
            '0' => {
                if (self.peek()) |next| {
                    if (isDigit(next)) {
                        return self.fail(
                            error.Unsupported,
                            "octal escapes are not supported",
                            start,
                        );
                    }
                }
                return .{ .byte = 0 };
            },
            '1'...'9' => return self.fail(
                error.Unsupported,
                "backreferences and octal escapes are not supported",
                start,
            ),
            'p', 'P' => return self.fail(
                error.Unsupported,
                "unicode property escapes are not supported",
                start,
            ),
            'k' => {
                if (self.peek() == '<') {
                    return self.fail(
                        error.Unsupported,
                        "backreferences are not supported",
                        start,
                    );
                }
                return .{ .byte = 'k' };
            },
            'x' => return .{ .byte = try self.parseHexByte(start) },
            'u' => {
                const cp = try self.parseUnicodeCodepoint(start);
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                if (len == 1) return .{ .byte = buf[0] };
                return .{ .bytes = .{ .buf = buf, .len = @intCast(len) } };
            },
            'c' => {
                if (self.peek()) |next| {
                    if (isAlpha(next)) {
                        self.pos += 1;
                        return .{ .byte = swapCase(next) & 0x1f };
                    }
                }
                return .{ .byte = 'c' };
            },
            else => return .{ .byte = e },
        }
    }
};

fn isValidGroupName(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (!isAlpha(first) and first != '_' and first != '$') return false;
    for (name[1..]) |c| {
        if (!isWord(c) and c != '$') return false;
    }
    return true;
}

fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Backtracking matcher (continuation-passing)
// ---------------------------------------------------------------------------

const Cont = struct {
    kind: union(enum) {
        accept,
        node: usize,
        repeat: struct { node: usize, count: u32, start: usize },
    },
    next: ?*const Cont,
};

const Matcher = struct {
    compiled: *const Compiled,
    input: []const u8,
    steps: usize,
    depth: usize = 0,
    exhausted: bool = false,

    fn tick(self: *Matcher) bool {
        if (self.steps == 0) {
            self.exhausted = true;
            return false;
        }
        self.steps -= 1;
        return true;
    }

    fn applyCont(self: *Matcher, cont: ?*const Cont, pos: usize) bool {
        if (!self.tick()) return false;
        const c = cont orelse return true;
        switch (c.kind) {
            .accept => return true,
            .node => |idx| return self.matchNode(idx, pos, c.next),
            .repeat => |frame| {
                if (pos == frame.start) {
                    // Empty iteration: further iterations would also be
                    // empty, so they can pad up to any minimum; proceed
                    // past the repeat instead of looping forever. If the
                    // continuation fails, backtracking still explores
                    // other ways for the child to match.
                    return self.applyCont(c.next, pos);
                }
                return self.matchRepeat(frame.node, frame.count, pos, c.next);
            },
        }
    }

    fn matchNode(self: *Matcher, idx: usize, pos: usize, cont: ?*const Cont) bool {
        if (!self.tick()) return false;
        if (self.depth >= max_match_depth) {
            self.exhausted = true;
            return false;
        }
        self.depth += 1;
        defer self.depth -= 1;

        const flags = self.compiled.flags;
        switch (self.compiled.nodes[idx]) {
            .empty => return self.applyCont(cont, pos),
            .literal => |byte| {
                if (pos < self.input.len and
                    literalEq(self.input[pos], byte, flags.ignore_case))
                {
                    return self.applyCont(cont, pos + 1);
                }
                return false;
            },
            .any_char => {
                if (pos < self.input.len and
                    (flags.dot_all or
                        (self.input[pos] != '\n' and self.input[pos] != '\r')))
                {
                    return self.applyCont(cont, pos + 1);
                }
                return false;
            },
            .class => |class_idx| {
                if (pos < self.input.len and classMatches(
                    self.compiled.classes[class_idx],
                    self.input[pos],
                    flags.ignore_case,
                )) {
                    return self.applyCont(cont, pos + 1);
                }
                return false;
            },
            .anchor_start => {
                const ok = pos == 0 or (flags.multiline and
                    (self.input[pos - 1] == '\n' or self.input[pos - 1] == '\r'));
                return ok and self.applyCont(cont, pos);
            },
            .anchor_end => {
                const ok = pos == self.input.len or (flags.multiline and
                    (self.input[pos] == '\n' or self.input[pos] == '\r'));
                return ok and self.applyCont(cont, pos);
            },
            .word_boundary, .not_word_boundary => |_, tag| {
                const before = pos > 0 and isWord(self.input[pos - 1]);
                const after = pos < self.input.len and isWord(self.input[pos]);
                const boundary = before != after;
                const ok = if (tag == .word_boundary) boundary else !boundary;
                return ok and self.applyCont(cont, pos);
            },
            .seq => |pair| {
                const next = Cont{ .kind = .{ .node = pair.right }, .next = cont };
                return self.matchNode(pair.left, pos, &next);
            },
            .alt => |pair| {
                if (self.matchNode(pair.left, pos, cont)) return true;
                if (self.exhausted) return false;
                return self.matchNode(pair.right, pos, cont);
            },
            .repeat => return self.matchRepeat(idx, 0, pos, cont),
        }
    }

    fn singleByteMatches(self: *const Matcher, node: Node, byte: u8) bool {
        const flags = self.compiled.flags;
        return switch (node) {
            .literal => |b| literalEq(byte, b, flags.ignore_case),
            .any_char => flags.dot_all or (byte != '\n' and byte != '\r'),
            .class => |class_idx| classMatches(
                self.compiled.classes[class_idx],
                byte,
                flags.ignore_case,
            ),
            else => unreachable,
        };
    }

    fn matchRepeat(
        self: *Matcher,
        idx: usize,
        count: u32,
        pos: usize,
        cont: ?*const Cont,
    ) bool {
        if (!self.tick()) return false;
        const rep = self.compiled.nodes[idx].repeat;
        const child = self.compiled.nodes[rep.child];

        // Fast path: repeating a single-byte atom is deterministic, so
        // count the run iteratively and backtrack over its length.
        switch (child) {
            .literal, .any_char, .class => {
                const min_needed: usize = if (rep.min > count) rep.min - count else 0;
                const max_allowed: ?usize = if (rep.max) |m|
                    (if (m > count) m - count else 0)
                else
                    null;
                var run: usize = 0;
                while (pos + run < self.input.len and
                    (max_allowed == null or run < max_allowed.?) and
                    self.singleByteMatches(child, self.input[pos + run]))
                {
                    if (!self.tick()) return false;
                    run += 1;
                }
                if (run < min_needed) return false;
                if (rep.greedy) {
                    var n = run;
                    while (true) {
                        if (self.applyCont(cont, pos + n)) return true;
                        if (self.exhausted or n == min_needed) return false;
                        n -= 1;
                    }
                } else {
                    var n = min_needed;
                    while (true) {
                        if (self.applyCont(cont, pos + n)) return true;
                        if (self.exhausted or n == run) return false;
                        n += 1;
                    }
                }
            },
            else => {},
        }

        const can_more = rep.max == null or count < rep.max.?;
        const must_more = count < rep.min;
        if (rep.greedy) {
            if (can_more) {
                const frame = Cont{
                    .kind = .{ .repeat = .{
                        .node = idx,
                        .count = count + 1,
                        .start = pos,
                    } },
                    .next = cont,
                };
                if (self.matchNode(rep.child, pos, &frame)) return true;
                if (self.exhausted) return false;
            }
            if (!must_more) return self.applyCont(cont, pos);
            return false;
        } else {
            if (!must_more) {
                if (self.applyCont(cont, pos)) return true;
                if (self.exhausted) return false;
            }
            if (can_more) {
                const frame = Cont{
                    .kind = .{ .repeat = .{
                        .node = idx,
                        .count = count + 1,
                        .start = pos,
                    } },
                    .next = cont,
                };
                return self.matchNode(rep.child, pos, &frame);
            }
            return false;
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectMatch(pattern: []const u8, flags: []const u8, input: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const compiled = try compile(arena.allocator(), pattern, flags, &diag);
    try std.testing.expect(compiled.matches(input));
}

fn expectNoMatch(pattern: []const u8, flags: []const u8, input: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const compiled = try compile(arena.allocator(), pattern, flags, &diag);
    try std.testing.expect(!compiled.matches(input));
}

fn expectCompileError(
    pattern: []const u8,
    flags: []const u8,
    expected: CompileError,
    expected_offset: ?usize,
) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    if (compile(arena.allocator(), pattern, flags, &diag)) |_| {
        return error.TestUnexpectedSuccess;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
    try std.testing.expect(diag.message.len > 0);
    if (expected_offset) |offset| {
        try std.testing.expectEqual(offset, diag.offset);
    }
}

test "unanchored search and empty pattern" {
    try expectMatch("css", "", "styles.css");
    try expectMatch("node", "", "xnode:fs");
    try expectNoMatch("css", "", "styles.js");
    try expectMatch("", "", "");
    try expectMatch("", "", "anything");
    try expectNoMatch("a", "", "");
}

test "anchors" {
    try expectMatch("^node:", "", "node:fs");
    try expectNoMatch("^node:", "", "xnode:fs");
    try expectMatch("\\.css$", "", "styles.css");
    try expectNoMatch("\\.css$", "", "styles.css.map");
    try expectMatch("^$", "", "");
    try expectNoMatch("^$", "", "a");
    // JS: without m, $ is only the very end, not before a final newline.
    try expectNoMatch("a$", "", "a\n");
    try expectNoMatch("^b", "", "a\nb");
}

test "scoped package pattern" {
    try expectMatch("^@scope/", "", "@scope/pkg");
    try expectNoMatch("^@scope/", "", "@other/pkg");
    try expectNoMatch("^@scope/", "", "scope/pkg");
    try expectMatch("^@scope/(pkg|other)$", "", "@scope/other");
    try expectNoMatch("^@scope/(pkg|other)$", "", "@scope/third");
}

test "alternation and groups" {
    try expectMatch("^(node:|bun:)", "", "bun:sqlite");
    try expectMatch("^(node:|bun:)", "", "node:fs");
    try expectNoMatch("^(node:|bun:)", "", "deno:fs");
    try expectMatch("a|b|c", "", "xbz");
    try expectMatch("^(?:ab)+$", "", "ababab");
    try expectNoMatch("^(?:ab)+$", "", "aba");
    try expectMatch("^(?<name>node):", "", "node:fs");
    try expectMatch("^a|b$", "", "xb");
    try expectMatch("a|", "", "zzz"); // empty branch matches anywhere
}

test "quantifiers" {
    try expectMatch("^ab*c$", "", "ac");
    try expectMatch("^ab*c$", "", "abbbc");
    try expectNoMatch("^ab+c$", "", "ac");
    try expectMatch("^ab+c$", "", "abc");
    try expectMatch("^ab?c$", "", "ac");
    try expectNoMatch("^ab?c$", "", "abbc");
    try expectMatch("^a{3}$", "", "aaa");
    try expectNoMatch("^a{3}$", "", "aa");
    try expectMatch("^a{2,}$", "", "aaaaa");
    try expectNoMatch("^a{2,}$", "", "a");
    try expectMatch("^a{2,3}$", "", "aaa");
    try expectNoMatch("^a{2,3}$", "", "aaaa");
    try expectMatch("^(ab){2,3}$", "", "ababab");
    try expectNoMatch("^(ab){2,3}$", "", "ab");
    try expectMatch("^a{0}$", "", "");
    // '{' that is not a well-formed quantifier is a literal.
    try expectMatch("^a{$", "", "a{");
    try expectMatch("^a{,3}$", "", "a{,3}");
}

test "lazy quantifiers" {
    try expectMatch("^a+?a$", "", "aaa");
    try expectMatch("^<.+?>$", "", "<a>");
    try expectMatch("^a*?b$", "", "aaab");
    try expectMatch("^a{1,3}?a$", "", "aa");
    try expectMatch("^(ab)+?b$", "", "ababb");
    try expectNoMatch("^a+?b$", "", "aaa");
}

test "character classes" {
    try expectMatch("^[a-z]+$", "", "hello");
    try expectNoMatch("^[a-z]+$", "", "hello1");
    try expectMatch("^[A-Za-z0-9_-]+$", "", "pkg-name_1");
    try expectMatch("^[^0-9]+$", "", "abc");
    try expectNoMatch("^[^0-9]+$", "", "ab1");
    try expectMatch("^[abc]+$", "", "cab");
    try expectMatch("^[\\d]+$", "", "123");
    try expectMatch("^[^\\d]+$", "", "abc");
    try expectMatch("^[\\D]+$", "", "abc");
    try expectMatch("^[a\\-z]+$", "", "a-z");
    try expectMatch("^[-a]+$", "", "-a-");
    try expectMatch("^[a-]+$", "", "a-a");
    try expectMatch("^[\\]]+$", "", "]]");
    try expectNoMatch("[]", "", "a"); // empty class never matches
    try expectMatch("[^]", "", "\n"); // negated empty class matches any byte
    try expectMatch("^[\\b]$", "", "\x08"); // \b in a class is backspace
}

test "builtin escapes and word boundary" {
    try expectMatch("^\\d{3}-\\d{4}$", "", "555-1234");
    try expectNoMatch("^\\d{3}-\\d{4}$", "", "55-1234");
    try expectMatch("^\\w+$", "", "abc_123");
    try expectNoMatch("^\\w+$", "", "abc-123");
    try expectMatch("^\\W+$", "", "-! ");
    try expectMatch("^\\s+$", "", " \t\n");
    try expectMatch("^\\S+$", "", "abc");
    try expectNoMatch("^\\S+$", "", "a b");
    try expectMatch("\\bword\\b", "", "a word here");
    try expectNoMatch("\\bword\\b", "", "swordfish");
    try expectMatch("\\Bord", "", "word");
    try expectNoMatch("\\bord", "", "word");
}

test "escaped metacharacters and simple escapes" {
    try expectMatch("^a\\.b$", "", "a.b");
    try expectNoMatch("^a\\.b$", "", "axb");
    try expectMatch("^\\+\\?\\(\\)\\|\\[\\]\\{\\}\\^\\$\\\\\\/$", "", "+?()|[]{}^$\\/");
    try expectMatch("^a\\nb\\tc\\rd$", "", "a\nb\tc\rd");
    try expectMatch("^\\x41\\u0042$", "", "AB");
    try expectMatch("^\\u{43}$", "", "C");
    // \u encodes UTF-8 literal bytes.
    try expectMatch("^\\u{1F600}$", "", "\xf0\x9f\x98\x80");
    try expectMatch("^\\ud83d\\ude00$", "", "\xf0\x9f\x98\x80");
    try expectMatch("^a\\0b$", "", "a\x00b");
}

test "flags i, m, s" {
    try expectMatch("^NODE:", "i", "node:fs");
    try expectMatch("^node:", "i", "NODE:FS");
    try expectNoMatch("^NODE:", "", "node:fs");
    try expectMatch("^[a-z]+$", "i", "AbC");
    try expectMatch("^[^a]+$", "i", "bcd");
    try expectNoMatch("^[^a]+$", "i", "bAd");
    try expectMatch("^b", "m", "a\nb");
    try expectMatch("a$", "m", "a\nb");
    try expectMatch("^b$", "m", "a\nb\nc");
    try expectMatch("a.b", "s", "a\nb");
    try expectNoMatch("a.b", "", "a\nb");
    try expectMatch("a.b", "", "axb");
}

test "flags g, y, d, u are accepted and ignored" {
    try expectMatch("node", "g", "xnode:fs");
    try expectMatch("node", "y", "xnode:fs"); // stateless search, not sticky
    try expectMatch("^NODE:", "gydiu", "node:fs");
    try expectMatch("^a$", "msi", "A");
}

test "unsupported constructs give diagnostics with offsets" {
    try expectCompileError("a(?=b)", "", error.Unsupported, 1);
    try expectCompileError("a(?!b)", "", error.Unsupported, 1);
    try expectCompileError("(?<=a)b", "", error.Unsupported, 0);
    try expectCompileError("(?<!a)b", "", error.Unsupported, 0);
    try expectCompileError("(a)\\1", "", error.Unsupported, 3);
    try expectCompileError("(?<n>a)\\k<n>", "", error.Unsupported, 7);
    try expectCompileError("\\p{L}", "", error.Unsupported, 0);
    try expectCompileError("\\P{L}", "", error.Unsupported, 0);
    try expectCompileError("[\\p{L}]", "", error.Unsupported, 1);
    try expectCompileError("\\01", "", error.Unsupported, 0); // octal
    try expectCompileError("(?i)a", "", error.Unsupported, 0);
    try expectCompileError("a", "v", error.Unsupported, 0);
}

test "invalid patterns give diagnostics with offsets" {
    try expectCompileError("(abc", "", error.InvalidPattern, 0);
    try expectCompileError("[abc", "", error.InvalidPattern, 0);
    try expectCompileError("a)", "", error.InvalidPattern, 1);
    try expectCompileError("*abc", "", error.InvalidPattern, 0);
    try expectCompileError("+abc", "", error.InvalidPattern, 0);
    try expectCompileError("?abc", "", error.InvalidPattern, 0);
    try expectCompileError("{2}abc", "", error.InvalidPattern, 0);
    try expectCompileError("a**", "", error.InvalidPattern, 2);
    try expectCompileError("a{3,2}", "", error.InvalidPattern, 1);
    try expectCompileError("[z-a]", "", error.InvalidPattern, 2);
    try expectCompileError("abc\\", "", error.InvalidPattern, 3);
    try expectCompileError("\\xZZ", "", error.InvalidPattern, 0);
    try expectCompileError("\\u12", "", error.InvalidPattern, 0);
    try expectCompileError("\\u{110000}", "", error.InvalidPattern, 0);
    try expectCompileError("\\ud800", "", error.InvalidPattern, 0);
    try expectCompileError("(?<>a)", "", error.InvalidPattern, 0);
    try expectCompileError("a", "q", error.InvalidPattern, 0);
    try expectCompileError("a", "iq", error.InvalidPattern, 1);
    try expectCompileError("a", "ii", error.InvalidPattern, 1);
}

test "empty-matching repeats terminate" {
    try expectMatch("^(a*)*b$", "", "aaab");
    try expectNoMatch("^(a*)*b$", "", "aaa");
    try expectMatch("^(a?){2}$", "", "");
    try expectMatch("^(?:)*$", "", "");
    try expectMatch("^()*a$", "", "a");
}

test "step budget stops pathological backtracking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    var compiled = try compile(arena.allocator(), "^(a+)+$", "", &diag);
    try std.testing.expect(compiled.matches("aaaaaaaaaaaaaaaaaaaa"));
    // Exponential without a budget; must terminate with false.
    try std.testing.expect(!compiled.matches("aaaaaaaaaaaaaaaaaaaaaaaaaaaa!"));
    compiled.step_budget = 10;
    try std.testing.expect(!compiled.matches("aaaaaaaaaaaaaaaaaaaa"));
}

test "deinit frees with a non-arena allocator" {
    var diag: Diagnostic = .{};
    var compiled = try compile(
        std.testing.allocator,
        "^@scope/[a-z]+\\.css$",
        "i",
        &diag,
    );
    defer compiled.deinit();
    try std.testing.expect(compiled.matches("@SCOPE/pkg.CSS"));
    try std.testing.expectEqualStrings("^@scope/[a-z]+\\.css$", compiled.pattern);
    try std.testing.expectEqualStrings("i", compiled.flags_str);
    try std.testing.expect(compiled.flags.ignore_case);

    // Error path must not leak either.
    try std.testing.expectError(
        error.InvalidPattern,
        compile(std.testing.allocator, "[abc", "", &diag),
    );
}
