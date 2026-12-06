//! CommonJS to ESM conversion on the yuku AST.
//!
//! The conversion is identity based: `exports` and `module.exports`
//! start as aliases for one initial object, and every whole-object
//! assignment (`module.exports = ...`, `exports = ...`) creates or
//! references an object identity. Only writes to the identity that
//! finally (or, for conditional/deferred assignments, potentially)
//! becomes `module.exports` declare ESM exports; writes to a
//! superseded or diverged identity keep their side effects but do
//! not export. That is what makes alias divergence behave:
//! `exports = {}` exports nothing, `exports.foo` after
//! `module.exports = fn` is dead, and the last unconditional
//! `module.exports = ...` wins.
//!
//! Converted patterns include named writes in nested, conditional,
//! sequence, chained, compound-first, destructuring, and update
//! positions (predeclared `export let` plus an in-place rewrite),
//! `Object.assign(exports, { ... })`, and
//! `Object.defineProperty(exports, "name", descriptor)` with a
//! value descriptor, a getter returning a top-level binding (a live
//! export), or a getter returning `requireBinding.prop` (the
//! TypeScript re-export pattern, including the `exports.foo = void 0`
//! prelude). The Rollup-style
//! `Object.defineProperty(exports, Symbol.toStringTag, ...)` marker
//! is dropped: an ESM namespace already carries that tag. Reserved
//! words are valid export names but not bindable
//! locals, so they are declared on generated locals and exported as
//! `export { __cjs_export_N as class }`.
//!
//! Genuinely dynamic shapes (a computed export name, an arbitrary
//! defineProperty descriptor, a dynamic require, `module.filename`,
//! ...) are a detailed build error through `Options.diagnostic`
//! rather than surviving `exports`/`module` references in the
//! output. Bare `exports` / `module.exports` reads become a snapshot
//! object of the named exports (or the default local), so they never
//! survive either; mutations through such a snapshot are not tracked.
//!
//! Define replacement / constant folding is NOT done here: the
//! caller folds `process.env.NODE_ENV` branches before converting,
//! or dead requires will enter the graph.

const std = @import("std");
const parser = @import("parser");
const ast = parser.ast;

const NodeIndex = ast.NodeIndex;
const Span = ast.Span;

pub const Diagnostic = struct {
    span: Span,
    message: []const u8,
};

pub const Options = struct {
    /// tsconfig esModuleInterop: synthesize a default export equal
    /// to `module.exports` (an object of the named exports) when
    /// the module declares no default of its own.
    synthetic_default: bool = false,
    /// Filled in when conversion fails with
    /// `error.UnsupportedCommonJs`.
    diagnostic: ?*Diagnostic = null,
};

pub const Error = std.mem.Allocator.Error || error{UnsupportedCommonJs};

/// Convert a parsed CJS module tree to ESM in place. Semantic
/// analysis, if any was run, is stale afterwards.
pub fn convert(tree: *ast.Tree, options: Options) Error!void {
    var ctx = Ctx.make(tree, options);
    try ctx.run();
}

const Target = enum { exports, module };

const IdentityKind = enum { initial, plain, value };

const PlainProp = struct {
    key: []const u8,
    index: NodeIndex,
    value: NodeIndex,
};

const Identity = struct {
    kind: IdentityKind,
    creation_node: NodeIndex = .null,
    value_node: NodeIndex = .null,
    top_stmt: ?usize = null,
    conditional: bool = false,
    deferred: bool = false,
    simple_top: bool = false,
    plain_props: []const PlainProp = &.{},
    require_spec: ?[]const u8 = null,
    require_props: []const []const u8 = &.{},
    is_final: bool = false,
    is_potential: bool = false,
    marker: bool = false,
    needs_object: bool = false,
    object_local: ?[]const u8 = null,
    default_local: ?[]const u8 = null,

    fn live(self: Identity) bool {
        return self.is_final or self.is_potential;
    }
};

const WholeInfo = struct {
    node: NodeIndex,
    identity: usize,
    target: Target,
    value_node: NodeIndex,
    alias_ref: ?Target = null,
    is_creation: bool = false,
    conditional: bool = false,
    deferred: bool = false,
    simple_top: bool = false,
    top_stmt: ?usize = null,
    order: usize = 0,
};

const OpKind = enum {
    write,
    read,
    delete_op,
    bare,
    define,
    assign,
    define_properties,
    whole,
    require_call,
    getter,
    marker,
    star,
    create_binding,
    typeof_bare,
    module_member,
};

const Op = struct {
    kind: OpKind,
    node: NodeIndex,
    parent: NodeIndex = .null,
    name: ?[]const u8 = null,
    identity: usize = 0,
    target: Target = .exports,
    value_node: NodeIndex = .null,
    order: usize = 0,
    top_stmt: ?usize = null,
    deferred: bool = false,
    conditional: bool = false,
    simple_top: bool = false,
    declaration_candidate: bool = false,
    operator: ?ast.AssignmentOperator = null,
    update: bool = false,
    destructuring: bool = false,
    info_index: ?usize = null,
    handled_statement: bool = false,
    assignment_transformed: bool = false,
    applied: bool = false,
};

const DefineKind = enum { value, getter_local, getter_require, getter_import, marker, tag, no_value, dead };

const DefineInfo = struct {
    call: NodeIndex,
    identity: usize,
    target: Target,
    name: []const u8,
    kind: DefineKind,
    value_node: NodeIndex = .null,
    local_name: ?[]const u8 = null,
    spec: ?[]const u8 = null,
    prop: ?[]const u8 = null,
    side_before: []const NodeIndex = &.{},
    side_after: []const NodeIndex = &.{},
    simple_top: bool = false,
    temp_local: ?[]const u8 = null,
};

const AssignProp = struct {
    name: []const u8,
    value_node: NodeIndex,
    prop_node: NodeIndex,
    marker: bool = false,
    synthetic: bool = false,
};

const AssignSourceKind = enum { props, synthetic, star };

const AssignSource = struct {
    kind: AssignSourceKind,
    props: []AssignProp = &.{},
    object_node: NodeIndex = .null,
    spec: ?[]const u8 = null,
    temp_local: ?[]const u8 = null,
};

const AssignInfo = struct {
    call: NodeIndex,
    identity: usize,
    target: Target,
    sources: []AssignSource,
    simple_top: bool = false,
};

const DefinePropertiesInfo = struct {
    call: NodeIndex,
    identity: usize,
    target: Target,
    entries: []const usize,
    simple_top: bool = false,
};

const StarInfo = struct {
    node: NodeIndex,
    spec: []const u8,
    identity: usize,
    target: Target,
};

const CreateBindingInfo = struct {
    node: NodeIndex,
    identity: usize,
    target: Target,
    name: []const u8,
    prop: []const u8,
    spec: []const u8,
};

const RequireBinding = struct {
    name: []const u8,
    spec: []const u8,
    declarator: NodeIndex,
    declaration: NodeIndex,
    use_count: usize = 0,
    member_use_count: usize = 0,
    getter_use_count: usize = 0,
    drop: bool = false,
    namespace_convert: bool = false,
};

const ImportBinding = struct {
    local: []const u8,
    imported: []const u8,
    spec: []const u8,
    namespace: bool = false,
};

const PlanMode = enum { declaration, predeclared, aliased, getter, reexport, snapshot_getter };

const ExportPlan = struct {
    name: []const u8,
    local: ?[]const u8 = null,
    mode: PlanMode = .predeclared,
    mutable: bool = false,
    declaration_op: ?usize = null,
    getter_op: ?usize = null,
    first_order: usize = 0,
    write_count: usize = 0,
    pre_getter_local: ?[]const u8 = null,
    reexport_spec: ?[]const u8 = null,
    reexport_prop: ?[]const u8 = null,
    imported_local: ?[]const u8 = null,
    aliased_local: ?[]const u8 = null,
    is_default: bool = false,
    declared: bool = false,
    op_indices: std.ArrayList(usize) = .empty,
    first_read_order: ?usize = null,
};

const Context = struct {
    top_stmt: ?usize = null,
    deferred: bool = false,
    conditional: bool = false,
    pattern_target: bool = false,
};

const ExitAction = enum {
    none,
    whole_assignment,
    prop_assignment,
    define_call,
    assign_call,
    define_properties_call,
    star_call,
    create_binding_call,
};

const FrameKind = enum { node, exit, restore_state, set_final_state };

const Frame = struct {
    kind: FrameKind = .node,
    node: NodeIndex = .null,
    parent: NodeIndex = .null,
    context: Context = .{},
    saved_exports: usize = 0,
    saved_module: usize = 0,
    restore_state: bool = false,
    shadow_delta: [4]u8 = .{ 0, 0, 0, 0 },
    exit_action: ExitAction = .none,
    captured_identity: usize = 0,
    captured_name: ?[]const u8 = null,
    captured_target: Target = .exports,
    captured_value: NodeIndex = .null,
    captured_operator: ?ast.AssignmentOperator = null,
    captured_info: ?usize = null,
};

const TraverseMode = enum { identity, ops };

