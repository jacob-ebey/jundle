//! jundle-zig spike: bundler core in Zig over yuku as a library.
//! JS host bindings: loadFile, writeFile, runPluginHooks.
//! v1 scope: single ESM bundle, relative imports, DFS graph,
//! import/export stripping, concatenated emit in dependency order.

const std = @import("std");
const parser = @import("parser");
const ast = parser.ast;

const gpa = std.heap.wasm_allocator;

// --- Host bindings -------------------------------------------------
// Strings cross as (ptr, len). loadFile/runPluginHooks allocate the
// result through the exported `alloc` and write its length to
// out_len; a null return means failure / no result.

extern "host" fn loadFile(path_ptr: [*]const u8, path_len: usize, out_len: *usize) ?[*]u8;
extern "host" fn writeFile(path_ptr: [*]const u8, path_len: usize, data_ptr: [*]const u8, data_len: usize) void;
extern "host" fn runPluginHooks(hook_ptr: [*]const u8, hook_len: usize, payload_ptr: [*]const u8, payload_len: usize, out_len: *usize) ?[*]u8;

export fn alloc(len: usize) ?[*]u8 {
    return (gpa.alloc(u8, len) catch return null).ptr;
}

fn hostLoad(path: []const u8) ?[]u8 {
    var len: usize = 0;
    const ptr = loadFile(path.ptr, path.len, &len) orelse return null;
    return ptr[0..len];
}

fn hostPlugin(hook: []const u8, payload: []const u8) ?[]u8 {
    var len: usize = 0;
    const ptr = runPluginHooks(hook.ptr, hook.len, payload.ptr, payload.len, &len) orelse return null;
    return ptr[0..len];
}

// --- Graph ---------------------------------------------------------

const Module = struct {
    path: []const u8,
    source: []u8,
    tree: ast.Tree,
    imports: []const []const u8,
};

var modules: std.ArrayList(Module) = .empty;
var seen: std.StringHashMap(void) = undefined;

fn resolveRelative(alloc_: std.mem.Allocator, importer: []const u8, spec: []const u8) ![]const u8 {
    const dir = std.fs.path.dirname(importer) orelse ".";
    const joined = try std.fs.path.join(alloc_, &.{ dir, spec });
    // Normalize ./ and ../ segments.
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, joined, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
        } else {
            try parts.append(alloc_, part);
        }
    }
    return std.mem.join(alloc_, "/", parts.items);
}

fn loadModule(path: []const u8) !void {
    if (seen.contains(path)) return;
    try seen.put(path, {});

    const source = hostLoad(path) orelse return error.LoadFailed;
    // Plugin transform hook: payload is "path\nsource", result is
    // replacement source or null for no change.
    var effective = source;
    const payload = try std.mem.concat(gpa, u8, &.{ path, "\n", source });
    if (hostPlugin("transform", payload)) |transformed| {
        effective = transformed;
    }

    var tree = try parser.parse(gpa, effective, .{
        .lang = .fromPath(path),
        .source_type = .module,
        .preserve_parens = false,
    });

    var imports: std.ArrayList([]const u8) = .empty;
    const program = tree.data(tree.root).program;
    for (tree.extra(program.body)) |stmt| {
        switch (tree.data(stmt)) {
            .import_declaration => |decl| {
                const spec = tree.string(tree.data(decl.source).string_literal.value);
                if (std.mem.startsWith(u8, spec, ".")) {
                    try imports.append(gpa, try resolveRelative(gpa, path, spec));
                }
            },
            .export_named_declaration => |decl| {
                if (decl.source != .null) {
                    const spec = tree.string(tree.data(decl.source).string_literal.value);
                    if (std.mem.startsWith(u8, spec, ".")) {
                        try imports.append(gpa, try resolveRelative(gpa, path, spec));
                    }
                }
            },
            .export_all_declaration => |decl| {
                const spec = tree.string(tree.data(decl.source).string_literal.value);
                if (std.mem.startsWith(u8, spec, ".")) {
                    try imports.append(gpa, try resolveRelative(gpa, path, spec));
                }
            },
            else => {},
        }
    }

    // Dependencies first (post-order emit).
    for (imports.items) |dep| try loadModule(dep);

    try modules.append(gpa, .{
        .path = path,
        .source = effective,
        .tree = tree,
        .imports = imports.items,
    });
}

/// Strip import/export declarations from the program body in place:
/// exported declarations keep their inner declaration.
fn stripModuleSyntax(tree: *ast.Tree) !void {
    const program = tree.data(tree.root).program;
    var body: std.ArrayList(ast.NodeIndex) = .empty;
    for (tree.extra(program.body)) |stmt| {
        switch (tree.data(stmt)) {
            .import_declaration, .export_all_declaration => {},
            .export_named_declaration => |decl| {
                if (decl.declaration != .null) try body.append(gpa, decl.declaration);
            },
            .export_default_declaration => |decl| {
                try body.append(gpa, decl.declaration);
            },
            else => try body.append(gpa, stmt),
        }
    }
    const range = try tree.addExtra(body.items);
    tree.setData(tree.root, .{ .program = .{
        .source_type = program.source_type,
        .body = range,
        .hashbang = program.hashbang,
    } });
}

export fn build(entry_ptr: [*]const u8, entry_len: usize, out_ptr: [*]const u8, out_len: usize) i32 {
    const entry = entry_ptr[0..entry_len];
    const out = out_ptr[0..out_len];
    seen = std.StringHashMap(void).init(gpa);

    loadModule(entry) catch return -1;

    var output: std.ArrayList(u8) = .empty;
    for (modules.items) |*module| {
        stripModuleSyntax(&module.tree) catch return -2;
        const result = parser.codegen.generate(gpa, &module.tree, .{}) catch return -3;
        output.appendSlice(gpa, result.code) catch return -4;
        output.append(gpa, '\n') catch return -4;
    }

    writeFile(out.ptr, out.len, output.items.ptr, output.items.len);
    return @intCast(modules.items.len);
}
