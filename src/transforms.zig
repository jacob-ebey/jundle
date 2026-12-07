//! AST transforms ported from jundle-js: define replacement with
//! constant folding (`define.ts`), TypeScript type erasure
//! (`strip-types.ts`), and JSX to the React automatic runtime
//! (`graph-builder.ts`, via estree-util-build-jsx semantics).
//!
//! All three mutate a yuku tree in place. `applyDefines` runs its
//! own semantic analysis when a define root or foldable global
//! might be shadowed (see `needsSemanticAnalysis`), so define
//! matching and constant folding never touch shadowed locals;
//! callers still analyze after transforming for linking.
//!
//! Failures carry diagnostics: on error the transform appends a
//! `Diagnostic` (message + span + optional help) to
//! `tree.diagnostics`; the caller adds the file path and renders
//! line/column with `formatDiagnostic`.

const std = @import("std");
const parser = @import("parser");
const ast = parser.ast;
const traverser = parser.traverser;
const transform_walk = traverser.transform;

const Allocator = std.mem.Allocator;

/// A transform failure: what went wrong and where. The span is a
/// byte range into `tree.source`; the caller supplies the path.
pub const Diagnostic = ast.Diagnostic;

pub const TransformError = Allocator.Error || error{TransformFailed};

/// 1-based line and column (in bytes) of a span's start.
pub fn lineCol(source: []const u8, span: ast.Span) struct { line: u32, column: u32 } {
    var line: u32 = 1;
    var line_start: usize = 0;
    const end = @min(span.start, source.len);
    for (source[0..end], 0..) |c, i| {
        if (c == '\n') {
            line += 1;
            line_start = i + 1;
        }
    }
    return .{ .line = line, .column = @intCast(end - line_start + 1) };
}

/// Render `path:line:column: message` plus help, for host errors.
pub fn formatDiagnostic(
    allocator: Allocator,
    path: []const u8,
    source: []const u8,
    diag: Diagnostic,
) Allocator.Error![]const u8 {
    const pos = lineCol(source, diag.span);
    if (diag.help) |help| {
        return std.fmt.allocPrint(allocator, "{s}:{d}:{d}: {s}\n  help: {s}", .{
            path, pos.line, pos.column, diag.message, help,
        });
    }
    return std.fmt.allocPrint(allocator, "{s}:{d}:{d}: {s}", .{
        path, pos.line, pos.column, diag.message,
    });
}

fn fail(tree: *ast.Tree, message: []const u8, span: ast.Span, help: ?[]const u8) Allocator.Error!void {
    try tree.addDiagnostic(.{ .message = message, .span = span, .help = help });
}
const NodeIndex = ast.NodeIndex;
const IndexRange = ast.IndexRange;

// ---------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------

/// Nodes to delete from child lists, and nodes to replace in a child
/// list by splicing another list in their place (top-level `if`
/// block splicing). The transform traverser cannot edit the parent
/// list a node sits in, so removals are recorded during the walk and
/// applied by `applyEdits` afterwards.
const Edits = struct {
    removed: std.AutoHashMap(NodeIndex, void),
    splices: std.AutoHashMap(NodeIndex, IndexRange),

    fn init(allocator: Allocator) Edits {
        return .{
            .removed = std.AutoHashMap(NodeIndex, void).init(allocator),
            .splices = std.AutoHashMap(NodeIndex, IndexRange).init(allocator),
        };
    }

    fn isEmpty(self: *const Edits) bool {
        return self.removed.count() == 0 and self.splices.count() == 0;
    }
};

/// Rewrite every child list / child slot in the tree applying the
/// recorded removals and splices. A removed node in a single-child
/// slot becomes `.null` (only valid for optional slots; removals in
/// this file only target list members or optional slots).
fn applyEdits(tree: *ast.Tree, edits: *const Edits) Allocator.Error!void {
    if (edits.isEmpty()) return;
    const allocator = tree.allocator();
    const count = tree.nodes.len;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const index: NodeIndex = @fromBackingInt(@intCast(i));
        if (edits.removed.contains(index) or edits.splices.contains(index)) continue;
        var data = tree.data(index);
        var changed = false;
        switch (data) {
            inline else => |*payload| {
                const T = @TypeOf(payload.*);
                if (@typeInfo(T) == .@"struct") {
                    const info = @typeInfo(T).@"struct";
                    inline for (info.field_names, info.field_types) |name, Field| {
                        if (Field == NodeIndex) {
                            const child = @field(payload, name);
                            if (child != .null and edits.removed.contains(child)) {
                                @field(payload, name) = .null;
                                changed = true;
                            }
                        } else if (Field == IndexRange) {
                            const range = @field(payload, name);
                            var needs = false;
                            for (tree.extra(range)) |child| {
                                if (edits.removed.contains(child) or
                                    edits.splices.contains(child))
                                {
                                    needs = true;
                                    break;
                                }
                            }
                            if (needs) {
                                var list: std.ArrayList(NodeIndex) = .empty;
                                for (tree.extra(range)) |child| {
                                    if (edits.removed.contains(child)) continue;
                                    if (edits.splices.get(child)) |splice| {
                                        for (tree.extra(splice)) |inner| {
                                            if (!edits.removed.contains(inner)) {
                                                try list.append(allocator, inner);
                                            }
                                        }
                                    } else {
                                        try list.append(allocator, child);
                                    }
                                }
                                @field(payload, name) = try tree.addExtra(list.items);
                                changed = true;
                            }
                        }
                    }
                }
            },
        }
        if (changed) tree.setData(index, data);
    }
}

/// Deep-copy a subtree from another tree into `tree`.
fn cloneSubtree(tree: *ast.Tree, src: *const ast.Tree, index: NodeIndex) Allocator.Error!NodeIndex {
    var data = src.data(index);
    switch (data) {
        inline else => |*payload| {
            const T = @TypeOf(payload.*);
            if (@typeInfo(T) == .@"struct") {
                const info = @typeInfo(T).@"struct";
                inline for (info.field_names, info.field_types) |name, Field| {
                    if (Field == NodeIndex) {
                        const child = @field(payload, name);
                        if (child != .null) {
                            @field(payload, name) = try cloneSubtree(tree, src, child);
                        }
                    } else if (Field == IndexRange) {
                        const range = @field(payload, name);
                        var list: std.ArrayList(NodeIndex) = .empty;
                        for (src.extra(range)) |child| {
                            try list.append(tree.allocator(), if (child == .null)
                                .null
                            else
                                try cloneSubtree(tree, src, child));
                        }
                        @field(payload, name) = try tree.addExtra(list.items);
                    } else if (Field == ast.String) {
                        @field(payload, name) = try tree.addString(src.string(@field(payload, name)));
                    }
                }
            }
        },
    }
    return tree.addNode(data, src.span(index));
}

/// Replace the node at `index` with a copy of the node at `other`
/// (same tree). Children are shared, not cloned.
fn replaceWith(tree: *ast.Tree, index: NodeIndex, other: NodeIndex) void {
    tree.setData(index, tree.data(other));
    tree.setSpan(index, tree.span(other));
}

fn identRef(tree: *ast.Tree, name: []const u8, span: ast.Span) Allocator.Error!NodeIndex {
    return tree.addNode(.{ .identifier_reference = .{ .name = try tree.addString(name) } }, span);
}

fn identName(tree: *ast.Tree, name: []const u8, span: ast.Span) Allocator.Error!NodeIndex {
    return tree.addNode(.{ .identifier_name = .{ .name = try tree.addString(name) } }, span);
}

fn stringLiteral(tree: *ast.Tree, value: []const u8, span: ast.Span) Allocator.Error!NodeIndex {
    return tree.addNode(.{ .string_literal = .{ .value = try tree.addString(value) } }, span);
}

fn isIdentifierName(name: []const u8) bool {
    if (name.len == 0) return false;
    // ASCII fast path; non-ASCII names from JSX are identifier names
    // in practice (the parser accepted them as JSX identifiers).
    for (name, 0..) |c, i| {
        const alpha = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$' or c >= 0x80;
        const digit = c >= '0' and c <= '9';
        if (!alpha and !(digit and i > 0)) return false;
    }
    return true;
}

// ---------------------------------------------------------------------
// Define replacement + constant folding
// ---------------------------------------------------------------------

pub const DefineMap = std.StringHashMap([]const u8);

