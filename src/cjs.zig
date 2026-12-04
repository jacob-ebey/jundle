//! CommonJS to ESM conversion on the yuku AST, ported from
//! jundle-js `packages/jundle/src/plugins/cjs-to-esm.ts`.
//!
//! Patterns converted (top level unless noted):
//!   exports.foo = <expr> / module.exports.foo = <expr>
//!     -> export function/class foo / export const foo = <expr>
//!   module.exports = <expr> / exports = <expr>
//!     -> export default <expr>, or named exports when <expr> is an
//!        object literal of plain properties
//!   module.exports = require("spec")
//!     -> export default <namespace> plus `export * from "spec"`
//!   const x = require("spec") / const { a, b } = require("spec") /
//!   const x = require("spec").prop
//!     -> import x / import { a, b } / import { prop as x } from "spec"
//!   require("spec");  ->  import "spec";
//!   require("spec") anywhere else (inline) -> a hoisted namespace
//!     import `import * as __cjs_ns_N from "spec"` and the call is
//!     replaced by the namespace identifier
//!   Object.defineProperty(exports, "__esModule", ...) -> dropped
//!   exports.foo / module.exports.foo reads -> the local binding foo
//!
//! Define replacement / constant folding is NOT done here: in
//! jundle-js core applies the bundle define before plugins, and the
//! Zig port keeps that separation. The caller must fold
//! `process.env.NODE_ENV` branches before converting, or dead
//! requires will enter the graph.
//!
//! Left alone (same gaps as the TS version): bare `module.exports` /
//! `exports` reads, dynamic require() with a non-literal argument,
//! and `__dirname` / `__filename`.

const std = @import("std");
const parser = @import("parser");
const ast = parser.ast;

const NodeIndex = ast.NodeIndex;
const Span = ast.Span;

/// Convert a parsed CJS module tree to ESM in place. The tree's
/// program body is replaced; new nodes are appended to the tree's
/// arena. Semantic analysis, if any was run, is stale afterwards —
/// re-analyze before linking.
pub fn convert(tree: *ast.Tree) std.mem.Allocator.Error!void {
    var ctx = Ctx.make(tree);
    try ctx.run();
}

