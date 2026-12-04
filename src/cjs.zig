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
//!   exports.foo / module.exports.foo reads -> the export's local
//!     binding (which may be an aliased or generated name, not foo)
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

pub const Options = struct {
    /// tsconfig esModuleInterop: synthesize a default export equal
    /// to `module.exports` (an object of the named exports) when
    /// the module declares no default of its own, so default
    /// imports of CJS work as TypeScript types them.
    synthetic_default: bool = false,
};

/// Convert a parsed CJS module tree to ESM in place. The tree's
/// program body is replaced; new nodes are appended to the tree's
/// arena. Semantic analysis, if any was run, is stale afterwards —
/// re-analyze before linking.
pub fn convert(tree: *ast.Tree, options: Options) std.mem.Allocator.Error!void {
    var ctx = Ctx.make(tree, options);
    try ctx.run();
}

const Ctx = struct {
    tree: *ast.Tree,
    alloc: std.mem.Allocator,
    top_level_names: std.StringHashMap(void),
    export_names: std.StringHashMap(void),
    reassigned_exports: std.StringHashMap(void),
    declared_exports: std.StringHashMap([]const u8),
    /// Declared export names in declaration order (deterministic
    /// synthetic-default property order).
    export_order: std.ArrayList([]const u8),
    has_default_export: bool = false,
    synthetic_default: bool,
    hoisted: std.ArrayList(NodeIndex),
    namespaces: std.StringHashMap([]const u8),
    /// Require calls already converted to imports; their orphaned
    /// nodes must not be rewritten into namespace imports.
    converted_requires: std.AutoHashMap(u32, void),
    ns_counter: u32 = 0,
    export_counter: u32 = 0,

    fn make(tree: *ast.Tree, options: Options) Ctx {
        const alloc = tree.allocator();
        return .{
            .synthetic_default = options.synthetic_default,
            .tree = tree,
            .alloc = alloc,
            .top_level_names = std.StringHashMap(void).init(alloc),
            .export_names = std.StringHashMap(void).init(alloc),
            .reassigned_exports = std.StringHashMap(void).init(alloc),
            .declared_exports = std.StringHashMap([]const u8).init(alloc),
            .export_order = .empty,
            .hoisted = .empty,
            .namespaces = std.StringHashMap([]const u8).init(alloc),
            .converted_requires = std.AutoHashMap(u32, void).init(alloc),
        };
    }

    fn run(self: *Ctx) !void {
        try self.collectTopLevelNames();
        const program = self.tree.data(self.tree.root).program;
        const body = self.tree.extra(program.body);

        try self.collectExportWrites(body);

        var out: std.ArrayList(NodeIndex) = .empty;
        for (body) |stmt| try self.convertStatement(stmt, &out);

        // Rewrite reads / inline requires in place across the whole
        // tree (flat node scan; replacement keeps the node index).
        try self.rewriteInline();

        if (self.synthetic_default and !self.has_default_export and
            !self.declared_exports.contains("default"))
        {
            try out.append(self.alloc, try self.syntheticDefault());
        }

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

    /// First pass: export names and which exports are reassigned.
    ///
    /// The first top-level declaration write for a name — an
    /// `exports.<name> = ...` statement or a property of a plain
    /// `module.exports = { ... }` object — declares the export.
    /// ANY other write to `exports.<name>` / `module.exports.<name>`
    /// makes it mutable (`let`, not `const`): a second top-level
    /// declaration write, a nested assignment, a compound operator
    /// (`+=`, `||=`, ...), an update (`++`/`--`), a destructuring
    /// assignment target, or a for-in/for-of target.
    fn collectExportWrites(self: *Ctx, body: []const NodeIndex) !void {
        var declared = std.StringHashMap(void).init(self.alloc);
        var declaration_assignments = std.AutoHashMap(u32, void).init(self.alloc);
        for (body) |stmt| {
            if (self.namedExportName(stmt)) |name| {
                try self.export_names.put(name, {});
                if (declared.contains(name)) {
                    try self.reassigned_exports.put(name, {});
                } else {
                    try declared.put(name, {});
                    const expr = self.tree.data(stmt).expression_statement.expression;
                    try declaration_assignments.put(@backingInt(expr), {});
                }
                continue;
            }
            if (try self.plainModuleExportsProps(stmt)) |props| {
                for (props) |prop| {
                    try self.export_names.put(prop.key, {});
                    if (declared.contains(prop.key)) {
                        try self.reassigned_exports.put(prop.key, {});
                    } else {
                        try declared.put(prop.key, {});
                    }
                }
            }
        }

        // Whole-file scan for writes other than the declaration
        // assignments identified above. (Plain-object properties
        // are not assignment nodes; repeats were handled above.)
        const node_count = self.tree.nodes.len;
        var i: usize = 0;
        while (i < node_count) : (i += 1) {
            const index: NodeIndex = @fromBackingInt(@intCast(i));
            switch (self.tree.data(index)) {
                .assignment_expression => |assign| {
                    if (declaration_assignments.contains(@backingInt(index))) continue;
                    try self.markPatternWrites(assign.left);
                },
                .update_expression => |update| try self.markPatternWrites(update.argument),
                .for_in_statement => |loop| try self.markPatternWrites(loop.left),
                .for_of_statement => |loop| try self.markPatternWrites(loop.left),
                else => {},
            }
        }
    }

    /// Mark every `exports.<name>` target inside an assignment
    /// target / destructuring pattern as a reassignment.
    fn markPatternWrites(self: *Ctx, pattern: NodeIndex) !void {
        if (pattern == .null) return;
        if (self.exportsTarget(pattern)) |name| {
            try self.reassigned_exports.put(name, {});
            return;
        }
        switch (self.tree.data(pattern)) {
            .object_pattern => |p| {
                for (self.tree.extra(p.properties)) |prop| {
                    try self.markPatternWrites(self.tree.data(prop).binding_property.value);
                }
                if (p.rest != .null) try self.markPatternWrites(p.rest);
            },
            .array_pattern => |p| {
                for (self.tree.extra(p.elements)) |el| try self.markPatternWrites(el);
                if (p.rest != .null) try self.markPatternWrites(p.rest);
            },
            .assignment_pattern => |p| try self.markPatternWrites(p.left),
            .binding_rest_element => |p| try self.markPatternWrites(p.argument),
            .parenthesized_expression => |p| try self.markPatternWrites(p.expression),
            else => {},
        }
    }

    const PlainProp = struct {
        key: []const u8,
        index: NodeIndex,
        value: NodeIndex,
    };

    /// Properties of an object literal that converts to named
    /// exports, or null when it is not plain: every property must
    /// be a non-computed init property (no method/getter/setter,
    /// no spread) with a valid-identifier key. Pure validation —
    /// records nothing, so a non-plain object can fall back to
    /// `export default` without polluting the export tables.
    fn plainObjectProps(self: *Ctx, value: NodeIndex) !?[]const PlainProp {
        const obj = switch (self.tree.data(value)) {
            .object_expression => |o| o,
            else => return null,
        };
        var props: std.ArrayList(PlainProp) = .empty;
        for (self.tree.extra(obj.properties)) |prop_index| {
            const prop = switch (self.tree.data(prop_index)) {
                .object_property => |p| p,
                else => return null,
            };
            if (prop.method or prop.kind != .init or prop.computed) return null;
            const key = self.keyName(prop.key) orelse return null;
            if (!isValidIdentifier(key)) return null;
            try props.append(self.alloc, .{
                .key = key,
                .index = prop_index,
                .value = prop.value,
            });
        }
        return props.items;
    }

    /// Plain-object properties when `stmt` is a top-level
    /// `module.exports = { ... }` / `exports = { ... }` that will
    /// convert to named exports, else null.
    fn plainModuleExportsProps(self: *Ctx, stmt: NodeIndex) !?[]const PlainProp {
        const es = switch (self.tree.data(stmt)) {
            .expression_statement => |e| e,
            else => return null,
        };
        const assign = switch (self.tree.data(es.expression)) {
            .assignment_expression => |a| a,
            else => return null,
        };
        if (assign.operator != .assign or !self.isWholeExports(assign.left)) return null;
        return self.plainObjectProps(assign.right);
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
                                self.has_default_export = true;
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
            try out.append(self.alloc, try self.assignStatement(declared, value));
            return;
        }
        const mutable = self.reassigned_exports.contains(name);
        // exports.foo = localBinding — export the binding itself.
        // When the export is reassigned, snapshot into a generated
        // `let` instead: the reassignment must not assign the
        // original binding (which may be const or an import).
        if (self.tree.data(value) == .identifier_reference) {
            const local = self.nameOf(value);
            if (self.top_level_names.contains(local)) {
                if (!mutable) {
                    try self.declareExport(name, local);
                    try out.append(self.alloc, try self.exportSpecifierDecl(local, name, value));
                    return;
                }
                try self.generatedExport(name, value, true, out);
                return;
            }
        }
        // A generated local when the export name cannot be declared
        // (invalid identifier, or already a top-level binding) or
        // the value reads the would-be declaration itself
        // (`exports.foo = foo` with no top-level `foo`).
        const self_reference = self.tree.data(value) == .identifier_reference and
            std.mem.eql(u8, self.nameOf(value), name);
        if (!isValidIdentifier(name) or self.top_level_names.contains(name) or self_reference) {
            try self.generatedExport(name, value, mutable, out);
            return;
        }
        switch (self.tree.data(value)) {
            .function => |f| {
                if (f.type == .function_expression) {
                    try self.declareExport(name, name);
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
                    try self.declareExport(name, name);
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
        try self.declareExport(name, name);
        const decl = try self.varDecl(name, value, mutable);
        try out.append(self.alloc, try self.exportDecl(decl, value));
    }

    /// Declare `name` on a generated local and export it under
    /// `name`: `const __cjs_export_N = <value>; export { __cjs_export_N as name };`
    fn generatedExport(self: *Ctx, name: []const u8, value: NodeIndex, mutable: bool, out: *std.ArrayList(NodeIndex)) !void {
        const local = try self.generatedExportLocal();
        try self.declareExport(name, local);
        try out.append(self.alloc, try self.varDecl(local, value, mutable));
        try out.append(self.alloc, try self.exportSpecifierDecl(local, name, value));
    }

    fn generatedExportLocal(self: *Ctx) ![]const u8 {
        while (true) {
            const local = try std.fmt.allocPrint(self.alloc, "__cjs_export_{d}", .{self.export_counter});
            self.export_counter += 1;
            if (self.top_level_names.contains(local) or
                self.export_names.contains(local) or
                self.declared_exports.contains(local)) continue;
            var values = self.declared_exports.valueIterator();
            var taken = false;
            while (values.next()) |declared| {
                if (std.mem.eql(u8, declared.*, local)) taken = true;
            }
            if (taken) continue;
            try self.top_level_names.put(local, {});
            return local;
        }
    }

    fn declareExport(self: *Ctx, name: []const u8, local: []const u8) !void {
        if (!self.declared_exports.contains(name)) {
            try self.export_order.append(self.alloc, name);
        }
        try self.declared_exports.put(name, local);
    }

    /// `export default { a, "foo-bar": __cjs_export_0 };` — the
    /// esModuleInterop synthetic default (module.exports). Appended
    /// last so reassigned exports read their final values; pure
    /// object literal, so tree-shaking drops it when unused.
    fn syntheticDefault(self: *Ctx) !NodeIndex {
        const span = self.tree.span(self.tree.root);
        var props: std.ArrayList(NodeIndex) = .empty;
        for (self.export_order.items) |name| {
            const local = self.declared_exports.get(name).?;
            const key = if (isValidIdentifier(name))
                try self.identName(name, self.tree.root)
            else
                try self.stringLiteral(name, self.tree.root);
            try props.append(self.alloc, try self.tree.addNode(.{ .object_property = .{
                .key = key,
                .value = try self.identRef(local, self.tree.root),
                .kind = .init,
                .method = false,
                .shorthand = false,
                .computed = false,
            } }, span));
        }
        const object = try self.tree.addNode(.{ .object_expression = .{
            .properties = try self.tree.addExtra(props.items),
        } }, span);
        return self.exportDefault(object, self.tree.root);
    }

    fn assignStatement(self: *Ctx, local: []const u8, value: NodeIndex) !NodeIndex {
        const span = self.tree.span(value);
        const assign = try self.tree.addNode(.{ .assignment_expression = .{
            .left = try self.identRef(local, value),
            .right = value,
            .operator = .assign,
        } }, span);
        return self.tree.addNode(.{ .expression_statement = .{ .expression = assign } }, span);
    }

    fn moduleExports(self: *Ctx, value: NodeIndex, stmt: NodeIndex, out: *std.ArrayList(NodeIndex)) !void {
        switch (self.tree.data(value)) {
            .object_expression => {
                // Validate the whole object before recording or
                // declaring anything: a non-plain object falls
                // through to `export default` untouched.
                if (try self.plainObjectProps(value)) |props| {
                    for (props) |prop| try self.plainExport(prop, out);
                    return;
                }
            },
            .function => |f| {
                if (f.type == .function_expression) {
                    var decl = f;
                    decl.type = .function_declaration;
                    const fn_node = try self.tree.addNode(.{ .function = decl }, self.tree.span(value));
                    self.has_default_export = true;
                    try out.append(self.alloc, try self.exportDefault(fn_node, stmt));
                    return;
                }
            },
            .class => |c| {
                if (c.type == .class_expression) {
                    var decl = c;
                    decl.type = .class_declaration;
                    const class_node = try self.tree.addNode(.{ .class = decl }, self.tree.span(value));
                    self.has_default_export = true;
                    try out.append(self.alloc, try self.exportDefault(class_node, stmt));
                    return;
                }
            },
            else => {},
        }
        self.has_default_export = true;
        try out.append(self.alloc, try self.exportDefault(value, stmt));
    }

    /// One property of a plain `module.exports = { ... }` object.
    /// Every property is recorded in `export_names` and
    /// `declared_exports` (shorthand included), so later
    /// `exports.<key>` reads rewrite to the local binding and
    /// reassignments assign it.
    fn plainExport(self: *Ctx, prop: PlainProp, out: *std.ArrayList(NodeIndex)) !void {
        const key = prop.key;
        try self.export_names.put(key, {});
        if (self.declared_exports.get(key)) |declared| {
            // Already declared (earlier export or duplicate key):
            // assign the existing local, do not redeclare.
            try out.append(self.alloc, try self.assignStatement(declared, prop.value));
            return;
        }
        const mutable = self.reassigned_exports.contains(key);
        const shorthand = self.tree.data(prop.value) == .identifier_reference and
            std.mem.eql(u8, self.nameOf(prop.value), key);
        if (shorthand and !mutable and self.top_level_names.contains(key)) {
            // module.exports = { foo } — export the binding itself.
            try self.declareExport(key, key);
            try out.append(self.alloc, try self.exportSpecifierDecl(key, key, prop.index));
            return;
        }
        if (self.top_level_names.contains(key) or shorthand) {
            // The key is already a top-level binding (or the value
            // reads the would-be declaration): declare a generated
            // local instead of duplicating the binding. This also
            // covers a reassigned shorthand, whose snapshot must
            // not assign the original binding.
            try self.generatedExport(key, prop.value, mutable, out);
            return;
        }
        try self.declareExport(key, key);
        const decl = try self.varDecl(key, prop.value, mutable);
        try out.append(self.alloc, try self.exportDecl(decl, prop.index));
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
                        // The recorded local binding, not the export
                        // name: they differ for aliased exports
                        // (`exports.foo = localBinding`), invalid
                        // identifiers (`exports["foo-bar"]`, declared
                        // as `__cjs_export_N`), and generated locals.
                        if (self.declared_exports.get(name)) |local| {
                            const str = try self.tree.addString(local);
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

// --- tests ----------------------------------------------------------

const testing = std.testing;

fn convertAndPrint(source: []const u8) ![]const u8 {
    var tree = try parser.parse(testing.allocator, source, .{
        .lang = .js,
        .preserve_parens = false,
    });
    defer tree.deinit();
    try convert(&tree, .{});
    const result = try parser.codegen.generate(testing.allocator, &tree, .{});
    testing.allocator.free(result.diagnostics);
    return result.code;
}

fn expectContains(code: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, code, needle) == null) {
        std.debug.print("expected to contain: {s}\n--- code ---\n{s}\n", .{ needle, code });
        return error.TestExpectedContains;
    }
}

fn expectNotContains(code: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, code, needle) != null) {
        std.debug.print("expected not to contain: {s}\n--- code ---\n{s}\n", .{ needle, code });
        return error.TestExpectedNotContains;
    }
}

test "aliased export reads rewrite to the local binding" {
    const code = try convertAndPrint(
        \\const localBinding = 1;
        \\exports.foo = localBinding;
        \\console.log(exports.foo, module.exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export { localBinding as foo }");
    try expectContains(code, "console.log(localBinding, localBinding)");
    try expectNotContains(code, "exports.foo");
}

test "invalid-identifier export reads rewrite to the generated local" {
    const code = try convertAndPrint(
        \\exports["foo-bar"] = 1;
        \\console.log(exports["foo-bar"]);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "const __cjs_export_0 = 1");
    try expectContains(code, "__cjs_export_0 as \"foo-bar\"");
    try expectContains(code, "console.log(__cjs_export_0)");
    try expectNotContains(code, "exports[");
}

test "single assignment stays const" {
    const code = try convertAndPrint(
        \\exports.foo = 1;
        \\console.log(exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectContains(code, "console.log(foo)");
    try expectNotContains(code, "let foo");
}

test "second top-level assignment makes the export let" {
    const code = try convertAndPrint(
        \\exports.foo = 1;
        \\exports.foo = 2;
        \\console.log(exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export let foo = 1");
    try expectContains(code, "foo = 2");
    try expectContains(code, "console.log(foo)");
    try expectNotContains(code, "const foo");
}

test "nested assignment makes the export let" {
    const code = try convertAndPrint(
        \\exports.foo = 1;
        \\function bump() { exports.foo = 2; }
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export let foo = 1");
    try expectContains(code, "foo = 2");
    try expectNotContains(code, "exports.foo");
}

test "compound and update writes make the export let" {
    const compound = try convertAndPrint(
        \\exports.foo = 1;
        \\exports.foo += 2;
        \\
    );
    defer testing.allocator.free(compound);
    try expectContains(compound, "export let foo = 1");
    try expectContains(compound, "foo += 2");

    const update = try convertAndPrint(
        \\exports.foo = 1;
        \\exports.foo++;
        \\
    );
    defer testing.allocator.free(update);
    try expectContains(update, "export let foo = 1");
    try expectContains(update, "foo++");
}

test "destructuring write makes the export let" {
    const code = try convertAndPrint(
        \\exports.foo = 1;
        \\({ x: exports.foo } = obj);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export let foo = 1");
    try expectNotContains(code, "exports.foo");
}

test "plain-object exports are recorded, shorthand included" {
    const code = try convertAndPrint(
        \\const bar = 2;
        \\module.exports = { foo: 1, bar };
        \\console.log(exports.foo, exports.bar);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectContains(code, "export { bar }");
    try expectContains(code, "console.log(foo, bar)");
    try expectNotContains(code, "exports.");
}

test "plain-object export reassigned afterwards is let" {
    const code = try convertAndPrint(
        \\module.exports = { foo: 1 };
        \\exports.foo = 2;
        \\console.log(exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export let foo = 1");
    try expectContains(code, "foo = 2");
    try expectContains(code, "console.log(foo)");
    try expectNotContains(code, "const foo");
}

test "plain-object key already a top-level binding uses a generated local" {
    const code = try convertAndPrint(
        \\const foo = 1;
        \\module.exports = { foo: 2 };
        \\console.log(exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "const __cjs_export_0 = 2");
    try expectContains(code, "__cjs_export_0 as foo");
    try expectContains(code, "console.log(__cjs_export_0)");
    try expectNotContains(code, "export const foo");
}

test "plain-object key already declared assigns the existing local" {
    const code = try convertAndPrint(
        \\exports.foo = 1;
        \\module.exports = { foo: 2 };
        \\console.log(exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export let foo = 1");
    try expectContains(code, "foo = 2");
    try expectContains(code, "console.log(foo)");
}

test "reassigned aliased export snapshots into a generated let" {
    const code = try convertAndPrint(
        \\const localBinding = 1;
        \\exports.foo = localBinding;
        \\exports.foo = 2;
        \\console.log(exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "let __cjs_export_0 = localBinding");
    try expectContains(code, "__cjs_export_0 as foo");
    try expectContains(code, "__cjs_export_0 = 2");
    try expectContains(code, "console.log(__cjs_export_0)");
    try expectNotContains(code, "localBinding = 2");
}

test "non-plain object falls back to export default without recording" {
    const sources = [_][]const u8{
        "module.exports = { foo: 1, bar() {} };\nconsole.log(exports.foo);\n",
        "module.exports = { foo: 1, get bar() { return 2; } };\nconsole.log(exports.foo);\n",
        "module.exports = { foo: 1, [\"bar\"]: 2 };\nconsole.log(exports.foo);\n",
        "module.exports = { foo: 1, ...rest };\nconsole.log(exports.foo);\n",
        "module.exports = { foo: 1, \"bar-baz\": 2 };\nconsole.log(exports.foo);\n",
    };
    for (sources) |source| {
        const code = try convertAndPrint(source);
        defer testing.allocator.free(code);
        try expectContains(code, "export default");
        // foo was not recorded, so its read is left alone.
        try expectContains(code, "console.log(exports.foo)");
        try expectNotContains(code, "export const foo");
        try expectNotContains(code, "export let foo");
    }
}

test "non-plain object does not pollute a later named export" {
    const code = try convertAndPrint(
        \\module.exports = { foo: 1, bar() {} };
        \\exports.foo = 2;
        \\console.log(exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export default");
    try expectContains(code, "export const foo = 2");
    try expectContains(code, "console.log(foo)");
}