const ConstValue = union(enum) {
    not_const,
    string: []const u8,
    number: f64,
    boolean: bool,
    null,
    undefined,

    fn truthy(self: ConstValue) bool {
        return switch (self) {
            .not_const => false,
            .string => |s| s.len > 0,
            .number => |n| n != 0 and !std.math.isNan(n),
            .boolean => |b| b,
            .null, .undefined => false,
        };
    }

    fn toNumber(self: ConstValue) f64 {
        return switch (self) {
            .not_const => std.math.nan(f64),
            .string => |s| parseJsNumber(s),
            .number => |n| n,
            .boolean => |b| if (b) 1 else 0,
            .null => 0,
            .undefined => std.math.nan(f64),
        };
    }
};

fn parseJsNumber(s: []const u8) f64 {
    const trimmed = std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
    if (trimmed.len == 0) return 0;
    if (std.mem.eql(u8, trimmed, "Infinity") or std.mem.eql(u8, trimmed, "+Infinity"))
        return std.math.inf(f64);
    if (std.mem.eql(u8, trimmed, "-Infinity")) return -std.math.inf(f64);
    if (trimmed.len > 2 and trimmed[0] == '0' and (trimmed[1] == 'x' or trimmed[1] == 'X')) {
        const v = std.fmt.parseInt(u64, trimmed[2..], 16) catch return std.math.nan(f64);
        return @floatFromInt(v);
    }
    return std.fmt.parseFloat(f64, trimmed) catch std.math.nan(f64);
}

/// JS `String(value)` for the constant types, for `+` folding.
fn constToString(allocator: Allocator, value: ConstValue) Allocator.Error![]const u8 {
    return switch (value) {
        .not_const => "",
        .string => |s| s,
        .boolean => |b| if (b) "true" else "false",
        .null => "null",
        .undefined => "undefined",
        .number => |n| blk: {
            if (std.math.isNan(n)) break :blk "NaN";
            if (std.math.isInf(n)) break :blk if (n > 0) "Infinity" else "-Infinity";
            if (n == 0) break :blk "0";
            // Integral values in the exact-integer range print plainly,
            // matching JS. Other values use Zig's shortest decimal,
            // which can differ from JS exponent formatting at extremes.
            if (n == @trunc(n) and @abs(n) < 1e21) {
                break :blk try std.fmt.allocPrint(allocator, "{d:.0}", .{n});
            }
            break :blk try std.fmt.allocPrint(allocator, "{d}", .{n});
        },
    };
}

fn isGlobalRef(semantic: ?parser.semantic.Semantic, index: NodeIndex) bool {
    const sem = semantic orelse return true;
    // Nodes appended after analysis (define replacements) have no
    // link entry; they are generated, hence unshadowed.
    if (@backingInt(index) >= sem.node_links.len) return true;
    return sem.symbolOf(index) == null;
}

fn constValue(
    tree: *const ast.Tree,
    semantic: ?parser.semantic.Semantic,
    index: NodeIndex,
    depth: u32,
) ConstValue {
    if (index == .null or depth > 512) return .not_const;
    switch (tree.data(index)) {
        .parenthesized_expression => |e| return constValue(tree, semantic, e.expression, depth + 1),
        .string_literal => |lit| return .{ .string = tree.string(lit.value) },
        .numeric_literal => |lit| return .{ .number = lit.value(tree) },
        .boolean_literal => |lit| return .{ .boolean = lit.value },
        .null_literal => return .null,
        .identifier_reference => |id| {
            if (!isGlobalRef(semantic, index)) return .not_const;
            const name = tree.string(id.name);
            if (std.mem.eql(u8, name, "undefined")) return .undefined;
            if (std.mem.eql(u8, name, "NaN")) return .{ .number = std.math.nan(f64) };
            if (std.mem.eql(u8, name, "Infinity")) return .{ .number = std.math.inf(f64) };
            return .not_const;
        },
        .template_literal => |tpl| {
            if (tpl.expressions.len != 0 or tpl.quasis.len == 0) return .not_const;
            const quasi = tree.extra(tpl.quasis)[0];
            const element = tree.data(quasi).template_element;
            if (element.is_cooked_undefined) return .not_const;
            return .{ .string = tree.string(element.cooked) };
        },
        .unary_expression => |e| {
            const arg = constValue(tree, semantic, e.argument, depth + 1);
            if (arg == .not_const) return .not_const;
            return switch (e.operator) {
                .logical_not => .{ .boolean = !arg.truthy() },
                .negate => if (arg == .number) .{ .number = -arg.number } else .not_const,
                .positive => if (arg == .number) arg else .not_const,
                .typeof => .{ .string = switch (arg) {
                    .string => "string",
                    .number => "number",
                    .boolean => "boolean",
                    .null => "object",
                    .undefined => "undefined",
                    .not_const => unreachable,
                } },
                .void => .undefined,
                else => .not_const,
            };
        },
        .binary_expression => |e| {
            const left = constValue(tree, semantic, e.left, depth + 1);
            const right = constValue(tree, semantic, e.right, depth + 1);
            if (left == .not_const or right == .not_const) return .not_const;
            return switch (e.operator) {
                .strict_equal => .{ .boolean = strictEqual(left, right) },
                .strict_not_equal => .{ .boolean = !strictEqual(left, right) },
                .equal => .{ .boolean = looseEqual(left, right) },
                .not_equal => .{ .boolean = !looseEqual(left, right) },
                .less_than, .less_than_or_equal, .greater_than, .greater_than_or_equal => blk: {
                    const cmp = compareConst(left, right);
                    break :blk .{ .boolean = switch (e.operator) {
                        .less_than => cmp == .lt,
                        .less_than_or_equal => cmp == .lt or cmp == .eq,
                        .greater_than => cmp == .gt,
                        .greater_than_or_equal => cmp == .gt or cmp == .eq,
                        else => unreachable,
                    } };
                },
                .add => blk: {
                    if (left == .string or right == .string) {
                        const alloc = @constCast(tree).allocator();
                        const ls = constToString(alloc, left) catch return .not_const;
                        const rs = constToString(alloc, right) catch return .not_const;
                        const joined = std.mem.concat(alloc, u8, &.{ ls, rs }) catch return .not_const;
                        break :blk .{ .string = joined };
                    }
                    if (left == .number and right == .number)
                        break :blk .{ .number = left.number + right.number };
                    break :blk .not_const;
                },
                .subtract, .multiply, .divide, .modulo, .exponent => blk: {
                    if (left != .number or right != .number) break :blk .not_const;
                    break :blk .{ .number = switch (e.operator) {
                        .subtract => left.number - right.number,
                        .multiply => left.number * right.number,
                        .divide => left.number / right.number,
                        .modulo => @rem(left.number, right.number),
                        .exponent => std.math.pow(f64, left.number, right.number),
                        else => unreachable,
                    } };
                },
                else => .not_const,
            };
        },
        .logical_expression => |e| {
            const left = constValue(tree, semantic, e.left, depth + 1);
            if (left == .not_const) return .not_const;
            return switch (e.operator) {
                .@"and" => if (left.truthy()) constValue(tree, semantic, e.right, depth + 1) else left,
                .@"or" => if (left.truthy()) left else constValue(tree, semantic, e.right, depth + 1),
                .nullish_coalescing => if (left == .null or left == .undefined)
                    constValue(tree, semantic, e.right, depth + 1)
                else
                    left,
            };
        },
        .conditional_expression => |e| {
            const test_value = constValue(tree, semantic, e.@"test", depth + 1);
            if (test_value == .not_const) return .not_const;
            return constValue(tree, semantic, if (test_value.truthy()) e.consequent else e.alternate, depth + 1);
        },
        else => return .not_const,
    }
}

fn strictEqual(a: ConstValue, b: ConstValue) bool {
    if (@as(std.meta.Tag(ConstValue), a) != @as(std.meta.Tag(ConstValue), b)) return false;
    return switch (a) {
        .string => std.mem.eql(u8, a.string, b.string),
        .number => a.number == b.number,
        .boolean => a.boolean == b.boolean,
        .null, .undefined, .not_const => true,
    };
}

fn looseEqual(a: ConstValue, b: ConstValue) bool {
    const a_nullish = a == .null or a == .undefined;
    const b_nullish = b == .null or b == .undefined;
    if (a_nullish or b_nullish) return a_nullish and b_nullish;
    if (@as(std.meta.Tag(ConstValue), a) == @as(std.meta.Tag(ConstValue), b))
        return strictEqual(a, b);
    return a.toNumber() == b.toNumber();
}

fn compareConst(a: ConstValue, b: ConstValue) std.math.Order {
    if (a == .string and b == .string) return std.mem.order(u8, a.string, b.string);
    const an = a.toNumber();
    const bn = b.toNumber();
    if (std.math.isNan(an) or std.math.isNan(bn)) return .gt; // all comparisons false; caller maps gt/lt/eq only
    return std.math.order(an, bn);
}

