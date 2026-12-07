//! Minification beyond yuku codegen's whitespace/literal
//! shortening: identifier mangling support, provably-safe
//! compress transforms, and CSS minification.
//!
//! Included compress transforms (each semantics-preserving by
//! construction, correctness over size):
//! - drop expression statements whose expression cannot throw
//!   or observe anything (literals, `void <literal>`, unary
//!   `!`/`~`/`typeof` of a literal, template without
//!   substitutions, function/class expressions without
//!   heritage/decorators/static blocks);
//! - `if (c) return a; else return b;` and the throw form
//!   become `return c ? a : b;` (only when both branches are
//!   exactly that statement, optionally block-wrapped);
//! - `if (c) expr; else expr;` becomes `c ? expr : expr;`
//!   and `if (c) expr;` becomes `c && expr;` (expression
//!   statements only, no declarations);
//! - adjacent `var`/`let`/`const` declarations of the same
//!   kind in one statement list merge into one declaration
//!   (declarator order and evaluation order unchanged);
//!
//! Excluded on purpose: dead-branch elimination beyond the
//! define fold that already runs, sequence folding of
//! arbitrary statements, property mangling, `eval`/`with`
//! scope transforms, and anything that needs flow analysis.
//! When in doubt the transform does not fire.

const std = @import("std");
const parser = @import("parser");
const ast = parser.ast;

const Allocator = std.mem.Allocator;
const NodeIndex = ast.NodeIndex;

// ---------------------------------------------------------------------
// Short names
// ---------------------------------------------------------------------

/// First-character alphabet for generated names. `$`/`_` come
/// last so common names stay plain letters.
const first_chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ$_";
/// Subsequent characters add digits.
const rest_chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ$_0123456789";

/// Reserved words that can never be a generated binding name.
/// Contextual keywords (`async`, `of`, `get`, `set`, `as`,
/// `from`, `target`, `accessor`) are legal binding names
/// and are allowed; `eval`/`arguments` are excluded because
/// declaring them is a SyntaxError in strict mode (modules).
const reserved_words = [_][]const u8{
    "break",      "case",     "catch",     "class",     "const",
    "continue",   "debugger", "default",   "delete",    "do",
    "else",       "export",   "extends",   "false",     "finally",
    "for",        "function", "if",        "import",    "in",
    "instanceof", "new",      "null",      "return",    "super",
    "switch",     "this",     "throw",     "true",      "try",
    "typeof",     "var",      "void",      "while",     "with",
    "yield",      "let",      "static",    "enum",      "await",
    "implements", "package",  "protected", "interface", "private",
    "public",     "eval",     "arguments",
};

pub fn isReserved(name: []const u8) bool {
    for (reserved_words) |word| {
        if (std.mem.eql(u8, name, word)) return true;
    }
    return false;
}

/// Length of the `index`-th generated name.
pub fn shortNameLen(index: usize) usize {
    var remaining = index;
    var len: usize = 1;
    var count: usize = first_chars.len;
    while (remaining >= count) {
        remaining -= count;
        len += 1;
        count = first_chars.len;
        for (1..len) |_| count *= rest_chars.len;
    }
    return len;
}

fn writeShortName(index: usize, out: []u8) void {
    var remaining = index;
    var len: usize = 1;
    var count: usize = first_chars.len;
    while (remaining >= count) {
        remaining -= count;
        len += 1;
        count = first_chars.len;
        for (1..len) |_| count *= rest_chars.len;
    }
    var value = remaining;
    var pos = len;
    while (pos > 1) {
        pos -= 1;
        out[pos] = rest_chars[value % rest_chars.len];
        value /= rest_chars.len;
    }
    out[0] = first_chars[value % first_chars.len];
}

/// The `index`-th generated name in length-then-alphabet
/// order: 54 one-char names, then two-char, and so on.
/// Reserved words are not skipped here; callers check
/// `isReserved` (only multi-char names can collide).
pub fn shortName(allocator: Allocator, index: usize) Allocator.Error![]const u8 {
    const name = try allocator.alloc(u8, shortNameLen(index));
    writeShortName(index, name);
    return name;
}

/// `shortName` into a caller buffer (no allocation, for
/// candidate probing); null when the name does not fit.
pub fn shortNameBuf(index: usize, buf: []u8) ?[]const u8 {
    const len = shortNameLen(index);
    if (len > buf.len) return null;
    writeShortName(index, buf[0..len]);
    return buf[0..len];
}