const Ctx = struct {
    tree: *ast.Tree,
    alloc: std.mem.Allocator,
    options: Options,
    top_statements: []const NodeIndex = &.{},
    top_level_names: std.StringHashMap(void),
    all_names: std.StringHashMap(void),
    binding_counts: std.StringHashMap(usize),
    const_strings: std.StringHashMap([]const u8),
    identities: std.ArrayList(Identity) = .empty,
    whole_infos: std.ArrayList(WholeInfo) = .empty,
    whole_by_node: std.AutoHashMap(u32, usize),
    ops: std.ArrayList(Op) = .empty,
    op_by_node: std.AutoHashMap(u32, usize),
    target_op_by_member: std.AutoHashMap(u32, usize),
    define_infos: std.ArrayList(DefineInfo) = .empty,
    assign_infos: std.ArrayList(AssignInfo) = .empty,
    define_properties_infos: std.ArrayList(DefinePropertiesInfo) = .empty,
    star_infos: std.ArrayList(StarInfo) = .empty,
    create_binding_infos: std.ArrayList(CreateBindingInfo) = .empty,
    require_bindings: std.ArrayList(RequireBinding) = .empty,
    require_by_name: std.StringHashMap(usize),
    import_bindings: std.ArrayList(ImportBinding) = .empty,
    import_by_name: std.StringHashMap(usize),
    plans: std.ArrayList(ExportPlan) = .empty,
    plan_by_name: std.StringHashMap(usize),
    plan_order: std.ArrayList(usize) = .empty,
    namespaces: std.StringHashMap([]const u8),
    converted_requires: std.AutoHashMap(u32, void),
    allowed_refs: std.AutoHashMap(u32, void),
    hoisted_imports: std.ArrayList(NodeIndex) = .empty,
    prelude: std.ArrayList(NodeIndex) = .empty,
    shadow_counts: [4]usize = .{ 0, 0, 0, 0 },
    alias_exports: usize = 0,
    alias_module: usize = 0,
    final_exports: usize = 0,
    final_module: usize = 0,
    last_unconditional_module_whole: ?usize = null,
    order_counter: usize = 0,
    generated_counter: u32 = 0,
    has_default_export: bool = false,
    shared_default_local: ?[]const u8 = null,
    default_flag_local: ?[]const u8 = null,
    synthetic_star_specs: std.ArrayList([]const u8) = .empty,

    fn make(tree: *ast.Tree, options: Options) Ctx {
        const alloc = tree.allocator();
        return .{
            .tree = tree,
            .alloc = alloc,
            .options = options,
            .top_level_names = std.StringHashMap(void).init(alloc),
            .all_names = std.StringHashMap(void).init(alloc),
            .binding_counts = std.StringHashMap(usize).init(alloc),
            .const_strings = std.StringHashMap([]const u8).init(alloc),
            .whole_by_node = std.AutoHashMap(u32, usize).init(alloc),
            .op_by_node = std.AutoHashMap(u32, usize).init(alloc),
            .target_op_by_member = std.AutoHashMap(u32, usize).init(alloc),
            .require_by_name = std.StringHashMap(usize).init(alloc),
            .import_by_name = std.StringHashMap(usize).init(alloc),
            .plan_by_name = std.StringHashMap(usize).init(alloc),
            .namespaces = std.StringHashMap([]const u8).init(alloc),
            .converted_requires = std.AutoHashMap(u32, void).init(alloc),
            .allowed_refs = std.AutoHashMap(u32, void).init(alloc),
        };
    }

    fn failUnsupported(self: *Ctx, node: NodeIndex, comptime fmt: []const u8, args: anytype) Error {
        const message = try std.fmt.allocPrint(self.alloc, fmt, args);
        if (self.options.diagnostic) |diag| {
            diag.* = .{ .span = self.tree.span(node), .message = message };
        }
        return error.UnsupportedCommonJs;
    }

    fn run(self: *Ctx) Error!void {
        const program = self.tree.data(self.tree.root).program;
        self.top_statements = self.tree.extra(program.body);
        try self.collectTopLevel();
        try self.identities.append(self.alloc, .{ .kind = .initial });
        // Pass A: identities and the final alias state.
        try self.traverse(.identity);
        self.final_exports = self.alias_exports;
        self.final_module = self.alias_module;
        self.markIdentities();
        // Pass B: operations, with deferred code seeing the final
        // alias state.
        self.alias_exports = 0;
        self.alias_module = 0;
        self.order_counter = 0;
        try self.traverse(.ops);
        try self.buildPlans();
        try self.buildPrelude();

        const original_node_count = self.tree.nodes.len;
        var out: std.ArrayList(NodeIndex) = .empty;
        for (self.top_statements, 0..) |stmt, index| {
            try self.convertStatement(stmt, index, &out);
        }
        try self.rewriteInline(original_node_count);

        var final: std.ArrayList(NodeIndex) = .empty;
        if (self.options.synthetic_default and !self.has_default_export) {
            try out.append(self.alloc, try self.syntheticDefault());
        } else if (self.default_flag_local) |flag| {
            try out.append(self.alloc, try self.defaultFlagAssignment(flag));
        }
        try final.appendSlice(self.alloc, self.hoisted_imports.items);
        try final.appendSlice(self.alloc, self.prelude.items);
        try final.appendSlice(self.alloc, out.items);
        const range = try self.tree.addExtra(final.items);
        self.tree.setData(self.tree.root, .{ .program = .{
            .source_type = .module,
            .body = range,
            .hashbang = program.hashbang,
        } });
        self.tree.source_type = .module;
        try self.validateNoSurvivingRefs();
    }

    fn markIdentities(self: *Ctx) void {
        self.identities.items[self.final_module].is_final = true;
        for (self.whole_infos.items) |*whole| {
            if (whole.alias_ref) |ref| {
                if (whole.deferred) {
                    whole.identity = if (ref == .exports) self.final_exports else self.final_module;
                }
            }
            if (whole.target != .module) continue;
            const potential = whole.deferred or
                (whole.conditional and
                    (self.last_unconditional_module_whole == null or
                        whole.order > self.last_unconditional_module_whole.?));
            if (potential) self.identities.items[whole.identity].is_potential = true;
        }
    }

    // --- collection -------------------------------------------------

    fn collectTopLevel(self: *Ctx) Error!void {
        // Every binding/reference name in the module, so generated
        // locals never capture or shadow user code.
        const node_count = self.tree.nodes.len;
        var i: usize = 0;
        while (i < node_count) : (i += 1) {
            const index: NodeIndex = @fromBackingInt(@intCast(i));
            switch (self.tree.data(index)) {
                .binding_identifier => {
                    const name = self.nameOf(index);
                    try self.all_names.put(name, {});
                    const entry = try self.binding_counts.getOrPut(name);
                    if (!entry.found_existing) entry.value_ptr.* = 0;
                    entry.value_ptr.* += 1;
                },
                .identifier_reference => try self.all_names.put(self.nameOf(index), {}),
                else => {},
            }
        }
        for (self.top_statements) |stmt| {
            const decl = switch (self.tree.data(stmt)) {
                .export_named_declaration => |d| d.declaration,
                .export_default_declaration => |d| d.declaration,
                else => stmt,
            };
            if (decl == .null) continue;
            switch (self.tree.data(decl)) {
                .variable_declaration => |d| {
                    for (self.tree.extra(d.declarators)) |declarator| {
                        const vd = self.tree.data(declarator).variable_declarator;
                        try self.collectPatternNames(vd.id, &self.top_level_names);
                        if (self.tree.data(vd.id) == .binding_identifier) {
                            const name = self.nameOf(vd.id);
                            if (d.kind == .@"const" and vd.init != .null) {
                                if (try self.constString(vd.init)) |value| {
                                    try self.const_strings.put(name, value);
                                }
                            }
                            if (vd.init != .null) {
                                if (self.requireBase(vd.init)) |base| {
                                    if (base.props.len == 0) {
                                        if (self.requireSpecifier(base.call)) |spec| {
                                            const idx = self.require_bindings.items.len;
                                            try self.require_bindings.append(self.alloc, .{
                                                .name = name,
                                                .spec = spec,
                                                .declarator = declarator,
                                                .declaration = stmt,
                                            });
                                            try self.require_by_name.put(name, idx);
                                        }
                                    }
                                }
                            }
                        }
                    }
                },
                .function => |f| {
                    if (f.id != .null) try self.top_level_names.put(self.nameOf(f.id), {});
                },
                .class => |c| {
                    if (c.id != .null) try self.top_level_names.put(self.nameOf(c.id), {});
                },
                .import_declaration => |d| {
                    const spec = self.keyName(d.source) orelse "";
                    for (self.tree.extra(d.specifiers)) |spec_node| {
                        const binding: ?ImportBinding = switch (self.tree.data(spec_node)) {
                            .import_specifier => |s| .{
                                .local = self.nameOf(s.local),
                                .imported = self.keyName(s.imported) orelse "",
                                .spec = spec,
                            },
                            .import_default_specifier => |s| .{
                                .local = self.nameOf(s.local),
                                .imported = "default",
                                .spec = spec,
                            },
                            .import_namespace_specifier => |s| .{
                                .local = self.nameOf(s.local),
                                .imported = "*",
                                .spec = spec,
                                .namespace = true,
                            },
                            else => null,
                        };
                        if (binding) |b| {
                            try self.top_level_names.put(b.local, {});
                            const idx = self.import_bindings.items.len;
                            try self.import_bindings.append(self.alloc, b);
                            try self.import_by_name.put(b.local, idx);
                        }
                    }
                },
                .ts_import_equals_declaration => |d| {
                    try self.top_level_names.put(self.nameOf(d.id), {});
                },
                .ts_enum_declaration => |d| try self.top_level_names.put(self.nameOf(d.id), {}),
                else => {},
            }
        }
        // A top-level binding named exports/module/Object/require
        // shadows the CommonJS globals for the whole module.
        const relevant = [_][]const u8{ "exports", "module", "Object", "require" };
        for (relevant, 0..) |name, idx| {
            if (self.top_level_names.contains(name)) self.shadow_counts[idx] = 1;
        }
    }

    fn collectPatternNames(self: *Ctx, pattern: NodeIndex, into: *std.StringHashMap(void)) Error!void {
        if (pattern == .null) return;
        switch (self.tree.data(pattern)) {
            .binding_identifier => try into.put(self.nameOf(pattern), {}),
            .object_pattern => |p| {
                for (self.tree.extra(p.properties)) |prop| {
                    try self.collectPatternNames(self.tree.data(prop).binding_property.value, into);
                }
                if (p.rest != .null) try self.collectPatternNames(p.rest, into);
            },
            .array_pattern => |p| {
                for (self.tree.extra(p.elements)) |el| try self.collectPatternNames(el, into);
                if (p.rest != .null) try self.collectPatternNames(p.rest, into);
            },
            .assignment_pattern => |p| try self.collectPatternNames(p.left, into),
            .binding_rest_element => |p| try self.collectPatternNames(p.argument, into),
            .ts_parameter_property => |p| try self.collectPatternNames(p.parameter, into),
            else => {},
        }
    }

    fn relevantIndex(name: []const u8) ?usize {
        if (std.mem.eql(u8, name, "exports")) return 0;
        if (std.mem.eql(u8, name, "module")) return 1;
        if (std.mem.eql(u8, name, "Object")) return 2;
        if (std.mem.eql(u8, name, "require")) return 3;
        return null;
    }

    fn isShadowed(self: *Ctx, name: []const u8) bool {
        const idx = relevantIndex(name) orelse return false;
        return self.shadow_counts[idx] > 0;
    }

    // --- recognition ------------------------------------------------

    fn nameOf(self: *Ctx, index: NodeIndex) []const u8 {
        return switch (self.tree.data(index)) {
            .binding_identifier => |n| self.tree.string(n.name),
            .identifier_reference => |n| self.tree.string(n.name),
            .identifier_name => |n| self.tree.string(n.name),
            .label_identifier => |n| self.tree.string(n.name),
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
            std.mem.eql(u8, self.nameOf(index), name) and !self.isShadowed(name);
    }

    fn unwrap(self: *Ctx, index: NodeIndex) NodeIndex {
        var current = index;
        while (true) {
            current = switch (self.tree.data(current)) {
                .parenthesized_expression => |p| p.expression,
                .ts_as_expression => |p| p.expression,
                .ts_satisfies_expression => |p| p.expression,
                .ts_non_null_expression => |p| p.expression,
                .ts_instantiation_expression => |p| p.expression,
                .ts_type_assertion => |p| p.expression,
                else => return current,
            };
        }
    }

    fn isModuleExports(self: *Ctx, index: NodeIndex) bool {
        const m = switch (self.tree.data(self.unwrap(index))) {
            .member_expression => |m| m,
            else => return false,
        };
        if (m.computed) {
            const prop = self.constString(m.property) catch null;
            return self.isIdent(m.object, "module") and prop != null and
                std.mem.eql(u8, prop.?, "exports");
        }
        return self.isIdent(m.object, "module") and
            self.tree.data(m.property) == .identifier_name and
            std.mem.eql(u8, self.nameOf(m.property), "exports");
    }

    /// The alias target of a whole-object assignment left side, or
    /// of a bare alias reference (`exports` / `module.exports`).
    fn wholeTarget(self: *Ctx, index: NodeIndex) ?Target {
        const unwrapped = self.unwrap(index);
        if (self.isIdent(unwrapped, "exports")) return .exports;
        if (self.isModuleExports(unwrapped)) return .module;
        return null;
    }

    const PropTarget = struct { target: Target, name: ?[]const u8, dynamic: bool };

    /// `exports.<name>` / `module.exports.<name>` member node.
    fn propTarget(self: *Ctx, index: NodeIndex) ?PropTarget {
        const m = switch (self.tree.data(index)) {
            .member_expression => |m| m,
            else => return null,
        };
        const target: Target = if (self.isIdent(m.object, "exports"))
            .exports
        else if (self.isModuleExports(m.object))
            .module
        else
            return null;
        if (m.computed) {
            const name = self.constString(m.property) catch null;
            return .{ .target = target, .name = name, .dynamic = name == null };
        }
        if (self.tree.data(m.property) != .identifier_name) return null;
        return .{ .target = target, .name = self.nameOf(m.property), .dynamic = false };
    }

    fn constString(self: *Ctx, index: NodeIndex) Error!?[]const u8 {
        const unwrapped = self.unwrap(index);
        switch (self.tree.data(unwrapped)) {
            .string_literal => |n| return self.tree.string(n.value),
            .template_literal => |t| {
                if (self.tree.extra(t.expressions).len != 0) return null;
                const quasis = self.tree.extra(t.quasis);
                if (quasis.len != 1) return null;
                const element = self.tree.data(quasis[0]).template_element;
                if (element.is_cooked_undefined) return null;
                return self.tree.string(element.cooked);
            },
            .binary_expression => |b| {
                if (b.operator != .add) return null;
                const left = (try self.constString(b.left)) orelse return null;
                const right = (try self.constString(b.right)) orelse return null;
                return try std.mem.concat(self.alloc, u8, &.{ left, right });
            },
            .identifier_reference => {
                const name = self.nameOf(unwrapped);
                if (self.isShadowed(name)) return null;
                return self.const_strings.get(name);
            },
            else => return null,
        }
    }

    fn isTrueLiteral(self: *Ctx, index: NodeIndex) bool {
        return switch (self.tree.data(self.unwrap(index))) {
            .boolean_literal => |b| b.value,
            else => false,
        };
    }

    fn isRequireCall(self: *Ctx, index: NodeIndex) bool {
        const call = switch (self.tree.data(self.unwrap(index))) {
            .call_expression => |c| c,
            else => return false,
        };
        return self.isIdent(call.callee, "require");
    }

    fn requireSpecifier(self: *Ctx, call_index: NodeIndex) ?[]const u8 {
        const call = self.tree.data(self.unwrap(call_index)).call_expression;
        const args = self.tree.extra(call.arguments);
        if (args.len == 0) return null;
        return self.constString(args[0]) catch null;
    }

    const RequireBase = struct { call: NodeIndex, props: []const []const u8 };

    fn requireBase(self: *Ctx, index: NodeIndex) ?RequireBase {
        const unwrapped = self.unwrap(index);
        if (self.isRequireCall(unwrapped)) return .{ .call = unwrapped, .props = &.{} };
        const m = switch (self.tree.data(unwrapped)) {
            .member_expression => |m| m,
            else => return null,
        };
        const base = self.requireBase(m.object) orelse return null;
        const prop: []const u8 = if (m.computed)
            (self.constString(m.property) catch null) orelse return null
        else if (self.tree.data(m.property) == .identifier_name)
            self.nameOf(m.property)
        else
            return null;
        var props: std.ArrayList([]const u8) = .empty;
        props.appendSlice(self.alloc, base.props) catch return null;
        props.append(self.alloc, prop) catch return null;
        return .{ .call = base.call, .props = props.items };
    }

    /// Properties of an object literal that converts to named
    /// exports, or null when it is not plain (method/getter/setter,
    /// spread, dynamic computed key, `__proto__`). Reserved-word and
    /// string keys are plain: they export through generated locals.
    fn plainObjectProps(self: *Ctx, value: NodeIndex) Error!?[]const PlainProp {
        const obj = switch (self.tree.data(self.unwrap(value))) {
            .object_expression => |o| o,
            else => return null,
        };
        var props: std.ArrayList(PlainProp) = .empty;
        for (self.tree.extra(obj.properties)) |prop_index| {
            const prop = switch (self.tree.data(prop_index)) {
                .object_property => |p| p,
                else => return null,
            };
            if (prop.method or prop.kind != .init) return null;
            const key = if (prop.computed)
                (try self.constString(prop.key)) orelse return null
            else
                self.keyName(prop.key) orelse return null;
            if (std.mem.eql(u8, key, "__proto__")) return null;
            try props.append(self.alloc, .{ .key = key, .index = prop_index, .value = prop.value });
        }
        return props.items;
    }

    fn identityFor(self: *Ctx, target: Target) usize {
        return if (target == .exports) self.alias_exports else self.alias_module;
    }

    fn setIdentityFor(self: *Ctx, target: Target, identity: usize) void {
        if (target == .exports) {
            self.alias_exports = identity;
        } else {
            self.alias_module = identity;
        }
    }

    fn nextOrder(self: *Ctx) usize {
        const order = self.order_counter;
        self.order_counter += 1;
        return order;
    }

    fn addOp(self: *Ctx, op: Op) Error!usize {
        var stored = op;
        stored.order = self.nextOrder();
        const idx = self.ops.items.len;
        try self.ops.append(self.alloc, stored);
        return idx;
    }

    // --- traversal --------------------------------------------------
    // One iterative walk serves both passes. It tracks lexical
    // shadowing of exports/module/Object/require, whether code is
    // deferred (function bodies, field initializers) or conditional
    // (branches, loops, try), and the current alias identities.
    // Conditional and deferred regions restore the alias state on
    // exit, so the state after the walk is the top-level state.

    fn traverse(self: *Ctx, mode: TraverseMode) Error!void {
        var stack: std.ArrayList(Frame) = .empty;
        try stack.append(self.alloc, .{ .node = self.tree.root });
        while (stack.pop()) |frame| {
            switch (frame.kind) {
                .exit => {
                    try self.runExitAction(mode, frame);
                    for (frame.shadow_delta, 0..) |delta, idx| {
                        self.shadow_counts[idx] -= delta;
                    }
                    if (frame.restore_state) {
                        self.alias_exports = frame.saved_exports;
                        self.alias_module = frame.saved_module;
                    }
                },
                .restore_state => {
                    self.alias_exports = frame.saved_exports;
                    self.alias_module = frame.saved_module;
                },
                .set_final_state => {
                    if (mode == .ops) {
                        self.alias_exports = self.final_exports;
                        self.alias_module = self.final_module;
                    }
                },
                .node => try self.enterNode(mode, &stack, frame),
            }
        }
    }

    fn pushNode(self: *Ctx, stack: *std.ArrayList(Frame), node: NodeIndex, parent: NodeIndex, context: Context) Error!void {
        if (node == .null) return;
        try stack.append(self.alloc, .{ .node = node, .parent = parent, .context = context });
    }

    fn pushRange(self: *Ctx, stack: *std.ArrayList(Frame), range: ast.IndexRange, parent: NodeIndex, context: Context) Error!void {
        const items = self.tree.extra(range);
        var i = items.len;
        while (i > 0) {
            i -= 1;
            try self.pushNode(stack, items[i], parent, context);
        }
    }

    fn pushGenericChildren(self: *Ctx, stack: *std.ArrayList(Frame), node: NodeIndex, context: Context) Error!void {
        switch (self.tree.data(node)) {
            inline else => |payload| {
                const T = @TypeOf(payload);
                if (@typeInfo(T) == .@"struct") {
                    const info = @typeInfo(T).@"struct";
                    inline for (0..info.field_names.len) |rev| {
                        const idx = info.field_names.len - 1 - rev;
                        const Field = info.field_types[idx];
                        if (Field == NodeIndex) {
                            try self.pushNode(stack, @field(payload, info.field_names[idx]), node, context);
                        } else if (Field == ast.IndexRange) {
                            try self.pushRange(stack, @field(payload, info.field_names[idx]), node, context);
                        }
                    }
                }
            },
        }
    }

    fn patternDelta(self: *Ctx, pattern: NodeIndex, delta: *[4]u8) void {
        if (pattern == .null) return;
        switch (self.tree.data(pattern)) {
            .binding_identifier => {
                if (relevantIndex(self.nameOf(pattern))) |idx| delta[idx] += 1;
            },
            .object_pattern => |p| {
                for (self.tree.extra(p.properties)) |prop| {
                    self.patternDelta(self.tree.data(prop).binding_property.value, delta);
                }
                self.patternDelta(p.rest, delta);
            },
            .array_pattern => |p| {
                for (self.tree.extra(p.elements)) |el| self.patternDelta(el, delta);
                self.patternDelta(p.rest, delta);
            },
            .assignment_pattern => |p| self.patternDelta(p.left, delta),
            .binding_rest_element => |p| self.patternDelta(p.argument, delta),
            .ts_parameter_property => |p| self.patternDelta(p.parameter, delta),
            else => {},
        }
    }

    fn declarationDelta(self: *Ctx, stmt: NodeIndex, delta: *[4]u8, include_var: bool) void {
        const decl = switch (self.tree.data(stmt)) {
            .export_named_declaration => |d| d.declaration,
            .export_default_declaration => |d| d.declaration,
            else => stmt,
        };
        if (decl == .null) return;
        switch (self.tree.data(decl)) {
            .variable_declaration => |d| {
                if (d.kind == .@"var" and !include_var) return;
                for (self.tree.extra(d.declarators)) |declarator| {
                    self.patternDelta(self.tree.data(declarator).variable_declarator.id, delta);
                }
            },
            .function => |f| {
                if (f.id != .null) {
                    if (relevantIndex(self.nameOf(f.id))) |idx| delta[idx] += 1;
                }
            },
            .class => |c| {
                if (c.id != .null) {
                    if (relevantIndex(self.nameOf(c.id))) |idx| delta[idx] += 1;
                }
            },
            .import_declaration => |d| {
                for (self.tree.extra(d.specifiers)) |spec| {
                    const local = switch (self.tree.data(spec)) {
                        .import_specifier => |s| s.local,
                        .import_default_specifier => |s| s.local,
                        .import_namespace_specifier => |s| s.local,
                        else => continue,
                    };
                    if (relevantIndex(self.nameOf(local))) |idx| delta[idx] += 1;
                }
            },
            else => {},
        }
    }

    fn varHoistDelta(self: *Ctx, node: NodeIndex, delta: *[4]u8) void {
        if (node == .null) return;
        switch (self.tree.data(node)) {
            .variable_declaration => |d| {
                if (d.kind == .@"var") {
                    for (self.tree.extra(d.declarators)) |declarator| {
                        self.patternDelta(self.tree.data(declarator).variable_declarator.id, delta);
                    }
                }
            },
            .block_statement => |b| {
                for (self.tree.extra(b.body)) |stmt| self.varHoistDelta(stmt, delta);
            },
            .if_statement => |s| {
                self.varHoistDelta(s.consequent, delta);
                self.varHoistDelta(s.alternate, delta);
            },
            .for_statement => |s| {
                self.varHoistDelta(s.init, delta);
                self.varHoistDelta(s.body, delta);
            },
            .for_in_statement => |s| {
                self.varHoistDelta(s.left, delta);
                self.varHoistDelta(s.body, delta);
            },
            .for_of_statement => |s| {
                self.varHoistDelta(s.left, delta);
                self.varHoistDelta(s.body, delta);
            },
            .while_statement => |s| self.varHoistDelta(s.body, delta),
            .do_while_statement => |s| self.varHoistDelta(s.body, delta),
            .try_statement => |s| {
                self.varHoistDelta(s.block, delta);
                self.varHoistDelta(s.handler, delta);
                self.varHoistDelta(s.finalizer, delta);
            },
            .catch_clause => |s| self.varHoistDelta(s.body, delta),
            .switch_statement => |s| {
                for (self.tree.extra(s.cases)) |case_node| {
                    for (self.tree.extra(self.tree.data(case_node).switch_case.consequent)) |stmt| {
                        self.varHoistDelta(stmt, delta);
                    }
                }
            },
            .labeled_statement => |s| self.varHoistDelta(s.body, delta),
            .with_statement => |s| self.varHoistDelta(s.body, delta),
            else => {},
        }
    }

    fn scopeDelta(self: *Ctx, node: NodeIndex) [4]u8 {
        var delta = [4]u8{ 0, 0, 0, 0 };
        switch (self.tree.data(node)) {
            .block_statement => |b| {
                for (self.tree.extra(b.body)) |stmt| self.declarationDelta(stmt, &delta, false);
            },
            .static_block => |b| {
                for (self.tree.extra(b.body)) |stmt| self.declarationDelta(stmt, &delta, true);
            },
            .switch_statement => |s| {
                for (self.tree.extra(s.cases)) |case_node| {
                    for (self.tree.extra(self.tree.data(case_node).switch_case.consequent)) |stmt| {
                        self.declarationDelta(stmt, &delta, false);
                    }
                }
            },
            .catch_clause => |c| self.patternDelta(c.param, &delta),
            .for_statement => |s| {
                if (s.init != .null and self.tree.data(s.init) == .variable_declaration) {
                    self.declarationDelta(s.init, &delta, false);
                }
            },
            .for_in_statement => |s| {
                if (self.tree.data(s.left) == .variable_declaration) {
                    self.declarationDelta(s.left, &delta, false);
                }
            },
            .for_of_statement => |s| {
                if (self.tree.data(s.left) == .variable_declaration) {
                    self.declarationDelta(s.left, &delta, false);
                }
            },
            .function => |f| {
                if (f.id != .null) {
                    if (relevantIndex(self.nameOf(f.id))) |idx| delta[idx] += 1;
                }
                const params = self.tree.data(f.params).formal_parameters;
                for (self.tree.extra(params.items)) |param| {
                    self.patternDelta(self.tree.data(param).formal_parameter.pattern, &delta);
                }
                self.patternDelta(params.rest, &delta);
                if (f.body != .null and self.tree.data(f.body) == .function_body) {
                    for (self.tree.extra(self.tree.data(f.body).function_body.body)) |stmt| {
                        self.declarationDelta(stmt, &delta, true);
                        self.varHoistDelta(stmt, &delta);
                    }
                }
            },
            .arrow_function_expression => |f| {
                const params = self.tree.data(f.params).formal_parameters;
                for (self.tree.extra(params.items)) |param| {
                    self.patternDelta(self.tree.data(param).formal_parameter.pattern, &delta);
                }
                self.patternDelta(params.rest, &delta);
                if (self.tree.data(f.body) == .function_body) {
                    for (self.tree.extra(self.tree.data(f.body).function_body.body)) |stmt| {
                        self.declarationDelta(stmt, &delta, true);
                        self.varHoistDelta(stmt, &delta);
                    }
                }
            },
            .class => |c| {
                if (c.id != .null) {
                    if (relevantIndex(self.nameOf(c.id))) |idx| delta[idx] += 1;
                }
            },
            else => {},
        }
        return delta;
    }

    fn isSimpleTop(self: *Ctx, frame: Frame) bool {
        if (frame.context.deferred or frame.context.conditional) return false;
        const top_stmt = frame.context.top_stmt orelse return false;
        if (top_stmt >= self.top_statements.len) return false;
        return frame.parent == self.top_statements[top_stmt] and
            self.tree.data(frame.parent) == .expression_statement;
    }

    fn enterNode(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame) Error!void {
        const node = frame.node;
        if (node == .null) return;
        const data = self.tree.data(node);
        const tag_name = @tagName(data);
        // Type-only subtrees never contain runtime references,
        // except the expression wrappers handled below.
        if (std.mem.startsWith(u8, tag_name, "ts_")) {
            switch (data) {
                .ts_as_expression => |p| try self.pushNode(stack, p.expression, node, frame.context),
                .ts_satisfies_expression => |p| try self.pushNode(stack, p.expression, node, frame.context),
                .ts_non_null_expression => |p| try self.pushNode(stack, p.expression, node, frame.context),
                .ts_instantiation_expression => |p| try self.pushNode(stack, p.expression, node, frame.context),
                .ts_type_assertion => |p| try self.pushNode(stack, p.expression, node, frame.context),
                .ts_export_assignment => |p| try self.enterExportAssignment(mode, stack, frame, p.expression),
                else => {},
            }
            return;
        }

        var child_context = frame.context;
        child_context.pattern_target = false;
        var restore_state = false;
        const saved_exports = self.alias_exports;
        const saved_module = self.alias_module;
        switch (data) {
            .function, .arrow_function_expression => {
                restore_state = true;
                child_context = .{ .deferred = true };
                if (mode == .ops) {
                    // Deferred code runs after module evaluation, so
                    // it sees the final alias identities.
                    self.alias_exports = self.final_exports;
                    self.alias_module = self.final_module;
                }
            },
            .if_statement,
            .conditional_expression,
            .logical_expression,
            .while_statement,
            .do_while_statement,
            .for_statement,
            .for_in_statement,
            .for_of_statement,
            .try_statement,
            .switch_statement,
            .with_statement,
            .class,
            => restore_state = true,
            else => {},
        }
        const delta = self.scopeDelta(node);
        const has_delta = delta[0] + delta[1] + delta[2] + delta[3] > 0;
        if (has_delta or restore_state) {
            for (delta, 0..) |d, idx| self.shadow_counts[idx] += d;
            try stack.append(self.alloc, .{
                .kind = .exit,
                .node = node,
                .parent = frame.parent,
                .context = frame.context,
                .saved_exports = saved_exports,
                .saved_module = saved_module,
                .restore_state = restore_state,
                .shadow_delta = delta,
            });
        }

        switch (data) {
            .program => |p| {
                const body = self.tree.extra(p.body);
                var i = body.len;
                while (i > 0) {
                    i -= 1;
                    try self.pushNode(stack, body[i], node, .{ .top_stmt = i });
                }
            },
            .assignment_expression => try self.enterAssignment(mode, stack, frame),
            .update_expression => try self.enterUpdate(mode, stack, frame),
            .call_expression => try self.enterCall(mode, stack, frame),
            .member_expression => try self.enterMember(mode, stack, frame),
            .identifier_reference => try self.enterIdentifier(mode, frame),
            .unary_expression => try self.enterUnary(mode, stack, frame),
            .if_statement => |s| {
                var branch = child_context;
                branch.conditional = true;
                try self.pushNode(stack, s.alternate, node, branch);
                try stack.append(self.alloc, .{
                    .kind = .restore_state,
                    .saved_exports = self.alias_exports,
                    .saved_module = self.alias_module,
                });
                try self.pushNode(stack, s.consequent, node, branch);
                try self.pushNode(stack, s.@"test", node, child_context);
            },
            .conditional_expression => |s| {
                var branch = child_context;
                branch.conditional = true;
                try self.pushNode(stack, s.alternate, node, branch);
                try stack.append(self.alloc, .{
                    .kind = .restore_state,
                    .saved_exports = self.alias_exports,
                    .saved_module = self.alias_module,
                });
                try self.pushNode(stack, s.consequent, node, branch);
                try self.pushNode(stack, s.@"test", node, child_context);
            },
            .logical_expression => |s| {
                var branch = child_context;
                branch.conditional = true;
                try self.pushNode(stack, s.right, node, branch);
                try self.pushNode(stack, s.left, node, child_context);
            },
            .while_statement => |s| {
                var branch = child_context;
                branch.conditional = true;
                try self.pushNode(stack, s.body, node, branch);
                try self.pushNode(stack, s.@"test", node, branch);
            },
            .do_while_statement => |s| {
                var branch = child_context;
                branch.conditional = true;
                try self.pushNode(stack, s.@"test", node, branch);
                try self.pushNode(stack, s.body, node, branch);
            },
            .for_statement => |s| {
                var branch = child_context;
                branch.conditional = true;
                try self.pushNode(stack, s.update, node, branch);
                try self.pushNode(stack, s.body, node, branch);
                try self.pushNode(stack, s.@"test", node, branch);
                try self.pushNode(stack, s.init, node, child_context);
            },
            .for_in_statement => |s| try self.enterForInOf(mode, stack, frame, s.left, s.right, s.body),
            .for_of_statement => |s| try self.enterForInOf(mode, stack, frame, s.left, s.right, s.body),
            .try_statement => |s| {
                var branch = child_context;
                branch.conditional = true;
                try self.pushNode(stack, s.finalizer, node, branch);
                try stack.append(self.alloc, .{
                    .kind = .restore_state,
                    .saved_exports = self.alias_exports,
                    .saved_module = self.alias_module,
                });
                try self.pushNode(stack, s.handler, node, branch);
                try stack.append(self.alloc, .{
                    .kind = .restore_state,
                    .saved_exports = self.alias_exports,
                    .saved_module = self.alias_module,
                });
                try self.pushNode(stack, s.block, node, branch);
            },
            .switch_statement => |s| {
                var branch = child_context;
                branch.conditional = true;
                try self.pushRange(stack, s.cases, node, branch);
                try self.pushNode(stack, s.discriminant, node, child_context);
            },
            .with_statement => |s| {
                var branch = child_context;
                branch.conditional = true;
                try self.pushNode(stack, s.body, node, branch);
                try self.pushNode(stack, s.object, node, child_context);
            },
            .function => |f| {
                try self.pushNode(stack, f.body, node, child_context);
                try self.pushNode(stack, f.params, node, child_context);
            },
            .arrow_function_expression => |f| {
                try self.pushNode(stack, f.body, node, child_context);
                try self.pushNode(stack, f.params, node, child_context);
            },
            .formal_parameters => |p| {
                try self.pushNode(stack, p.rest, node, frame.context);
                try self.pushRange(stack, p.items, node, frame.context);
            },
            .formal_parameter => |p| try self.pushNode(stack, p.pattern, node, frame.context),
            .class => |c| {
                try self.pushNode(stack, c.body, node, child_context);
                try self.pushNode(stack, c.super_class, node, child_context);
                try self.pushRange(stack, c.decorators, node, child_context);
            },
            .class_body => |b| try self.pushRange(stack, b.body, node, frame.context),
            .method_definition => |m| {
                try self.pushNode(stack, m.value, node, frame.context);
                if (m.computed) try self.pushNode(stack, m.key, node, frame.context);
                try self.pushRange(stack, m.decorators, node, frame.context);
            },
            .property_definition => |p| {
                if (p.value != .null) {
                    if (p.static) {
                        try self.pushNode(stack, p.value, node, frame.context);
                    } else {
                        // Instance field initializers run at
                        // construction: deferred, final aliases.
                        try stack.append(self.alloc, .{
                            .kind = .restore_state,
                            .saved_exports = self.alias_exports,
                            .saved_module = self.alias_module,
                        });
                        try self.pushNode(stack, p.value, node, .{ .deferred = true });
                        try stack.append(self.alloc, .{ .kind = .set_final_state });
                    }
                }
                if (p.computed) try self.pushNode(stack, p.key, node, frame.context);
                try self.pushRange(stack, p.decorators, node, frame.context);
            },
            .static_block => |b| {
                var branch = frame.context;
                branch.conditional = true;
                try self.pushRange(stack, b.body, node, branch);
            },
            .object_expression => |o| try self.pushRange(stack, o.properties, node, frame.context),
            .object_property => |p| {
                try self.pushNode(stack, p.value, node, frame.context);
                if (p.computed) try self.pushNode(stack, p.key, node, frame.context);
            },
            .variable_declaration => |d| try self.pushRange(stack, d.declarators, node, frame.context),
            .variable_declarator => |d| {
                try self.pushNode(stack, d.id, node, frame.context);
                try self.pushNode(stack, d.init, node, frame.context);
            },
            .object_pattern,
            .array_pattern,
            .binding_property,
            .assignment_pattern,
            .binding_rest_element,
            => try self.enterPattern(mode, stack, frame),
            .binding_identifier,
            .identifier_name,
            .label_identifier,
            .private_identifier,
            .jsx_identifier,
            .directive,
            => {},
            .import_declaration, .export_all_declaration => {},
            .export_named_declaration => |d| {
                if (mode == .ops and d.source == .null) {
                    for (self.tree.extra(d.specifiers)) |spec| {
                        const local = self.tree.data(spec).export_specifier.local;
                        if (self.tree.data(local) == .identifier_reference) {
                            const name = self.nameOf(local);
                            if (relevantIndex(name) != null and !self.isShadowed(name) and
                                !std.mem.eql(u8, name, "Object"))
                            {
                                return self.failUnsupported(spec, "unsupported CommonJS export pattern: export {{ {s} }} re-exports the CommonJS {s} object, which has no ESM binding; rewrite it as named exports (exports.<name> = ...) or module.exports = ...", .{ name, name });
                            }
                        }
                    }
                }
                try self.pushNode(stack, d.declaration, node, frame.context);
            },
            .export_default_declaration => |d| try self.pushNode(stack, d.declaration, node, frame.context),
            .jsx_opening_element => |e| try self.pushRange(stack, e.attributes, node, frame.context),
            else => try self.pushGenericChildren(stack, node, child_context),
        }
    }

    fn enterPattern(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame) Error!void {
        _ = mode;
        const node = frame.node;
        var pattern_context = frame.context;
        var expr_context = frame.context;
        expr_context.pattern_target = false;
        switch (self.tree.data(node)) {
            .object_pattern => |p| {
                try self.pushNode(stack, p.rest, node, pattern_context);
                try self.pushRange(stack, p.properties, node, pattern_context);
            },
            .array_pattern => |p| {
                try self.pushNode(stack, p.rest, node, pattern_context);
                try self.pushRange(stack, p.elements, node, pattern_context);
            },
            .binding_property => |p| {
                try self.pushNode(stack, p.value, node, pattern_context);
                if (p.computed) try self.pushNode(stack, p.key, node, expr_context);
            },
            .assignment_pattern => |p| {
                try self.pushNode(stack, p.left, node, pattern_context);
                try self.pushNode(stack, p.right, node, expr_context);
            },
            .binding_rest_element => |p| try self.pushNode(stack, p.argument, node, pattern_context),
            else => unreachable,
        }
        _ = &pattern_context;
    }

    fn enterForInOf(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame, left: NodeIndex, right: NodeIndex, body: NodeIndex) Error!void {
        _ = mode;
        var branch = frame.context;
        branch.conditional = true;
        var target_context = branch;
        target_context.pattern_target = self.tree.data(left) != .variable_declaration;
        try self.pushNode(stack, body, frame.node, branch);
        try self.pushNode(stack, left, frame.node, target_context);
        try self.pushNode(stack, right, frame.node, frame.context);
    }

    fn enterExportAssignment(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame, expression: NodeIndex) Error!void {
        // TypeScript `export = expr` is `module.exports = expr`.
        const simple_top = frame.parent == self.tree.root or
            (frame.context.top_stmt != null and
                frame.node == self.top_statements[frame.context.top_stmt.?]);
        if (mode == .identity) {
            if (!self.whole_by_node.contains(@backingInt(frame.node))) {
                const identity = try self.createIdentity(frame, .module, expression);
                const idx = self.whole_infos.items.len;
                try self.whole_infos.append(self.alloc, .{
                    .node = frame.node,
                    .identity = identity,
                    .target = .module,
                    .value_node = expression,
                    .is_creation = true,
                    .conditional = frame.context.conditional,
                    .deferred = frame.context.deferred,
                    .simple_top = simple_top,
                    .top_stmt = frame.context.top_stmt,
                    .order = self.nextOrder(),
                });
                try self.whole_by_node.put(@backingInt(frame.node), idx);
                if (!frame.context.conditional and !frame.context.deferred) {
                    self.last_unconditional_module_whole = self.whole_infos.items[idx].order;
                }
            }
        }
        const whole_idx = self.whole_by_node.get(@backingInt(frame.node)).?;
        try stack.append(self.alloc, .{
            .kind = .exit,
            .node = frame.node,
            .parent = frame.parent,
            .context = frame.context,
            .exit_action = .whole_assignment,
            .captured_identity = self.whole_infos.items[whole_idx].identity,
            .captured_target = .module,
            .captured_value = expression,
            .captured_info = whole_idx,
        });
        try self.pushNode(stack, expression, frame.node, frame.context);
    }

    fn createIdentity(self: *Ctx, frame: Frame, target: Target, value: NodeIndex) Error!usize {
        _ = target;
        const unwrapped = self.unwrap(value);
        var identity: Identity = .{
            .kind = .value,
            .creation_node = frame.node,
            .value_node = value,
            .top_stmt = frame.context.top_stmt,
            .conditional = frame.context.conditional,
            .deferred = frame.context.deferred,
            .simple_top = self.isSimpleTop(frame),
        };
        if (try self.plainObjectProps(unwrapped)) |props| {
            identity.kind = .plain;
            identity.plain_props = props;
        } else if (self.requireBase(unwrapped)) |base| {
            if (self.requireSpecifier(base.call)) |spec| {
                identity.require_spec = spec;
                identity.require_props = base.props;
            }
        }
        const idx = self.identities.items.len;
        try self.identities.append(self.alloc, identity);
        return idx;
    }

    fn enterAssignment(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame) Error!void {
        const node = frame.node;
        const assign = self.tree.data(node).assignment_expression;
        const left = self.unwrap(assign.left);
        if (assign.operator == .assign) {
            if (self.wholeTarget(left)) |target| {
                try self.enterWholeAssignment(mode, stack, frame, target, assign.right);
                return;
            }
        } else if (self.wholeTarget(left) != null) {
            if (mode == .ops) {
                return self.failUnsupported(node, "unsupported CommonJS export pattern: compound assignment to {s} cannot be converted to ESM exports; rewrite it as a plain assignment (module.exports = ...)", .{if (self.wholeTarget(left).? == .exports) "exports" else "module.exports"});
            }
            try self.pushNode(stack, assign.right, node, frame.context);
            return;
        }
        if (self.propTarget(left)) |prop| {
            if (prop.dynamic) {
                if (mode == .ops) {
                    return self.failUnsupported(left, "unsupported CommonJS export pattern: assignment to {s}[<computed>] has a dynamic export name; use a static name ({s}.<name> = ... or {s}[\"<name>\"] = ...)", .{
                        if (prop.target == .exports) "exports" else "module.exports",
                        if (prop.target == .exports) "exports" else "module.exports",
                        if (prop.target == .exports) "exports" else "module.exports",
                    });
                }
                try self.pushNode(stack, assign.right, node, frame.context);
                return;
            }
            const identity = self.identityFor(prop.target);
            try stack.append(self.alloc, .{
                .kind = .exit,
                .node = node,
                .parent = frame.parent,
                .context = frame.context,
                .exit_action = .prop_assignment,
                .captured_identity = identity,
                .captured_name = prop.name,
                .captured_target = prop.target,
                .captured_value = assign.right,
                .captured_operator = assign.operator,
            });
            try self.pushNode(stack, assign.right, node, frame.context);
            return;
        }
        switch (self.tree.data(left)) {
            .object_pattern, .array_pattern => {
                var pattern_context = frame.context;
                pattern_context.pattern_target = true;
                try self.pushNode(stack, left, node, pattern_context);
                try self.pushNode(stack, assign.right, node, frame.context);
            },
            .identifier_reference => {
                const name = self.nameOf(left);
                if (mode == .ops and relevantIndex(name) != null and !self.isShadowed(name) and
                    !std.mem.eql(u8, name, "Object"))
                {
                    return self.failUnsupported(node, "unsupported CommonJS export pattern: assignment to the CommonJS {s} binding cannot be converted to ESM; rewrite it with named exports or module.exports = ...", .{name});
                }
                if (self.require_by_name.get(name)) |idx| {
                    self.require_bindings.items[idx].use_count += 1;
                }
                try self.pushNode(stack, assign.right, node, frame.context);
            },
            else => {
                try self.pushNode(stack, assign.right, node, frame.context);
                try self.pushNode(stack, assign.left, node, frame.context);
            },
        }
    }

    fn enterWholeAssignment(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame, target: Target, right: NodeIndex) Error!void {
        const node = frame.node;
        const unwrapped_right = self.unwrap(right);
        const alias_ref = self.wholeTarget(unwrapped_right);
        const chained_whole = self.tree.data(unwrapped_right) == .assignment_expression and
            self.tree.data(unwrapped_right).assignment_expression.operator == .assign and
            self.wholeTarget(self.unwrap(self.tree.data(unwrapped_right).assignment_expression.left)) != null;
        var whole_idx: usize = undefined;
        if (mode == .identity) {
            if (self.whole_by_node.get(@backingInt(node))) |existing| {
                whole_idx = existing;
            } else {
                var identity: usize = 0;
                var is_creation = false;
                if (alias_ref) |ref| {
                    identity = self.identityFor(ref);
                } else if (chained_whole) {
                    identity = 0; // resolved on exit from the inner assignment
                } else {
                    identity = try self.createIdentity(frame, target, right);
                    is_creation = true;
                }
                whole_idx = self.whole_infos.items.len;
                try self.whole_infos.append(self.alloc, .{
                    .node = node,
                    .identity = identity,
                    .target = target,
                    .value_node = right,
                    .alias_ref = alias_ref,
                    .is_creation = is_creation,
                    .conditional = frame.context.conditional,
                    .deferred = frame.context.deferred,
                    .simple_top = self.isSimpleTop(frame),
                    .top_stmt = frame.context.top_stmt,
                    .order = self.nextOrder(),
                });
                try self.whole_by_node.put(@backingInt(node), whole_idx);
                if (target == .module and !frame.context.conditional and !frame.context.deferred) {
                    self.last_unconditional_module_whole = self.whole_infos.items[whole_idx].order;
                }
            }
        } else {
            whole_idx = self.whole_by_node.get(@backingInt(node)).?;
        }
        const identity = if (alias_ref) |ref|
            self.identityFor(ref)
        else
            self.whole_infos.items[whole_idx].identity;
        try stack.append(self.alloc, .{
            .kind = .exit,
            .node = node,
            .parent = frame.parent,
            .context = frame.context,
            .exit_action = .whole_assignment,
            .captured_identity = identity,
            .captured_target = target,
            .captured_value = right,
            .captured_info = whole_idx,
        });
        if (alias_ref == null) {
            try self.pushNode(stack, right, node, frame.context);
        }
    }

    fn enterUpdate(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame) Error!void {
        const node = frame.node;
        const update = self.tree.data(node).update_expression;
        const argument = self.unwrap(update.argument);
        if (self.propTarget(argument)) |prop| {
            if (prop.dynamic) {
                if (mode == .ops) {
                    return self.failUnsupported(argument, "unsupported CommonJS export pattern: update of {s}[<computed>] has a dynamic export name; use a static name", .{if (prop.target == .exports) "exports" else "module.exports"});
                }
                return;
            }
            if (mode == .ops) {
                const op_idx = try self.addOp(.{
                    .kind = .write,
                    .node = node,
                    .parent = frame.parent,
                    .name = prop.name,
                    .identity = self.identityFor(prop.target),
                    .target = prop.target,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                    .update = true,
                });
                try self.op_by_node.put(@backingInt(node), op_idx);
                try self.target_op_by_member.put(@backingInt(argument), op_idx);
            }
            return;
        }
        if (self.wholeTarget(argument) != null) {
            if (mode == .ops) {
                return self.failUnsupported(node, "unsupported CommonJS export pattern: update of the CommonJS exports object cannot be converted to ESM exports", .{});
            }
            return;
        }
        try self.pushNode(stack, update.argument, node, frame.context);
    }

    fn enterUnary(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame) Error!void {
        const node = frame.node;
        const unary = self.tree.data(node).unary_expression;
        const argument = self.unwrap(unary.argument);
        if (unary.operator == .delete) {
            if (self.propTarget(argument)) |prop| {
                if (prop.dynamic) {
                    if (mode == .ops) {
                        return self.failUnsupported(argument, "unsupported CommonJS export pattern: delete of {s}[<computed>] has a dynamic export name; use a static name", .{if (prop.target == .exports) "exports" else "module.exports"});
                    }
                    return;
                }
                if (mode == .ops) {
                    const op_idx = try self.addOp(.{
                        .kind = .delete_op,
                        .node = node,
                        .parent = frame.parent,
                        .name = prop.name,
                        .identity = self.identityFor(prop.target),
                        .target = prop.target,
                        .top_stmt = frame.context.top_stmt,
                        .deferred = frame.context.deferred,
                        .conditional = frame.context.conditional,
                    });
                    try self.op_by_node.put(@backingInt(node), op_idx);
                }
                return;
            }
            if (self.wholeTarget(argument) != null or
                (self.tree.data(argument) == .identifier_reference and
                    relevantIndex(self.nameOf(argument)) != null and
                    !self.isShadowed(self.nameOf(argument))))
            {
                if (mode == .ops) {
                    return self.failUnsupported(node, "unsupported CommonJS export pattern: delete of the CommonJS exports object cannot be converted to ESM exports", .{});
                }
                return;
            }
        }
        if (unary.operator == .typeof) {
            if (self.tree.data(argument) == .identifier_reference) {
                const name = self.nameOf(argument);
                if (relevantIndex(name) != null and !self.isShadowed(name) and
                    !std.mem.eql(u8, name, "Object"))
                {
                    if (mode == .ops) {
                        const op_idx = try self.addOp(.{
                            .kind = .typeof_bare,
                            .node = node,
                            .parent = frame.parent,
                            .name = name,
                            .identity = if (std.mem.eql(u8, name, "exports"))
                                self.alias_exports
                            else
                                self.alias_module,
                            .target = if (std.mem.eql(u8, name, "exports")) .exports else .module,
                            .top_stmt = frame.context.top_stmt,
                            .deferred = frame.context.deferred,
                            .conditional = frame.context.conditional,
                        });
                        try self.op_by_node.put(@backingInt(node), op_idx);
                    }
                    return;
                }
            }
            if (self.isModuleExports(argument)) {
                if (mode == .ops) {
                    const op_idx = try self.addOp(.{
                        .kind = .typeof_bare,
                        .node = node,
                        .parent = frame.parent,
                        .name = "module.exports",
                        .identity = self.alias_module,
                        .target = .module,
                        .top_stmt = frame.context.top_stmt,
                        .deferred = frame.context.deferred,
                        .conditional = frame.context.conditional,
                    });
                    try self.op_by_node.put(@backingInt(node), op_idx);
                }
                return;
            }
        }
        try self.pushNode(stack, unary.argument, node, frame.context);
    }

    fn enterMember(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame) Error!void {
        const node = frame.node;
        const member = self.tree.data(node).member_expression;
        if (frame.context.pattern_target) {
            if (self.propTarget(node)) |prop| {
                if (prop.dynamic) {
                    if (mode == .ops) {
                        return self.failUnsupported(node, "unsupported CommonJS export pattern: destructuring assignment to {s}[<computed>] has a dynamic export name; use a static name", .{if (prop.target == .exports) "exports" else "module.exports"});
                    }
                    return;
                }
                if (mode == .ops) {
                    const op_idx = try self.addOp(.{
                        .kind = .write,
                        .node = node,
                        .parent = frame.parent,
                        .name = prop.name,
                        .identity = self.identityFor(prop.target),
                        .target = prop.target,
                        .top_stmt = frame.context.top_stmt,
                        .deferred = frame.context.deferred,
                        .conditional = frame.context.conditional,
                        .destructuring = true,
                    });
                    try self.target_op_by_member.put(@backingInt(node), op_idx);
                }
                return;
            }
            // A destructuring target like `obj.prop`: traverse the
            // object/computed key as reads.
            var expr_context = frame.context;
            expr_context.pattern_target = false;
            if (member.computed) try self.pushNode(stack, member.property, node, expr_context);
            try self.pushNode(stack, member.object, node, expr_context);
            return;
        }
        if (self.propTarget(node)) |prop| {
            if (prop.dynamic) {
                if (mode == .ops) {
                    return self.failUnsupported(node, "unsupported CommonJS export pattern: read of {s}[<computed>] has a dynamic export name; use a static name ({s}.<name> or {s}[\"<name>\"])", .{
                        if (prop.target == .exports) "exports" else "module.exports",
                        if (prop.target == .exports) "exports" else "module.exports",
                        if (prop.target == .exports) "exports" else "module.exports",
                    });
                }
                try self.pushNode(stack, member.property, node, frame.context);
                return;
            }
            if (mode == .ops) {
                const op_idx = try self.addOp(.{
                    .kind = .read,
                    .node = node,
                    .parent = frame.parent,
                    .name = prop.name,
                    .identity = self.identityFor(prop.target),
                    .target = prop.target,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                });
                try self.op_by_node.put(@backingInt(node), op_idx);
            }
            return;
        }
        if (self.isModuleExports(node)) {
            if (mode == .ops) {
                const op_idx = try self.addOp(.{
                    .kind = .bare,
                    .node = node,
                    .parent = frame.parent,
                    .name = "module.exports",
                    .identity = self.alias_module,
                    .target = .module,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                });
                try self.op_by_node.put(@backingInt(node), op_idx);
            }
            return;
        }
        if (self.isIdent(member.object, "module")) {
            // Computed reads (`module[requireString]`, React's
            // development-build require probe) resolve against
            // the bare-module snapshot `{ exports: ... }`, so
            // the probe misses and its fallback runs. Static
            // members (module.filename, module.require) and
            // writes stay detailed errors.
            const parent_is_write = blk: {
                if (frame.parent == .null) break :blk false;
                break :blk switch (self.tree.data(frame.parent)) {
                    .assignment_expression => |a| self.unwrap(a.left) == node,
                    .update_expression => |u| self.unwrap(u.argument) == node,
                    .unary_expression => |u| u.operator == .delete and
                        self.unwrap(u.argument) == node,
                    else => false,
                };
            };
            if (member.computed and !parent_is_write) {
                if (mode == .ops) {
                    const op_idx = try self.addOp(.{
                        .kind = .module_member,
                        .node = node,
                        .parent = frame.parent,
                        .name = "module",
                        .identity = self.alias_module,
                        .target = .module,
                        .top_stmt = frame.context.top_stmt,
                        .deferred = frame.context.deferred,
                        .conditional = frame.context.conditional,
                    });
                    try self.op_by_node.put(@backingInt(node), op_idx);
                }
                try self.pushNode(stack, member.property, node, frame.context);
                return;
            }
            if (mode == .ops) {
                const prop_name = if (member.computed)
                    (try self.constString(member.property)) orelse "<computed>"
                else
                    self.nameOf(member.property);
                return self.failUnsupported(node, "unsupported CommonJS pattern: module.{s} has no ESM equivalent in the bundle; only module.exports can be converted", .{prop_name});
            }
            return;
        }
        if (self.isIdent(member.object, "require")) {
            if (mode == .ops) {
                const prop_name = if (member.computed)
                    (try self.constString(member.property)) orelse "<computed>"
                else
                    self.nameOf(member.property);
                return self.failUnsupported(node, "unsupported CommonJS pattern: require.{s} cannot be converted to an ESM import; use a static require(\"<specifier>\") or an import declaration", .{prop_name});
            }
            return;
        }
        if (member.computed) try self.pushNode(stack, member.property, node, frame.context);
        try self.pushNode(stack, member.object, node, frame.context);
    }

    fn enterIdentifier(self: *Ctx, mode: TraverseMode, frame: Frame) Error!void {
        const node = frame.node;
        const name = self.nameOf(node);
        if (frame.context.pattern_target) {
            if (mode == .ops and relevantIndex(name) != null and !self.isShadowed(name) and
                !std.mem.eql(u8, name, "Object"))
            {
                return self.failUnsupported(node, "unsupported CommonJS export pattern: destructuring assignment to the CommonJS {s} binding cannot be converted to ESM exports", .{name});
            }
            if (self.require_by_name.get(name)) |idx| {
                self.require_bindings.items[idx].use_count += 1;
            }
            return;
        }
        if (relevantIndex(name) != null and self.isShadowed(name)) {
            try self.allowed_refs.put(@backingInt(node), {});
            return;
        }
        if (mode != .ops) return;
        if (std.mem.eql(u8, name, "exports") and !self.isShadowed(name)) {
            const op_idx = try self.addOp(.{
                .kind = .bare,
                .node = node,
                .parent = frame.parent,
                .name = "exports",
                .identity = self.alias_exports,
                .target = .exports,
                .top_stmt = frame.context.top_stmt,
                .deferred = frame.context.deferred,
                .conditional = frame.context.conditional,
            });
            try self.op_by_node.put(@backingInt(node), op_idx);
            return;
        }
        if (std.mem.eql(u8, name, "module") and !self.isShadowed(name)) {
            const op_idx = try self.addOp(.{
                .kind = .bare,
                .node = node,
                .parent = frame.parent,
                .name = "module",
                .identity = self.alias_module,
                .target = .module,
                .top_stmt = frame.context.top_stmt,
                .deferred = frame.context.deferred,
                .conditional = frame.context.conditional,
            });
            try self.op_by_node.put(@backingInt(node), op_idx);
            return;
        }
        if (std.mem.eql(u8, name, "require") and !self.isShadowed(name)) {
            return self.failUnsupported(node, "unsupported CommonJS pattern: bare require cannot be converted to an ESM import; use a static require(\"<specifier>\") call", .{});
        }
        if (self.require_by_name.get(name)) |idx| {
            self.require_bindings.items[idx].use_count += 1;
            if (frame.parent != .null and self.tree.data(frame.parent) == .member_expression and
                self.tree.data(frame.parent).member_expression.object == node)
            {
                self.require_bindings.items[idx].member_use_count += 1;
            }
        }
    }

    fn isObjectRef(self: *Ctx, node: NodeIndex) bool {
        const unwrapped = self.unwrap(node);
        if (self.isIdent(unwrapped, "Object")) return true;
        const member = switch (self.tree.data(unwrapped)) {
            .member_expression => |m| m,
            else => return false,
        };
        if (self.top_level_names.contains("globalThis")) return false;
        if (!self.isIdent(member.object, "globalThis")) return false;
        const prop = if (member.computed)
            self.constString(member.property) catch null
        else
            self.keyName(member.property);
        return prop != null and std.mem.eql(u8, prop.?, "Object");
    }

    fn isSymbolToStringTag(self: *Ctx, node: NodeIndex) bool {
        if (self.top_level_names.contains("Symbol")) return false;
        const member = switch (self.tree.data(self.unwrap(node))) {
            .member_expression => |m| m,
            else => return false,
        };
        if (member.optional or !self.isIdent(member.object, "Symbol")) return false;
        const prop = if (member.computed)
            self.constString(member.property) catch null
        else
            self.keyName(member.property);
        return prop != null and std.mem.eql(u8, prop.?, "toStringTag");
    }

    fn objectMethodName(self: *Ctx, callee: NodeIndex) ?[]const u8 {
        const member = switch (self.tree.data(self.unwrap(callee))) {
            .member_expression => |m| m,
            else => return null,
        };
        if (member.optional or !self.isObjectRef(member.object)) return null;
        if (member.computed) return self.constString(member.property) catch null;
        return self.keyName(member.property);
    }

    fn enterCall(self: *Ctx, mode: TraverseMode, stack: *std.ArrayList(Frame), frame: Frame) Error!void {
        const node = frame.node;
        const call = self.tree.data(node).call_expression;
        const args = self.tree.extra(call.arguments);
        const simple_top = self.isSimpleTop(frame);

        if (self.objectMethodName(call.callee)) |method| {
            const is_define = std.mem.eql(u8, method, "defineProperty");
            const is_define_properties = std.mem.eql(u8, method, "defineProperties");
            const is_assign = std.mem.eql(u8, method, "assign");
            if ((is_define or is_define_properties or is_assign) and args.len >= 1) {
                if (self.wholeTarget(self.unwrap(args[0]))) |target| {
                    const identity = self.identityFor(target);
                    if (mode == .identity) {
                        var i = args.len;
                        while (i > 1) {
                            i -= 1;
                            try self.pushNode(stack, args[i], node, frame.context);
                        }
                        return;
                    }
                    if (is_define) {
                        const info = try self.parseDefineInfo(node, target, identity, args, simple_top);
                        const info_idx = self.define_infos.items.len;
                        try self.define_infos.append(self.alloc, info);
                        try stack.append(self.alloc, .{
                            .kind = .exit,
                            .node = node,
                            .parent = frame.parent,
                            .context = frame.context,
                            .exit_action = .define_call,
                            .captured_identity = identity,
                            .captured_name = info.name,
                            .captured_target = target,
                            .captured_info = info_idx,
                        });
                        try self.pushDefineChildren(stack, node, frame.context, info, args);
                        return;
                    }
                    if (is_define_properties) {
                        const info = try self.parseDefinePropertiesInfo(node, target, identity, args, simple_top);
                        const info_idx = self.define_properties_infos.items.len;
                        try self.define_properties_infos.append(self.alloc, info);
                        try stack.append(self.alloc, .{
                            .kind = .exit,
                            .node = node,
                            .parent = frame.parent,
                            .context = frame.context,
                            .exit_action = .define_properties_call,
                            .captured_identity = identity,
                            .captured_target = target,
                            .captured_info = info_idx,
                        });
                        if (!self.identities.items[identity].live()) {
                            var i = args.len;
                            while (i > 1) {
                                i -= 1;
                                try self.pushNode(stack, args[i], node, frame.context);
                            }
                        } else {
                            var children: std.ArrayList(NodeIndex) = .empty;
                            for (info.entries) |entry_idx| {
                                const entry = self.define_infos.items[entry_idx];
                                try children.appendSlice(self.alloc, entry.side_before);
                                if (entry.kind == .value) try children.append(self.alloc, entry.value_node);
                                try children.appendSlice(self.alloc, entry.side_after);
                            }
                            if (args.len > 2) try children.appendSlice(self.alloc, args[2..]);
                            var i = children.items.len;
                            while (i > 0) {
                                i -= 1;
                                try self.pushNode(stack, children.items[i], node, frame.context);
                            }
                        }
                        return;
                    }
                    // Object.assign
                    const info = try self.parseAssignInfo(node, target, identity, args, simple_top);
                    const info_idx = self.assign_infos.items.len;
                    try self.assign_infos.append(self.alloc, info);
                    try stack.append(self.alloc, .{
                        .kind = .exit,
                        .node = node,
                        .parent = frame.parent,
                        .context = frame.context,
                        .exit_action = .assign_call,
                        .captured_identity = identity,
                        .captured_target = target,
                        .captured_info = info_idx,
                    });
                    if (!self.identities.items[identity].live()) {
                        var i = args.len;
                        while (i > 1) {
                            i -= 1;
                            try self.pushNode(stack, args[i], node, frame.context);
                        }
                    } else {
                        var children: std.ArrayList(NodeIndex) = .empty;
                        for (info.sources) |source| {
                            switch (source.kind) {
                                .props => for (source.props) |prop| {
                                    try children.append(self.alloc, prop.value_node);
                                },
                                .synthetic => try children.append(self.alloc, source.object_node),
                                .star => {},
                            }
                        }
                        var i = children.items.len;
                        while (i > 0) {
                            i -= 1;
                            try self.pushNode(stack, children.items[i], node, frame.context);
                        }
                    }
                    return;
                }
            }
        }

        // Reflect.defineProperty on the exports object: same shape,
        // but not converted; error rather than snapshot-mutate.
        if (mode == .ops and args.len >= 1 and self.wholeTarget(self.unwrap(args[0])) != null) {
            const callee = self.unwrap(call.callee);
            if (self.tree.data(callee) == .member_expression) {
                const member = self.tree.data(callee).member_expression;
                if (self.isIdent(member.object, "Reflect")) {
                    const prop = if (member.computed)
                        try self.constString(member.property)
                    else
                        self.keyName(member.property);
                    if (prop != null and std.mem.eql(u8, prop.?, "defineProperty")) {
                        return self.failUnsupported(node, "unsupported CommonJS export pattern: Reflect.defineProperty on the exports object cannot be converted to an ESM export; rewrite it as Object.defineProperty(exports, \"<name>\", {{ value: ... }}) or exports.<name> = ...", .{});
                    }
                }
                if (self.propTarget(callee)) |prop| {
                    if (prop.name != null and
                        (std.mem.eql(u8, prop.name.?, "__defineGetter__") or
                            std.mem.eql(u8, prop.name.?, "__defineSetter__")))
                    {
                        return self.failUnsupported(node, "unsupported CommonJS export pattern: {s} cannot be converted to an ESM export; rewrite it as Object.defineProperty(exports, \"<name>\", {{ get() {{ return <local>; }} }})", .{prop.name.?});
                    }
                }
            }
        }

        // TypeScript helpers: __exportStar(require("m"), exports) and
        // __createBinding(exports, require("m"), "name"[, "alias"]).
        if (self.tree.data(self.unwrap(call.callee)) == .identifier_reference) {
            const callee_name = self.nameOf(self.unwrap(call.callee));
            if (std.mem.eql(u8, callee_name, "__exportStar") and args.len == 2) {
                if (self.wholeTarget(self.unwrap(args[1]))) |target| {
                    if (self.requireBase(args[0])) |base| {
                        if (base.props.len == 0) {
                            if (self.requireSpecifier(base.call)) |spec| {
                                if (mode == .identity) return;
                                try self.converted_requires.put(@backingInt(base.call), {});
                                const info_idx = self.star_infos.items.len;
                                try self.star_infos.append(self.alloc, .{
                                    .node = node,
                                    .spec = spec,
                                    .identity = self.identityFor(target),
                                    .target = target,
                                });
                                try stack.append(self.alloc, .{
                                    .kind = .exit,
                                    .node = node,
                                    .parent = frame.parent,
                                    .context = frame.context,
                                    .exit_action = .star_call,
                                    .captured_identity = self.identityFor(target),
                                    .captured_target = target,
                                    .captured_info = info_idx,
                                });
                                return;
                            }
                        }
                    }
                }
            }
            if (std.mem.eql(u8, callee_name, "__createBinding") and (args.len == 3 or args.len == 4)) {
                if (self.wholeTarget(self.unwrap(args[0]))) |target| {
                    const prop = try self.constString(args[2]);
                    const alias = if (args.len == 4) try self.constString(args[3]) else prop;
                    var spec: ?[]const u8 = null;
                    if (self.requireBase(args[1])) |base| {
                        if (base.props.len == 0) {
                            spec = self.requireSpecifier(base.call);
                            if (mode == .ops and spec != null) {
                                try self.converted_requires.put(@backingInt(base.call), {});
                            }
                        }
                    } else if (self.tree.data(self.unwrap(args[1])) == .identifier_reference) {
                        if (self.require_by_name.get(self.nameOf(self.unwrap(args[1])))) |idx| {
                            spec = self.require_bindings.items[idx].spec;
                            if (mode == .ops) self.require_bindings.items[idx].getter_use_count += 1;
                        }
                    }
                    if (prop != null and alias != null and spec != null) {
                        if (mode == .identity) return;
                        const info_idx = self.create_binding_infos.items.len;
                        try self.create_binding_infos.append(self.alloc, .{
                            .node = node,
                            .identity = self.identityFor(target),
                            .target = target,
                            .name = alias.?,
                            .prop = prop.?,
                            .spec = spec.?,
                        });
                        try stack.append(self.alloc, .{
                            .kind = .exit,
                            .node = node,
                            .parent = frame.parent,
                            .context = frame.context,
                            .exit_action = .create_binding_call,
                            .captured_identity = self.identityFor(target),
                            .captured_name = alias.?,
                            .captured_target = target,
                            .captured_info = info_idx,
                        });
                        return;
                    }
                }
            }
        }

        if (self.isRequireCall(node)) {
            if (mode == .ops) {
                const spec = self.requireSpecifier(node) orelse {
                    return self.failUnsupported(node, "unsupported CommonJS pattern: dynamic require() with a non-literal specifier cannot be converted to an ESM import; use a static require(\"<specifier>\") or an import declaration", .{});
                };
                const op_idx = try self.addOp(.{
                    .kind = .require_call,
                    .node = node,
                    .parent = frame.parent,
                    .name = spec,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                    .simple_top = simple_top,
                });
                try self.op_by_node.put(@backingInt(node), op_idx);
            }
            var i = args.len;
            while (i > 1) {
                i -= 1;
                try self.pushNode(stack, args[i], node, frame.context);
            }
            return;
        }

        var i = args.len;
        while (i > 0) {
            i -= 1;
            try self.pushNode(stack, args[i], node, frame.context);
        }
        try self.pushNode(stack, call.callee, node, frame.context);
    }

    fn pushDefineChildren(self: *Ctx, stack: *std.ArrayList(Frame), node: NodeIndex, context: Context, info: DefineInfo, args: []const NodeIndex) Error!void {
        if (info.kind == .dead) {
            var i = args.len;
            while (i > 1) {
                i -= 1;
                try self.pushNode(stack, args[i], node, context);
            }
            return;
        }
        var children: std.ArrayList(NodeIndex) = .empty;
        try children.appendSlice(self.alloc, info.side_before);
        if (info.kind == .value) try children.append(self.alloc, info.value_node);
        try children.appendSlice(self.alloc, info.side_after);
        var i = children.items.len;
        while (i > 0) {
            i -= 1;
            try self.pushNode(stack, children.items[i], node, context);
        }
    }

    const GetterReturn = struct {
        kind: DefineKind,
        local_name: ?[]const u8 = null,
        spec: ?[]const u8 = null,
        prop: ?[]const u8 = null,
    };

    fn parseGetterReturn(self: *Ctx, call: NodeIndex, name: []const u8, getter: NodeIndex) Error!GetterReturn {
        const unwrapped = self.unwrap(getter);
        var params: NodeIndex = .null;
        var body: NodeIndex = .null;
        var concise = false;
        switch (self.tree.data(unwrapped)) {
            .function => |f| {
                params = f.params;
                body = f.body;
            },
            .arrow_function_expression => |f| {
                params = f.params;
                body = f.body;
                concise = f.expression;
            },
            else => return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) has a getter that is not a function returning a top-level binding or a require() property; rewrite it as exports.{s} = <value> or a getter returning a local binding", .{ name, name }),
        }
        const formal = self.tree.data(params).formal_parameters;
        if (self.tree.extra(formal.items).len != 0 or formal.rest != .null) {
            return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) getter takes parameters; a converted getter must return a top-level binding or a require() property", .{name});
        }
        var return_expr: ?NodeIndex = null;
        if (concise) {
            return_expr = body;
        } else if (body != .null and self.tree.data(body) == .function_body) {
            for (self.tree.extra(self.tree.data(body).function_body.body)) |stmt| {
                switch (self.tree.data(stmt)) {
                    .directive => continue,
                    .return_statement => |r| {
                        if (return_expr != null or r.argument == .null) {
                            return_expr = null;
                            break;
                        }
                        return_expr = r.argument;
                    },
                    else => {
                        return_expr = null;
                        break;
                    },
                }
            }
        }
        const expr = return_expr orelse {
            return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) has an arbitrary getter; only a getter returning a top-level binding or requireBinding.<prop> (the TypeScript re-export pattern) can be converted to a live ESM export", .{name});
        };
        const returned = self.unwrap(expr);
        switch (self.tree.data(returned)) {
            .identifier_reference => {
                const local = self.nameOf(returned);
                if (self.require_by_name.get(local)) |idx| {
                    self.require_bindings.items[idx].getter_use_count += 1;
                    return .{ .kind = .getter_require, .spec = self.require_bindings.items[idx].spec, .prop = "default" };
                }
                if (self.top_level_names.contains(local)) {
                    return .{ .kind = .getter_local, .local_name = local };
                }
            },
            .member_expression => |member| {
                const prop: ?[]const u8 = if (member.computed)
                    try self.constString(member.property)
                else
                    self.keyName(member.property);
                if (prop != null) {
                    const object = self.unwrap(member.object);
                    if (self.tree.data(object) == .identifier_reference) {
                        const object_name = self.nameOf(object);
                        if (self.require_by_name.get(object_name)) |idx| {
                            self.require_bindings.items[idx].getter_use_count += 1;
                            return .{ .kind = .getter_require, .spec = self.require_bindings.items[idx].spec, .prop = prop };
                        }
                        if (self.import_by_name.get(object_name)) |idx| {
                            const binding = self.import_bindings.items[idx];
                            if (binding.namespace) {
                                return .{ .kind = .getter_import, .spec = binding.spec, .prop = prop };
                            }
                        }
                    }
                    if (self.requireBase(returned)) |base| {
                        if (base.props.len == 1) {
                            if (self.requireSpecifier(base.call)) |spec| {
                                try self.converted_requires.put(@backingInt(base.call), {});
                                return .{ .kind = .getter_require, .spec = spec, .prop = base.props[0] };
                            }
                        }
                    }
                }
            },
            .call_expression => {
                if (self.isRequireCall(returned)) {
                    if (self.requireSpecifier(returned)) |spec| {
                        try self.converted_requires.put(@backingInt(returned), {});
                        return .{ .kind = .getter_require, .spec = spec, .prop = "default" };
                    }
                }
            },
            else => {},
        }
        return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) has an arbitrary getter; only a getter returning a top-level binding or requireBinding.<prop> (the TypeScript re-export pattern) can be converted to a live ESM export", .{name});
    }

    fn parseDefineDescriptor(self: *Ctx, call: NodeIndex, target: Target, identity: usize, name: []const u8, descriptor: NodeIndex, extra_args: []const NodeIndex, simple_top: bool) Error!DefineInfo {
        var info: DefineInfo = .{
            .call = call,
            .identity = identity,
            .target = target,
            .name = name,
            .kind = .no_value,
            .simple_top = simple_top,
        };
        const obj = switch (self.tree.data(self.unwrap(descriptor))) {
            .object_expression => |o| o,
            else => return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", <descriptor>) has a non-literal descriptor; use an object literal with a value, or a getter returning a top-level binding or requireBinding.<prop>", .{name}),
        };
        const DescProp = struct {
            key: []const u8,
            value: NodeIndex,
            order: usize,
        };
        var props: std.ArrayList(DescProp) = .empty;
        var chosen_value: ?usize = null;
        var chosen_get: ?usize = null;
        var chosen_set: ?usize = null;
        for (self.tree.extra(obj.properties), 0..) |prop_index, order| {
            const prop = switch (self.tree.data(prop_index)) {
                .object_property => |p| p,
                else => return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) descriptor contains a spread; use a plain descriptor object literal", .{name}),
            };
            const key = if (prop.computed)
                (try self.constString(prop.key)) orelse return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) descriptor has a computed key; use plain value/get/enumerable keys", .{name})
            else
                self.keyName(prop.key) orelse return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) descriptor has a non-string key; use plain value/get/enumerable keys", .{name});
            if (prop.kind != .init) {
                return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) descriptor defines \"{s}\" with an accessor; use a plain value or get function", .{ name, key });
            }
            const idx = props.items.len;
            try props.append(self.alloc, .{ .key = key, .value = prop.value, .order = order });
            if (std.mem.eql(u8, key, "value")) chosen_value = idx;
            if (std.mem.eql(u8, key, "get")) chosen_get = idx;
            if (std.mem.eql(u8, key, "set")) chosen_set = idx;
        }
        if (chosen_value != null and (chosen_get != null or chosen_set != null)) {
            return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) descriptor has both a value and a getter/setter, which is invalid; keep only one", .{name});
        }
        if (chosen_set != null) {
            return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, \"{s}\", ...) has a setter, which cannot be converted to an ESM export; rewrite it as exports.{s} = <value>", .{ name, name });
        }
        const chosen = chosen_value orelse chosen_get;
        var side_before: std.ArrayList(NodeIndex) = .empty;
        var side_after: std.ArrayList(NodeIndex) = .empty;
        for (props.items, 0..) |prop, idx| {
            if (chosen != null and idx == chosen.?) continue;
            if (chosen != null and prop.order > props.items[chosen.?].order) {
                try side_after.append(self.alloc, prop.value);
            } else {
                try side_before.append(self.alloc, prop.value);
            }
        }
        try side_after.appendSlice(self.alloc, extra_args);
        info.side_before = side_before.items;
        info.side_after = side_after.items;
        if (chosen_value) |idx| {
            info.value_node = props.items[idx].value;
            info.kind = if (std.mem.eql(u8, name, "__esModule") and self.isTrueLiteral(info.value_node))
                .marker
            else
                .value;
        } else if (chosen_get) |idx| {
            const getter = try self.parseGetterReturn(call, name, props.items[idx].value);
            info.kind = getter.kind;
            info.local_name = getter.local_name;
            info.spec = getter.spec;
            info.prop = getter.prop;
            info.value_node = props.items[idx].value;
        } else {
            info.kind = .no_value;
        }
        return info;
    }

    fn parseDefineInfo(self: *Ctx, call: NodeIndex, target: Target, identity: usize, args: []const NodeIndex, simple_top: bool) Error!DefineInfo {
        if (!self.identities.items[identity].live()) {
            const name = if (args.len >= 2) (try self.constString(args[1])) orelse "" else "";
            return .{
                .call = call,
                .identity = identity,
                .target = target,
                .name = name,
                .kind = .dead,
                .simple_top = simple_top,
            };
        }
        if (args.len < 3) {
            return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty on the exports object needs a static name and a descriptor object literal", .{});
        }
        const name = (try self.constString(args[1])) orelse {
            if (self.isSymbolToStringTag(args[1])) {
                // ESM namespaces already have Symbol.toStringTag
                // "Module"; evaluate the descriptor for side
                // effects and drop the definition.
                return .{
                    .call = call,
                    .identity = identity,
                    .target = target,
                    .name = "",
                    .kind = .tag,
                    .side_before = args[2..],
                    .simple_top = simple_top,
                };
            }
            return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperty(exports, <computed>, ...) has a dynamic export name; use a static string name", .{});
        };
        return self.parseDefineDescriptor(call, target, identity, name, args[2], args[3..], simple_top);
    }

    fn parseDefinePropertiesInfo(self: *Ctx, call: NodeIndex, target: Target, identity: usize, args: []const NodeIndex, simple_top: bool) Error!DefinePropertiesInfo {
        var entries: std.ArrayList(usize) = .empty;
        if (!self.identities.items[identity].live()) {
            return .{ .call = call, .identity = identity, .target = target, .entries = entries.items, .simple_top = simple_top };
        }
        if (args.len < 2) {
            return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperties on the exports object needs a descriptor map object literal", .{});
        }
        const obj = switch (self.tree.data(self.unwrap(args[1]))) {
            .object_expression => |o| o,
            else => return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperties(exports, <descriptors>) has a non-literal descriptor map; use an object literal of value/get descriptors", .{}),
        };
        for (self.tree.extra(obj.properties)) |prop_index| {
            const prop = switch (self.tree.data(prop_index)) {
                .object_property => |p| p,
                else => return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperties(exports, ...) descriptor map contains a spread; use plain descriptors", .{}),
            };
            if (prop.method or prop.kind != .init) {
                return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperties(exports, ...) descriptor map entries must be plain descriptor objects", .{});
            }
            const name = if (prop.computed)
                (try self.constString(prop.key)) orelse return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperties(exports, ...) has a computed export name; use static names", .{})
            else
                self.keyName(prop.key) orelse return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.defineProperties(exports, ...) has a non-string export name; use static names", .{});
            const info = try self.parseDefineDescriptor(call, target, identity, name, prop.value, &.{}, simple_top);
            const idx = self.define_infos.items.len;
            try self.define_infos.append(self.alloc, info);
            try entries.append(self.alloc, idx);
        }
        return .{ .call = call, .identity = identity, .target = target, .entries = entries.items, .simple_top = simple_top };
    }

    fn parseAssignObject(self: *Ctx, call: NodeIndex, object_node: NodeIndex, props: *std.ArrayList(AssignProp), synthetic: *bool) Error!void {
        const obj = self.tree.data(self.unwrap(object_node)).object_expression;
        for (self.tree.extra(obj.properties)) |prop_index| {
            switch (self.tree.data(prop_index)) {
                .spread_element => |spread| {
                    const spread_value = self.unwrap(spread.argument);
                    if (self.tree.data(spread_value) == .object_expression) {
                        try self.parseAssignObject(call, spread_value, props, synthetic);
                    } else {
                        return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.assign(exports, {{ ...<computed> }}) has dynamic export names; assign static properties or use export * from \"<specifier>\"", .{});
                    }
                },
                .object_property => |prop| {
                    const key = if (prop.computed)
                        (try self.constString(prop.key)) orelse return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.assign(exports, {{ [<computed>]: ... }}) has a dynamic export name; use static property names", .{})
                    else
                        self.keyName(prop.key) orelse return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.assign(exports, ...) has a non-string property name; use static property names", .{});
                    if (prop.kind != .init) synthetic.* = true;
                    if (std.mem.eql(u8, key, "__proto__") and prop.kind == .init) {
                        try props.append(self.alloc, .{
                            .name = key,
                            .value_node = prop.value,
                            .prop_node = prop_index,
                            .marker = true,
                        });
                        continue;
                    }
                    if (std.mem.eql(u8, key, "__proto__")) continue;
                    try props.append(self.alloc, .{
                        .name = key,
                        .value_node = prop.value,
                        .prop_node = prop_index,
                        .marker = std.mem.eql(u8, key, "__esModule") and prop.kind == .init and
                            self.isTrueLiteral(prop.value),
                        .synthetic = prop.kind != .init,
                    });
                },
                else => return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.assign(exports, ...) source is not a plain object literal", .{}),
            }
        }
    }

    fn parseAssignInfo(self: *Ctx, call: NodeIndex, target: Target, identity: usize, args: []const NodeIndex, simple_top: bool) Error!AssignInfo {
        var sources: std.ArrayList(AssignSource) = .empty;
        if (!self.identities.items[identity].live()) {
            return .{ .call = call, .identity = identity, .target = target, .sources = sources.items, .simple_top = simple_top };
        }
        for (args[1..]) |source_node| {
            const source = self.unwrap(source_node);
            if (self.requireBase(source)) |base| {
                if (base.props.len == 0) {
                    if (self.requireSpecifier(base.call)) |spec| {
                        try self.converted_requires.put(@backingInt(base.call), {});
                        try sources.append(self.alloc, .{ .kind = .star, .spec = spec, .object_node = source_node });
                        continue;
                    }
                }
            }
            if (self.tree.data(source) != .object_expression) {
                return self.failUnsupported(call, "unsupported CommonJS export pattern: Object.assign(exports, <computed>) has dynamic export names; assign an object literal with static properties, or use export * from \"<specifier>\" for a re-export", .{});
            }
            var props: std.ArrayList(AssignProp) = .empty;
            var synthetic = false;
            try self.parseAssignObject(call, source, &props, &synthetic);
            if (synthetic) {
                for (props.items) |*prop| prop.synthetic = true;
            }
            try sources.append(self.alloc, .{
                .kind = if (synthetic) .synthetic else .props,
                .props = props.items,
                .object_node = source_node,
            });
        }
        return .{ .call = call, .identity = identity, .target = target, .sources = sources.items, .simple_top = simple_top };
    }

    fn runExitAction(self: *Ctx, mode: TraverseMode, frame: Frame) Error!void {
        switch (frame.exit_action) {
            .none => {},
            .whole_assignment => {
                const whole_idx = frame.captured_info.?;
                var identity = frame.captured_identity;
                const whole = &self.whole_infos.items[whole_idx];
                if (whole.alias_ref == null and !whole.is_creation) {
                    // Chained whole assignment: identity of the inner.
                    const inner = self.unwrap(frame.captured_value);
                    if (self.whole_by_node.get(@backingInt(inner))) |inner_idx| {
                        identity = self.whole_infos.items[inner_idx].identity;
                        whole.identity = identity;
                    }
                }
                if (mode == .identity) {
                    self.setIdentityFor(frame.captured_target, identity);
                    return;
                }
                const op_idx = try self.addOp(.{
                    .kind = .whole,
                    .node = frame.node,
                    .parent = frame.parent,
                    .identity = identity,
                    .target = frame.captured_target,
                    .value_node = frame.captured_value,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                    .simple_top = whole.simple_top,
                    .info_index = whole_idx,
                });
                try self.op_by_node.put(@backingInt(frame.node), op_idx);
                if (whole.is_creation and self.identities.items[identity].kind == .plain) {
                    for (self.identities.items[identity].plain_props) |prop| {
                        const is_marker = std.mem.eql(u8, prop.key, "__esModule") and
                            self.isTrueLiteral(prop.value);
                        _ = try self.addOp(.{
                            .kind = if (is_marker) .marker else .write,
                            .node = prop.index,
                            .parent = frame.node,
                            .name = prop.key,
                            .identity = identity,
                            .target = frame.captured_target,
                            .value_node = prop.value,
                            .top_stmt = frame.context.top_stmt,
                            .deferred = frame.context.deferred,
                            .conditional = frame.context.conditional,
                            .simple_top = whole.simple_top,
                            .declaration_candidate = whole.simple_top and
                                self.identities.items[identity].live(),
                        });
                    }
                }
                self.setIdentityFor(frame.captured_target, identity);
            },
            .prop_assignment => {
                if (mode != .ops) return;
                const name = frame.captured_name.?;
                const is_marker = frame.captured_operator.? == .assign and
                    ((std.mem.eql(u8, name, "__esModule") and self.isTrueLiteral(frame.captured_value)) or
                        std.mem.eql(u8, name, "__proto__"));
                const assign = self.tree.data(frame.node).assignment_expression;
                const op_idx = try self.addOp(.{
                    .kind = if (is_marker) .marker else .write,
                    .node = frame.node,
                    .parent = frame.parent,
                    .name = name,
                    .identity = frame.captured_identity,
                    .target = frame.captured_target,
                    .value_node = frame.captured_value,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                    .simple_top = self.isSimpleTop(frame),
                    .declaration_candidate = self.isSimpleTop(frame) and
                        frame.captured_operator.? == .assign and
                        self.identities.items[frame.captured_identity].live(),
                    .operator = frame.captured_operator,
                });
                try self.op_by_node.put(@backingInt(frame.node), op_idx);
                try self.target_op_by_member.put(@backingInt(self.unwrap(assign.left)), op_idx);
            },
            .define_call => {
                if (mode != .ops) return;
                const info = self.define_infos.items[frame.captured_info.?];
                const op_idx = try self.addOp(.{
                    .kind = .define,
                    .node = frame.node,
                    .parent = frame.parent,
                    .name = info.name,
                    .identity = frame.captured_identity,
                    .target = frame.captured_target,
                    .value_node = info.value_node,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                    .simple_top = info.simple_top,
                    .declaration_candidate = info.simple_top and
                        (info.kind == .value or info.kind == .no_value) and
                        self.identities.items[frame.captured_identity].live(),
                    .info_index = frame.captured_info,
                });
                try self.op_by_node.put(@backingInt(frame.node), op_idx);
            },
            .assign_call => {
                if (mode != .ops) return;
                const info = self.assign_infos.items[frame.captured_info.?];
                const op_idx = try self.addOp(.{
                    .kind = .assign,
                    .node = frame.node,
                    .parent = frame.parent,
                    .identity = frame.captured_identity,
                    .target = frame.captured_target,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                    .simple_top = info.simple_top,
                    .info_index = frame.captured_info,
                });
                try self.op_by_node.put(@backingInt(frame.node), op_idx);
            },
            .define_properties_call => {
                if (mode != .ops) return;
                const info = self.define_properties_infos.items[frame.captured_info.?];
                const op_idx = try self.addOp(.{
                    .kind = .define_properties,
                    .node = frame.node,
                    .parent = frame.parent,
                    .identity = frame.captured_identity,
                    .target = frame.captured_target,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                    .simple_top = info.simple_top,
                    .info_index = frame.captured_info,
                });
                try self.op_by_node.put(@backingInt(frame.node), op_idx);
            },
            .star_call => {
                if (mode != .ops) return;
                const op_idx = try self.addOp(.{
                    .kind = .star,
                    .node = frame.node,
                    .parent = frame.parent,
                    .identity = frame.captured_identity,
                    .target = frame.captured_target,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                    .info_index = frame.captured_info,
                });
                try self.op_by_node.put(@backingInt(frame.node), op_idx);
            },
            .create_binding_call => {
                if (mode != .ops) return;
                const op_idx = try self.addOp(.{
                    .kind = .create_binding,
                    .node = frame.node,
                    .parent = frame.parent,
                    .name = frame.captured_name,
                    .identity = frame.captured_identity,
                    .target = frame.captured_target,
                    .top_stmt = frame.context.top_stmt,
                    .deferred = frame.context.deferred,
                    .conditional = frame.context.conditional,
                    .info_index = frame.captured_info,
                });
                try self.op_by_node.put(@backingInt(frame.node), op_idx);
            },
        }
    }

    // --- planning ---------------------------------------------------

    fn getOrCreatePlan(self: *Ctx, name: []const u8, order: usize) Error!usize {
        if (self.plan_by_name.get(name)) |idx| return idx;
        const idx = self.plans.items.len;
        try self.plans.append(self.alloc, .{
            .name = name,
            .first_order = order,
            .is_default = std.mem.eql(u8, name, "default"),
        });
        try self.plan_by_name.put(name, idx);
        try self.plan_order.append(self.alloc, idx);
        return idx;
    }

    fn addPlanOp(self: *Ctx, name: []const u8, op_idx: usize) Error!void {
        const plan_idx = try self.getOrCreatePlan(name, self.ops.items[op_idx].order);
        const plan = &self.plans.items[plan_idx];
        if (plan.op_indices.items.len == 0 or
            plan.op_indices.items[plan.op_indices.items.len - 1] != op_idx)
        {
            try plan.op_indices.append(self.alloc, op_idx);
        }
        if (self.ops.items[op_idx].order < plan.first_order) {
            plan.first_order = self.ops.items[op_idx].order;
        }
    }

    fn buildPlans(self: *Ctx) Error!void {
        // Marker flags and dead-object / default-local needs.
        for (self.ops.items) |op| {
            const identity = &self.identities.items[op.identity];
            switch (op.kind) {
                .marker => {
                    if (op.name != null and std.mem.eql(u8, op.name.?, "__esModule")) {
                        identity.marker = true;
                    }
                    if (!identity.live() and op.operator != null and op.operator.? != .assign) {
                        identity.needs_object = true;
                    }
                },
                .read, .bare, .delete_op => {
                    if (!identity.live()) identity.needs_object = true;
                    if (identity.live() and identity.kind == .value) identity.needs_object = true;
                },
                .write => {
                    if (!identity.live() and (op.update or op.destructuring or
                        (op.operator != null and op.operator.? != .assign)))
                    {
                        identity.needs_object = true;
                    }
                    if (identity.live() and identity.kind == .value) identity.needs_object = true;
                },
                .define => {
                    const info = self.define_infos.items[op.info_index.?];
                    if (info.kind == .marker) identity.marker = true;
                    if (identity.live() and identity.kind == .value) identity.needs_object = true;
                },
                .assign => {
                    const info = self.assign_infos.items[op.info_index.?];
                    for (info.sources) |source| {
                        for (source.props) |prop| {
                            if (prop.marker and std.mem.eql(u8, prop.name, "__esModule")) {
                                identity.marker = true;
                            }
                        }
                    }
                    if (identity.live() and identity.kind == .value) identity.needs_object = true;
                },
                .define_properties => {
                    const info = self.define_properties_infos.items[op.info_index.?];
                    for (info.entries) |entry_idx| {
                        if (self.define_infos.items[entry_idx].kind == .marker) {
                            identity.marker = true;
                        }
                    }
                    if (identity.live() and identity.kind == .value) identity.needs_object = true;
                },
                else => {},
            }
        }
        // Live value identities created by `exports = <value>` need a
        // local even when simple: a later `module.exports = exports`
        // or property write must reference the same object.
        for (self.whole_infos.items) |whole| {
            if (!whole.is_creation) continue;
            const identity = &self.identities.items[whole.identity];
            if (identity.live() and identity.kind == .value and whole.target == .exports) {
                identity.needs_object = true;
            }
            if (identity.live() and identity.kind == .value and
                (identity.conditional or identity.deferred or !identity.simple_top))
            {
                identity.needs_object = true;
            }
            // A named function/class whose name collides with a
            // top-level binding cannot become `export default
            // function name` beside that binding; give it a
            // generated local instead.
            if (identity.live() and identity.kind == .value) {
                const unwrapped = self.unwrap(identity.value_node);
                const id = switch (self.tree.data(unwrapped)) {
                    .function => |f| f.id,
                    .class => |c| c.id,
                    else => NodeIndex.null,
                };
                if (id != .null) {
                    const name = self.nameOf(id);
                    if (!isBindableIdentifier(name) or self.top_level_names.contains(name) or
                        (self.binding_counts.get(name) orelse 0) != 1)
                    {
                        identity.needs_object = true;
                    }
                }
            }
        }

        // Group live export operations by name.
        for (self.ops.items, 0..) |op, op_idx| {
            const identity = self.identities.items[op.identity];
            if (!identity.live()) continue;
            switch (op.kind) {
                .write => {
                    const name = op.name.?;
                    if (std.mem.eql(u8, name, "default") and identity.kind == .value) continue;
                    try self.addPlanOp(name, op_idx);
                },
                .define => {
                    const info = self.define_infos.items[op.info_index.?];
                    switch (info.kind) {
                        .value, .no_value, .getter_local, .getter_require, .getter_import => {
                            if (std.mem.eql(u8, info.name, "default") and identity.kind == .value) continue;
                            try self.addPlanOp(info.name, op_idx);
                        },
                        else => {},
                    }
                },
                .assign => {
                    const info = self.assign_infos.items[op.info_index.?];
                    for (info.sources) |source| {
                        if (source.kind == .star) {
                            try self.synthetic_star_specs.append(self.alloc, source.spec.?);
                            continue;
                        }
                        for (source.props) |prop| {
                            if (prop.marker) continue;
                            if (std.mem.eql(u8, prop.name, "default") and identity.kind == .value) continue;
                            try self.addPlanOp(prop.name, op_idx);
                        }
                    }
                },
                .define_properties => {
                    const info = self.define_properties_infos.items[op.info_index.?];
                    for (info.entries) |entry_idx| {
                        const entry = self.define_infos.items[entry_idx];
                        switch (entry.kind) {
                            .value, .no_value, .getter_local, .getter_require, .getter_import => {
                                if (std.mem.eql(u8, entry.name, "default") and identity.kind == .value) continue;
                                try self.addPlanOp(entry.name, op_idx);
                            },
                            else => {},
                        }
                    }
                },
                .create_binding => try self.addPlanOp(op.name.?, op_idx),
                .star => {
                    const info = self.star_infos.items[op.info_index.?];
                    try self.synthetic_star_specs.append(self.alloc, info.spec);
                },
                else => {},
            }
        }
        for (self.ops.items) |op| {
            if (op.kind != .read) continue;
            if (!self.identities.items[op.identity].live()) continue;
            if (self.plan_by_name.get(op.name.?)) |plan_idx| {
                const plan = &self.plans.items[plan_idx];
                if (plan.first_read_order == null or op.order < plan.first_read_order.?) {
                    plan.first_read_order = op.order;
                }
            }
        }

        // Shared default local: several live identities, or a
        // conditional/deferred value identity competing with named
        // exports / a default plan.
        var live_value_count: usize = 0;
        var potential_value = false;
        var potential_plain = false;
        for (self.identities.items) |identity| {
            if (!identity.live()) continue;
            if (identity.kind == .value) {
                live_value_count += 1;
                if (identity.is_potential) potential_value = true;
            }
            if (identity.kind == .plain and identity.is_potential) potential_plain = true;
        }
        const default_plan_exists = self.plan_by_name.contains("default");
        const shared = live_value_count > 1 or
            (potential_value and (default_plan_exists or live_value_count >= 1)) or
            (potential_plain and live_value_count >= 1);
        if (shared) {
            self.shared_default_local = try self.generatedLocal("__cjs_default");
            self.has_default_export = true;
            if (self.options.synthetic_default and potential_value and !default_plan_exists and
                self.identities.items[self.final_module].kind != .value)
            {
                self.default_flag_local = try self.generatedLocal("__cjs_default_set");
            }
        }
        if (live_value_count > 0 or default_plan_exists) self.has_default_export = true;

        for (self.identities.items) |*identity| {
            if (identity.live() and identity.kind == .value) {
                if (self.shared_default_local) |local| {
                    identity.default_local = local;
                    identity.object_local = local;
                } else if (identity.needs_object) {
                    const local = self.safeFunctionName(identity.value_node) orelse
                        try self.generatedLocal("__cjs_default");
                    identity.default_local = local;
                    identity.object_local = local;
                }
            } else if (!identity.live() and identity.needs_object) {
                identity.object_local = try self.generatedLocal("__cjs_dead");
            }
        }

        for (self.plan_order.items) |plan_idx| {
            try self.determinePlan(plan_idx);
        }

        for (self.require_bindings.items) |*binding| {
            if (binding.getter_use_count > 0 and binding.use_count == 0) {
                binding.drop = true;
            } else if (binding.getter_use_count > 0 and binding.use_count == binding.member_use_count and
                binding.member_use_count > 0)
            {
                binding.namespace_convert = true;
            }
        }
    }

    fn safeFunctionName(self: *Ctx, value: NodeIndex) ?[]const u8 {
        const unwrapped = self.unwrap(value);
        const id = switch (self.tree.data(unwrapped)) {
            .function => |f| f.id,
            .class => |c| c.id,
            else => return null,
        };
        if (id == .null) return null;
        const name = self.nameOf(id);
        if (!isBindableIdentifier(name)) return null;
        if (self.top_level_names.contains(name)) return null;
        if ((self.binding_counts.get(name) orelse 0) != 1) return null;
        return name;
    }

    const PlanEntryKind = enum { write, define_value, define_no_value, getter, assign_prop, create_binding };

    const PlanEntry = struct {
        op_idx: usize,
        kind: PlanEntryKind,
        order: usize,
        declaration_candidate: bool = false,
        value_node: NodeIndex = .null,
        define_info: ?usize = null,
    };

    fn planEntries(self: *Ctx, plan_idx: usize) Error![]const PlanEntry {
        const plan = self.plans.items[plan_idx];
        var entries: std.ArrayList(PlanEntry) = .empty;
        for (plan.op_indices.items) |op_idx| {
            const op = self.ops.items[op_idx];
            switch (op.kind) {
                .write => try entries.append(self.alloc, .{
                    .op_idx = op_idx,
                    .kind = .write,
                    .order = op.order,
                    .declaration_candidate = op.declaration_candidate,
                    .value_node = op.value_node,
                }),
                .define => {
                    const info = self.define_infos.items[op.info_index.?];
                    try entries.append(self.alloc, .{
                        .op_idx = op_idx,
                        .kind = switch (info.kind) {
                            .value => .define_value,
                            .no_value => .define_no_value,
                            else => .getter,
                        },
                        .order = op.order,
                        .declaration_candidate = op.declaration_candidate,
                        .value_node = info.value_node,
                        .define_info = op.info_index,
                    });
                },
                .assign => {
                    const info = self.assign_infos.items[op.info_index.?];
                    for (info.sources) |source| {
                        if (source.kind == .star) continue;
                        for (source.props) |prop| {
                            if (prop.marker or !std.mem.eql(u8, prop.name, plan.name)) continue;
                            try entries.append(self.alloc, .{
                                .op_idx = op_idx,
                                .kind = .assign_prop,
                                .order = op.order,
                                .declaration_candidate = info.simple_top and source.kind == .props,
                                .value_node = prop.value_node,
                            });
                        }
                    }
                },
                .define_properties => {
                    const info = self.define_properties_infos.items[op.info_index.?];
                    for (info.entries) |entry_idx| {
                        const entry = self.define_infos.items[entry_idx];
                        if (!std.mem.eql(u8, entry.name, plan.name)) continue;
                        switch (entry.kind) {
                            .value, .no_value, .getter_local, .getter_require, .getter_import => {
                                try entries.append(self.alloc, .{
                                    .op_idx = op_idx,
                                    .kind = switch (entry.kind) {
                                        .value => .define_value,
                                        .no_value => .define_no_value,
                                        else => .getter,
                                    },
                                    .order = op.order,
                                    .declaration_candidate = info.simple_top and
                                        (entry.kind == .value or entry.kind == .no_value),
                                    .value_node = entry.value_node,
                                    .define_info = entry_idx,
                                });
                            },
                            else => {},
                        }
                    }
                },
                .create_binding => try entries.append(self.alloc, .{
                    .op_idx = op_idx,
                    .kind = .create_binding,
                    .order = op.order,
                }),
                else => {},
            }
        }
        return entries.items;
    }

    fn determinePlan(self: *Ctx, plan_idx: usize) Error!void {
        const entries = try self.planEntries(plan_idx);
        var write_count: usize = 0;
        var getter_entry: ?PlanEntry = null;
        var mutable = false;
        for (entries) |entry| {
            switch (entry.kind) {
                .getter, .create_binding => {
                    if (getter_entry == null) getter_entry = entry;
                },
                else => write_count += 1,
            }
            const op = self.ops.items[entry.op_idx];
            if (op.update or op.destructuring or
                (op.operator != null and op.operator.? != .assign))
            {
                mutable = true;
            }
        }
        if (write_count > 1) mutable = true;
        // A live delete of this name also makes it mutable and
        // predeclared when it precedes any declaration.
        var first_delete_order: ?usize = null;
        for (self.ops.items) |op| {
            if (op.kind == .delete_op and op.name != null and
                std.mem.eql(u8, op.name.?, self.plans.items[plan_idx].name) and
                self.identities.items[op.identity].live())
            {
                mutable = true;
                if (first_delete_order == null or op.order < first_delete_order.?) {
                    first_delete_order = op.order;
                }
            }
        }

        const plan = &self.plans.items[plan_idx];
        plan.write_count = write_count;
        plan.mutable = mutable;

        if (getter_entry) |getter| {
            plan.getter_op = getter.op_idx;
            var writes_after = false;
            for (entries) |entry| {
                if (entry.kind != .getter and entry.kind != .create_binding and
                    entry.order > getter.order)
                {
                    writes_after = true;
                }
            }
            const reads_before = plan.first_read_order != null and
                plan.first_read_order.? < getter.order;
            if (reads_before and !writes_after) {
                plan.pre_getter_local = try self.generatedLocal("__cjs_snapshot");
            }
            // Resolve the getter source.
            var reexport_spec: ?[]const u8 = null;
            var reexport_prop: ?[]const u8 = null;
            var getter_local: ?[]const u8 = null;
            if (getter.kind == .create_binding) {
                const info = self.create_binding_infos.items[self.ops.items[getter.op_idx].info_index.?];
                reexport_spec = info.spec;
                reexport_prop = info.prop;
            } else {
                const info = self.define_infos.items[getter.define_info.?];
                switch (info.kind) {
                    .getter_local => getter_local = info.local_name,
                    .getter_require, .getter_import => {
                        reexport_spec = info.spec;
                        reexport_prop = info.prop;
                    },
                    else => unreachable,
                }
            }
            if (reexport_spec != null) {
                plan.reexport_spec = reexport_spec;
                plan.reexport_prop = reexport_prop;
                plan.imported_local = try self.generatedLocal("__cjs_reexport");
            }
            if (writes_after) {
                plan.mode = .snapshot_getter;
                plan.mutable = true;
                plan.local = if (plan.is_default and self.shared_default_local != null)
                    self.shared_default_local
                else
                    try self.generatedLocal("__cjs_export");
                if (getter_local) |local| plan.aliased_local = local;
                return;
            }
            if (reexport_spec != null) {
                plan.mode = .reexport;
                plan.local = plan.imported_local;
                return;
            }
            const local = getter_local.?;
            if ((self.binding_counts.get(local) orelse 0) > 1) {
                // A nested binding shadows the getter local, so
                // internal reads cannot reference it safely;
                // snapshot instead of a live export.
                plan.mode = .snapshot_getter;
                plan.mutable = true;
                plan.aliased_local = local;
                plan.local = if (plan.is_default and self.shared_default_local != null)
                    self.shared_default_local
                else
                    try self.generatedLocal("__cjs_export");
                return;
            }
            plan.mode = .getter;
            plan.local = local;
            plan.aliased_local = local;
            return;
        }

        const first = entries[0];
        const read_before = plan.first_read_order != null and
            plan.first_read_order.? < first.order;
        const delete_before = first_delete_order != null and
            first_delete_order.? < first.order;
        if (first.declaration_candidate and !read_before and !delete_before) {
            // Aliased export: exports.foo = localBinding / { foo }.
            if (first.kind == .write and write_count == 1 and !mutable and !plan.is_default) {
                const value = self.unwrap(first.value_node);
                if (self.tree.data(value) == .identifier_reference) {
                    const local = self.nameOf(value);
                    if (self.top_level_names.contains(local) and
                        (self.binding_counts.get(local) orelse 0) <= 1)
                    {
                        plan.mode = .aliased;
                        plan.local = local;
                        plan.aliased_local = local;
                        plan.declaration_op = first.op_idx;
                        return;
                    }
                }
            }
            plan.mode = .declaration;
            plan.declaration_op = first.op_idx;
            plan.local = try self.planLocal(plan_idx);
            return;
        }
        plan.mode = .predeclared;
        plan.mutable = true;
        plan.local = try self.planLocal(plan_idx);
    }

    fn planLocal(self: *Ctx, plan_idx: usize) Error![]const u8 {
        const plan = self.plans.items[plan_idx];
        if (plan.is_default) {
            if (self.shared_default_local) |local| return local;
            return self.generatedLocal("__cjs_export");
        }
        if (isBindableIdentifier(plan.name) and !self.all_names.contains(plan.name)) {
            try self.all_names.put(plan.name, {});
            return plan.name;
        }
        return self.generatedLocal("__cjs_export");
    }

    // --- node builders ----------------------------------------------

    fn generatedLocal(self: *Ctx, prefix: []const u8) Error![]const u8 {
        while (true) {
            const local = try std.fmt.allocPrint(self.alloc, "{s}_{d}", .{ prefix, self.generated_counter });
            self.generated_counter += 1;
            if (self.all_names.contains(local)) continue;
            try self.all_names.put(local, {});
            return local;
        }
    }

    fn identRef(self: *Ctx, name: []const u8, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .identifier_reference = .{ .name = try self.tree.addString(name) } }, self.tree.span(from));
    }

    fn bindingIdent(self: *Ctx, name: []const u8, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .binding_identifier = .{ .name = try self.tree.addString(name) } }, self.tree.span(from));
    }

    fn identName(self: *Ctx, name: []const u8, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .identifier_name = .{ .name = try self.tree.addString(name) } }, self.tree.span(from));
    }

    fn stringLiteral(self: *Ctx, value: []const u8, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .string_literal = .{ .value = try self.tree.addString(value) } }, self.tree.span(from));
    }

    /// An imported/exported name node: identifier name when the
    /// name is an IdentifierName (reserved words included), else a
    /// string literal.
    fn moduleExportName(self: *Ctx, name: []const u8, from: NodeIndex) Error!NodeIndex {
        if (isIdentifierName(name)) return self.identName(name, from);
        return self.stringLiteral(name, from);
    }

    fn memberNode(self: *Ctx, object: NodeIndex, prop: []const u8, from: NodeIndex) Error!NodeIndex {
        if (isIdentifierName(prop)) {
            return self.tree.addNode(.{ .member_expression = .{
                .object = object,
                .property = try self.identName(prop, from),
                .computed = false,
                .optional = false,
            } }, self.tree.span(from));
        }
        return self.tree.addNode(.{ .member_expression = .{
            .object = object,
            .property = try self.stringLiteral(prop, from),
            .computed = true,
            .optional = false,
        } }, self.tree.span(from));
    }

    fn varDecl(self: *Ctx, name: []const u8, init_node: NodeIndex, mutable: bool, from: NodeIndex) Error!NodeIndex {
        const declarator = try self.tree.addNode(.{ .variable_declarator = .{
            .id = try self.bindingIdent(name, from),
            .init = init_node,
        } }, self.tree.span(from));
        const range = try self.tree.addExtra(&.{declarator});
        return self.tree.addNode(.{ .variable_declaration = .{
            .kind = if (mutable) .let else .@"const",
            .declarators = range,
        } }, self.tree.span(from));
    }

    fn exportDecl(self: *Ctx, declaration: NodeIndex, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .export_named_declaration = .{
            .declaration = declaration,
            .specifiers = .empty,
            .source = .null,
            .attributes = .empty,
        } }, self.tree.span(from));
    }

    fn exportSpecifierDecl(self: *Ctx, local: []const u8, exported: []const u8, from: NodeIndex) Error!NodeIndex {
        const specifier = try self.tree.addNode(.{ .export_specifier = .{
            .local = try self.identRef(local, from),
            .exported = try self.moduleExportName(exported, from),
        } }, self.tree.span(from));
        const range = try self.tree.addExtra(&.{specifier});
        return self.tree.addNode(.{ .export_named_declaration = .{
            .declaration = .null,
            .specifiers = range,
            .source = .null,
            .attributes = .empty,
        } }, self.tree.span(from));
    }

    fn exportDefault(self: *Ctx, declaration: NodeIndex, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .export_default_declaration = .{ .declaration = declaration } }, self.tree.span(from));
    }

    fn exportAll(self: *Ctx, spec: []const u8, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .export_all_declaration = .{
            .exported = .null,
            .source = try self.stringLiteral(spec, from),
            .attributes = .empty,
        } }, self.tree.span(from));
    }

    fn importDecl(self: *Ctx, specifiers: []const NodeIndex, spec: []const u8, from: NodeIndex) Error!NodeIndex {
        const range = try self.tree.addExtra(specifiers);
        return self.tree.addNode(.{ .import_declaration = .{
            .specifiers = range,
            .source = try self.stringLiteral(spec, from),
            .attributes = .empty,
            .phase = null,
        } }, self.tree.span(from));
    }

    fn importSpecifier(self: *Ctx, imported: []const u8, local: []const u8, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .import_specifier = .{
            .imported = try self.moduleExportName(imported, from),
            .local = try self.bindingIdent(local, from),
        } }, self.tree.span(from));
    }

    fn namespaceFor(self: *Ctx, spec: []const u8, from: NodeIndex) Error![]const u8 {
        if (self.namespaces.get(spec)) |existing| return existing;
        const name = try self.generatedLocal("__cjs_ns");
        try self.namespaces.put(spec, name);
        const specifier = try self.tree.addNode(.{ .import_namespace_specifier = .{
            .local = try self.bindingIdent(name, from),
        } }, self.tree.span(from));
        try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{specifier}, spec, from));
        return name;
    }

    fn voidZero(self: *Ctx, from: NodeIndex) Error!NodeIndex {
        const zero = try self.tree.addNode(.{ .numeric_literal = .{
            .kind = .decimal,
            .raw = try self.tree.addString("0"),
        } }, self.tree.span(from));
        return self.tree.addNode(.{ .unary_expression = .{
            .argument = zero,
            .operator = .void,
        } }, self.tree.span(from));
    }

    fn trueNode(self: *Ctx, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .boolean_literal = .{ .value = true } }, self.tree.span(from));
    }

    fn assignmentNode(self: *Ctx, local: []const u8, value: NodeIndex, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .assignment_expression = .{
            .left = try self.identRef(local, from),
            .right = value,
            .operator = .assign,
        } }, self.tree.span(from));
    }

    fn assignStatement(self: *Ctx, local: []const u8, value: NodeIndex, from: NodeIndex) Error!NodeIndex {
        const assign = try self.assignmentNode(local, value, from);
        return self.tree.addNode(.{ .expression_statement = .{ .expression = assign } }, self.tree.span(from));
    }

    /// Replace `node`'s data with a sequence of `expressions`
    /// (or the single expression, or `void 0` when empty).
    fn setSequence(self: *Ctx, node: NodeIndex, expressions: []const NodeIndex) Error!void {
        if (expressions.len == 0) {
            const void_node = try self.voidZero(node);
            self.tree.setData(node, self.tree.data(void_node));
            return;
        }
        if (expressions.len == 1) {
            try self.ensureApplied(expressions[0]);
            self.tree.setData(node, self.tree.data(expressions[0]));
            return;
        }
        const range = try self.tree.addExtra(expressions);
        self.tree.setData(node, .{ .sequence_expression = .{ .expressions = range } });
    }

    fn snapshotObject(self: *Ctx, identity_idx: usize, from: NodeIndex) Error!NodeIndex {
        const identity = self.identities.items[identity_idx];
        var props: std.ArrayList(NodeIndex) = .empty;
        for (self.synthetic_star_specs.items) |spec| {
            const ns = try self.namespaceFor(spec, from);
            try props.append(self.alloc, try self.tree.addNode(.{ .spread_element = .{
                .argument = try self.identRef(ns, from),
            } }, self.tree.span(from)));
        }
        for (self.plan_order.items) |plan_idx| {
            const plan = self.plans.items[plan_idx];
            const local = plan.local orelse continue;
            const key = try self.moduleExportName(plan.name, from);
            try props.append(self.alloc, try self.tree.addNode(.{ .object_property = .{
                .key = key,
                .value = try self.identRef(local, from),
                .kind = .init,
                .method = false,
                .shorthand = false,
                .computed = false,
            } }, self.tree.span(from)));
        }
        if (identity.marker) {
            try props.append(self.alloc, try self.tree.addNode(.{ .object_property = .{
                .key = try self.identName("__esModule", from),
                .value = try self.trueNode(from),
                .kind = .init,
                .method = false,
                .shorthand = false,
                .computed = false,
            } }, self.tree.span(from)));
        }
        return self.tree.addNode(.{ .object_expression = .{
            .properties = try self.tree.addExtra(props.items),
        } }, self.tree.span(from));
    }

    fn syntheticDefault(self: *Ctx) Error!NodeIndex {
        const object = try self.snapshotObject(self.final_module, self.tree.root);
        return self.exportDefault(object, self.tree.root);
    }

    fn defaultFlagAssignment(self: *Ctx, flag: []const u8) Error!NodeIndex {
        // if (!__cjs_default_set) __cjs_default = { ...named };
        const root = self.tree.root;
        const test_node = try self.tree.addNode(.{ .unary_expression = .{
            .argument = try self.identRef(flag, root),
            .operator = .logical_not,
        } }, self.tree.span(root));
        const object = try self.snapshotObject(self.final_module, root);
        const assign = try self.assignmentNode(self.shared_default_local.?, object, root);
        const consequent = try self.tree.addNode(.{ .expression_statement = .{
            .expression = assign,
        } }, self.tree.span(root));
        return self.tree.addNode(.{ .if_statement = .{
            .@"test" = test_node,
            .consequent = consequent,
            .alternate = .null,
        } }, self.tree.span(root));
    }

    fn buildPrelude(self: *Ctx) Error!void {
        var lets: std.ArrayList(NodeIndex) = .empty;
        var exports: std.ArrayList(NodeIndex) = .empty;
        const root = self.tree.root;

        // Star re-exports and dead helper side-effect imports.
        for (self.ops.items) |op| {
            switch (op.kind) {
                .star => {
                    const info = self.star_infos.items[op.info_index.?];
                    try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{}, info.spec, op.node));
                    if (self.identities.items[op.identity].live()) {
                        try exports.append(self.alloc, try self.exportAll(info.spec, op.node));
                    }
                },
                .assign => {
                    if (!self.identities.items[op.identity].live()) continue;
                    const info = self.assign_infos.items[op.info_index.?];
                    for (info.sources) |source| {
                        if (source.kind == .star) {
                            try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{}, source.spec.?, op.node));
                            try exports.append(self.alloc, try self.exportAll(source.spec.?, op.node));
                        }
                    }
                },
                .create_binding => {
                    if (!self.identities.items[op.identity].live()) {
                        const info = self.create_binding_infos.items[op.info_index.?];
                        try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{}, info.spec, op.node));
                    }
                },
                else => {},
            }
        }

        for (self.identities.items) |identity| {
            if (!identity.live() and identity.object_local != null) {
                const local = identity.object_local.?;
                const init = if (identity.kind == .initial)
                    try self.tree.addNode(.{ .object_expression = .{ .properties = .empty } }, self.tree.span(root))
                else
                    NodeIndex.null;
                try lets.append(self.alloc, try self.varDecl(local, init, true, root));
            }
        }
        // Descriptor / synthetic-assign temporaries.
        for (self.define_infos.items) |*info| {
            if (info.kind == .value and info.side_after.len > 0 and
                self.identities.items[info.identity].live())
            {
                const temp = try self.generatedLocal("__cjs_temp");
                info.temp_local = temp;
                try lets.append(self.alloc, try self.varDecl(temp, .null, true, info.call));
            }
        }
        for (self.assign_infos.items) |*info| {
            for (info.sources) |*source| {
                if (source.kind == .synthetic) {
                    const temp = try self.generatedLocal("__cjs_assign");
                    source.temp_local = temp;
                    try lets.append(self.alloc, try self.varDecl(temp, .null, true, info.call));
                }
            }
        }
        if (self.shared_default_local) |local| {
            try lets.append(self.alloc, try self.varDecl(local, .null, true, root));
            try exports.append(self.alloc, try self.exportSpecifierDecl(local, "default", root));
            if (self.default_flag_local) |flag| {
                const false_node = try self.tree.addNode(.{ .boolean_literal = .{ .value = false } }, self.tree.span(root));
                try lets.append(self.alloc, try self.varDecl(flag, false_node, true, root));
            }
        }
        // A live value identity whose creation is not a simple
        // top-level statement (chained, conditional, deferred, ...)
        // gets its default local declared and exported here; the
        // creation assignment itself rewrites to that local. A
        // simple top-level creation emits its own default export in
        // statement conversion.
        for (self.identities.items) |identity| {
            if (!identity.live() or identity.kind != .value) continue;
            if (identity.simple_top) continue;
            if (self.shared_default_local == null) {
                if (identity.default_local) |local| {
                    try lets.append(self.alloc, try self.varDecl(local, .null, true, root));
                    try exports.append(self.alloc, try self.exportSpecifierDecl(local, "default", root));
                }
            }
            if (identity.require_spec) |spec| {
                if (identity.require_props.len == 0) {
                    try exports.append(self.alloc, try self.exportAll(spec, root));
                }
            }
        }
        for (self.plan_order.items) |plan_idx| {
            const plan = self.plans.items[plan_idx];
            if (plan.pre_getter_local) |local| {
                try lets.append(self.alloc, try self.varDecl(local, .null, true, root));
            }
            switch (plan.mode) {
                .predeclared, .snapshot_getter => {
                    const local = plan.local.?;
                    if (plan.reexport_spec) |spec| {
                        const specifier = try self.importSpecifier(plan.reexport_prop.?, plan.imported_local.?, root);
                        try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{specifier}, spec, root));
                        try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{}, spec, root));
                    }
                    if (!(plan.is_default and self.shared_default_local != null and
                        std.mem.eql(u8, local, self.shared_default_local.?)))
                    {
                        if (std.mem.eql(u8, local, plan.name) and isBindableIdentifier(plan.name)) {
                            const decl = try self.varDecl(local, .null, true, root);
                            try exports.append(self.alloc, try self.exportDecl(decl, root));
                        } else {
                            try lets.append(self.alloc, try self.varDecl(local, .null, true, root));
                            try exports.append(self.alloc, try self.exportSpecifierDecl(local, plan.name, root));
                        }
                    }
                },
                .getter => {
                    try exports.append(self.alloc, try self.exportSpecifierDecl(plan.local.?, plan.name, root));
                },
                .reexport => {
                    const spec = plan.reexport_spec.?;
                    const specifier = try self.importSpecifier(plan.reexport_prop.?, plan.imported_local.?, root);
                    try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{specifier}, spec, root));
                    try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{}, spec, root));
                    try exports.append(self.alloc, try self.exportSpecifierDecl(plan.local.?, plan.name, root));
                },
                .declaration, .aliased => {},
            }
        }
        try self.prelude.appendSlice(self.alloc, lets.items);
        try self.prelude.appendSlice(self.alloc, exports.items);
    }

    // --- statement conversion ---------------------------------------

    fn convertStatement(self: *Ctx, stmt: NodeIndex, index: usize, out: *std.ArrayList(NodeIndex)) Error!void {
        _ = index;
        switch (self.tree.data(stmt)) {
            .variable_declaration => |decl| {
                try self.convertRequireDeclaration(stmt, decl, out);
                return;
            },
            .ts_export_assignment => {
                if (self.op_by_node.get(@backingInt(stmt))) |op_idx| {
                    const op = self.ops.items[op_idx];
                    if (op.kind == .whole and self.identities.items[op.identity].live()) {
                        self.ops.items[op_idx].handled_statement = true;
                        try self.convertWholeStatement(op_idx, stmt, out);
                        return;
                    }
                }
            },
            .ts_import_equals_declaration => |decl| {
                if (self.tree.data(decl.module_reference) == .ts_external_module_reference) {
                    const spec_node = self.tree.data(decl.module_reference).ts_external_module_reference.expression;
                    if (self.keyName(spec_node)) |spec| {
                        const specifier = try self.tree.addNode(.{ .import_default_specifier = .{
                            .local = try self.bindingIdent(self.nameOf(decl.id), stmt),
                        } }, self.tree.span(stmt));
                        try out.append(self.alloc, try self.importDecl(&.{specifier}, spec, stmt));
                        return;
                    }
                }
            },
            .expression_statement => |es| {
                const expr = es.expression;
                if (self.op_by_node.get(@backingInt(expr))) |op_idx| {
                    const op = self.ops.items[op_idx];
                    switch (op.kind) {
                        .whole => {
                            const whole = self.whole_infos.items[op.info_index.?];
                            if (whole.simple_top and self.identities.items[op.identity].live() and
                                (whole.is_creation or whole.alias_ref != null))
                            {
                                self.ops.items[op_idx].handled_statement = true;
                                if (whole.is_creation) {
                                    try self.convertWholeStatement(op_idx, stmt, out);
                                }
                                // Alias-reference whole assignments
                                // need no statement: the identity's
                                // declarations already exist. Chained
                                // whole assignments fall through: the
                                // inline rewrite copies the inner
                                // assignment's transform over the outer.
                                return;
                            }
                        },
                        .write => {
                            if (self.plan_by_name.get(op.name.?)) |plan_idx| {
                                const plan = self.plans.items[plan_idx];
                                if (plan.declaration_op != null and plan.declaration_op.? == op_idx and
                                    (plan.mode == .declaration or plan.mode == .aliased))
                                {
                                    self.ops.items[op_idx].handled_statement = true;
                                    try self.namedDeclarationStatement(plan_idx, op.value_node, stmt, out);
                                    try self.appendDefaultPropSync(op.identity, op.name.?, self.plans.items[plan_idx].local.?, stmt, out);
                                    return;
                                }
                            }
                        },
                        .define => {
                            const info = self.define_infos.items[op.info_index.?];
                            if (self.plan_by_name.get(info.name)) |plan_idx| {
                                const plan = self.plans.items[plan_idx];
                                if (plan.declaration_op != null and plan.declaration_op.? == op_idx and
                                    plan.mode == .declaration)
                                {
                                    self.ops.items[op_idx].handled_statement = true;
                                    const value = if (info.kind == .no_value)
                                        try self.voidZero(stmt)
                                    else
                                        info.value_node;
                                    try self.namedDeclarationStatement(plan_idx, value, stmt, out);
                                    // Descriptor side effects still run.
                                    for (info.side_before) |side| {
                                        try out.append(self.alloc, try self.expressionStatement(side, stmt));
                                    }
                                    for (info.side_after) |side| {
                                        try out.append(self.alloc, try self.expressionStatement(side, stmt));
                                    }
                                    try self.appendDefaultPropSync(op.identity, info.name, self.plans.items[plan_idx].local.?, stmt, out);
                                    return;
                                }
                            }
                        },
                        .assign => {
                            const info = self.assign_infos.items[op.info_index.?];
                            if (info.simple_top and self.identities.items[op.identity].live()) {
                                var synthetic = false;
                                for (info.sources) |source| {
                                    if (source.kind == .synthetic) synthetic = true;
                                }
                                if (!synthetic) {
                                    self.ops.items[op_idx].handled_statement = true;
                                    try self.convertAssignStatement(op_idx, stmt, out);
                                    return;
                                }
                            }
                        },
                        .define_properties => {
                            const info = self.define_properties_infos.items[op.info_index.?];
                            if (info.simple_top and self.identities.items[op.identity].live()) {
                                self.ops.items[op_idx].handled_statement = true;
                                try self.convertDefinePropertiesStatement(op_idx, stmt, out);
                                return;
                            }
                        },
                        .require_call => {
                            try self.converted_requires.put(@backingInt(expr), {});
                            try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{}, op.name.?, stmt));
                            self.ops.items[op_idx].handled_statement = true;
                            return;
                        },
                        .marker => {
                            if (op.name != null and std.mem.eql(u8, op.name.?, "__esModule")) {
                                self.ops.items[op_idx].handled_statement = true;
                                return;
                            }
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
        try out.append(self.alloc, stmt);
    }

    fn expressionStatement(self: *Ctx, expr: NodeIndex, from: NodeIndex) Error!NodeIndex {
        return self.tree.addNode(.{ .expression_statement = .{ .expression = expr } }, self.tree.span(from));
    }

    fn namedDeclarationStatement(self: *Ctx, plan_idx: usize, value: NodeIndex, from: NodeIndex, out: *std.ArrayList(NodeIndex)) Error!void {
        const plan = &self.plans.items[plan_idx];
        plan.declared = true;
        const local = plan.local.?;
        if (plan.mode == .aliased) {
            try out.append(self.alloc, try self.exportSpecifierDecl(local, plan.name, from));
            return;
        }
        if (std.mem.eql(u8, local, plan.name) and isBindableIdentifier(local)) {
            switch (self.tree.data(self.unwrap(value))) {
                .function => |f| {
                    if (f.type == .function_expression and
                        (f.id == .null or std.mem.eql(u8, self.nameOf(f.id), local)))
                    {
                        var decl = f;
                        decl.type = .function_declaration;
                        decl.id = try self.bindingIdent(local, from);
                        const fn_node = try self.tree.addNode(.{ .function = decl }, self.tree.span(value));
                        try out.append(self.alloc, try self.exportDecl(fn_node, from));
                        return;
                    }
                },
                .class => |c| {
                    if (c.type == .class_expression and
                        (c.id == .null or std.mem.eql(u8, self.nameOf(c.id), local)))
                    {
                        var decl = c;
                        decl.type = .class_declaration;
                        decl.id = try self.bindingIdent(local, from);
                        const class_node = try self.tree.addNode(.{ .class = decl }, self.tree.span(value));
                        try out.append(self.alloc, try self.exportDecl(class_node, from));
                        return;
                    }
                },
                else => {},
            }
        }
        const decl = try self.varDecl(local, value, plan.mutable, from);
        if (std.mem.eql(u8, local, plan.name)) {
            try out.append(self.alloc, try self.exportDecl(decl, from));
        } else {
            try out.append(self.alloc, decl);
            try out.append(self.alloc, try self.exportSpecifierDecl(local, plan.name, from));
        }
    }

    fn planAssignmentStatement(self: *Ctx, plan_idx: usize, value: NodeIndex, from: NodeIndex, out: *std.ArrayList(NodeIndex)) Error!void {
        const plan = self.plans.items[plan_idx];
        switch (plan.mode) {
            .getter, .reexport => {
                if (plan.pre_getter_local) |local| {
                    try out.append(self.alloc, try self.assignStatement(local, value, from));
                } else {
                    try out.append(self.alloc, try self.expressionStatement(value, from));
                }
            },
            else => {
                try out.append(self.alloc, try self.assignStatement(plan.local.?, value, from));
            },
        }
    }

    fn appendDefaultPropSync(self: *Ctx, identity_idx: usize, name: []const u8, local: []const u8, from: NodeIndex, out: *std.ArrayList(NodeIndex)) Error!void {
        const identity = self.identities.items[identity_idx];
        if (identity.kind != .value or identity.default_local == null) return;
        const target = try self.memberNode(
            try self.identRef(identity.default_local.?, from),
            name,
            from,
        );
        const assign = try self.tree.addNode(.{ .assignment_expression = .{
            .left = target,
            .right = try self.identRef(local, from),
            .operator = .assign,
        } }, self.tree.span(from));
        try out.append(self.alloc, try self.expressionStatement(assign, from));
    }

    fn convertAssignStatement(self: *Ctx, op_idx: usize, stmt: NodeIndex, out: *std.ArrayList(NodeIndex)) Error!void {
        const op = self.ops.items[op_idx];
        const info = self.assign_infos.items[op.info_index.?];
        const identity = self.identities.items[op.identity];
        for (info.sources) |source| {
            if (source.kind == .star) continue;
            for (source.props) |prop| {
                if (prop.marker) {
                    try out.append(self.alloc, try self.expressionStatement(prop.value_node, stmt));
                    continue;
                }
                if (std.mem.eql(u8, prop.name, "default") and identity.kind == .value) {
                    const local = identity.default_local.?;
                    const target = try self.memberNode(try self.identRef(local, stmt), "default", stmt);
                    const assign = try self.tree.addNode(.{ .assignment_expression = .{
                        .left = target,
                        .right = prop.value_node,
                        .operator = .assign,
                    } }, self.tree.span(stmt));
                    try out.append(self.alloc, try self.expressionStatement(assign, stmt));
                    continue;
                }
                const plan_idx = self.plan_by_name.get(prop.name).?;
                const plan = self.plans.items[plan_idx];
                if (plan.mode == .declaration and plan.declaration_op != null and
                    plan.declaration_op.? == op_idx and !plan.declared)
                {
                    try self.namedDeclarationStatement(plan_idx, prop.value_node, stmt, out);
                    try self.appendDefaultPropSync(op.identity, prop.name, self.plans.items[plan_idx].local.?, stmt, out);
                } else {
                    try self.planAssignmentStatement(plan_idx, prop.value_node, stmt, out);
                    // Sync a property on a default-value identity.
                    if (identity.kind == .value and identity.default_local != null and
                        plan.mode != .getter and plan.mode != .reexport)
                    {
                        const target = try self.memberNode(
                            try self.identRef(identity.default_local.?, stmt),
                            prop.name,
                            stmt,
                        );
                        const assign = try self.tree.addNode(.{ .assignment_expression = .{
                            .left = target,
                            .right = try self.identRef(plan.local.?, stmt),
                            .operator = .assign,
                        } }, self.tree.span(stmt));
                        try out.append(self.alloc, try self.expressionStatement(assign, stmt));
                    }
                }
            }
        }
    }

    fn convertDefinePropertiesStatement(self: *Ctx, op_idx: usize, stmt: NodeIndex, out: *std.ArrayList(NodeIndex)) Error!void {
        const op = self.ops.items[op_idx];
        const info = self.define_properties_infos.items[op.info_index.?];
        const identity = self.identities.items[op.identity];
        for (info.entries) |entry_idx| {
            const entry = self.define_infos.items[entry_idx];
            for (entry.side_before) |side| {
                try out.append(self.alloc, try self.expressionStatement(side, stmt));
            }
            switch (entry.kind) {
                .marker, .tag => {},
                .value, .no_value => {
                    const value = if (entry.kind == .no_value) try self.voidZero(stmt) else entry.value_node;
                    if (std.mem.eql(u8, entry.name, "default") and identity.kind == .value) {
                        const target = try self.memberNode(
                            try self.identRef(identity.default_local.?, stmt),
                            "default",
                            stmt,
                        );
                        const assign = try self.tree.addNode(.{ .assignment_expression = .{
                            .left = target,
                            .right = value,
                            .operator = .assign,
                        } }, self.tree.span(stmt));
                        try out.append(self.alloc, try self.expressionStatement(assign, stmt));
                    } else {
                        const plan_idx = self.plan_by_name.get(entry.name).?;
                        const plan = self.plans.items[plan_idx];
                        if (plan.mode == .declaration and plan.declaration_op != null and
                            plan.declaration_op.? == op_idx and !plan.declared)
                        {
                            try self.namedDeclarationStatement(plan_idx, value, stmt, out);
                            try self.appendDefaultPropSync(op.identity, entry.name, self.plans.items[plan_idx].local.?, stmt, out);
                        } else {
                            try self.planAssignmentStatement(plan_idx, value, stmt, out);
                        }
                    }
                },
                .getter_local, .getter_require, .getter_import => {
                    if (std.mem.eql(u8, entry.name, "default") and identity.kind == .value) {
                        const source = try self.getterSourceNode(entry, null, stmt);
                        const target = try self.memberNode(
                            try self.identRef(identity.default_local.?, stmt),
                            "default",
                            stmt,
                        );
                        const assign = try self.tree.addNode(.{ .assignment_expression = .{
                            .left = target,
                            .right = source,
                            .operator = .assign,
                        } }, self.tree.span(stmt));
                        try out.append(self.alloc, try self.expressionStatement(assign, stmt));
                    } else if (self.plan_by_name.get(entry.name)) |plan_idx| {
                        const plan = self.plans.items[plan_idx];
                        if (plan.mode == .snapshot_getter) {
                            const source = try self.getterSourceNode(entry, plan_idx, stmt);
                            try out.append(self.alloc, try self.assignStatement(plan.local.?, source, stmt));
                            try self.appendDefaultPropSync(op.identity, entry.name, plan.local.?, stmt, out);
                        }
                        // Getter/re-export plans are declared in
                        // the prelude; no statement is needed.
                    }
                },
                .dead => {},
            }
            for (entry.side_after) |side| {
                try out.append(self.alloc, try self.expressionStatement(side, stmt));
            }
        }
    }

    fn convertWholeStatement(self: *Ctx, op_idx: usize, stmt: NodeIndex, out: *std.ArrayList(NodeIndex)) Error!void {
        const op = self.ops.items[op_idx];
        const identity = self.identities.items[op.identity];
        const whole = self.whole_infos.items[op.info_index.?];
        switch (identity.kind) {
            .initial => {},
            .plain => {
                for (identity.plain_props) |prop| {
                    if (std.mem.eql(u8, prop.key, "__esModule") and self.isTrueLiteral(prop.value)) {
                        continue;
                    }
                    const plan_idx = self.plan_by_name.get(prop.key).?;
                    const plan = self.plans.items[plan_idx];
                    if ((plan.mode == .declaration or plan.mode == .aliased) and !plan.declared) {
                        try self.namedDeclarationStatement(plan_idx, prop.value, stmt, out);
                    } else {
                        try self.planAssignmentStatement(plan_idx, prop.value, stmt, out);
                    }
                }
                if (self.shared_default_local) |local| {
                    const snapshot = try self.snapshotObject(op.identity, stmt);
                    try out.append(self.alloc, try self.assignStatement(local, snapshot, stmt));
                }
            },
            .value => {
                const value = whole.value_node;
                const shared = self.shared_default_local != null and identity.default_local != null and
                    std.mem.eql(u8, identity.default_local.?, self.shared_default_local.?);
                if (identity.require_spec) |spec| {
                    const base = self.requireBase(self.unwrap(value)).?;
                    try self.converted_requires.put(@backingInt(base.call), {});
                    const ns = try self.namespaceFor(spec, stmt);
                    var value_expr = try self.identRef(ns, stmt);
                    for (identity.require_props) |prop| {
                        value_expr = try self.memberNode(value_expr, prop, stmt);
                    }
                    if (identity.default_local) |local| {
                        var init = value_expr;
                        if (identity.require_props.len == 0 and !self.isShadowed("Object") and
                            self.identityHasPropWrites(op.identity))
                        {
                            // A namespace object is immutable; an
                            // object inheriting from it accepts the
                            // property writes module.exports gets.
                            const object_ref = try self.identRef("Object", stmt);
                            const create = try self.memberNode(object_ref, "create", stmt);
                            const args_range = try self.tree.addExtra(&.{value_expr});
                            init = try self.tree.addNode(.{ .call_expression = .{
                                .callee = create,
                                .arguments = args_range,
                                .optional = false,
                            } }, self.tree.span(stmt));
                        }
                        if (shared) {
                            try out.append(self.alloc, try self.assignStatement(local, init, stmt));
                        } else {
                            try out.append(self.alloc, try self.varDecl(local, init, false, stmt));
                            try out.append(self.alloc, try self.exportSpecifierDecl(local, "default", stmt));
                        }
                    } else {
                        try out.append(self.alloc, try self.exportDefault(value_expr, stmt));
                    }
                    if (identity.require_props.len == 0) {
                        try out.append(self.alloc, try self.exportAll(spec, stmt));
                    }
                    return;
                }
                if (identity.default_local) |local| {
                    if (shared) {
                        try out.append(self.alloc, try self.assignStatement(local, value, stmt));
                        return;
                    }
                    // Anonymous or safely named function/class keeps
                    // declaration form (hoisting) under the local.
                    switch (self.tree.data(self.unwrap(value))) {
                        .function => |f| {
                            if (f.type == .function_expression and
                                (f.id == .null or std.mem.eql(u8, self.nameOf(f.id), local)))
                            {
                                var decl = f;
                                decl.type = .function_declaration;
                                decl.id = try self.bindingIdent(local, stmt);
                                const fn_node = try self.tree.addNode(.{ .function = decl }, self.tree.span(value));
                                try out.append(self.alloc, try self.exportDefault(fn_node, stmt));
                                return;
                            }
                        },
                        .class => |c| {
                            if (c.type == .class_expression and
                                (c.id == .null or std.mem.eql(u8, self.nameOf(c.id), local)))
                            {
                                var decl = c;
                                decl.type = .class_declaration;
                                decl.id = try self.bindingIdent(local, stmt);
                                const class_node = try self.tree.addNode(.{ .class = decl }, self.tree.span(value));
                                try out.append(self.alloc, try self.exportDefault(class_node, stmt));
                                return;
                            }
                        },
                        else => {},
                    }
                    try out.append(self.alloc, try self.varDecl(local, value, false, stmt));
                    try out.append(self.alloc, try self.exportSpecifierDecl(local, "default", stmt));
                    return;
                }
                switch (self.tree.data(self.unwrap(value))) {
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
            },
        }
    }

    fn identityHasPropWrites(self: *Ctx, identity_idx: usize) bool {
        for (self.ops.items) |op| {
            if (op.identity != identity_idx) continue;
            switch (op.kind) {
                .write, .define, .assign, .define_properties, .delete_op => return true,
                else => {},
            }
        }
        return false;
    }

    fn convertRequireDeclaration(self: *Ctx, stmt: NodeIndex, decl: ast.VariableDeclaration, out: *std.ArrayList(NodeIndex)) Error!void {
        var kept: std.ArrayList(NodeIndex) = .empty;
        for (self.tree.extra(decl.declarators)) |declarator_index| {
            const result = try self.convertRequireDeclarator(declarator_index);
            switch (result) {
                .import_decl => |node| try out.append(self.alloc, node),
                .kept => try kept.append(self.alloc, declarator_index),
                .dropped => {},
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

    const DeclaratorResult = union(enum) { import_decl: NodeIndex, kept, dropped };

    fn convertRequireDeclarator(self: *Ctx, declarator_index: NodeIndex) Error!DeclaratorResult {
        const d = self.tree.data(declarator_index).variable_declarator;
        if (d.init == .null) return .kept;
        const base = self.requireBase(d.init) orelse return .kept;
        const spec = self.requireSpecifier(base.call) orelse return .kept;
        try self.converted_requires.put(@backingInt(base.call), {});
        const span = self.tree.span(declarator_index);

        if (self.tree.data(d.id) == .binding_identifier) {
            const local = self.nameOf(d.id);
            if (self.require_by_name.get(local)) |idx| {
                const binding = self.require_bindings.items[idx];
                if (binding.declarator == declarator_index and binding.drop) return .dropped;
                if (binding.declarator == declarator_index and binding.namespace_convert) {
                    const specifier = try self.tree.addNode(.{ .import_namespace_specifier = .{
                        .local = try self.bindingIdent(local, d.id),
                    } }, span);
                    return .{ .import_decl = try self.importDecl(&.{specifier}, spec, declarator_index) };
                }
            }
            if (base.props.len == 0) {
                const specifier = try self.tree.addNode(.{ .import_default_specifier = .{
                    .local = try self.bindingIdent(local, d.id),
                } }, span);
                return .{ .import_decl = try self.importDecl(&.{specifier}, spec, declarator_index) };
            }
            if (base.props.len == 1) {
                const specifier = try self.importSpecifier(base.props[0], local, declarator_index);
                return .{ .import_decl = try self.importDecl(&.{specifier}, spec, declarator_index) };
            }
            const ns = try self.namespaceFor(spec, base.call);
            var init = try self.identRef(ns, base.call);
            for (base.props) |prop| init = try self.memberNode(init, prop, declarator_index);
            var updated = d;
            updated.init = init;
            self.tree.setData(declarator_index, .{ .variable_declarator = updated });
            return .kept;
        }
        if (self.tree.data(d.id) == .object_pattern and base.props.len == 0) {
            if (try self.patternSpecifiers(d.id)) |specifiers| {
                return .{ .import_decl = try self.importDecl(specifiers, spec, declarator_index) };
            }
        }
        const ns = try self.namespaceFor(spec, base.call);
        var init = try self.identRef(ns, base.call);
        for (base.props) |prop| init = try self.memberNode(init, prop, declarator_index);
        var updated = d;
        updated.init = init;
        self.tree.setData(declarator_index, .{ .variable_declarator = updated });
        return .kept;
    }

    fn patternSpecifiers(self: *Ctx, pattern: NodeIndex) Error!?[]const NodeIndex {
        const obj = self.tree.data(pattern).object_pattern;
        if (obj.rest != .null) return null;
        var specifiers: std.ArrayList(NodeIndex) = .empty;
        for (self.tree.extra(obj.properties)) |prop_index| {
            const prop = self.tree.data(prop_index).binding_property;
            const key = if (prop.computed)
                (try self.constString(prop.key)) orelse return null
            else
                self.keyName(prop.key) orelse return null;
            if (self.tree.data(prop.value) != .binding_identifier) return null;
            const specifier = try self.importSpecifier(key, self.nameOf(prop.value), prop_index);
            try specifiers.append(self.alloc, specifier);
        }
        return specifiers.items;
    }

    // --- inline rewrite ---------------------------------------------
    // Flat reverse scan over the original nodes: children have
    // lower indices than their parents, so nested rewrites land
    // before a parent copies or sequences over them.

    fn rewriteInline(self: *Ctx, original_node_count: usize) Error!void {
        var i = original_node_count;
        while (i > 0) {
            i -= 1;
            if (self.op_by_node.get(@intCast(i))) |op_idx| {
                if (!self.ops.items[op_idx].handled_statement and
                    !self.ops.items[op_idx].applied)
                {
                    self.ops.items[op_idx].applied = true;
                    try self.applyOp(op_idx);
                }
            } else if (self.target_op_by_member.get(@intCast(i))) |op_idx| {
                const member_node: NodeIndex = @fromBackingInt(@intCast(i));
                try self.applyTargetMember(op_idx, member_node);
            }
        }
    }

    fn replaceWithIdentifier(self: *Ctx, node: NodeIndex, local: []const u8) Error!void {
        const ident = try self.identRef(local, node);
        self.tree.setData(node, self.tree.data(ident));
    }

    fn replaceWithMember(self: *Ctx, node: NodeIndex, local: []const u8, prop: []const u8) Error!void {
        const member_node = try self.memberNode(try self.identRef(local, node), prop, node);
        self.tree.setData(node, self.tree.data(member_node));
    }

    fn replaceWithVoid(self: *Ctx, node: NodeIndex) Error!void {
        const void_node = try self.voidZero(node);
        self.tree.setData(node, self.tree.data(void_node));
    }

    fn planFor(self: *Ctx, name: []const u8) ?usize {
        return self.plan_by_name.get(name);
    }

    fn applyTargetMember(self: *Ctx, op_idx: usize, member_node: NodeIndex) Error!void {
        const op = self.ops.items[op_idx];
        if (op.assignment_transformed) return;
        const identity = self.identities.items[op.identity];
        const name = op.name.?;
        if (!identity.live()) {
            if (identity.object_local) |local| {
                try self.replaceWithMember(member_node, local, name);
            }
            return;
        }
        if (std.mem.eql(u8, name, "default") and identity.kind == .value) {
            try self.replaceWithMember(member_node, identity.default_local.?, "default");
            return;
        }
        if (op.kind == .marker) {
            if (std.mem.eql(u8, name, "__proto__") and identity.kind == .value) {
                try self.replaceWithMember(member_node, identity.default_local.?, "__proto__");
            }
            return;
        }
        const plan_idx = self.planFor(name) orelse return;
        const plan = self.plans.items[plan_idx];
        if ((plan.mode == .getter or plan.mode == .reexport) and
            plan.getter_op != null and op.order < self.ops.items[plan.getter_op.?].order)
        {
            if (plan.pre_getter_local) |local| {
                try self.replaceWithIdentifier(member_node, local);
            } else {
                const temp = try self.generatedLocal("__cjs_temp");
                try self.prelude.append(self.alloc, try self.varDecl(temp, .null, true, member_node));
                try self.replaceWithIdentifier(member_node, temp);
            }
            return;
        }
        try self.replaceWithIdentifier(member_node, plan.local.?);
    }

    /// Apply the op recorded for `node` (unwrapped) if the reverse
    /// scan has not reached it yet. Node indices do not guarantee
    /// children precede parents, so a transform that copies a child
    /// node's data must ensure the child op landed first.
    fn ensureApplied(self: *Ctx, node: NodeIndex) Error!void {
        const unwrapped = self.unwrap(node);
        if (self.op_by_node.get(@backingInt(unwrapped))) |op_idx| {
            if (!self.ops.items[op_idx].applied and
                !self.ops.items[op_idx].handled_statement)
            {
                self.ops.items[op_idx].applied = true;
                try self.applyOp(op_idx);
            }
        }
    }

    fn applyOp(self: *Ctx, op_idx: usize) Error!void {
        const op = self.ops.items[op_idx];
        const identity = self.identities.items[op.identity];
        switch (op.kind) {
            .write => try self.applyWriteOp(op_idx),
            .marker => {
                if (!identity.live() and identity.object_local != null) return;
                if (identity.live() and identity.kind == .value and
                    op.name != null and std.mem.eql(u8, op.name.?, "__proto__"))
                {
                    return;
                }
                // Evaluate the right side for side effects only.
                self.ops.items[op_idx].assignment_transformed = true;
                try self.ensureApplied(op.value_node);
                self.tree.setData(op.node, self.tree.data(op.value_node));
            },
            .read => {
                const name = op.name.?;
                if (!identity.live()) {
                    if (std.mem.eql(u8, name, "__esModule") and identity.marker and
                        identity.object_local == null)
                    {
                        const true_node = try self.trueNode(op.node);
                        self.tree.setData(op.node, self.tree.data(true_node));
                    } else if (identity.object_local) |local| {
                        try self.replaceWithMember(op.node, local, name);
                    } else {
                        try self.replaceWithVoid(op.node);
                    }
                    return;
                }
                if (std.mem.eql(u8, name, "default") and identity.kind == .value) {
                    try self.replaceWithMember(op.node, identity.default_local.?, "default");
                    return;
                }
                if (self.planFor(name)) |plan_idx| {
                    const plan = self.plans.items[plan_idx];
                    if ((plan.mode == .getter or plan.mode == .reexport) and
                        plan.getter_op != null and
                        op.order < self.ops.items[plan.getter_op.?].order and
                        plan.pre_getter_local != null)
                    {
                        try self.replaceWithIdentifier(op.node, plan.pre_getter_local.?);
                    } else {
                        try self.replaceWithIdentifier(op.node, plan.local.?);
                    }
                    return;
                }
                if (std.mem.eql(u8, name, "__esModule") and identity.marker) {
                    const true_node = try self.trueNode(op.node);
                    self.tree.setData(op.node, self.tree.data(true_node));
                    return;
                }
                if (identity.kind == .value and identity.default_local != null) {
                    try self.replaceWithMember(op.node, identity.default_local.?, name);
                    return;
                }
                if (self.synthetic_star_specs.items.len > 0) {
                    const snapshot = try self.snapshotObject(op.identity, op.node);
                    const member_node = try self.memberNode(snapshot, name, op.node);
                    self.tree.setData(op.node, self.tree.data(member_node));
                    return;
                }
                try self.replaceWithVoid(op.node);
            },
            .delete_op => {
                const name = op.name.?;
                var expressions: std.ArrayList(NodeIndex) = .empty;
                if (!identity.live()) {
                    if (identity.object_local) |local| {
                        const member_node = try self.memberNode(try self.identRef(local, op.node), name, op.node);
                        var unary = self.tree.data(op.node).unary_expression;
                        unary.argument = member_node;
                        self.tree.setData(op.node, .{ .unary_expression = unary });
                        return;
                    }
                    try expressions.append(self.alloc, try self.trueNode(op.node));
                } else {
                    if (self.planFor(name)) |plan_idx| {
                        const plan = self.plans.items[plan_idx];
                        if (plan.mode != .getter and plan.mode != .reexport) {
                            try expressions.append(self.alloc, try self.assignmentNode(
                                plan.local.?,
                                try self.voidZero(op.node),
                                op.node,
                            ));
                        }
                    }
                    if (identity.kind == .value and identity.default_local != null) {
                        const member_node = try self.memberNode(
                            try self.identRef(identity.default_local.?, op.node),
                            name,
                            op.node,
                        );
                        try expressions.append(self.alloc, try self.tree.addNode(.{ .unary_expression = .{
                            .argument = member_node,
                            .operator = .delete,
                        } }, self.tree.span(op.node)));
                    }
                    try expressions.append(self.alloc, try self.trueNode(op.node));
                }
                try self.setSequence(op.node, expressions.items);
            },
            .bare, .module_member => {
                const representation = try self.representationNode(op.identity, op.node);
                if (op.name != null and std.mem.eql(u8, op.name.?, "module")) {
                    const prop = try self.tree.addNode(.{ .object_property = .{
                        .key = try self.identName("exports", op.node),
                        .value = representation,
                        .kind = .init,
                        .method = false,
                        .shorthand = false,
                        .computed = false,
                    } }, self.tree.span(op.node));
                    const object = try self.tree.addNode(.{ .object_expression = .{
                        .properties = try self.tree.addExtra(&.{prop}),
                    } }, self.tree.span(op.node));
                    if (op.kind == .module_member) {
                        const member = self.tree.data(op.node).member_expression;
                        const access = try self.tree.addNode(.{ .member_expression = .{
                            .object = object,
                            .property = member.property,
                            .computed = member.computed,
                            .optional = member.optional,
                        } }, self.tree.span(op.node));
                        self.tree.setData(op.node, self.tree.data(access));
                    } else {
                        self.tree.setData(op.node, self.tree.data(object));
                    }
                } else {
                    self.tree.setData(op.node, self.tree.data(representation));
                }
            },
            .typeof_bare => {
                const name = op.name.?;
                if (std.mem.eql(u8, name, "require") or std.mem.eql(u8, name, "module")) {
                    const literal = try self.stringLiteral(
                        if (std.mem.eql(u8, name, "require")) "function" else "object",
                        op.node,
                    );
                    self.tree.setData(op.node, self.tree.data(literal));
                    return;
                }
                if (identity.kind == .value and identity.default_local != null) {
                    var unary = self.tree.data(op.node).unary_expression;
                    unary.argument = try self.identRef(identity.default_local.?, op.node);
                    self.tree.setData(op.node, .{ .unary_expression = unary });
                    return;
                }
                if (!identity.live() and identity.object_local != null) {
                    var unary = self.tree.data(op.node).unary_expression;
                    unary.argument = try self.identRef(identity.object_local.?, op.node);
                    self.tree.setData(op.node, .{ .unary_expression = unary });
                    return;
                }
                const literal = try self.stringLiteral("object", op.node);
                self.tree.setData(op.node, self.tree.data(literal));
            },
            .define => try self.applyDefineOp(op_idx),
            .assign => try self.applyAssignOp(op_idx),
            .define_properties => try self.applyDefinePropertiesOp(op_idx),
            .whole => try self.applyWholeOp(op_idx),
            .require_call => {
                if (self.converted_requires.contains(@backingInt(op.node))) return;
                const ns = try self.namespaceFor(op.name.?, op.node);
                try self.replaceWithIdentifier(op.node, ns);
            },
            .star, .create_binding => try self.replaceWithVoid(op.node),
            .getter => unreachable,
        }
    }

    fn representationNode(self: *Ctx, identity_idx: usize, from: NodeIndex) Error!NodeIndex {
        const identity = self.identities.items[identity_idx];
        if (identity.live() and identity.kind == .value) {
            return self.identRef(identity.default_local.?, from);
        }
        if (!identity.live() and identity.object_local != null) {
            return self.identRef(identity.object_local.?, from);
        }
        return self.snapshotObject(identity_idx, from);
    }

    fn applyWriteOp(self: *Ctx, op_idx: usize) Error!void {
        const op = self.ops.items[op_idx];
        const identity = self.identities.items[op.identity];
        const name = op.name.?;
        if (op.update) {
            // Update node: sync a default-value property when needed,
            // else the member target rewrite suffices.
            if (identity.live() and identity.kind == .value and
                identity.default_local != null and self.planFor(name) != null and
                !std.mem.eql(u8, name, "default"))
            {
                const plan = self.plans.items[self.planFor(name).?];
                if (plan.mode != .getter and plan.mode != .reexport) {
                    const temp = try self.generatedLocal("__cjs_temp");
                    try self.prelude.append(self.alloc, try self.varDecl(temp, .null, true, op.node));
                    var expressions: std.ArrayList(NodeIndex) = .empty;
                    // __cjs_temp = <update of plan local>, then sync
                    // the default object's property, then yield the
                    // update's value. Build the update directly on
                    // the plan local: copying the original node would
                    // keep the unrewritten exports member target.
                    const original = self.tree.data(op.node).update_expression;
                    const update_copy = try self.tree.addNode(.{ .update_expression = .{
                        .argument = try self.identRef(plan.local.?, op.node),
                        .operator = original.operator,
                        .prefix = original.prefix,
                    } }, self.tree.span(op.node));
                    try expressions.append(self.alloc, try self.assignmentNode(temp, update_copy, op.node));
                    const target = try self.memberNode(
                        try self.identRef(identity.default_local.?, op.node),
                        name,
                        op.node,
                    );
                    const sync = try self.tree.addNode(.{ .assignment_expression = .{
                        .left = target,
                        .right = try self.identRef(plan.local.?, op.node),
                        .operator = .assign,
                    } }, self.tree.span(op.node));
                    try expressions.append(self.alloc, sync);
                    try expressions.append(self.alloc, try self.identRef(temp, op.node));
                    self.ops.items[op_idx].assignment_transformed = true;
                    try self.setSequence(op.node, expressions.items);
                    return;
                }
            }
            return;
        }
        if (!identity.live()) {
            if (identity.object_local != null) return;
            self.ops.items[op_idx].assignment_transformed = true;
            try self.ensureApplied(op.value_node);
            self.tree.setData(op.node, self.tree.data(op.value_node));
            return;
        }
        if (std.mem.eql(u8, name, "default") and identity.kind == .value) {
            var assign = self.tree.data(op.node).assignment_expression;
            assign.left = try self.memberNode(
                try self.identRef(identity.default_local.?, op.node),
                "default",
                op.node,
            );
            self.tree.setData(op.node, .{ .assignment_expression = assign });
            self.ops.items[op_idx].assignment_transformed = true;
            return;
        }
        const plan_idx = self.planFor(name) orelse {
            self.ops.items[op_idx].assignment_transformed = true;
            try self.ensureApplied(op.value_node);
            self.tree.setData(op.node, self.tree.data(op.value_node));
            return;
        };
        const plan = self.plans.items[plan_idx];
        if (plan.mode == .getter or plan.mode == .reexport) {
            if (plan.pre_getter_local != null and plan.getter_op != null and
                op.order < self.ops.items[plan.getter_op.?].order)
            {
                return; // target member becomes the snapshot local
            }
            self.ops.items[op_idx].assignment_transformed = true;
            try self.ensureApplied(op.value_node);
            self.tree.setData(op.node, self.tree.data(op.value_node));
            return;
        }
        if (identity.kind == .value and identity.default_local != null) {
            var expressions: std.ArrayList(NodeIndex) = .empty;
            const assign = try self.tree.addNode(.{ .assignment_expression = .{
                .left = try self.identRef(plan.local.?, op.node),
                .right = op.value_node,
                .operator = op.operator.?,
            } }, self.tree.span(op.node));
            try expressions.append(self.alloc, assign);
            const target = try self.memberNode(
                try self.identRef(identity.default_local.?, op.node),
                name,
                op.node,
            );
            const sync = try self.tree.addNode(.{ .assignment_expression = .{
                .left = target,
                .right = try self.identRef(plan.local.?, op.node),
                .operator = .assign,
            } }, self.tree.span(op.node));
            try expressions.append(self.alloc, sync);
            self.ops.items[op_idx].assignment_transformed = true;
            try self.setSequence(op.node, expressions.items);
            return;
        }
        // Plain assignment to the plan local via the target member.
    }

    fn defineEntryExpressions(self: *Ctx, info: DefineInfo, op: Op, expressions: *std.ArrayList(NodeIndex)) Error!void {
        const identity = self.identities.items[info.identity];
        try expressions.appendSlice(self.alloc, info.side_before);
        switch (info.kind) {
            .marker, .tag, .no_value, .dead => {},
            .value => {
                if (std.mem.eql(u8, info.name, "default") and identity.kind == .value) {
                    const target = try self.memberNode(
                        try self.identRef(identity.default_local.?, op.node),
                        "default",
                        op.node,
                    );
                    if (info.temp_local) |temp| {
                        try expressions.append(self.alloc, try self.assignmentNode(temp, info.value_node, op.node));
                        try expressions.appendSlice(self.alloc, info.side_after);
                        const assign = try self.tree.addNode(.{ .assignment_expression = .{
                            .left = target,
                            .right = try self.identRef(temp, op.node),
                            .operator = .assign,
                        } }, self.tree.span(op.node));
                        try expressions.append(self.alloc, assign);
                        return;
                    }
                    const assign = try self.tree.addNode(.{ .assignment_expression = .{
                        .left = target,
                        .right = info.value_node,
                        .operator = .assign,
                    } }, self.tree.span(op.node));
                    try expressions.append(self.alloc, assign);
                } else if (self.planFor(info.name)) |plan_idx| {
                    const plan = self.plans.items[plan_idx];
                    if ((plan.mode == .getter or plan.mode == .reexport) and
                        plan.getter_op != null and op.order < self.ops.items[plan.getter_op.?].order)
                    {
                        if (plan.pre_getter_local) |local| {
                            try expressions.append(self.alloc, try self.assignmentNode(local, info.value_node, op.node));
                        } else {
                            try expressions.append(self.alloc, info.value_node);
                        }
                    } else if (info.temp_local) |temp| {
                        try expressions.append(self.alloc, try self.assignmentNode(temp, info.value_node, op.node));
                        try expressions.appendSlice(self.alloc, info.side_after);
                        try expressions.append(self.alloc, try self.assignmentNode(
                            plan.local.?,
                            try self.identRef(temp, op.node),
                            op.node,
                        ));
                        if (identity.kind == .value and identity.default_local != null) {
                            const target = try self.memberNode(
                                try self.identRef(identity.default_local.?, op.node),
                                info.name,
                                op.node,
                            );
                            const sync = try self.tree.addNode(.{ .assignment_expression = .{
                                .left = target,
                                .right = try self.identRef(plan.local.?, op.node),
                                .operator = .assign,
                            } }, self.tree.span(op.node));
                            try expressions.append(self.alloc, sync);
                        }
                        return;
                    } else {
                        try expressions.append(self.alloc, try self.assignmentNode(plan.local.?, info.value_node, op.node));
                        if (identity.kind == .value and identity.default_local != null) {
                            const target = try self.memberNode(
                                try self.identRef(identity.default_local.?, op.node),
                                info.name,
                                op.node,
                            );
                            const sync = try self.tree.addNode(.{ .assignment_expression = .{
                                .left = target,
                                .right = try self.identRef(plan.local.?, op.node),
                                .operator = .assign,
                            } }, self.tree.span(op.node));
                            try expressions.append(self.alloc, sync);
                        }
                    }
                } else {
                    try expressions.append(self.alloc, info.value_node);
                }
            },
            .getter_local, .getter_require, .getter_import => {
                if (std.mem.eql(u8, info.name, "default") and identity.kind == .value) {
                    const source = try self.getterSourceNode(info, null, op.node);
                    const target = try self.memberNode(
                        try self.identRef(identity.default_local.?, op.node),
                        "default",
                        op.node,
                    );
                    const assign = try self.tree.addNode(.{ .assignment_expression = .{
                        .left = target,
                        .right = source,
                        .operator = .assign,
                    } }, self.tree.span(op.node));
                    try expressions.append(self.alloc, assign);
                } else if (self.planFor(info.name)) |plan_idx| {
                    const plan = self.plans.items[plan_idx];
                    if (plan.mode == .snapshot_getter) {
                        const source = try self.getterSourceNode(info, plan_idx, op.node);
                        try expressions.append(self.alloc, try self.assignmentNode(plan.local.?, source, op.node));
                        if (identity.kind == .value and identity.default_local != null and
                            !(plan.is_default and self.shared_default_local != null))
                        {
                            const target = try self.memberNode(
                                try self.identRef(identity.default_local.?, op.node),
                                info.name,
                                op.node,
                            );
                            const sync = try self.tree.addNode(.{ .assignment_expression = .{
                                .left = target,
                                .right = try self.identRef(plan.local.?, op.node),
                                .operator = .assign,
                            } }, self.tree.span(op.node));
                            try expressions.append(self.alloc, sync);
                        }
                    }
                }
            },
        }
        try expressions.appendSlice(self.alloc, info.side_after);
    }

    fn getterSourceNode(self: *Ctx, info: DefineInfo, plan_idx: ?usize, from: NodeIndex) Error!NodeIndex {
        if (info.kind == .getter_local) {
            return self.identRef(info.local_name.?, from);
        }
        if (plan_idx) |idx| {
            const plan = self.plans.items[idx];
            if (plan.imported_local) |local| return self.identRef(local, from);
        }
        // Default-property getter on a value identity: import the
        // re-exported property under a generated local.
        const local = try self.generatedLocal("__cjs_reexport");
        const specifier = try self.importSpecifier(info.prop.?, local, from);
        try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{specifier}, info.spec.?, from));
        try self.hoisted_imports.append(self.alloc, try self.importDecl(&.{}, info.spec.?, from));
        return self.identRef(local, from);
    }

    fn applyDefineOp(self: *Ctx, op_idx: usize) Error!void {
        const op = self.ops.items[op_idx];
        const info = self.define_infos.items[op.info_index.?];
        const identity = self.identities.items[op.identity];
        if (info.kind == .dead) {
            const call = self.tree.data(op.node).call_expression;
            const args = self.tree.extra(call.arguments);
            if (identity.object_local) |local| {
                var new_args: std.ArrayList(NodeIndex) = .empty;
                try new_args.append(self.alloc, try self.identRef(local, op.node));
                if (args.len > 1) try new_args.appendSlice(self.alloc, args[1..]);
                var updated = call;
                updated.arguments = try self.tree.addExtra(new_args.items);
                self.tree.setData(op.node, .{ .call_expression = updated });
            } else {
                var expressions: std.ArrayList(NodeIndex) = .empty;
                if (args.len > 1) try expressions.appendSlice(self.alloc, args[1..]);
                try self.setSequence(op.node, expressions.items);
            }
            return;
        }
        var expressions: std.ArrayList(NodeIndex) = .empty;
        try self.defineEntryExpressions(info, op, &expressions);
        if (op.parent == .null or self.tree.data(op.parent) != .expression_statement) {
            try expressions.append(self.alloc, try self.representationNode(op.identity, op.node));
        }
        try self.setSequence(op.node, expressions.items);
    }

    fn applyDefinePropertiesOp(self: *Ctx, op_idx: usize) Error!void {
        const op = self.ops.items[op_idx];
        const info = self.define_properties_infos.items[op.info_index.?];
        const identity = self.identities.items[op.identity];
        if (!identity.live()) {
            const call = self.tree.data(op.node).call_expression;
            const args = self.tree.extra(call.arguments);
            if (identity.object_local) |local| {
                var new_args: std.ArrayList(NodeIndex) = .empty;
                try new_args.append(self.alloc, try self.identRef(local, op.node));
                if (args.len > 1) try new_args.appendSlice(self.alloc, args[1..]);
                var updated = call;
                updated.arguments = try self.tree.addExtra(new_args.items);
                self.tree.setData(op.node, .{ .call_expression = updated });
            } else {
                var expressions: std.ArrayList(NodeIndex) = .empty;
                if (args.len > 1) try expressions.appendSlice(self.alloc, args[1..]);
                try self.setSequence(op.node, expressions.items);
            }
            return;
        }
        var expressions: std.ArrayList(NodeIndex) = .empty;
        for (info.entries) |entry_idx| {
            try self.defineEntryExpressions(self.define_infos.items[entry_idx], op, &expressions);
        }
        const call = self.tree.data(op.node).call_expression;
        const args = self.tree.extra(call.arguments);
        if (args.len > 2) try expressions.appendSlice(self.alloc, args[2..]);
        if (op.parent == .null or self.tree.data(op.parent) != .expression_statement) {
            try expressions.append(self.alloc, try self.representationNode(op.identity, op.node));
        }
        try self.setSequence(op.node, expressions.items);
    }

    fn applyAssignOp(self: *Ctx, op_idx: usize) Error!void {
        const op = self.ops.items[op_idx];
        const info = self.assign_infos.items[op.info_index.?];
        const identity = self.identities.items[op.identity];
        if (!identity.live()) {
            const call = self.tree.data(op.node).call_expression;
            const args = self.tree.extra(call.arguments);
            if (identity.object_local) |local| {
                var new_args: std.ArrayList(NodeIndex) = .empty;
                try new_args.append(self.alloc, try self.identRef(local, op.node));
                if (args.len > 1) try new_args.appendSlice(self.alloc, args[1..]);
                var updated = call;
                updated.arguments = try self.tree.addExtra(new_args.items);
                self.tree.setData(op.node, .{ .call_expression = updated });
            } else {
                var expressions: std.ArrayList(NodeIndex) = .empty;
                if (args.len > 1) try expressions.appendSlice(self.alloc, args[1..]);
                try self.setSequence(op.node, expressions.items);
            }
            return;
        }
        var expressions: std.ArrayList(NodeIndex) = .empty;
        for (info.sources) |source| {
            switch (source.kind) {
                .star => {},
                .props => {
                    for (source.props) |prop| {
                        try self.assignPropExpression(op, identity, prop, prop.value_node, &expressions);
                    }
                },
                .synthetic => {
                    const temp = source.temp_local.?;
                    const empty_object = try self.tree.addNode(.{ .object_expression = .{
                        .properties = .empty,
                    } }, self.tree.span(op.node));
                    try expressions.append(self.alloc, try self.assignmentNode(temp, empty_object, op.node));
                    const object_ref = try self.identRef("Object", op.node);
                    const assign_callee = try self.memberNode(object_ref, "assign", op.node);
                    const args_range = try self.tree.addExtra(&.{
                        try self.identRef(temp, op.node),
                        source.object_node,
                    });
                    const assign_call = try self.tree.addNode(.{ .call_expression = .{
                        .callee = assign_callee,
                        .arguments = args_range,
                        .optional = false,
                    } }, self.tree.span(op.node));
                    try expressions.append(self.alloc, assign_call);
                    for (source.props) |prop| {
                        if (prop.marker) continue;
                        const value = try self.memberNode(try self.identRef(temp, op.node), prop.name, op.node);
                        try self.assignPropExpression(op, identity, prop, value, &expressions);
                    }
                },
            }
        }
        if (op.parent == .null or self.tree.data(op.parent) != .expression_statement) {
            try expressions.append(self.alloc, try self.representationNode(op.identity, op.node));
        }
        try self.setSequence(op.node, expressions.items);
    }

    fn assignPropExpression(self: *Ctx, op: Op, identity: Identity, prop: AssignProp, value: NodeIndex, expressions: *std.ArrayList(NodeIndex)) Error!void {
        if (prop.marker) {
            try expressions.append(self.alloc, value);
            return;
        }
        if (std.mem.eql(u8, prop.name, "default") and identity.kind == .value) {
            const target = try self.memberNode(
                try self.identRef(identity.default_local.?, op.node),
                "default",
                op.node,
            );
            const assign = try self.tree.addNode(.{ .assignment_expression = .{
                .left = target,
                .right = value,
                .operator = .assign,
            } }, self.tree.span(op.node));
            try expressions.append(self.alloc, assign);
            return;
        }
        const plan_idx = self.planFor(prop.name) orelse {
            try expressions.append(self.alloc, value);
            return;
        };
        const plan = self.plans.items[plan_idx];
        if ((plan.mode == .getter or plan.mode == .reexport) and
            plan.getter_op != null and op.order < self.ops.items[plan.getter_op.?].order)
        {
            if (plan.pre_getter_local) |local| {
                try expressions.append(self.alloc, try self.assignmentNode(local, value, op.node));
            } else {
                try expressions.append(self.alloc, value);
            }
            return;
        }
        try expressions.append(self.alloc, try self.assignmentNode(plan.local.?, value, op.node));
        if (identity.kind == .value and identity.default_local != null) {
            const target = try self.memberNode(
                try self.identRef(identity.default_local.?, op.node),
                prop.name,
                op.node,
            );
            const sync = try self.tree.addNode(.{ .assignment_expression = .{
                .left = target,
                .right = try self.identRef(plan.local.?, op.node),
                .operator = .assign,
            } }, self.tree.span(op.node));
            try expressions.append(self.alloc, sync);
        }
    }

    fn applyWholeOp(self: *Ctx, op_idx: usize) Error!void {
        const op = self.ops.items[op_idx];
        const whole = self.whole_infos.items[op.info_index.?];
        const identity = self.identities.items[op.identity];
        if (whole.alias_ref != null) {
            const representation = try self.representationNode(op.identity, op.node);
            self.tree.setData(op.node, self.tree.data(representation));
            return;
        }
        if (!whole.is_creation) {
            // Chained whole assignment (`module.exports = exports =
            // ...`): rewrite the inner assignment to the identity's
            // local/sequence first (node order does not guarantee
            // the reverse scan reached it), then copy its transform
            // over the outer assignment; its value is this
            // assignment's value.
            const inner = self.unwrap(op.value_node);
            try self.ensureApplied(inner);
            self.tree.setData(op.node, self.tree.data(inner));
            return;
        }
        if (!identity.live()) {
            if (identity.object_local) |local| {
                var assign = self.tree.data(op.node).assignment_expression;
                assign.left = try self.identRef(local, op.node);
                self.tree.setData(op.node, .{ .assignment_expression = assign });
            } else {
                try self.ensureApplied(op.value_node);
                self.tree.setData(op.node, self.tree.data(op.value_node));
            }
            return;
        }
        switch (identity.kind) {
            .initial => {
                const representation = try self.representationNode(op.identity, op.node);
                self.tree.setData(op.node, self.tree.data(representation));
            },
            .plain => {
                var expressions: std.ArrayList(NodeIndex) = .empty;
                for (identity.plain_props) |prop| {
                    if (std.mem.eql(u8, prop.key, "__esModule") and self.isTrueLiteral(prop.value)) {
                        continue;
                    }
                    const plan_idx = self.planFor(prop.key).?;
                    const plan = self.plans.items[plan_idx];
                    if ((plan.mode == .getter or plan.mode == .reexport) and
                        plan.getter_op != null and op.order < self.ops.items[plan.getter_op.?].order)
                    {
                        if (plan.pre_getter_local) |local| {
                            try expressions.append(self.alloc, try self.assignmentNode(local, prop.value, op.node));
                        } else {
                            try expressions.append(self.alloc, prop.value);
                        }
                    } else {
                        try expressions.append(self.alloc, try self.assignmentNode(plan.local.?, prop.value, op.node));
                    }
                }
                if (self.shared_default_local) |local| {
                    const snapshot = try self.snapshotObject(op.identity, op.node);
                    try expressions.append(self.alloc, try self.assignmentNode(local, snapshot, op.node));
                    if (op.parent == .null or self.tree.data(op.parent) != .expression_statement) {
                        try expressions.append(self.alloc, try self.identRef(local, op.node));
                    }
                } else if (op.parent == .null or self.tree.data(op.parent) != .expression_statement) {
                    try expressions.append(self.alloc, try self.snapshotObject(op.identity, op.node));
                }
                try self.setSequence(op.node, expressions.items);
            },
            .value => {
                const local = identity.default_local.?;
                var right = op.value_node;
                if (identity.require_spec != null and identity.require_props.len == 0 and
                    !self.isShadowed("Object") and self.identityHasPropWrites(op.identity))
                {
                    const object_ref = try self.identRef("Object", op.node);
                    const create = try self.memberNode(object_ref, "create", op.node);
                    const args_range = try self.tree.addExtra(&.{right});
                    right = try self.tree.addNode(.{ .call_expression = .{
                        .callee = create,
                        .arguments = args_range,
                        .optional = false,
                    } }, self.tree.span(op.node));
                }
                if (self.default_flag_local != null and identity.is_potential) {
                    var expressions: std.ArrayList(NodeIndex) = .empty;
                    try expressions.append(self.alloc, try self.assignmentNode(local, right, op.node));
                    try expressions.append(self.alloc, try self.assignmentNode(
                        self.default_flag_local.?,
                        try self.trueNode(op.node),
                        op.node,
                    ));
                    try expressions.append(self.alloc, try self.identRef(local, op.node));
                    try self.setSequence(op.node, expressions.items);
                    return;
                }
                var assign = self.tree.data(op.node).assignment_expression;
                assign.left = try self.identRef(local, op.node);
                assign.right = right;
                self.tree.setData(op.node, .{ .assignment_expression = assign });
            },
        }
    }

    fn validateNoSurvivingRefs(self: *Ctx) Error!void {
        var visited = std.AutoHashMap(u32, void).init(self.alloc);
        var stack: std.ArrayList(NodeIndex) = .empty;
        try stack.append(self.alloc, self.tree.root);
        while (stack.pop()) |node| {
            if (node == .null) continue;
            if (visited.contains(@backingInt(node))) continue;
            try visited.put(@backingInt(node), {});
            const data = self.tree.data(node);
            const tag_name = @tagName(data);
            if (std.mem.startsWith(u8, tag_name, "ts_")) {
                switch (data) {
                    .ts_as_expression => |p| try stack.append(self.alloc, p.expression),
                    .ts_satisfies_expression => |p| try stack.append(self.alloc, p.expression),
                    .ts_non_null_expression => |p| try stack.append(self.alloc, p.expression),
                    .ts_instantiation_expression => |p| try stack.append(self.alloc, p.expression),
                    .ts_type_assertion => |p| try stack.append(self.alloc, p.expression),
                    else => {},
                }
                continue;
            }
            if (data == .identifier_reference) {
                const name = self.nameOf(node);
                if ((std.mem.eql(u8, name, "exports") or std.mem.eql(u8, name, "module") or
                    std.mem.eql(u8, name, "require")) and
                    !self.allowed_refs.contains(@backingInt(node)) and
                    !self.top_level_names.contains(name))
                {
                    return self.failUnsupported(node, "unsupported CommonJS pattern: a reference to {s} cannot be converted to ESM; rewrite it with named exports, module.exports = ..., or a static require(\"<specifier>\")", .{name});
                }
                continue;
            }
            switch (data) {
                inline else => |payload| {
                    const T = @TypeOf(payload);
                    if (@typeInfo(T) == .@"struct") {
                        const info = @typeInfo(T).@"struct";
                        inline for (info.field_names, info.field_types) |field_name, Field| {
                            if (Field == NodeIndex) {
                                try stack.append(self.alloc, @field(payload, field_name));
                            } else if (Field == ast.IndexRange) {
                                for (self.tree.extra(@field(payload, field_name))) |child| {
                                    try stack.append(self.alloc, child);
                                }
                            }
                        }
                    }
                },
            }
        }
    }
};

/// An IdentifierName: reserved words included, so `class` and
/// `default` are valid export/import/member names.
fn isIdentifierName(name: []const u8) bool {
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

const reserved_words = [_][]const u8{
    "break",     "case",      "catch",        "class",     "const",    "continue",   "debugger",
    "default",   "delete",    "do",           "else",      "export",   "extends",    "false",
    "finally",   "for",       "function",     "if",        "import",   "in",         "instanceof",
    "new",       "null",      "return",       "super",     "switch",   "this",       "throw",
    "true",      "try",       "typeof",       "var",       "void",     "while",      "with",
    "yield",     "let",       "static",       "enum",      "await",    "implements", "package",
    "protected", "interface", "private",      "public",    "abstract", "boolean",    "byte",
    "char",      "double",    "final",        "float",     "goto",     "int",        "long",
    "native",    "short",     "synchronized", "transient", "volatile", "eval",       "arguments",
};

/// A name that can be declared as a local binding in a module:
/// an IdentifierName that is not a reserved word (including the
/// strict-mode-only `eval` / `arguments` and module `await`).
fn isBindableIdentifier(name: []const u8) bool {
    if (!isIdentifierName(name)) return false;
    for (reserved_words) |word| {
        if (std.mem.eql(u8, name, word)) return false;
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

test "reserved-word exports use generated locals" {
    const code = try convertAndPrint(
        \\exports.class = 1;
        \\exports.default = 2;
        \\exports.delete = 3;
        \\exports.eval = 4;
        \\exports.arguments = 5;
        \\exports.yield = 6;
        \\exports.await = 7;
        \\console.log(exports.class, exports.default);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "as class");
    try expectContains(code, "as default");
    try expectContains(code, "as delete");
    try expectContains(code, "as eval");
    try expectContains(code, "as arguments");
    try expectContains(code, "as yield");
    try expectContains(code, "as await");
    try expectNotContains(code, "const class");
    try expectNotContains(code, "const default");
    try expectNotContains(code, "exports.");
}

test "reserved-word plain object exports use generated locals" {
    const code = try convertAndPrint(
        \\module.exports = { class: 1, default: 2 };
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "as class");
    try expectContains(code, "as default");
    try expectNotContains(code, "const class");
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

test "nested-only write predeclares the export let" {
    const code = try convertAndPrint(
        \\const flag = globalThis.flag;
        \\if (flag) { exports.foo = 1; } else { exports.foo = 2; }
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export let foo");
    try expectContains(code, "foo = 1");
    try expectContains(code, "foo = 2");
    try expectNotContains(code, "exports.");
}

test "sequence, compound-first, and chained writes predeclare" {
    const sequence = try convertAndPrint(
        \\(exports.foo = 1, exports.bar = 2);
        \\
    );
    defer testing.allocator.free(sequence);
    try expectContains(sequence, "export let foo");
    try expectContains(sequence, "export let bar");
    try expectNotContains(sequence, "exports.");

    const compound = try convertAndPrint(
        \\exports.foo ??= 3;
        \\
    );
    defer testing.allocator.free(compound);
    try expectContains(compound, "export let foo");
    try expectContains(compound, "foo ??= 3");

    const chained = try convertAndPrint(
        \\exports.foo = exports.bar = 1;
        \\
    );
    defer testing.allocator.free(chained);
    try expectContains(chained, "export let bar");
    try expectNotContains(chained, "exports.");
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
        \\console.log(module.exports.foo, module.exports.bar);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectContains(code, "export { bar }");
    try expectContains(code, "console.log(foo, bar)");
    try expectNotContains(code, "exports.");
}

test "exports write after a plain module.exports is dead" {
    const code = try convertAndPrint(
        \\module.exports = { foo: 1 };
        \\exports.foo = 2;
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectNotContains(code, "foo = 2");
    try expectNotContains(code, "exports.");
}

test "module.exports write after a plain module.exports reassigns" {
    const code = try convertAndPrint(
        \\module.exports = { foo: 1 };
        \\module.exports.foo = 2;
        \\console.log(module.exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export let foo = 1");
    try expectContains(code, "foo = 2");
    try expectContains(code, "console.log(foo)");
}

test "plain-object key already a top-level binding uses a generated local" {
    const code = try convertAndPrint(
        \\const foo = 1;
        \\module.exports = { foo: 2 };
        \\console.log(module.exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "__cjs_export_0 = 2");
    try expectContains(code, "__cjs_export_0 as foo");
    try expectContains(code, "console.log(__cjs_export_0)");
    try expectNotContains(code, "export const foo");
}

test "export before a plain module.exports is superseded" {
    const code = try convertAndPrint(
        \\exports.foo = 1;
        \\module.exports = { foo: 2 };
        \\console.log(module.exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 2");
    try expectContains(code, "console.log(foo)");
    try expectNotContains(code, "let foo");
}

test "reassigned aliased export snapshots into a let" {
    const code = try convertAndPrint(
        \\const localBinding = 1;
        \\exports.foo = localBinding;
        \\exports.foo = 2;
        \\console.log(exports.foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export let foo = localBinding");
    try expectContains(code, "foo = 2");
    try expectContains(code, "console.log(foo)");
    try expectNotContains(code, "localBinding = 2");
}

test "non-plain object falls back to a default local" {
    const sources = [_][]const u8{
        "module.exports = { foo: 1, bar() {} };\nconsole.log(module.exports.foo);\n",
        "module.exports = { foo: 1, get bar() { return 2; } };\nconsole.log(module.exports.foo);\n",
        "module.exports = { foo: 1, ...rest };\nconsole.log(module.exports.foo);\n",
    };
    for (sources) |source| {
        const code = try convertAndPrint(source);
        defer testing.allocator.free(code);
        try expectContains(code, "as default");
        try expectContains(code, ".foo)");
        try expectNotContains(code, "exports.");
        try expectNotContains(code, "export const foo");
    }
}

test "string and computed plain keys are named exports" {
    const code = try convertAndPrint(
        \\module.exports = { foo: 1, "bar-baz": 2, ["qux"]: 3 };
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectContains(code, "as \"bar-baz\"");
    try expectContains(code, "export const qux = 3");
}

test "defineProperty value descriptor declares a named export" {
    const code = try convertAndPrint(
        \\Object.defineProperty(exports, "foo", { value: 42 });
        \\Object.defineProperty(module.exports, "class", { enumerable: true, value: 1 });
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 42");
    try expectContains(code, "as class");
    try expectNotContains(code, "defineProperty");
    try expectNotContains(code, "exports");
}

test "defineProperty getter returning a local is a live export" {
    const code = try convertAndPrint(
        \\let x = 1;
        \\Object.defineProperty(exports, "foo", { enumerable: true, get() { return x; } });
        \\x = 2;
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export { x as foo }");
    try expectNotContains(code, "defineProperty");
}

test "defineProperty getter returning a require property re-exports" {
    const code = try convertAndPrint(
        \\exports.foo = void 0;
        \\const dep = require("./dep.cjs");
        \\Object.defineProperty(exports, "foo", { enumerable: true, get() { return dep.foo; } });
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "foo as __cjs_reexport");
    try expectContains(code, "as foo");
    try expectNotContains(code, "dep.foo");
    try expectNotContains(code, "exports.");
}

test "esModule markers are dropped for both targets" {
    const code = try convertAndPrint(
        \\Object.defineProperty(module.exports, "__esModule", { value: true });
        \\Object.defineProperty(exports, "__es" + "Module", { value: true });
        \\exports.__esModule = true;
        \\exports.foo = 1;
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectNotContains(code, "__esModule");
    try expectNotContains(code, "module");
}

test "arbitrary defineProperty descriptor is a detailed error" {
    var tree = try parser.parse(testing.allocator, "Object.defineProperty(exports, \"foo\", { get() { return Math.random(); } });\n", .{ .lang = .js, .preserve_parens = false });
    defer tree.deinit();
    var diagnostic: Diagnostic = undefined;
    try testing.expectError(error.UnsupportedCommonJs, convert(&tree, .{ .diagnostic = &diagnostic }));
    try testing.expect(std.mem.indexOf(u8, diagnostic.message, "arbitrary getter") != null);
    try testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"foo\"") != null);
}

test "alias divergence: exports assignment exports nothing" {
    const code = try convertAndPrint(
        \\exports = { foo: 1 };
        \\
    );
    defer testing.allocator.free(code);
    try expectNotContains(code, "export const foo");
    try expectNotContains(code, "exports");
}

test "alias divergence: last module.exports wins" {
    const code = try convertAndPrint(
        \\exports.foo = 1;
        \\module.exports = { bar: 2 };
        \\module.exports = { baz: 3 };
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const baz = 3");
    try expectNotContains(code, "export const foo");
    try expectNotContains(code, "export const bar");
}

test "function default with a property export syncs both" {
    const code = try convertAndPrint(
        \\module.exports = function () {};
        \\module.exports.foo = 1;
        \\exports.bar = 2;
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectContains(code, ".foo = foo");
    try expectNotContains(code, "export const bar");
    try expectNotContains(code, "exports.");
    try expectNotContains(code, "module.");
}

test "Object.assign exports declares named exports" {
    const code = try convertAndPrint(
        \\Object.assign(exports, { foo: 1, class: 2 });
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectContains(code, "as class");
    try expectNotContains(code, "Object.assign");
    try expectNotContains(code, "exports");
}

test "shadowed exports parameter is left alone" {
    const code = try convertAndPrint(
        \\exports.foo = 1;
        \\function g(exports) { exports.foo = 99; return exports.foo; }
        \\exports.out = g({ foo: 5 });
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectContains(code, "exports.foo = 99");
    try expectContains(code, "return exports.foo");
}

test "chained whole assignment exports the default local" {
    const code = try convertAndPrint(
        \\module.exports = exports = function () {};
        \\exports.foo = 1;
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "as default");
    try expectContains(code, "export const foo = 1");
    try expectNotContains(code, "exports.");
    try expectNotContains(code, "module.");
}

test "defineProperties with a getter still declares value exports" {
    const code = try convertAndPrint(
        \\let x = 2;
        \\Object.defineProperties(exports, { foo: { value: 1 }, bar: { get() { return x; } } });
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "export const foo = 1");
    try expectContains(code, "x as bar");
    try expectNotContains(code, "exports");
}

test "chained plain whole assignment assigns the named exports" {
    const code = try convertAndPrint(
        \\module.exports = exports = { foo: 3 };
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "foo = 3");
    try expectNotContains(code, "exports");
    try expectNotContains(code, "module.");
}

test "dead chained write and marker nested write keep side effects" {
    const code = try convertAndPrint(
        \\module.exports = function () {};
        \\exports.foo = exports.bar = 1;
        \\console.log(exports.bar);
        \\
    );
    defer testing.allocator.free(code);
    try expectNotContains(code, "exports.");
    try expectNotContains(code, "module.");

    const code2 = try convertAndPrint(
        \\exports.__proto__ = (exports.foo = 1);
        \\
    );
    defer testing.allocator.free(code2);
    try expectContains(code2, "export let foo");
    try expectContains(code2, "foo = 1");
    try expectNotContains(code2, "__proto__");
    try expectNotContains(code2, "exports.");
}

test "update of a function property export syncs both" {
    const code = try convertAndPrint(
        \\module.exports = function () {};
        \\module.exports.foo = 1;
        \\module.exports.bump = () => { module.exports.foo++; };
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "foo++");
    try expectContains(code, ".foo = foo");
    try expectNotContains(code, "module.");
    try expectNotContains(code, "exports.");
}

test "named function default colliding with a top-level binding" {
    const code = try convertAndPrint(
        \\const foo = 1;
        \\module.exports = function foo() { return foo; };
        \\console.log(foo);
        \\
    );
    defer testing.allocator.free(code);
    try expectContains(code, "as default");
    try expectContains(code, "const foo = 1");
    try expectNotContains(code, "export default function foo");
}