/// Write a constant as a literal node at `index`; false when the
/// value is not representable as one (negative/non-finite numbers),
/// matching jundle-js.
fn writeConstLiteral(tree: *ast.Tree, index: NodeIndex, value: ConstValue) Allocator.Error!bool {
    const span = tree.span(index);
    switch (value) {
        .string => |s| tree.setData(index, .{ .string_literal = .{ .value = try tree.addString(s) } }),
        .boolean => |b| tree.setData(index, .{ .boolean_literal = .{ .value = b } }),
        .null => tree.setData(index, .{ .null_literal = .{} }),
        .undefined => {
            const zero = try tree.addNode(.{ .numeric_literal = .{
                .kind = .decimal,
                .raw = try tree.addString("0"),
            } }, span);
            tree.setData(index, .{ .unary_expression = .{ .argument = zero, .operator = .void } });
        },
        .number => |n| {
            if (!std.math.isFinite(n) or n < 0) return false;
            const raw = try constToString(tree.allocator(), value);
            tree.setData(index, .{ .numeric_literal = .{
                .kind = .decimal,
                .raw = try tree.addString(raw),
            } });
        },
        .not_const => return false,
    }
    return true;
}

const DefineVisitor = struct {
    define: DefineMap,
    /// Null when `needsSemanticAnalysis` proved no candidate name
    /// can be shadowed, so every candidate reference is global.
    semantic: ?parser.semantic.Semantic,
    roots: std.StringHashMap(void),
    /// Parsed replacement trees by replacement source text; the
    /// expression node to clone for each.
    replacements: std.StringHashMap(Replacement),
    edits: Edits,
    changed: bool = false,
    oom: bool = false,

    const Replacement = struct {
        tree: ast.Tree,
        expression: NodeIndex,
    };

    fn dottedName(self: *DefineVisitor, tree: *ast.Tree, index: NodeIndex) Allocator.Error!?[]const u8 {
        switch (tree.data(index)) {
            .identifier_reference => |id| return tree.string(id.name),
            .meta_property => |meta| {
                const meta_name = tree.string(tree.data(meta.meta).identifier_name.name);
                const prop = tree.string(tree.data(meta.property).identifier_name.name);
                return try std.mem.concat(tree.allocator(), u8, &.{ meta_name, ".", prop });
            },
            .member_expression => |member| {
                if (member.computed or member.optional) return null;
                if (tree.data(member.property) != .identifier_name) return null;
                const object = (try self.dottedName(tree, member.object)) orelse return null;
                const prop = tree.string(tree.data(member.property).identifier_name.name);
                return try std.mem.concat(tree.allocator(), u8, &.{ object, ".", prop });
            },
            else => return null,
        }
    }

    fn rootNode(tree: *const ast.Tree, index: NodeIndex) ?NodeIndex {
        var current = index;
        while (true) {
            switch (tree.data(current)) {
                .identifier_reference => return current,
                .meta_property => return current,
                .member_expression => |member| current = member.object,
                else => return null,
            }
        }
    }

    fn rootName(tree: *const ast.Tree, root_node: NodeIndex) []const u8 {
        return switch (tree.data(root_node)) {
            .identifier_reference => |id| tree.string(id.name),
            .meta_property => |meta| tree.string(tree.data(meta.meta).identifier_name.name),
            else => "",
        };
    }

    pub fn enter_node(
        self: *DefineVisitor,
        data: ast.NodeData,
        index: NodeIndex,
        ctx: *transform_walk.Ctx,
    ) Allocator.Error!traverser.Action {
        if (data != .identifier_reference and data != .member_expression) return .proceed;
        const tree = ctx.tree;
        const root_node = rootNode(tree, index) orelse return .proceed;
        const root = rootName(tree, root_node);
        if (!self.roots.contains(root)) return .proceed;
        // Semantic-aware: a locally bound root (parameter, import,
        // declaration) shadows the define and is left alone.
        // import.meta is syntax, never shadowed.
        if (tree.data(root_node) != .meta_property and
            !isGlobalRef(self.semantic, root_node)) return .skip;

        // Not an assignment/update/delete target, and not a binding
        // or export position. Yuku already distinguishes binding and
        // key identifiers by tag, so only reference positions remain.
        if (ctx.path.parent()) |parent| {
            switch (tree.data(parent)) {
                .assignment_expression => |e| if (e.left == index) return .skip,
                .update_expression => return .skip,
                .unary_expression => |e| if (e.operator == .delete) return .skip,
                .export_specifier => return .skip,
                .binding_property => return .skip,
                .assignment_pattern => |e| if (e.left == index) return .skip,
                else => {},
            }
        }

        const name = (try self.dottedName(tree, index)) orelse return .proceed;
        const replacement_source = self.define.get(name) orelse return .proceed;

        const repl = try self.replacement(tree, replacement_source) orelse return .proceed;
        const cloned = try cloneSubtree(tree, &repl.tree, repl.expression);
        replaceWith(tree, index, cloned);

        // `{ process }` shorthand becomes `{ process: <replacement> }`.
        if (ctx.path.parent()) |parent| {
            if (tree.data(parent) == .object_property) {
                var prop = tree.data(parent).object_property;
                if (prop.value == index and prop.shorthand) {
                    prop.shorthand = false;
                    tree.setData(parent, .{ .object_property = prop });
                }
            }
        }
        self.changed = true;
        return .skip;
    }

    fn replacement(
        self: *DefineVisitor,
        tree: *ast.Tree,
        source: []const u8,
    ) Allocator.Error!?Replacement {
        if (self.replacements.get(source)) |cached| return cached;
        const allocator = tree.allocator();
        const wrapped = try std.mem.concat(allocator, u8, &.{ "export default (", source, ");" });
        // The parsed tree's arena is backed by the target tree's
        // arena, so it shares the target's lifetime and is not
        // deinitialized separately.
        var parsed = try parser.parse(allocator, wrapped, .{
            .lang = .js,
            .source_type = .module,
            .preserve_parens = false,
            .comments = .none,
        });
        const program = parsed.data(parsed.root).program;
        if (program.body.len == 0) return null;
        const stmt = parsed.extra(program.body)[0];
        if (parsed.data(stmt) != .export_default_declaration) return null;
        var expression = parsed.data(stmt).export_default_declaration.declaration;
        while (parsed.data(expression) == .parenthesized_expression) {
            expression = parsed.data(expression).parenthesized_expression.expression;
        }
        const result: Replacement = .{ .tree = parsed, .expression = expression };
        try self.replacements.put(source, result);
        return result;
    }

    pub fn exit_node(
        self: *DefineVisitor,
        data: ast.NodeData,
        index: NodeIndex,
        ctx: *transform_walk.Ctx,
    ) void {
        self.exitImpl(data, index, ctx) catch {
            self.oom = true;
        };
    }

    fn exitImpl(
        self: *DefineVisitor,
        data: ast.NodeData,
        index: NodeIndex,
        ctx: *transform_walk.Ctx,
    ) Allocator.Error!void {
        const tree = ctx.tree;
        switch (data) {
            .if_statement => |stmt| {
                const test_value = constValue(tree, self.semantic, stmt.@"test", 0);
                if (test_value == .not_const) return;
                const branch = if (test_value.truthy()) stmt.consequent else stmt.alternate;
                self.changed = true;
                if (branch == .null) {
                    tree.setData(index, .{ .empty_statement = .{} });
                    return;
                }
                // Splice a top-level taken block into the program
                // body so its statements convert as top-level
                // statements (the NODE_ENV entry pattern), unless
                // lexical declarations would change scope.
                const parent = ctx.path.parent();
                if (tree.data(branch) == .block_statement and parent != null and
                    tree.data(parent.?) == .program)
                {
                    const body = tree.data(branch).block_statement.body;
                    var spliceable = true;
                    for (tree.extra(body)) |inner| {
                        switch (tree.data(inner)) {
                            .class => spliceable = false,
                            .function => |f| if (f.type == .function_declaration) {
                                spliceable = false;
                            },
                            .variable_declaration => |decl| if (decl.kind != .@"var") {
                                spliceable = false;
                            },
                            else => {},
                        }
                    }
                    if (spliceable) {
                        if (body.len == 0) {
                            tree.setData(index, .{ .empty_statement = .{} });
                        } else {
                            try self.edits.splices.put(index, body);
                            tree.setData(index, .{ .empty_statement = .{} });
                        }
                        return;
                    }
                }
                replaceWith(tree, index, branch);
            },
            .conditional_expression => |expr| {
                const test_value = constValue(tree, self.semantic, expr.@"test", 0);
                if (test_value == .not_const) return;
                replaceWith(tree, index, if (test_value.truthy()) expr.consequent else expr.alternate);
                self.changed = true;
            },
            .logical_expression => |expr| {
                const left = constValue(tree, self.semantic, expr.left, 0);
                if (left == .not_const) return;
                self.changed = true;
                switch (expr.operator) {
                    .@"and" => if (left.truthy()) {
                        replaceWith(tree, index, expr.right);
                    } else if (!try writeConstLiteral(tree, index, left)) {
                        replaceWith(tree, index, expr.left);
                    },
                    .@"or" => if (!left.truthy()) {
                        replaceWith(tree, index, expr.right);
                    } else if (!try writeConstLiteral(tree, index, left)) {
                        replaceWith(tree, index, expr.left);
                    },
                    .nullish_coalescing => if (left == .null or left == .undefined) {
                        replaceWith(tree, index, expr.right);
                    } else if (!try writeConstLiteral(tree, index, left)) {
                        replaceWith(tree, index, expr.left);
                    },
                }
            },
            .binary_expression, .unary_expression => {
                if (data == .unary_expression and data.unary_expression.operator == .void) return;
                const value = constValue(tree, self.semantic, index, 0);
                if (value == .not_const) return;
                if (try writeConstLiteral(tree, index, value)) self.changed = true;
            },
            else => {},
        }
    }
};