/// Inverse of `shortName`: the index of `name` in the
/// generated sequence, or null when `name` can never be
/// generated (bad characters, or longer than 7 — reaching
/// an 8-char candidate would take trillions of bindings).
/// Lets mangling work in index space instead of allocating
/// and hashing every probed candidate string.
const first_char_pos = blk: {
    @setEvalBranchQuota(10000);
    var table: [256]i16 = @splat(-1);
    for (first_chars, 0..) |c, i| table[c] = @intCast(i);
    break :blk table;
};
const rest_char_pos = blk: {
    @setEvalBranchQuota(10000);
    var table: [256]i16 = @splat(-1);
    for (rest_chars, 0..) |c, i| table[c] = @intCast(i);
    break :blk table;
};

pub fn shortNameIndex(name: []const u8) ?usize {
    if (name.len == 0 or name.len > 7) return null;
    const first_pos = first_char_pos[name[0]];
    if (first_pos < 0) return null;
    var within: usize = @intCast(first_pos);
    for (name[1..]) |c| {
        const pos = rest_char_pos[c];
        if (pos < 0) return null;
        within = within * rest_chars.len + @as(usize, @intCast(pos));
    }
    var base: usize = 0;
    var count: usize = first_chars.len;
    for (1..name.len) |_| {
        base += count;
        count *= rest_chars.len;
    }
    return base + within;
}

/// Whether the `index`-th generated name is safe for a JSX
/// component binding (first character not lowercase, so it
/// cannot read as an intrinsic tag).
pub fn shortNameJsxSafe(index: usize) bool {
    var buf: [8]u8 = undefined;
    const name = shortNameBuf(index, &buf) orelse return true;
    return !(name[0] >= 'a' and name[0] <= 'z');
}

/// Sorted indices of reserved words in the generated
/// sequence (words that can never be generated, like
/// `instanceof`, are absent).
const reserved_indices = blk: {
    @setEvalBranchQuota(10000);
    var indices: [reserved_words.len]usize = undefined;
    var count: usize = 0;
    for (reserved_words) |word| {
        if (shortNameIndex(word)) |index| {
            indices[count] = index;
            count += 1;
        }
    }
    // Insertion sort at comptime; count is tiny.
    var i: usize = 1;
    while (i < count) : (i += 1) {
        var j = i;
        while (j > 0 and indices[j - 1] > indices[j]) : (j -= 1) {
            const tmp = indices[j - 1];
            indices[j - 1] = indices[j];
            indices[j] = tmp;
        }
    }
    break :blk indices[0..count].*;
};

pub fn isReservedIndex(index: usize) bool {
    return std.sort.binarySearch(
        usize,
        &reserved_indices,
        index,
        struct {
            fn order(a: usize, b: usize) std.math.Order {
                return std.math.order(a, b);
            }
        }.order,
    ) != null;
}

test "short name index inverts shortName" {
    const allocator = std.testing.allocator;
    for ([_]usize{ 0, 25, 26, 53, 54, 100, 3509, 3510, 100_000, 224_693 }) |index| {
        const name = try shortName(allocator, index);
        defer allocator.free(name);
        try std.testing.expectEqual(index, shortNameIndex(name).?);
        try std.testing.expectEqual(name.len, shortNameLen(index));
        var buf: [8]u8 = undefined;
        try std.testing.expectEqualStrings(name, shortNameBuf(index, &buf).?);
    }
    try std.testing.expectEqual(@as(?usize, null), shortNameIndex(""));
    try std.testing.expectEqual(@as(?usize, null), shortNameIndex("1abc"));
    try std.testing.expectEqual(@as(?usize, null), shortNameIndex("abcdefgh"));
    try std.testing.expect(isReservedIndex(shortNameIndex("do").?));
    try std.testing.expect(isReservedIndex(shortNameIndex("eval").?));
    try std.testing.expect(!isReservedIndex(shortNameIndex("abc").?));
    try std.testing.expect(!shortNameJsxSafe(shortNameIndex("abc").?));
    try std.testing.expect(shortNameJsxSafe(shortNameIndex("Abc").?));
}

// ---------------------------------------------------------------------
// Compress
// ---------------------------------------------------------------------