const Ctx = struct {
    tree: *ast.Tree,
    alloc: std.mem.Allocator,
    top_level_names: std.StringHashMap(void),
    export_names: std.StringHashMap(void),
    reassigned_exports: std.StringHashMap(void),
    declared_exports: std.StringHashMap([]const u8),
    hoisted: std.ArrayList(NodeIndex),
    namespaces: std.StringHashMap([]const u8),
    /// Require calls already converted to imports; their orphaned
    /// nodes must not be rewritten into namespace imports.
    converted_requires: std.AutoHashMap(u32, void),
    ns_counter: u32 = 0,
    export_counter: u32 = 0,

    fn make(tree: *ast.Tree) Ctx {
        const alloc = tree.allocator();
        return .{
            .tree = tree,
            .alloc = alloc,
            .top_level_names = std.StringHashMap(void).init(alloc),
            .export_names = std.StringHashMap(void).init(alloc),
            .reassigned_exports = std.StringHashMap(void).init(alloc),
            .declared_exports = std.StringHashMap([]const u8).init(alloc),
            .hoisted = .empty,
            .namespaces = std.StringHashMap([]const u8).init(alloc),
            .converted_requires = std.AutoHashMap(u32, void).init(alloc),
        };
    }

    fn run(self: *Ctx) !void {
        try self.collectTopLevelNames();
        const program = self.tree.data(self.tree.root).program;
        const body = self.tree.extra(program.body);

        // First pass: collect export names + assignment counts.
        // Top-level assignments count once here and once in the
        // whole-file scan below, so >2 means reassigned (as in TS).
        var counts = std.StringHashMap(u32).init(self.alloc);
        for (body) |stmt| {
            if (self.namedExportName(stmt)) |name| {
                try self.export_names.put(name, {});
                const entry = try counts.getOrPut(name);
                entry.value_ptr.* = if (entry.found_existing) entry.value_ptr.* + 1 else 1;
            }
        }
        // Whole-file scan for nested assignments to exports.<name>.
        const node_count = self.tree.nodes.len;
        var i: usize = 0;
        while (i < node_count) : (i += 1) {
            const index: NodeIndex = @fromBackingInt(@intCast(i));
            switch (self.tree.data(index)) {
                .assignment_expression => |assign| {
                    if (self.exportsTarget(assign.left)) |name| {
                        const entry = try counts.getOrPut(name);
                        entry.value_ptr.* = if (entry.found_existing) entry.value_ptr.* + 1 else 1;
                    }
                },
                else => {},
            }
        }
        var it = counts.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* > 2) try self.reassigned_exports.put(entry.key_ptr.*, {});
        }

        var out: std.ArrayList(NodeIndex) = .empty;
        for (body) |stmt| try self.convertStatement(stmt, &out);

        // Rewrite reads / inline requires in place across the whole
        // tree (flat node scan; replacement keeps the node index).
        try self.rewriteInline();

        var final: std.ArrayList(NodeIndex) = .empty;
        try final.appendSlice(self.alloc, self.hoisted.items);
        try final.appendSlice(self.alloc, out.items);
        const range = try self.tree.addExtra(final.items);
        self.tree.setData(self.tree.root, .{ .program = .{
            .source_type = .module,
            .body = range,
            .hashbang = program.hashbang,
        } });
        self.tree.source_type = .module;
    }

    // --- top-level names -------------------------------------------

    fn collectTopLevelNames(self: *Ctx) !void {
        const program = self.tree.data(self.tree.root).program;
        for (self.tree.extra(program.body)) |stmt| {
            const decl = switch (self.tree.data(stmt)) {
                .export_named_declaration => |d| d.declaration,
                .export_default_declaration => |d| d.declaration,
                else => stmt,
            };
            if (decl == .null) continue;
            switch (self.tree.data(decl)) {
                .variable_declaration => |d| {
                    for (self.tree.extra(d.declarators)) |declarator| {
                        try self.collectPattern(self.tree.data(declarator).variable_declarator.id);
                    }
                },
                .function => |f| {
                    if (f.id != .null) try self.top_level_names.put(self.nameOf(f.id), {});
                },
                .class => |c| {
                    if (c.id != .null) try self.top_level_names.put(self.nameOf(c.id), {});
                },
                .import_declaration => |d| {
                    for (self.tree.extra(d.specifiers)) |spec| {
                        const local = switch (self.tree.data(spec)) {
                            .import_specifier => |s| s.local,
                            .import_default_specifier => |s| s.local,
                            .import_namespace_specifier => |s| s.local,
                            else => continue,
                        };
                        try self.top_level_names.put(self.nameOf(local), {});
                    }
                },
                else => {},
            }
        }
    }

    fn collectPattern(self: *Ctx, pattern: NodeIndex) !void {
        if (pattern == .null) return;
        switch (self.tree.data(pattern)) {
            .binding_identifier => try self.top_level_names.put(self.nameOf(pattern), {}),
            .object_pattern => |p| {
                for (self.tree.extra(p.properties)) |prop| {
                    try self.collectPattern(self.tree.data(prop).binding_property.value);
                }
                if (p.rest != .null) try self.collectPattern(p.rest);
            },
            .array_pattern => |p| {
                for (self.tree.extra(p.elements)) |el| try self.collectPattern(el);
                if (p.rest != .null) try self.collectPattern(p.rest);
            },
            .assignment_pattern => |p| try self.collectPattern(p.left),
            .binding_rest_element => |p| try self.collectPattern(p.argument),
            else => {},
        }
    }

    // --- statement conversion --------------------------------------

    fn convertStatement(self: *Ctx, stmt: NodeIndex, out: *std.ArrayList(NodeIndex)) !void {
        if (self.namedExportName(stmt)) |name| {
            const expr = self.tree.data(stmt).expression_statement.expression;
            const value = self.tree.data(expr).assignment_expression.right;
            try self.namedExport(name, value, out);
            return;
        }
        switch (self.tree.data(stmt)) {
            .expression_statement => |es| {
                const expr = es.expression;
                switch (self.tree.data(expr)) {
                    .assignment_expression => |assign| {
                        if (assign.operator == .assign and self.isWholeExports(assign.left)) {
                            if (self.requireBase(assign.right)) |base| {
                                if (self.requireSpecifier(base.call)) |spec| {
                                    try self.converted_requires.put(@backingInt(base.call), {});
                                    const ns = try self.namespaceFor(spec, base.call);
                                    if (base.props.len == 0) {
                                        try out.append(self.alloc, try self.exportDefault(try self.identRef(ns, base.call), stmt));
                                        try out.append(self.alloc, try self.exportAll(spec, stmt));
                                    } else {
                                        var value = try self.identRef(ns, base.call);
                                        for (base.props) |prop| value = try self.member(value, prop, stmt);
                                        try out.append(self.alloc, try self.exportDefault(value, stmt));
                                    }
                                    return;
                                }
                            }
                            try self.moduleExports(assign.right, stmt, out);
                            return;
                        }
                    },
                    .call_expression => {
                        if (self.isEsModuleMarker(stmt)) return;
                        if (self.isRequireCall(expr)) {
                            if (self.requireSpecifier(expr)) |spec| {
                                try self.converted_requires.put(@backingInt(expr), {});
                                try self.hoisted.append(self.alloc, try self.importDecl(&.{}, spec, stmt));
                                return;
                            }
                        }
                    },
                    else => {},
                }
            },
            .variable_declaration => |decl| {
                try self.convertRequireDeclaration(stmt, decl, out);
                return;
            },
            else => {},
        }
        try out.append(self.alloc, stmt);
    }

    fn namedExport(self: *Ctx, name: []const u8, value: NodeIndex, out: *std.ArrayList(NodeIndex)) !void {
        const span = self.tree.span(value);
        if (self.declared_exports.get(name)) |declared| {
            const assign = try self.tree.addNode(.{ .assignment_expression = .{
                .left = try self.identRef(declared, value),
                .right = value,
                .operator = .assign,
            } }, span);
            try out.append(self.alloc, try self.tree.addNode(.{ .expression_statement = .{ .expression = assign } }, span));
            return;
        }
        // exports.foo = localBinding — export the binding itself.
        if (self.tree.data(value) == .identifier_reference) {
            const local = self.nameOf(value);
            if (self.top_level_names.contains(local)) {
                try self.declared_exports.put(name, local);
                try out.append(self.alloc, try self.exportSpecifierDecl(local, name, value));
                return;
            }
        }
        if (!isValidIdentifier(name)) {
            const local = try std.fmt.allocPrint(self.alloc, "__cjs_export_{d}", .{self.export_counter});
            self.export_counter += 1;
            try self.declared_exports.put(name, local);
            try out.append(self.alloc, try self.varDecl(local, value, self.reassigned_exports.contains(name)));
            try out.append(self.alloc, try self.exportSpecifierDecl(local, name, value));
            return;
        }
        switch (self.tree.data(value)) {
            .function => |f| {
                if (f.type == .function_expression) {
                    try self.declared_exports.put(name, name);
                    var decl = f;
                    decl.type = .function_declaration;
                    decl.id = try self.bindingIdent(name, value);
                    const fn_node = try self.tree.addNode(.{ .function = decl }, span);
                    try out.append(self.alloc, try self.exportDecl(fn_node, value));
                    return;
                }
            },
            .class => |c| {
                if (c.type == .class_expression) {
                    try self.declared_exports.put(name, name);
                    var decl = c;
                    decl.type = .class_declaration;
                    decl.id = try self.bindingIdent(name, value);
                    const class_node = try self.tree.addNode(.{ .class = decl }, span);
                    try out.append(self.alloc, try self.exportDecl(class_node, value));
                    return;
                }
            },
            else => {},
        }
        try self.declared_exports.put(name, name);
        const decl = try self.varDecl(name, value, self.reassigned_exports.contains(name));
        try out.append(self.alloc, try self.exportDecl(decl, value));
    }

    fn moduleExports(self: *Ctx, value: NodeIndex, stmt: NodeIndex, out: *std.ArrayList(NodeIndex)) !void {
        switch (self.tree.data(value)) {
            .object_expression => |obj| {
                var named: std.ArrayList(NodeIndex) = .empty;
                var plain = true;
                for (self.tree.extra(obj.properties)) |prop_index| {
                    const prop = switch (self.tree.data(prop_index)) {
                        .object_property => |p| p,
                        else => {
                            plain = false;
                            break;
                        },
                    };
                    if (prop.method or prop.kind != .init or prop.computed) {
                        plain = false;
                        break;
                    }
                    const key = self.keyName(prop.key) orelse {
                        plain = false;
                        break;
                    };
                    if (!isValidIdentifier(key)) {
                        plain = false;
                        break;
                    }
                    if (self.tree.data(prop.value) == .identifier_reference and
                        std.mem.eql(u8, self.nameOf(prop.value), key))
                    {
                        try named.append(self.alloc, try self.exportSpecifierDecl(key, key, prop_index));
                    } else {
                        try self.declared_exports.put(key, key);
                        const decl = try self.varDecl(key, prop.value, self.reassigned_exports.contains(key));
                        try named.append(self.alloc, try self.exportDecl(decl, prop_index));
                    }
                }
                if (plain) {
                    try out.appendSlice(self.alloc, named.items);
                    return;
                }
            },
            .function => |f| {
                if (f.type == .function_expression) {
                    var decl = f;
                    decl.type = .function_declaration;
                    const fn_node = try self.tree.addNode(.{ .function = decl }, self.tree.span(value));
                    try out.append(self.alloc, try self.exportDefault(fn_node, stmt));
                    return;
                }
            },
            .class => |c| {
                if (c.type == .class_expression) {
                    var decl = c;
                    decl.type = .class_declaration;
                    const class_node = try self.tree.addNode(.{ .class = decl }, self.tree.span(value));
                    try out.append(self.alloc, try self.exportDefault(class_node, stmt));
                    return;
                }
            },
            else => {},
        }
        try out.append(self.alloc, try self.exportDefault(value, stmt));
    }

    fn convertRequireDeclaration(self: *Ctx, stmt: NodeIndex, decl: ast.VariableDeclaration, out: *std.ArrayList(NodeIndex)) !void {
        var kept: std.ArrayList(NodeIndex) = .empty;
        for (self.tree.extra(decl.declarators)) |declarator_index| {
            const result = try self.convertRequireDeclarator(declarator_index);
            switch (result) {
                .import_decl => |node| try out.append(self.alloc, node),
                .kept => try kept.append(self.alloc, declarator_index),
            }
        }
        if (kept.items.len > 0) {
            const range = try self.tree.addExtra(kept.items);
            try out.append(self.alloc, try self.tree.addNode(.{ .variable_declaration = .{
                .kind = decl.kind,
                .declarators = range,
                .declare = decl.declare,
            } }, self.tree.span(stmt)));
        }
    }

    const DeclaratorResult = union(enum) { import_decl: NodeIndex, kept };

    fn convertRequireDeclarator(self: *Ctx, declarator_index: NodeIndex) !DeclaratorResult {
        const d = self.tree.data(declarator_index).variable_declarator;
        if (d.init == .null) return .kept;
        const base = self.requireBase(d.init) orelse return .kept;
        const spec = self.requireSpecifier(base.call) orelse return .kept;
        try self.converted_requires.put(@backingInt(base.call), {});
        const span = self.tree.span(declarator_index);

        if (self.tree.data(d.id) == .binding_identifier) {
            const local = self.nameOf(d.id);
            if (base.props.len == 0) {
                const specifier = try self.tree.addNode(.{ .import_default_specifier = .{
                    .local = try self.bindingIdent(local, d.id),
                } }, span);
                return .{ .import_decl = try self.importDecl(&.{specifier}, spec, declarator_index) };
            }
            if (base.props.len == 1 and isValidIdentifier(base.props[0])) {
                const specifier = try self.tree.addNode(.{ .import_specifier = .{
                    .imported = try self.identName(base.props[0], declarator_index),
                    .local = try self.bindingIdent(local, d.id),
                } }, span);
                return .{ .import_decl = try self.importDecl(&.{specifier}, spec, declarator_index) };
            }
            // Deeper member access: keep declarator against namespace.
            const ns = try self.namespaceFor(spec, base.call);
            var init = try self.identRef(ns, base.call);
            for (base.props) |prop| init = try self.member(init, prop, declarator_index);
            var updated = d;
            updated.init = init;
            self.tree.setData(declarator_index, .{ .variable_declarator = updated });
            return .kept;
        }
        if (self.tree.data(d.id) == .object_pattern and base.props.len == 0) {
            if (try self.patternSpecifiers(d.id)) |specifiers| {
                return .{ .import_decl = try self.importDecl(specifiers, spec, declarator_index) };
            }
            const ns = try self.namespaceFor(spec, base.call);
            var updated = d;
            updated.init = try self.identRef(ns, base.call);
            self.tree.setData(declarator_index, .{ .variable_declarator = updated });
            return .kept;
        }
        return .kept;
    }

    fn patternSpecifiers(self: *Ctx, pattern: NodeIndex) !?[]const NodeIndex {
        const obj = self.tree.data(pattern).object_pattern;
        if (obj.rest != .null) return null;
        var specifiers: std.ArrayList(NodeIndex) = .empty;
        for (self.tree.extra(obj.properties)) |prop_index| {
            const prop = self.tree.data(prop_index).binding_property;
            if (prop.computed) return null;
            const key = self.keyName(prop.key) orelse return null;
            if (!isValidIdentifier(key)) return null;
            if (self.tree.data(prop.value) != .binding_identifier) return null;
            const specifier = try self.tree.addNode(.{ .import_specifier = .{
                .imported = try self.identName(key, prop.key),
                .local = try self.bindingIdent(self.nameOf(prop.value), prop.value),
            } }, self.tree.span(prop_index));
            try specifiers.append(self.alloc, specifier);
        }
        return specifiers.items;
    }

    fn namespaceFor(self: *Ctx, spec: []const u8, from: NodeIndex) ![]const u8 {
        if (self.namespaces.get(spec)) |existing| return existing;
        const name = try std.fmt.allocPrint(self.alloc, "__cjs_ns_{d}", .{self.ns_counter});
        self.ns_counter += 1;
        try self.namespaces.put(spec, name);
        const specifier = try self.tree.addNode(.{ .import_namespace_specifier = .{
            .local = try self.bindingIdent(name, from),
        } }, self.tree.span(from));
        try self.hoisted.append(self.alloc, try self.importDecl(&.{specifier}, spec, from));
        return name;
    }

    /// Flat scan: exports.<name> reads -> local binding; inline
    /// require() -> namespace identifier. Runs after top-level
    /// conversion, so converted assignments are already gone.
    fn rewriteInline(self: *Ctx) !void {
        const node_count = self.tree.nodes.len;
        var i: usize = 0;
        while (i < node_count) : (i += 1) {
            const index: NodeIndex = @fromBackingInt(@intCast(i));
            switch (self.tree.data(index)) {
                .member_expression => {
                    if (self.exportsTarget(index)) |name| {
                        if (self.export_names.contains(name)) {
                            const str = try self.tree.addString(name);
                            self.tree.setData(index, .{ .identifier_reference = .{ .name = str } });
                        }
                    }
                },
                .call_expression => {
                    if (self.converted_requires.contains(@backingInt(index))) continue;
                    if (self.isRequireCall(index)) {
                        if (self.requireSpecifier(index)) |spec| {
                            const ns = try self.namespaceFor(spec, index);
                            const str = try self.tree.addString(ns);
                            self.tree.setData(index, .{ .identifier_reference = .{ .name = str } });
                        }
                    }
                },
                else => {},
            }
        }
    }

    // --- recognition ------------------------------------------------

    fn nameOf(self: *Ctx, index: NodeIndex) []const u8 {
        return switch (self.tree.data(index)) {
            .binding_identifier => |n| self.tree.string(n.name),
            .identifier_reference => |n| self.tree.string(n.name),
            .identifier_name => |n| self.tree.string(n.name),
            else => "",
        };
    }

    fn keyName(self: *Ctx, index: NodeIndex) ?[]const u8 {
        return switch (self.tree.data(index)) {
            .identifier_name, .identifier_reference, .binding_identifier => self.nameOf(index),
            .string_literal => |n| self.tree.string(n.value),
            else => null,
        };
    }

    fn isIdent(self: *Ctx, index: NodeIndex, name: []const u8) bool {
        return self.tree.data(index) == .identifier_reference and
            std.mem.eql(u8, self.nameOf(index), name);
    }

    fn isModuleExports(self: *Ctx, index: NodeIndex) bool {
        const m = switch (self.tree.data(index)) {
            .member_expression => |m| m,
            else => return false,
        };
        return !m.computed and self.isIdent(m.object, "module") and
            self.tree.data(m.property) == .identifier_name and
            std.mem.eql(u8, self.nameOf(m.property), "exports");
    }

    fn isWholeExports(self: *Ctx, index: NodeIndex) bool {
        return self.isIdent(index, "exports") or self.isModuleExports(index);
    }

    /// Name of `exports.<name>` / `module.exports.<name>`, else null.
    fn exportsTarget(self: *Ctx, index: NodeIndex) ?[]const u8 {
        const m = switch (self.tree.data(index)) {
            .member_expression => |m| m,
            else => return null,
        };
        const on_exports = self.isIdent(m.object, "exports") or self.isModuleExports(m.object);
        if (!on_exports) return null;
        if (m.computed) {
            return switch (self.tree.data(m.property)) {
                .string_literal => |n| self.tree.string(n.value),
                else => null,
            };
        }
        if (self.tree.data(m.property) != .identifier_name) return null;
        return self.nameOf(m.property);
    }

    fn namedExportName(self: *Ctx, stmt: NodeIndex) ?[]const u8 {
        const es = switch (self.tree.data(stmt)) {
            .expression_statement => |e| e,
            else => return null,
        };
        const assign = switch (self.tree.data(es.expression)) {
            .assignment_expression => |a| a,
            else => return null,
        };
        if (assign.operator != .assign) return null;
        return self.exportsTarget(assign.left);
    }

    fn isEsModuleMarker(self: *Ctx, stmt: NodeIndex) bool {
        const es = switch (self.tree.data(stmt)) {
            .expression_statement => |e| e,
            else => return false,
        };
        const call = switch (self.tree.data(es.expression)) {
            .call_expression => |c| c,
            else => return false,
        };
        const callee = switch (self.tree.data(call.callee)) {
            .member_expression => |m| m,
            else => return false,
        };
        if (callee.computed or !self.isIdent(callee.object, "Object")) return false;
        if (self.tree.data(callee.property) != .identifier_name) return false;
        if (!std.mem.eql(u8, self.nameOf(callee.property), "defineProperty")) return false;
        const args = self.tree.extra(call.arguments);
        if (args.len < 2) return false;
        if (!self.isIdent(args[0], "exports")) return false;
        return switch (self.tree.data(args[1])) {
            .string_literal => |n| std.mem.eql(u8, self.tree.string(n.value), "__esModule"),
            else => false,
        };
    }

    fn isRequireCall(self: *Ctx, index: NodeIndex) bool {
        const call = switch (self.tree.data(index)) {
            .call_expression => |c| c,
            else => return false,
        };
        return self.isIdent(call.callee, "require");
    }

    fn requireSpecifier(self: *Ctx, call_index: NodeIndex) ?[]const u8 {
        const call = self.tree.data(call_index).call_expression;
        const args = self.tree.extra(call.arguments);
        if (args.len == 0) return null;
        return switch (self.tree.data(args[0])) {
            .string_literal => |n| self.tree.string(n.value),
            else => null,
        };
    }

    const RequireBase = struct { call: NodeIndex, props: []const []const u8 };

    fn requireBase(self: *Ctx, index: NodeIndex) ?RequireBase {
        if (self.isRequireCall(index)) return .{ .call = index, .props = &.{} };
        const m = switch (self.tree.data(index)) {
            .member_expression => |m| m,
            else => return null,
        };
        const base = self.requireBase(m.object) orelse return null;
        const prop: []const u8 = if (m.computed)
            switch (self.tree.data(m.property)) {
                .string_literal => |n| self.tree.string(n.value),
                else => return null,
            }
        else if (self.tree.data(m.property) == .identifier_name)
            self.nameOf(m.property)
        else
            return null;
        var props: std.ArrayList([]const u8) = .empty;
        props.appendSlice(self.alloc, base.props) catch return null;
        props.append(self.alloc, prop) catch return null;
        return .{ .call = base.call, .props = props.items };
    }

    // --- node builders ----------------------------------------------

    fn identRef(self: *Ctx, name: []const u8, from: NodeIndex) !NodeIndex {
        return self.tree.addNode(.{ .identifier_reference = .{ .name = try self.tree.addString(name) } }, self.tree.span(from));
    }

    fn bindingIdent(self: *Ctx, name: []const u8, from: NodeIndex) !NodeIndex {
        return self.tree.addNode(.{ .binding_identifier = .{ .name = try self.tree.addString(name) } }, self.tree.span(from));
    }

    fn identName(self: *Ctx, name: []const u8, from: NodeIndex) !NodeIndex {
        return self.tree.addNode(.{ .identifier_name = .{ .name = try self.tree.addString(name) } }, self.tree.span(from));
    }

    fn stringLiteral(self: *Ctx, value: []const u8, from: NodeIndex) !NodeIndex {
        return self.tree.addNode(.{ .string_literal = .{ .value = try self.tree.addString(value) } }, self.tree.span(from));
    }

    fn member(self: *Ctx, object: NodeIndex, prop: []const u8, from: NodeIndex) !NodeIndex {
        return self.tree.addNode(.{ .member_expression = .{
            .object = object,
            .property = try self.identName(prop, from),
            .computed = false,
            .optional = false,
        } }, self.tree.span(from));
    }

    fn varDecl(self: *Ctx, name: []const u8, init_node: NodeIndex, mutable: bool) !NodeIndex {
        const span = self.tree.span(init_node);
        const declarator = try self.tree.addNode(.{ .variable_declarator = .{
            .id = try self.bindingIdent(name, init_node),
            .init = init_node,
        } }, span);
        const range = try self.tree.addExtra(&.{declarator});
        return self.tree.addNode(.{ .variable_declaration = .{
            .kind = if (mutable) .let else .@"const",
            .declarators = range,
        } }, span);
    }

    fn exportDecl(self: *Ctx, declaration: NodeIndex, from: NodeIndex) !NodeIndex {
        return self.tree.addNode(.{ .export_named_declaration = .{
            .declaration = declaration,
            .specifiers = .empty,
            .source = .null,
            .attributes = .empty,
        } }, self.tree.span(from));
    }

    fn exportSpecifierDecl(self: *Ctx, local: []const u8, exported: []const u8, from: NodeIndex) !NodeIndex {
        const span = self.tree.span(from);
        const exported_node = if (isValidIdentifier(exported))
            try self.identName(exported, from)
        else
            try self.stringLiteral(exported, from);
        const specifier = try self.tree.addNode(.{ .export_specifier = .{
            .local = try self.identRef(local, from),
            .exported = exported_node,
        } }, span);
        const range = try self.tree.addExtra(&.{specifier});
        return self.tree.addNode(.{ .export_named_declaration = .{
            .declaration = .null,
            .specifiers = range,
            .source = .null,
            .attributes = .empty,
        } }, span);
    }

    fn exportDefault(self: *Ctx, declaration: NodeIndex, from: NodeIndex) !NodeIndex {
        return self.tree.addNode(.{ .export_default_declaration = .{ .declaration = declaration } }, self.tree.span(from));
    }

    fn exportAll(self: *Ctx, spec: []const u8, from: NodeIndex) !NodeIndex {
        return self.tree.addNode(.{ .export_all_declaration = .{
            .exported = .null,
            .source = try self.stringLiteral(spec, from),
            .attributes = .empty,
        } }, self.tree.span(from));
    }

    fn importDecl(self: *Ctx, specifiers: []const NodeIndex, spec: []const u8, from: NodeIndex) !NodeIndex {
        const range = try self.tree.addExtra(specifiers);
        return self.tree.addNode(.{ .import_declaration = .{
            .specifiers = range,
            .source = try self.stringLiteral(spec, from),
            .attributes = .empty,
            .phase = null,
        } }, self.tree.span(from));
    }
};

fn isValidIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, i| {
        const alpha = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$';
        const digit = c >= '0' and c <= '9';
        if (i == 0) {
            if (!alpha) return false;
        } else if (!alpha and !digit) return false;
    }
    return true;
}