/// Record `name` in `mask` if it is a candidate; returns whether
/// that makes some candidate both referenced and declared.
fn markCandidate(
    candidates: []const []const u8,
    name: []const u8,
    mask: *u64,
    other: u64,
) bool {
    for (candidates, 0..) |candidate, i| {
        if (!std.mem.eql(u8, candidate, name)) continue;
        mask.* |= @as(u64, 1) << @intCast(i);
        return mask.* & other != 0;
    }
    return false;
}

/// The name a declaration node declares without a
/// `binding_identifier`: an enum member (`enum E { process = 1 }`,
/// quoted names included), an `export as namespace N` name, or a
/// qualified namespace part (`namespace A.process {}`). These are
/// exactly the declarations the semantic binder creates symbols
/// for besides `binding_identifier`s.
fn declaredName(tree: *const ast.Tree, index: NodeIndex) ?[]const u8 {
    if (index == .null) return null;
    return switch (tree.data(index)) {
        .identifier_name => |id| tree.string(id.name),
        .string_literal => |lit| tree.string(lit.value),
        .template_literal => |tpl| blk: {
            if (tpl.expressions.len != 0 or tpl.quasis.len != 1) break :blk null;
            const quasi = tree.data(tree.extra(tpl.quasis)[0]).template_element;
            if (quasi.is_cooked_undefined) break :blk null;
            break :blk tree.string(quasi.cooked);
        },
        else => null,
    };
}

/// Whether `applyDefines` needs semantic analysis to tell shadowed
/// candidate references from global ones. The candidates are the
/// define roots (replacement) and `undefined`/`NaN`/`Infinity`
/// (constant folding): those are the only references whose
/// handling consults semantic info, and analysis can only report
/// a local symbol for one when some declaration in the tree
/// declares that name. So when no candidate name is both
/// referenced and declared, every candidate reference is global
/// (or absent) and running without semantic info gives identical
/// answers. The scan does not track scopes, so a declaration in
/// an unrelated scope still triggers analysis; it only proves
/// analysis unnecessary, never that a reference is shadowed.
fn needsSemanticAnalysis(
    tree: *const ast.Tree,
    roots: *const std.StringHashMap(void),
) bool {
    // Candidate masks below hold at most 64 names.
    if (roots.count() > 61) return true;
    var candidates: [64][]const u8 = undefined;
    var count: usize = 0;
    for ([_][]const u8{ "undefined", "NaN", "Infinity" }) |name| {
        candidates[count] = name;
        count += 1;
    }
    var key_it = roots.keyIterator();
    while (key_it.next()) |key| {
        if (std.mem.eql(u8, key.*, "undefined") or
            std.mem.eql(u8, key.*, "NaN") or
            std.mem.eql(u8, key.*, "Infinity")) continue;
        candidates[count] = key.*;
        count += 1;
    }
    const names = candidates[0..count];

    var referenced: u64 = 0;
    var declared: u64 = 0;
    for (tree.nodes.items(.data)) |data| {
        switch (data) {
            .identifier_reference => |id| {
                if (markCandidate(names, tree.string(id.name), &referenced, declared))
                    return true;
            },
            .binding_identifier => |id| {
                if (markCandidate(names, tree.string(id.name), &declared, referenced))
                    return true;
            },
            .ts_enum_member => |member| {
                if (declaredName(tree, member.id)) |name| {
                    if (markCandidate(names, name, &declared, referenced)) return true;
                }
            },
            .ts_namespace_export_declaration => |decl| {
                if (declaredName(tree, decl.id)) |name| {
                    if (markCandidate(names, name, &declared, referenced)) return true;
                }
            },
            .ts_module_declaration => |decl| {
                var id = decl.id;
                while (id != .null and tree.data(id) == .ts_qualified_name) {
                    const qualified = tree.data(id).ts_qualified_name;
                    if (declaredName(tree, qualified.right)) |name| {
                        if (markCandidate(names, name, &declared, referenced)) return true;
                    }
                    id = qualified.left;
                }
            },
            else => {},
        }
    }
    return false;
}

/// Replace define keys (dotted names like `process.env.NODE_ENV`,
/// or plain identifiers) with the parsed replacement expression and
/// fold constant branches away, in one walk. Returns whether
/// anything changed. Matching is semantic-aware: a root bound
/// locally (parameter, import, declaration) is never replaced, and
/// `undefined`/`NaN`/`Infinity` only fold when unshadowed.
/// Constant folding runs whether or not any define matches, and
/// whether or not the define map is empty.
pub fn applyDefines(tree: *ast.Tree, define: DefineMap) Allocator.Error!bool {
    const allocator = tree.allocator();
    var roots = std.StringHashMap(void).init(allocator);
    var key_it = define.keyIterator();
    while (key_it.next()) |key| {
        const dot = std.mem.indexOfScalar(u8, key.*, '.') orelse key.len;
        try roots.put(key.*[0..dot], {});
    }
    const semantic: ?parser.semantic.Semantic =
        if (needsSemanticAnalysis(tree, &roots))
            try parser.semantic.analyze(tree, .{ .check = false })
        else
            null;

    var visitor = DefineVisitor{
        .define = define,
        .semantic = semantic,
        .roots = roots,
        .replacements = std.StringHashMap(DefineVisitor.Replacement).init(allocator),
        .edits = Edits.init(allocator),
    };
    try transform_walk.traverse(DefineVisitor, tree, &visitor);
    if (visitor.oom) return error.OutOfMemory;
    try applyEdits(tree, &visitor.edits);
    return visitor.changed;
}

// ---------------------------------------------------------------------
// Type erasure
// ---------------------------------------------------------------------