/// Expression that cannot throw, run user code, or observe
/// state when evaluated and discarded. Deliberately stricter
/// than tree-shaking purity: identifier reads can hit the TDZ,
/// binary operators can throw on conversion, member access
/// can run getters, so none of those qualify.
fn isInertExpression(tree: *ast.Tree, expr: NodeIndex, depth: usize) bool {
    if (depth > 64) return false;
    return switch (tree.data(expr)) {
        .string_literal,
        .numeric_literal,
        .bigint_literal,
        .boolean_literal,
        .null_literal,
        .regexp_literal,
        => true,
        .template_literal => |template| template.expressions.len == 0,
        .unary_expression => |unary| switch (unary.operator) {
            .logical_not, .bitwise_not, .typeof, .void, .negate, .positive => isInertExpression(tree, unary.argument, depth + 1),
            .delete => false,
        },
        .function => |func| func.type == .function_expression,
        .arrow_function_expression => true,
        .class => |class| class.type == .class_expression and
            class.decorators.len == 0 and class.super_class == .null and
            classBodyInert(tree, class.body),
        .parenthesized_expression => |paren| isInertExpression(tree, paren.expression, depth + 1),
        else => false,
    };
}

fn classBodyInert(tree: *ast.Tree, body_node: NodeIndex) bool {
    const body = switch (tree.data(body_node)) {
        .class_body => |b| b,
        else => return false,
    };
    for (tree.extra(body.body)) |member| {
        switch (tree.data(member)) {
            .static_block => return false,
            .method_definition => |method| {
                if (method.decorators.len != 0 or method.computed) return false;
            },
            .property_definition => |property| {
                if (property.decorators.len != 0 or property.computed) return false;
                // Static initializers evaluate at definition.
                if (property.static and property.value != .null) return false;
            },
            else => {},
        }
    }
    return true;
}

/// Unwrap a block holding exactly one statement.
fn singleStatement(tree: *ast.Tree, stmt: NodeIndex) NodeIndex {
    return switch (tree.data(stmt)) {
        .block_statement => |block| if (block.body.len == 1)
            tree.extra(block.body)[0]
        else
            stmt,
        else => stmt,
    };
}

fn voidZero(tree: *ast.Tree, span: ast.Span) Allocator.Error!NodeIndex {
    const zero = try tree.addNode(.{ .numeric_literal = .{
        .kind = .decimal,
        .raw = try tree.addString("0"),
    } }, span);
    return tree.addNode(.{ .unary_expression = .{
        .argument = zero,
        .operator = .void,
    } }, span);
}

/// `if` with matching branch shapes becomes a conditional /
/// logical expression statement, or a conditional return /
/// throw. Anything else is left alone.
fn compressIf(tree: *ast.Tree, index: NodeIndex) Allocator.Error!void {
    const stmt = tree.data(index).if_statement;
    const consequent = singleStatement(tree, stmt.consequent);
    const span = tree.span(index);
    if (stmt.alternate == .null) {
        if (tree.data(consequent) == .expression_statement) {
            const expr = tree.data(consequent).expression_statement.expression;
            const logical = try tree.addNode(.{ .logical_expression = .{
                .left = stmt.@"test",
                .right = expr,
                .operator = .@"and",
            } }, span);
            tree.setData(index, .{ .expression_statement = .{ .expression = logical } });
        }
        return;
    }
    const alternate = singleStatement(tree, stmt.alternate);
    const cons_data = tree.data(consequent);
    const alt_data = tree.data(alternate);
    if (cons_data == .return_statement and alt_data == .return_statement) {
        const cons_arg = if (cons_data.return_statement.argument == .null)
            try voidZero(tree, span)
        else
            cons_data.return_statement.argument;
        const alt_arg = if (alt_data.return_statement.argument == .null)
            try voidZero(tree, span)
        else
            alt_data.return_statement.argument;
        const conditional = try tree.addNode(.{ .conditional_expression = .{
            .@"test" = stmt.@"test",
            .consequent = cons_arg,
            .alternate = alt_arg,
        } }, span);
        tree.setData(index, .{ .return_statement = .{ .argument = conditional } });
    } else if (cons_data == .throw_statement and alt_data == .throw_statement) {
        const conditional = try tree.addNode(.{ .conditional_expression = .{
            .@"test" = stmt.@"test",
            .consequent = cons_data.throw_statement.argument,
            .alternate = alt_data.throw_statement.argument,
        } }, span);
        tree.setData(index, .{ .throw_statement = .{ .argument = conditional } });
    } else if (cons_data == .expression_statement and
        alt_data == .expression_statement)
    {
        const conditional = try tree.addNode(.{ .conditional_expression = .{
            .@"test" = stmt.@"test",
            .consequent = cons_data.expression_statement.expression,
            .alternate = alt_data.expression_statement.expression,
        } }, span);
        tree.setData(index, .{ .expression_statement = .{ .expression = conditional } });
    }
}