const StripVisitor = struct {
    edits: Edits,
    failed: bool = false,

    pub fn enter_node(
        self: *StripVisitor,
        data: ast.NodeData,
        index: NodeIndex,
        ctx: *transform_walk.Ctx,
    ) Allocator.Error!traverser.Action {
        const tree = ctx.tree;
        switch (data) {
            // Type-only declarations are removed wholesale.
            .ts_interface_declaration,
            .ts_type_alias_declaration,
            .ts_global_declaration,
            .ts_namespace_export_declaration,
            .ts_index_signature,
            => {
                try self.edits.removed.put(index, {});
                return .skip;
            },
            // Erasable syntax only: enums and namespaces with
            // runtime code are detailed errors, never downleveled
            // or silently deleted. Ambient declarations erase.
            .ts_enum_declaration => |decl| {
                if (decl.declare) {
                    try self.edits.removed.put(index, {});
                    return .skip;
                }
                try fail(tree, "enum is not erasable syntax", tree.span(index), "only erasable TypeScript syntax is supported; use a plain object with `as const` instead of an enum");
                self.failed = true;
                return .skip;
            },
            .ts_module_declaration => |decl| {
                if (decl.declare or decl.body == .null or
                    tree.data(decl.id) == .string_literal)
                {
                    // Ambient module / augmentation: no runtime.
                    try self.edits.removed.put(index, {});
                    return .skip;
                }
                try fail(tree, "namespace is not erasable syntax", tree.span(index), "only erasable TypeScript syntax is supported; use ES modules instead of namespaces");
                self.failed = true;
                return .skip;
            },
            .variable_declaration => |decl| if (decl.declare) {
                try self.edits.removed.put(index, {});
                return .skip;
            },
            .class => |class| if (class.declare) {
                try self.edits.removed.put(index, {});
                return .skip;
            },
            .function => |func| if (func.declare or
                func.type == .ts_declare_function or
                func.type == .ts_empty_body_function_expression)
            {
                // Overload signatures in a class body are removed
                // with their method below; a bare function node in
                // a statement list is removed directly.
                const parent = ctx.path.parent();
                if (parent == null or tree.data(parent.?) != .method_definition) {
                    try self.edits.removed.put(index, {});
                    return .skip;
                }
            },
            .method_definition => |method| {
                const value = tree.data(method.value);
                if (method.abstract or
                    (value == .function and value.function.body == .null))
                {
                    try self.edits.removed.put(index, {});
                    return .skip;
                }
                if (method.kind == .constructor) {
                    try self.checkParameterProperties(tree, method.value);
                }
            },
            .property_definition => |prop| if (prop.abstract or prop.declare) {
                try self.edits.removed.put(index, {});
                return .skip;
            },
            .import_declaration => |decl| {
                if (decl.import_kind == .type) {
                    try self.edits.removed.put(index, {});
                    return .skip;
                }
                try self.filterTypeSpecifiers(tree, index, decl.specifiers, .import);
            },
            .export_named_declaration => |decl| {
                if (decl.export_kind == .type) {
                    try self.edits.removed.put(index, {});
                    return .skip;
                }
                try self.filterTypeSpecifiers(tree, index, decl.specifiers, .@"export");
            },
            .export_all_declaration => |decl| if (decl.export_kind == .type) {
                try self.edits.removed.put(index, {});
                return .skip;
            },
            .formal_parameters => |params| {
                // A `this` parameter is a type-level marker.
                if (params.items.len > 0) {
                    const first = tree.extra(params.items)[0];
                    if (tree.data(first) == .formal_parameter and
                        tree.data(tree.data(first).formal_parameter.pattern) == .ts_this_parameter)
                    {
                        try self.edits.removed.put(first, {});
                    }
                }
            },
            // Type assertions unwrap to their inner expression.
            .ts_as_expression,
            .ts_satisfies_expression,
            .ts_non_null_expression,
            .ts_type_assertion,
            .ts_instantiation_expression,
            => {
                var inner = switch (data) {
                    inline .ts_as_expression,
                    .ts_satisfies_expression,
                    .ts_non_null_expression,
                    .ts_type_assertion,
                    .ts_instantiation_expression,
                    => |e| e.expression,
                    else => unreachable,
                };
                while (true) {
                    switch (tree.data(inner)) {
                        inline .ts_as_expression,
                        .ts_satisfies_expression,
                        .ts_non_null_expression,
                        .ts_type_assertion,
                        .ts_instantiation_expression,
                        => |e| inner = e.expression,
                        else => break,
                    }
                }
                replaceWith(tree, index, inner);
                // The walker re-reads the node and walks the
                // replacement's children; generic field erasure
                // below must not run on the stale payload.
                return .proceed;
            },
            else => {},
        }
        eraseTypeFields(tree, index);
        return .proceed;
    }

    fn filterTypeSpecifiers(
        self: *StripVisitor,
        tree: *ast.Tree,
        index: NodeIndex,
        specifiers: IndexRange,
        comptime kind: enum { import, @"export" },
    ) Allocator.Error!void {
        var kept: std.ArrayList(NodeIndex) = .empty;
        var dropped = false;
        for (tree.extra(specifiers)) |spec| {
            const type_only = switch (kind) {
                .import => switch (tree.data(spec)) {
                    .import_specifier => |s| s.import_kind == .type,
                    else => false,
                },
                .@"export" => switch (tree.data(spec)) {
                    .export_specifier => |s| s.export_kind == .type,
                    else => false,
                },
            };
            if (type_only) {
                dropped = true;
            } else {
                try kept.append(tree.allocator(), spec);
            }
        }
        if (!dropped) return;
        if (kept.items.len == 0 and specifiers.len > 0) {
            // Every specifier was type-only: the declaration goes.
            // (A side-effect import has no specifiers to drop.)
            try self.edits.removed.put(index, {});
            return;
        }
        const range = try tree.addExtra(kept.items);
        switch (kind) {
            .import => {
                var decl = tree.data(index).import_declaration;
                decl.specifiers = range;
                tree.setData(index, .{ .import_declaration = decl });
            },
            .@"export" => {
                var decl = tree.data(index).export_named_declaration;
                decl.specifiers = range;
                tree.setData(index, .{ .export_named_declaration = decl });
            },
        }
    }

    /// Constructor parameter properties are non-erasable: error.
    fn checkParameterProperties(
        self: *StripVisitor,
        tree: *ast.Tree,
        func_index: NodeIndex,
    ) Allocator.Error!void {
        const func = tree.data(func_index).function;
        const params = tree.data(func.params).formal_parameters;
        for (tree.extra(params.items)) |item| {
            const pattern = switch (tree.data(item)) {
                .formal_parameter => |fp| fp.pattern,
                .ts_parameter_property => item,
                else => continue,
            };
            if (tree.data(pattern) != .ts_parameter_property) continue;
            try fail(tree, "parameter property is not erasable syntax", tree.span(item), "only erasable TypeScript syntax is supported; declare the field and assign it in the constructor body");
            self.failed = true;
        }
    }
};

/// Erase the type-carrying fields of a node, wherever they appear.
fn eraseTypeFields(tree: *ast.Tree, index: NodeIndex) void {
    @setEvalBranchQuota(100_000);
    var data = tree.data(index);
    var changed = false;
    switch (data) {
        inline else => |*payload, tag| {
            const T = @TypeOf(payload.*);
            if (@typeInfo(T) == .@"struct") {
                const info = @typeInfo(T).@"struct";
                inline for (info.field_names, info.field_types) |name, Field| {
                    if (Field == NodeIndex and (comptime std.mem.eql(u8, name, "type_annotation") or
                        std.mem.eql(u8, name, "return_type") or
                        std.mem.eql(u8, name, "type_parameters") or
                        std.mem.eql(u8, name, "type_arguments") or
                        std.mem.eql(u8, name, "super_type_arguments")))
                    {
                        if (@field(payload, name) != .null) {
                            @field(payload, name) = .null;
                            changed = true;
                        }
                    } else if (Field == IndexRange and comptime std.mem.eql(u8, name, "implements")) {
                        if (@field(payload, name).len != 0) {
                            @field(payload, name) = .empty;
                            changed = true;
                        }
                    } else if (Field == ast.Accessibility and comptime std.mem.eql(u8, name, "accessibility")) {
                        if (@field(payload, name) != .none) {
                            @field(payload, name) = .none;
                            changed = true;
                        }
                    } else if (Field == bool and (comptime std.mem.eql(u8, name, "readonly") or
                        std.mem.eql(u8, name, "abstract") or
                        std.mem.eql(u8, name, "override") or
                        std.mem.eql(u8, name, "definite") or
                        (std.mem.eql(u8, name, "optional") and
                            tag != .member_expression and tag != .call_expression)))
                    {
                        // `optional` on a member/call expression is
                        // optional chaining, runtime semantics; on
                        // parameters and properties it is a
                        // type-level marker.
                        if (@field(payload, name)) {
                            @field(payload, name) = false;
                            changed = true;
                        }
                    }
                }
            }
        },
    }
    if (changed) tree.setData(index, data);
}

/// Type erasure: turn a TypeScript AST into plain JavaScript.
/// Only erasable syntax is supported (tsconfig
/// `erasableSyntaxOnly` semantics): annotations, type parameters,
/// return types, `this` parameters, and type-only declarations
/// are removed; `as` / `satisfies` / non-null assertions unwrap.
/// Non-erasable syntax (enums, namespaces with runtime code,
/// parameter properties) is a detailed error, never downleveled
/// or silently deleted. Decorators are left in place. On failure
/// a diagnostic is appended to `tree.diagnostics` and
/// `error.TransformFailed` is returned.
pub fn stripTypes(tree: *ast.Tree) TransformError!void {
    if (tree.lang == .js or tree.lang == .jsx) return;
    var visitor = StripVisitor{ .edits = Edits.init(tree.allocator()) };
    try transform_walk.traverse(StripVisitor, tree, &visitor);
    if (visitor.failed) return error.TransformFailed;
    try applyEdits(tree, &visitor.edits);
}

// ---------------------------------------------------------------------
// JSX (React automatic runtime)
// ---------------------------------------------------------------------

const JsxVisitor = struct {
    jsx_name: []const u8,
    jsxs_name: []const u8,
    fragment_name: []const u8,
    used_jsx: bool = false,
    used_jsxs: bool = false,
    used_fragment: bool = false,
    changed: bool = false,
    failed: bool = false,
    oom: bool = false,

    fn failAt(self: *JsxVisitor, tree: *ast.Tree, message: []const u8, span: ast.Span, help: ?[]const u8) Allocator.Error!void {
        try fail(tree, message, span, help);
        self.failed = true;
    }

    pub fn exit_node(
        self: *JsxVisitor,
        data: ast.NodeData,
        index: NodeIndex,
        ctx: *transform_walk.Ctx,
    ) void {
        self.exitImpl(data, index, ctx) catch {
            self.oom = true;
        };
    }

    fn exitImpl(
        self: *JsxVisitor,
        data: ast.NodeData,
        index: NodeIndex,
        ctx: *transform_walk.Ctx,
    ) Allocator.Error!void {
        if (data != .jsx_element and data != .jsx_fragment) return;
        const tree = ctx.tree;
        const span = tree.span(index);
        const allocator = tree.allocator();

        // Children, already transformed (exit order).
        const children_range = switch (data) {
            .jsx_element => |e| e.children,
            .jsx_fragment => |f| f.children,
            else => unreachable,
        };
        var children: std.ArrayList(NodeIndex) = .empty;
        for (tree.extra(children_range)) |child| {
            switch (tree.data(child)) {
                .jsx_expression_container => |container| {
                    if (tree.data(container.expression) != .jsx_empty_expression) {
                        try children.append(allocator, container.expression);
                    }
                },
                .jsx_text => |text| {
                    const normalized = try normalizeJsxText(allocator, tree.string(text.value));
                    if (normalized.len > 0) {
                        try children.append(allocator, try stringLiteral(tree, normalized, tree.span(child)));
                    }
                },
                .jsx_spread_child => {
                    try self.failAt(tree, "JSX spread children are not supported", tree.span(child), "pass the value as a child expression instead: {...items} is not valid JSX");
                    return;
                },
                else => try children.append(allocator, child),
            }
        }

        var fields: std.ArrayList(NodeIndex) = .empty;
        var key: NodeIndex = .null;
        var name_node: NodeIndex = undefined;

        switch (data) {
            .jsx_element => |element| {
                const opening = tree.data(element.opening_element).jsx_opening_element;
                name_node = try self.tagName(tree, opening.name);
                var spread_seen = false;
                for (tree.extra(opening.attributes)) |attribute| {
                    switch (tree.data(attribute)) {
                        .jsx_spread_attribute => |spread| {
                            if (tree.data(spread.argument) == .object_expression) {
                                const props = tree.data(spread.argument).object_expression.properties;
                                try fields.appendSlice(allocator, tree.extra(props));
                            } else {
                                const spread_node = try tree.addNode(.{ .spread_element = .{
                                    .argument = spread.argument,
                                } }, tree.span(attribute));
                                try fields.append(allocator, spread_node);
                            }
                            spread_seen = true;
                        },
                        .jsx_attribute => |attr| {
                            const prop_name = try self.attributeName(tree, attr.name);
                            const is_key = prop_name.kind == .identifier and
                                std.mem.eql(u8, prop_name.text, "key");
                            const value = try self.attributeValue(tree, attr);
                            if (self.failed) return;
                            if (is_key) {
                                if (spread_seen) {
                                    try self.failAt(tree, "JSX `key` must come before spread attributes", tree.span(attribute), "move `key` before the spread so it is not overwritten");
                                    return;
                                }
                                key = value;
                            } else {
                                const key_node = switch (prop_name.kind) {
                                    .identifier => try identName(tree, prop_name.text, tree.span(attr.name)),
                                    .string => try stringLiteral(tree, prop_name.text, tree.span(attr.name)),
                                };
                                const prop = try tree.addNode(.{ .object_property = .{
                                    .key = key_node,
                                    .value = value,
                                    .kind = .init,
                                    .method = false,
                                    .shorthand = false,
                                    .computed = false,
                                } }, tree.span(attribute));
                                try fields.append(allocator, prop);
                            }
                        },
                        else => {},
                    }
                }
            },
            .jsx_fragment => {
                self.used_fragment = true;
                name_node = try identRef(tree, self.fragment_name, span);
            },
            else => unreachable,
        }

        if (children.items.len > 0) {
            const value = if (children.items.len > 1)
                try tree.addNode(.{ .array_expression = .{
                    .elements = try tree.addExtra(children.items),
                } }, span)
            else
                children.items[0];
            const prop = try tree.addNode(.{ .object_property = .{
                .key = try identName(tree, "children", span),
                .value = value,
                .kind = .init,
                .method = false,
                .shorthand = false,
                .computed = false,
            } }, span);
            try fields.append(allocator, prop);
        }

        const props = try tree.addNode(.{ .object_expression = .{
            .properties = try tree.addExtra(fields.items),
        } }, span);

        var arguments: std.ArrayList(NodeIndex) = .empty;
        try arguments.append(allocator, name_node);
        try arguments.append(allocator, props);
        if (key != .null) try arguments.append(allocator, key);

        const static_children = children.items.len > 1;
        const callee_name = if (static_children) blk: {
            self.used_jsxs = true;
            break :blk self.jsxs_name;
        } else blk: {
            self.used_jsx = true;
            break :blk self.jsx_name;
        };
        tree.setData(index, .{ .call_expression = .{
            .callee = try identRef(tree, callee_name, span),
            .arguments = try tree.addExtra(arguments.items),
            .optional = false,
        } });
        self.changed = true;
    }

    /// Tag name to expression: lowercase identifier tags are host
    /// components (string literal), member expressions and
    /// capitalized identifiers are component references, namespaced
    /// names are strings.
    fn tagName(self: *JsxVisitor, tree: *ast.Tree, name: NodeIndex) Allocator.Error!NodeIndex {
        const span = tree.span(name);
        switch (tree.data(name)) {
            .jsx_identifier => |id| {
                const text = tree.string(id.name);
                if (!isIdentifierName(text) or (text.len > 0 and text[0] >= 'a' and text[0] <= 'z')) {
                    return stringLiteral(tree, text, span);
                }
                return identRef(tree, text, span);
            },
            .jsx_namespaced_name => |ns| {
                const namespace = tree.string(tree.data(ns.namespace).jsx_identifier.name);
                const local = tree.string(tree.data(ns.name).jsx_identifier.name);
                const joined = try std.mem.concat(tree.allocator(), u8, &.{ namespace, ":", local });
                return stringLiteral(tree, joined, span);
            },
            .jsx_member_expression => |member| {
                const object = try self.tagName(tree, member.object);
                const prop_text = tree.string(tree.data(member.property).jsx_identifier.name);
                if (isIdentifierName(prop_text)) {
                    return tree.addNode(.{ .member_expression = .{
                        .object = object,
                        .property = try identName(tree, prop_text, tree.span(member.property)),
                        .computed = false,
                        .optional = false,
                    } }, span);
                }
                return tree.addNode(.{ .member_expression = .{
                    .object = object,
                    .property = try stringLiteral(tree, prop_text, tree.span(member.property)),
                    .computed = true,
                    .optional = false,
                } }, span);
            },
            else => return stringLiteral(tree, "", span),
        }
    }

    const AttributeName = struct {
        kind: enum { identifier, string },
        text: []const u8,
    };

    fn attributeName(self: *JsxVisitor, tree: *ast.Tree, name: NodeIndex) Allocator.Error!AttributeName {
        _ = self;
        switch (tree.data(name)) {
            .jsx_identifier => |id| {
                const text = tree.string(id.name);
                return .{
                    .kind = if (isIdentifierName(text)) .identifier else .string,
                    .text = text,
                };
            },
            .jsx_namespaced_name => |ns| {
                const namespace = tree.string(tree.data(ns.namespace).jsx_identifier.name);
                const local = tree.string(tree.data(ns.name).jsx_identifier.name);
                return .{
                    .kind = .string,
                    .text = try std.mem.concat(tree.allocator(), u8, &.{ namespace, ":", local }),
                };
            },
            else => return .{ .kind = .string, .text = "" },
        }
    }

    fn attributeValue(
        self: *JsxVisitor,
        tree: *ast.Tree,
        attr: ast.JSXAttribute,
    ) Allocator.Error!NodeIndex {
        if (attr.value == .null) {
            return tree.addNode(.{ .boolean_literal = .{ .value = true } }, tree.span(attr.name));
        }
        switch (tree.data(attr.value)) {
            .jsx_expression_container => |container| {
                if (tree.data(container.expression) == .jsx_empty_expression) {
                    try self.failAt(tree, "JSX attribute value must not be an empty expression", tree.span(attr.value), null);
                    return .null;
                }
                return container.expression;
            },
            // String literal, or an element/fragment already
            // transformed into a call in place.
            else => return attr.value,
        }
    }
};