/// One statement list: drop empty/inert statements and merge
/// adjacent same-kind variable declarations. Returns the new
/// list, or null when unchanged. Directives are never dropped
/// (they are not expression statements).
fn compressStatementList(
    allocator: Allocator,
    tree: *ast.Tree,
    body: []const NodeIndex,
) Allocator.Error!?[]const NodeIndex {
    var out: std.ArrayList(NodeIndex) = .empty;
    try out.ensureTotalCapacity(allocator, body.len);
    var changed = false;
    // A run of merged declarations accumulates declarators
    // here and writes back once at the end of the run;
    // copying the growing list into the tree per merge made
    // long declaration runs quadratic.
    const Pending = struct {
        node: ?NodeIndex = null,
        declarators: std.ArrayList(NodeIndex) = .empty,
        // Declarators already in the run. A statement list
        // can be visited twice when define folding rewrites
        // an if node into a block sharing the else body;
        // without this, the second visit re-appends the
        // merged declarators.
        seen: std.AutoHashMap(NodeIndex, void) = undefined,
        seen_init: bool = false,

        fn appendDeclarators(
            self: *@This(),
            allocator_: Allocator,
            items: []const NodeIndex,
        ) Allocator.Error!void {
            if (!self.seen_init) {
                self.seen = std.AutoHashMap(NodeIndex, void).init(allocator_);
                self.seen_init = true;
            }
            for (items) |item| {
                if (self.seen.contains(item)) continue;
                try self.seen.put(item, {});
                try self.declarators.append(allocator_, item);
            }
        }

        fn flush(self: *@This(), tree_: *ast.Tree) Allocator.Error!void {
            const node = self.node orelse return;
            var merged = tree_.data(node).variable_declaration;
            merged.declarators = try tree_.addExtra(self.declarators.items);
            tree_.setData(node, .{ .variable_declaration = merged });
            self.node = null;
            self.declarators.clearRetainingCapacity();
            if (self.seen_init) self.seen.clearRetainingCapacity();
        }
    };
    var pending: Pending = .{};
    for (body) |stmt| {
        switch (tree.data(stmt)) {
            .empty_statement => {
                changed = true;
                continue;
            },
            .expression_statement => |expr| {
                if (isInertExpression(tree, expr.expression, 0)) {
                    changed = true;
                    continue;
                }
            },
            .variable_declaration => |decl| {
                if (decl.kind != .using and decl.kind != .await_using and
                    !decl.declare and out.items.len > 0)
                {
                    const prev = out.items[out.items.len - 1];
                    if (tree.data(prev) == .variable_declaration) {
                        const prev_decl = tree.data(prev).variable_declaration;
                        if (prev_decl.kind == decl.kind and !prev_decl.declare) {
                            if (pending.node == null) {
                                pending.node = prev;
                                try pending.appendDeclarators(
                                    allocator,
                                    tree.extra(prev_decl.declarators),
                                );
                            }
                            try pending.appendDeclarators(
                                allocator,
                                tree.extra(decl.declarators),
                            );
                            changed = true;
                            continue;
                        }
                    }
                }
            },
            else => {},
        }
        try pending.flush(tree);
        try out.append(allocator, stmt);
    }
    try pending.flush(tree);
    return if (changed) out.items else null;
}

/// Apply the compress transforms to a whole module tree.
pub fn compress(
    allocator: Allocator,
    tree: *ast.Tree,
) Allocator.Error!void {
    // Snapshot: transforms append nodes, which need no visit.
    const count = tree.nodes.len;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const index: NodeIndex = @fromBackingInt(@intCast(i));
        switch (tree.data(index)) {
            .if_statement => try compressIf(tree, index),
            .expression_statement => |expr| {
                if (isInertExpression(tree, expr.expression, 0)) {
                    tree.setData(index, .{ .empty_statement = .{} });
                }
            },
            .program => |program| {
                if (try compressStatementList(
                    allocator,
                    tree,
                    tree.extra(program.body),
                )) |body| {
                    var updated = program;
                    updated.body = try tree.addExtra(body);
                    tree.setData(index, .{ .program = updated });
                }
            },
            .block_statement => |block| {
                if (try compressStatementList(
                    allocator,
                    tree,
                    tree.extra(block.body),
                )) |body| {
                    var updated = block;
                    updated.body = try tree.addExtra(body);
                    tree.setData(index, .{ .block_statement = updated });
                }
            },
            .switch_case => |case| {
                if (try compressStatementList(
                    allocator,
                    tree,
                    tree.extra(case.consequent),
                )) |body| {
                    var updated = case;
                    updated.consequent = try tree.addExtra(body);
                    tree.setData(index, .{ .switch_case = updated });
                }
            },
            else => {},
        }
    }
}