/// JSX text normalization, matching Babel's
/// cleanJSXElementLiteralChild: tabs to spaces; leading
/// spaces trimmed on every line but the first, trailing
/// spaces on every line but the last (so a space adjacent
/// to an expression on the same line survives); non-empty
/// lines joined with a single space.
fn normalizeJsxText(allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitAny(u8, text, "\n\r");
    while (it.next()) |line| {
        const spaced = try allocator.dupe(u8, line);
        for (spaced) |*c| {
            if (c.* == '\t') c.* = ' ';
        }
        try lines.append(allocator, spaced);
    }
    var last_non_empty: usize = 0;
    for (lines.items, 0..) |line, i| {
        if (std.mem.trim(u8, line, " ").len > 0) last_non_empty = i;
    }
    var out: std.ArrayList(u8) = .empty;
    for (lines.items, 0..) |raw, i| {
        var line = raw;
        if (i != 0) line = std.mem.trimStart(u8, line, " ");
        if (i != lines.items.len - 1) line = std.mem.trimEnd(u8, line, " ");
        if (line.len == 0) continue;
        try out.appendSlice(allocator, line);
        if (i != last_non_empty) try out.append(allocator, ' ');
    }
    return out.items;
}

fn uniqueName(tree: *ast.Tree, base: []const u8) Allocator.Error![]const u8 {
    var taken = std.StringHashMap(void).init(tree.allocator());
    for (tree.nodes.items(.data)) |data| {
        switch (data) {
            .binding_identifier => |id| try taken.put(tree.string(id.name), {}),
            else => {},
        }
    }
    if (!taken.contains(base)) return base;
    var n: u32 = 2;
    while (true) : (n += 1) {
        const candidate = try std.fmt.allocPrint(tree.allocator(), "{s}{d}", .{ base, n });
        if (!taken.contains(candidate)) return candidate;
    }
}

/// Transform JSX to the React automatic runtime
/// (`react/jsx-runtime`), injecting the runtime import after any
/// directives. Returns whether anything changed. Runtime binding
/// names avoid every binding already in the module. On failure a
/// diagnostic is appended to `tree.diagnostics` and
/// `error.InvalidJsx` is returned.
pub fn transformJsx(tree: *ast.Tree) (Allocator.Error || error{InvalidJsx})!bool {
    if (tree.lang != .tsx and tree.lang != .jsx) return false;
    var visitor = JsxVisitor{
        .jsx_name = try uniqueName(tree, "_jsx"),
        .jsxs_name = try uniqueName(tree, "_jsxs"),
        .fragment_name = try uniqueName(tree, "_Fragment"),
    };
    try transform_walk.traverse(JsxVisitor, tree, &visitor);
    if (visitor.oom) return error.OutOfMemory;
    if (visitor.failed) return error.InvalidJsx;
    if (!visitor.changed) return false;

    const allocator = tree.allocator();
    const span = tree.span(tree.root);
    var specifiers: std.ArrayList(NodeIndex) = .empty;
    const imports = [_]struct { used: bool, imported: []const u8, local: []const u8 }{
        .{ .used = visitor.used_fragment, .imported = "Fragment", .local = visitor.fragment_name },
        .{ .used = visitor.used_jsx, .imported = "jsx", .local = visitor.jsx_name },
        .{ .used = visitor.used_jsxs, .imported = "jsxs", .local = visitor.jsxs_name },
    };
    for (imports) |entry| {
        if (!entry.used) continue;
        const spec = try tree.addNode(.{ .import_specifier = .{
            .imported = try identName(tree, entry.imported, span),
            .local = try tree.addNode(.{ .binding_identifier = .{
                .name = try tree.addString(entry.local),
            } }, span),
        } }, span);
        try specifiers.append(allocator, spec);
    }
    const declaration = try tree.addNode(.{ .import_declaration = .{
        .specifiers = try tree.addExtra(specifiers.items),
        .source = try stringLiteral(tree, "react/jsx-runtime", span),
        .attributes = .empty,
        .phase = null,
    } }, span);

    const program = tree.data(tree.root).program;
    var body: std.ArrayList(NodeIndex) = .empty;
    var injected = false;
    for (tree.extra(program.body)) |stmt| {
        if (!injected and tree.data(stmt) != .directive) {
            try body.append(allocator, declaration);
            injected = true;
        }
        try body.append(allocator, stmt);
    }
    if (!injected) try body.append(allocator, declaration);
    var new_program = program;
    new_program.body = try tree.addExtra(body.items);
    tree.setData(tree.root, .{ .program = new_program });
    return true;
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

const testing = std.testing;

fn printTree(tree: *ast.Tree) ![]const u8 {
    const result = try parser.codegen.generate(testing.allocator, tree, .{});
    return result.code;
}

test "applyDefines replaces and folds NODE_ENV branch" {
    var tree = try parser.parse(testing.allocator,
        \\if (process.env.NODE_ENV === "production") {
        \\  module.exports = require("./prod.js");
        \\} else {
        \\  module.exports = require("./dev.js");
        \\}
    , .{ .lang = .js, .preserve_parens = false });
    defer tree.deinit();
    var define = DefineMap.init(testing.allocator);
    defer define.deinit();
    try define.put("process.env.NODE_ENV", "\"production\"");
    try testing.expect(try applyDefines(&tree, define));
    const code = try printTree(&tree);
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "prod.js") != null);
    try testing.expect(std.mem.indexOf(u8, code, "dev.js") == null);
    try testing.expect(std.mem.indexOf(u8, code, "if") == null);
}

test "applyDefines leaves assignment targets and shorthand" {
    var tree = try parser.parse(testing.allocator,
        \\process.env.NODE_ENV = "x";
        \\const o = { process };
        \\const v = process.env.NODE_ENV ?? "fallback";
    , .{ .lang = .js, .preserve_parens = false });
    defer tree.deinit();
    var define = DefineMap.init(testing.allocator);
    defer define.deinit();
    try define.put("process.env.NODE_ENV", "\"production\"");
    try define.put("process", "globalThis.process");
    _ = try applyDefines(&tree, define);
    const code = try printTree(&tree);
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "process.env.NODE_ENV =") != null);
    try testing.expect(std.mem.indexOf(u8, code, "process: globalThis.process") != null);
    try testing.expect(std.mem.indexOf(u8, code, "\"production\"") != null);
}

test "stripTypes erases annotations and type declarations" {
    var tree = try parser.parse(testing.allocator,
        \\import type { Foo } from "./foo";
        \\import { bar, type Baz } from "./bar";
        \\interface Props { name: string }
        \\type Alias = Props | null;
        \\export function greet(this: void, props: Props): string {
        \\  const x = props as Props;
        \\  return x!.name satisfies string;
        \\}
        \\class Counter implements Foo {
        \\  private count: number = 0;
        \\  constructor(label: string) { this.label = label; }
        \\  get value(): number { return this.count; }
        \\}
        \\const n = bar<number>(1);
    , .{ .lang = .ts, .preserve_parens = false });
    defer tree.deinit();
    try stripTypes(&tree);
    const code = try printTree(&tree);
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "interface") == null);
    try testing.expect(std.mem.indexOf(u8, code, "Props") == null);
    try testing.expect(std.mem.indexOf(u8, code, "private") == null);
    try testing.expect(std.mem.indexOf(u8, code, "this.label = label") != null);
    try testing.expect(std.mem.indexOf(u8, code, "import { bar }") != null);
    // Output parses as plain JS.
    var reparsed = try parser.parse(testing.allocator, code, .{ .lang = .js });
    defer reparsed.deinit();
    try testing.expect(!reparsed.hasErrors());
}

test "transformJsx automatic runtime" {
    var tree = try parser.parse(testing.allocator,
        \\"use client";
        \\export function Page({ name }) {
        \\  return (
        \\    <main className="page" key="root">
        \\      <h1>Hello {name}</h1>
        \\      <Counter />
        \\      <>
        \\        <p>one</p>
        \\        <p>two</p>
        \\      </>
        \\    </main>
        \\  );
        \\}
    , .{ .lang = .tsx, .preserve_parens = false });
    defer tree.deinit();
    try testing.expect(try transformJsx(&tree));
    const code = try printTree(&tree);
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "react/jsx-runtime") != null);
    try testing.expect(std.mem.indexOf(u8, code, "_jsxs(\"main\"") != null);
    try testing.expect(std.mem.indexOf(u8, code, "_jsx(Counter") != null);
    try testing.expect(std.mem.indexOf(u8, code, "_Fragment") != null);
    try testing.expect(std.mem.indexOf(u8, code, "\"root\"") != null);
    var reparsed = try parser.parse(testing.allocator, code, .{ .lang = .js });
    defer reparsed.deinit();
    try testing.expect(!reparsed.hasErrors());
}

test "applyDefines does not replace shadowed locals" {
    var tree = try parser.parse(testing.allocator,
        \\function f(process) {
        \\  return process.env.NODE_ENV;
        \\}
        \\const g = process.env.NODE_ENV;
        \\function h(undefined) {
        \\  return undefined === undefined ? "same" : "diff";
        \\}
    , .{ .lang = .js, .preserve_parens = false });
    defer tree.deinit();
    var define = DefineMap.init(testing.allocator);
    defer define.deinit();
    try define.put("process.env.NODE_ENV", "\"production\"");
    _ = try applyDefines(&tree, define);
    const code = try printTree(&tree);
    defer testing.allocator.free(code);
    // Shadowed parameter untouched, global replaced.
    try testing.expect(std.mem.indexOf(u8, code, "return process.env.NODE_ENV") != null);
    try testing.expect(std.mem.indexOf(u8, code, "const g = \"production\"") != null);
    // Shadowed undefined does not fold.
    try testing.expect(std.mem.indexOf(u8, code, "? \"same\"") != null);
}

test "applyDefines folds without defines" {
    var tree = try parser.parse(testing.allocator,
        \\if (1 < 2) {
        \\  console.log("yes");
        \\} else {
        \\  console.log("no");
        \\}
        \\const v = true ? "a" : "b";
    , .{ .lang = .js, .preserve_parens = false });
    defer tree.deinit();
    var define = DefineMap.init(testing.allocator);
    defer define.deinit();
    try testing.expect(try applyDefines(&tree, define));
    const code = try printTree(&tree);
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "\"yes\"") != null);
    try testing.expect(std.mem.indexOf(u8, code, "\"no\"") == null);
    try testing.expect(std.mem.indexOf(u8, code, "const v = \"a\"") != null);
}

test "needsSemanticAnalysis only when a candidate is referenced and declared" {
    var roots = std.StringHashMap(void).init(testing.allocator);
    defer roots.deinit();
    try roots.put("process", {});
    const cases = [_]struct {
        source: []const u8,
        lang: ast.Lang = .js,
        expected: bool,
    }{
        // Referenced but never declared: global, no analysis.
        .{ .source = "const g = process.env.NODE_ENV;", .expected = false },
        .{ .source = "const v = undefined === undefined;", .expected = false },
        // A property key is not a declaration.
        .{ .source = "const o = { process: 1 }; const g = process;", .expected = false },
        // Declared but never referenced: nothing to shadow.
        .{ .source = "const process = 1;", .expected = false },
        // Different candidates declared and referenced.
        .{ .source = "function f(process) { return 1; } const v = undefined;", .expected = false },
        // Same candidate declared and referenced: analyze.
        .{ .source = "function f(process) { return process.env.NODE_ENV; }", .expected = true },
        .{ .source = "import process from \"x\"; const g = process;", .expected = true },
        .{ .source = "function f(undefined) { return undefined; }", .expected = true },
        .{ .source = "function f(NaN) { return NaN; }", .expected = true },
        // Declarations without a binding_identifier still count.
        .{ .source = "enum E { process = 1, next = process }", .lang = .ts, .expected = true },
        .{ .source = "enum E { \"process\" = 1, next = process }", .lang = .ts, .expected = true },
        .{ .source = "namespace A.process { export const x = process; }", .lang = .ts, .expected = true },
        .{ .source = "export as namespace process; const g = process;", .lang = .dts, .expected = true },
    };
    for (cases) |case| {
        var tree = try parser.parse(testing.allocator, case.source, .{
            .lang = case.lang,
            .preserve_parens = false,
        });
        defer tree.deinit();
        try testing.expectEqual(case.expected, needsSemanticAnalysis(&tree, &roots));
    }
}

test "applyDefines folds unshadowed NaN and Infinity only" {
    var tree = try parser.parse(testing.allocator,
        \\function f(NaN, Infinity) {
        \\  return NaN === NaN ? "same" : "diff";
        \\}
        \\const big = Infinity > 1 ? "big" : "small";
        \\const nan = NaN === NaN ? "same" : "diff";
    , .{ .lang = .js, .preserve_parens = false });
    defer tree.deinit();
    var define = DefineMap.init(testing.allocator);
    defer define.deinit();
    _ = try applyDefines(&tree, define);
    const code = try printTree(&tree);
    defer testing.allocator.free(code);
    // Shadowed NaN does not fold; the globals do.
    try testing.expect(std.mem.indexOf(u8, code, "return NaN === NaN ?") != null);
    try testing.expect(std.mem.indexOf(u8, code, "const big = \"big\"") != null);
    try testing.expect(std.mem.indexOf(u8, code, "const nan = \"diff\"") != null);
}

test "applyDefines does not replace enum member names" {
    var tree = try parser.parse(testing.allocator,
        \\enum E {
        \\  process = 1,
        \\  next = process + 1,
        \\}
        \\const g = process;
    , .{ .lang = .ts, .preserve_parens = false });
    defer tree.deinit();
    var define = DefineMap.init(testing.allocator);
    defer define.deinit();
    try define.put("process", "globalThis.process");
    _ = try applyDefines(&tree, define);
    const code = try printTree(&tree);
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "next = process + 1") != null);
    try testing.expect(std.mem.indexOf(u8, code, "const g = globalThis.process") != null);
}

test "transform errors carry message and span" {
    var tree = try parser.parse(testing.allocator,
        \\const el = <div {...props} key="k" />;
    , .{ .lang = .tsx, .preserve_parens = false });
    defer tree.deinit();
    try testing.expectError(error.InvalidJsx, transformJsx(&tree));
    try testing.expect(tree.diagnostics.items.len > 0);
    const diag = tree.diagnostics.items[tree.diagnostics.items.len - 1];
    try testing.expect(std.mem.indexOf(u8, diag.message, "key") != null);
    const pos = lineCol(tree.source, diag.span);
    try testing.expectEqual(@as(u32, 1), pos.line);
    try testing.expect(pos.column > 1);
    const rendered = try formatDiagnostic(testing.allocator, "src/page.tsx", tree.source, diag);
    defer testing.allocator.free(rendered);
    try testing.expect(std.mem.startsWith(u8, rendered, "src/page.tsx:1:"));
}

test "stripTypes errors on non-erasable enum and namespace" {
    var tree = try parser.parse(testing.allocator,
        \\enum Color { Red }
        \\namespace Util { export const x = 1; }
    , .{ .lang = .ts, .preserve_parens = false });
    defer tree.deinit();
    try testing.expectError(
        error.TransformFailed,
        stripTypes(&tree),
    );
    try testing.expect(tree.diagnostics.items.len >= 2);
    const first = tree.diagnostics.items[tree.diagnostics.items.len - 2];
    try testing.expect(std.mem.indexOf(u8, first.message, "enum") != null);
    const rendered = try formatDiagnostic(testing.allocator, "src/color.ts", tree.source, first);
    defer testing.allocator.free(rendered);
    try testing.expect(std.mem.startsWith(u8, rendered, "src/color.ts:1:1:"));
}

test "stripTypes errors on parameter properties" {
    var tree = try parser.parse(testing.allocator,
        \\class Counter {
        \\  constructor(private label: string) {}
        \\}
    , .{ .lang = .ts, .preserve_parens = false });
    defer tree.deinit();
    try testing.expectError(error.TransformFailed, stripTypes(&tree));
    try testing.expect(tree.diagnostics.items.len > 0);
    const diag = tree.diagnostics.items[tree.diagnostics.items.len - 1];
    try testing.expect(std.mem.indexOf(u8, diag.message, "parameter property") != null);
    const pos = lineCol(tree.source, diag.span);
    try testing.expectEqual(@as(u32, 2), pos.line);
}
