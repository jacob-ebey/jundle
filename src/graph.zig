//! Graph core: config, bundles/environments/contexts, directive
//! routing, split points, reference modules, RSC transforms,
//! manifest virtual modules, preload/preinit (PORT.md §0-2, §6).
//!
//! Host boundary (minimal transfer):
//! - build(configJson) -> manifestJson. Config JSON is documented
//!   in packages/jundle/src/mod.ts (serializeConfig).
//! - loadFile(path) -> source | null
//! - writeFile(path, contents)
//! - runPluginHooks(hook, payload) -> result | null. Payloads:
//!   "resolve"/"load": JSON; "transform": JSON header line + "\n" +
//!   source, result is replacement source.
//! - createResolver(optionsJson) -> id; resolve(id, specifier,
//!   importer) -> "<moduleType>\t<path-or-request>" | null, where
//!   moduleType is external|module|commonjs|json|wasm|addon|text.
//!
//! Tree-shaking, chunking, renaming/deconfliction, facades, and
//! emission (PORT.md §3-5, §7) live below the graph builder.

const std = @import("std");
const parser = @import("parser");
const ast = parser.ast;
const transforms = @import("transforms.zig");
const cjs = @import("cjs.zig");

const Allocator = std.mem.Allocator;
const NodeIndex = ast.NodeIndex;

extern "host" fn loadFile(path_ptr: [*]const u8, path_len: usize, out_len: *usize) ?[*]u8;
extern "host" fn writeFile(path_ptr: [*]const u8, path_len: usize, data_ptr: [*]const u8, data_len: usize) void;
extern "host" fn runPluginHooks(hook_ptr: [*]const u8, hook_len: usize, payload_ptr: [*]const u8, payload_len: usize, out_len: *usize) ?[*]u8;
extern "host" fn createResolver(options_ptr: [*]const u8, options_len: usize) u32;
extern "host" fn resolve(resolver_id: u32, spec_ptr: [*]const u8, spec_len: usize, importer_ptr: [*]const u8, importer_len: usize, out_len: *usize) ?[*]u8;

// ---------------------------------------------------------------------
// Arena + errors
// ---------------------------------------------------------------------

var arena_state: ?std.heap.ArenaAllocator = null;
var last_error: []const u8 = "";

fn alloc() Allocator {
    return arena_state.?.allocator();
}

pub fn errorMessage() []const u8 {
    return last_error;
}

const BuildError = error{ BuildFailed, OutOfMemory };

fn fail(comptime fmt: []const u8, args: anytype) BuildError {
    const message = std.fmt.allocPrint(alloc(), fmt, args) catch "out of memory";
    if (diag_context) |ctx| {
        last_error = std.fmt.allocPrint(alloc(), "{s}: {s}", .{
            locationOf(ctx.file, ctx.source, ctx.span),
            message,
        }) catch message;
    } else {
        last_error = message;
    }
    return error.BuildFailed;
}

/// Diagnostic location context: set around operations whose errors
/// belong to a specific source span (resolution from an import
/// declaration, directive routing, RSC generation). Errors are
/// detailed messages with `path:line:column` pointers.
const DiagContext = struct {
    file: []const u8,
    source: []const u8,
    span: ast.Span,
};
var diag_context: ?DiagContext = null;

fn locationOf(file: []const u8, source: []const u8, span: ast.Span) []const u8 {
    var line: usize = 1;
    var line_start: usize = 0;
    const upto = @min(@as(usize, span.start), source.len);
    for (source[0..upto], 0..) |c, i| {
        if (c == '\n') {
            line += 1;
            line_start = i + 1;
        }
    }
    // Column in UTF-16 code units, matching JS tooling.
    var column: usize = 1;
    var view = std.unicode.Utf8View.initUnchecked(source[line_start..upto]);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        column += if (cp >= 0x10000) 2 else 1;
    }
    return std.fmt.allocPrint(alloc(), "{s}:{d}:{d}", .{ file, line, column }) catch file;
}

fn failAt(
    file: []const u8,
    source: []const u8,
    span: ast.Span,
    comptime fmt: []const u8,
    args: anytype,
) BuildError {
    const message = std.fmt.allocPrint(alloc(), fmt, args) catch "out of memory";
    last_error = std.fmt.allocPrint(alloc(), "{s}: {s}", .{
        locationOf(file, source, span),
        message,
    }) catch message;
    return error.BuildFailed;
}

/// Surface the first parse error diagnostic with its span.
fn checkParseDiagnostics(file: []const u8, source: []const u8, tree: *ast.Tree) BuildError!void {
    for (tree.diagnostics.items) |diag| {
        if (diag.severity != .@"error") continue;
        if (diag.help) |help| {
            return failAt(file, source, diag.span, "{s} ({s})", .{ diag.message, help });
        }
        return failAt(file, source, diag.span, "{s}", .{diag.message});
    }
}

fn oom(err: anyerror) BuildError {
    if (err != error.OutOfMemory) {
        last_error = std.fmt.allocPrint(alloc(), "transform failed: {s}", .{@errorName(err)}) catch "transform failed";
        return error.BuildFailed;
    }
    last_error = "out of memory";
    return error.OutOfMemory;
}

// ---------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------

const Platform = enum { browser, cloudflare, neutral, node };

const External = union(enum) {
    package: []const u8,
    regex: []const u8,
};

const Resolution = struct {
    conditions: []const []const u8,
    externals: []const External,
    context: ?[]const u8,
};

const Environment = struct {
    name: []const u8,
    resolution: Resolution,
};

const Entry = struct {
    request: []const u8,
    environment: ?[]const u8,
};

const Bundle = struct {
    name: []const u8,
    platform: Platform,
    entries: []const Entry,
    resolution: Resolution,
    environments: []const Environment,
    define: transforms.DefineMap,
    out_dir: []const u8,
    source_maps: enum { off, on, inline_ },
    // Graph state (insertion-ordered, deduped by node index).
    entry_nodes: std.ArrayList(usize) = .empty,
    server_entries: std.ArrayList(usize) = .empty,
    resolver_id: ?u32 = null,
    env_resolver_ids: std.StringHashMap(u32) = undefined,
};

const Plugin = struct {
    name: []const u8,
    server_dom: []const u8 = "react-server-dom-jundle",
};

const Config = struct {
    client_bundle: []const u8,
    server_bundle: []const u8,
    bundles: []Bundle,
    plugins: []const Plugin,
    treeshake: bool,
    module_side_effects: ?bool = null,
};

var config: Config = undefined;

fn bundleIndex(name: []const u8) ?usize {
    for (config.bundles, 0..) |*bundle, i| {
        if (std.mem.eql(u8, bundle.name, name)) return i;
    }
    return null;
}

fn contextFor(bundle: usize, env: ?[]const u8) ?[]const u8 {
    const b = &config.bundles[bundle];
    if (env) |name| {
        for (b.environments) |environment| {
            if (std.mem.eql(u8, environment.name, name)) {
                if (environment.resolution.context) |ctx| return ctx;
                break;
            }
        }
    }
    return b.resolution.context;
}

fn hasPlugin(name: []const u8) bool {
    for (config.plugins) |plugin| {
        if (std.mem.eql(u8, plugin.name, name)) return true;
    }
    return false;
}

fn reactPlugin() ?Plugin {
    for (config.plugins) |plugin| {
        if (std.mem.eql(u8, plugin.name, "jundle:react")) return plugin;
    }
    return null;
}

// JSON helpers ---------------------------------------------------------

const Json = std.json.Value;

fn jsonGet(value: Json, key: []const u8) ?Json {
    if (value != .object) return null;
    return value.object.get(key);
}

fn jsonString(value: ?Json) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn jsonArray(value: ?Json) []const Json {
    const v = value orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn jsonBool(value: ?Json, default: bool) bool {
    const v = value orelse return default;
    return if (v == .bool) v.bool else default;
}

const node_builtins = [_][]const u8{
    "assert",   "async_hooks",         "buffer",         "child_process",
    "cluster",  "console",             "constants",      "crypto",
    "dgram",    "diagnostics_channel", "dns",            "domain",
    "events",   "fs",                  "http",           "http2",
    "https",    "inspector",           "module",         "net",
    "os",       "path",                "perf_hooks",     "process",
    "punycode", "querystring",         "readline",       "repl",
    "sea",      "stream",              "string_decoder", "sys",
    "test",     "timers",              "tls",            "trace_events",
    "tty",      "url",                 "util",           "v8",
    "vm",       "wasi",                "worker_threads", "zlib",
};

fn defaultConditions(platform: Platform) []const []const u8 {
    return switch (platform) {
        .node => &.{ "node", "import", "default" },
        .cloudflare => &.{ "workerd", "import", "default" },
        else => &.{ "import", "default" },
    };
}

fn defaultExternals(platform: Platform) BuildError![]const External {
    var list: std.ArrayList(External) = .empty;
    if (platform == .cloudflare) {
        for ([_][]const u8{
            "cloudflare:workers", "cloudflare:sockets",   "cloudflare:email",
            "cloudflare:node",    "cloudflare:pipelines", "cloudflare:workflows",
        }) |name| try list.append(alloc(), .{ .package = name });
    }
    if (platform == .node or platform == .cloudflare) {
        for (node_builtins) |name| {
            try list.append(alloc(), .{ .package = name });
            try list.append(alloc(), .{ .package = try std.fmt.allocPrint(alloc(), "node:{s}", .{name}) });
        }
    }
    return list.items;
}

fn parseResolution(value: ?Json, platform: Platform) BuildError!Resolution {
    const defaults = defaultConditions(platform);
    var conditions: std.ArrayList([]const u8) = .empty;
    if (jsonGet(value orelse .null, "conditions")) |raw| {
        for (jsonArray(raw)) |item| {
            const condition = jsonString(item) orelse continue;
            if (std.mem.eql(u8, condition, "...")) {
                for (defaults) |d| try conditions.append(alloc(), d);
            } else {
                try conditions.append(alloc(), condition);
            }
        }
    } else {
        for (defaults) |d| try conditions.append(alloc(), d);
    }

    var externals: std.ArrayList(External) = .empty;
    if (jsonGet(value orelse .null, "externals")) |raw| {
        for (jsonArray(raw)) |item| {
            if (jsonString(item)) |name| {
                if (std.mem.eql(u8, name, "...")) {
                    for (try defaultExternals(platform)) |external| {
                        try externals.append(alloc(), external);
                    }
                } else {
                    try externals.append(alloc(), .{ .package = name });
                }
            } else if (jsonString(jsonGet(item, "regex"))) |pattern| {
                try externals.append(alloc(), .{ .regex = pattern });
            }
        }
    } else {
        for (try defaultExternals(platform)) |external| {
            try externals.append(alloc(), external);
        }
    }

    return .{
        .conditions = conditions.items,
        .externals = externals.items,
        .context = jsonString(jsonGet(value orelse .null, "context")),
    };
}

fn parseConfig(root: Json) BuildError!Config {
    const output = jsonGet(root, "output");
    const output_dir = jsonString(jsonGet(output orelse .null, "dir")) orelse "dist";
    const output_maps = jsonGet(output orelse .null, "sourceMaps");

    var bundles: std.ArrayList(Bundle) = .empty;
    for (jsonArray(jsonGet(root, "bundles"))) |raw| {
        const name = jsonString(jsonGet(raw, "name")) orelse
            return fail("bundle without a name", .{});
        const platform: Platform = if (jsonString(jsonGet(raw, "platform"))) |p|
            std.meta.stringToEnum(Platform, p) orelse .neutral
        else if (std.mem.eql(u8, name, "browser"))
            .browser
        else if (std.mem.eql(u8, name, "cloudflare"))
            .cloudflare
        else if (std.mem.eql(u8, name, "node"))
            .node
        else
            .neutral;

        const graph = jsonGet(raw, "graph");
        var environments: std.ArrayList(Environment) = .empty;
        for (jsonArray(jsonGet(graph orelse .null, "environments"))) |env_raw| {
            try environments.append(alloc(), .{
                .name = jsonString(jsonGet(env_raw, "name")) orelse continue,
                .resolution = try parseResolution(env_raw, platform),
            });
        }

        var entries: std.ArrayList(Entry) = .empty;
        for (jsonArray(jsonGet(raw, "entries"))) |entry_raw| {
            try entries.append(alloc(), .{
                .request = jsonString(jsonGet(entry_raw, "request")) orelse continue,
                .environment = jsonString(jsonGet(entry_raw, "environment")),
            });
        }

        var define = transforms.DefineMap.init(alloc());
        try define.put("process.env.NODE_ENV", "\"production\"");
        if (jsonGet(raw, "define")) |define_raw| {
            if (define_raw == .object) {
                var it = define_raw.object.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* == .string) {
                        try define.put(entry.key_ptr.*, entry.value_ptr.string);
                    }
                }
            }
        }

        const maps_raw = jsonGet(raw, "sourceMaps") orelse output_maps;
        const source_maps: @TypeOf(@as(Bundle, undefined).source_maps) =
            if (maps_raw) |m|
                if (m == .bool)
                    (if (m.bool) .on else .off)
                else if (m == .string and std.mem.eql(u8, m.string, "inline"))
                    .inline_
                else
                    .on
            else if (platform == .browser)
                .off
            else
                .on;

        try bundles.append(alloc(), .{
            .name = name,
            .platform = platform,
            .entries = entries.items,
            .resolution = try parseResolution(jsonGet(graph orelse .null, "resolution"), platform),
            .environments = environments.items,
            .define = define,
            .out_dir = jsonString(jsonGet(raw, "outDir")) orelse
                try std.fmt.allocPrint(alloc(), "{s}/{s}", .{ output_dir, name }),
            .source_maps = source_maps,
            .env_resolver_ids = std.StringHashMap(u32).init(alloc()),
        });
    }

    var plugins: std.ArrayList(Plugin) = .empty;
    for (jsonArray(jsonGet(root, "plugins"))) |raw| {
        const name = jsonString(jsonGet(raw, "name")) orelse continue;
        const options = jsonGet(raw, "options");
        try plugins.append(alloc(), .{
            .name = name,
            .server_dom = jsonString(jsonGet(options orelse .null, "serverDom")) orelse
                "react-server-dom-jundle",
        });
    }

    return .{
        .client_bundle = jsonString(jsonGet(root, "clientBundle")) orelse "browser",
        .server_bundle = jsonString(jsonGet(root, "serverBundle")) orelse "node",
        .bundles = bundles.items,
        .plugins = plugins.items,
        .treeshake = jsonBool(jsonGet(root, "treeshake"), true),
        .module_side_effects = if (jsonGet(root, "moduleSideEffects")) |v|
            if (v == .bool) v.bool else null
        else
            null,
    };
}

// ---------------------------------------------------------------------
// Graph storage
// ---------------------------------------------------------------------

const Binding = struct {
    imported: []const u8,
    local: []const u8,
    type_only: bool,
};

const ImportRef = struct {
    target: usize,
    kind: enum { static, dynamic },
    specifier: []const u8,
    bindings: []const Binding = &.{},
    phase: ?[]const u8 = null,
};

const ExportRef = struct {
    kind: enum { named, re_export, namespace, star, equals, global },
    name: ?[]const u8 = null,
    local: ?[]const u8 = null,
    from: ?usize = null,
    from_name: ?[]const u8 = null,
    specifier: ?[]const u8 = null,
    type_only: bool = false,
};

/// Out-of-band placeholder (Jacob decision): generated modules
/// carry no `jundle:` substrings in their AST/source; placeholder
/// string-literal nodes are recorded here keyed by node index and
/// expanded at emit.
const Placeholder = union(enum) {
    client_reference: struct { target: usize, export_name: ?[]const u8 },
    server_reference: struct { target: usize, export_name: ?[]const u8 },
    client_entries: usize, // server-entry node
    client_entry_deps: usize,
    client_module_preload: usize,
};

const Module = struct {
    placeholders: std.AutoHashMap(NodeIndex, Placeholder) = undefined,
    tree: ?*ast.Tree = null,
    source: []const u8 = "",
    imports: []const ImportRef = &.{},
    exports: []const ExportRef = &.{},
    client: bool = false,
    split_point: bool = false,
    reference_target: ?usize = null,
    server_entry: bool = false,
    dropped: bool = false,
    /// Dynamic-import / require specifier literal node -> target node,
    /// recorded at link time so emission can rewrite the literal to
    /// the target chunk's path without re-matching records.
    specifier_nodes: std.AutoHashMap(NodeIndex, usize) = undefined,
    state: enum { empty, building, done } = .empty,
};

/// Tagged owner (PORT.md §10.14): never stringly-typed.
const Owner = union(enum) {
    module: usize,
    client_association: usize, // server-entry node index
};

const Node = struct {
    key: []const u8,
    bundle: ?usize,
    env: ?[]const u8,
    file: []const u8,
    kind: union(enum) {
        module: Module,
        external,
        client_entry: usize,
        server_entry: usize,
    },
    dependents_static: std.ArrayList(usize) = .empty,
    dependents_dynamic: std.ArrayList(usize) = .empty,
};

var nodes: std.ArrayList(Node) = .empty;
var node_by_key: std.StringHashMap(usize) = undefined;
var client_entry_imports: std.AutoHashMap(usize, std.ArrayList(usize)) = undefined;
var load_cache: std.StringHashMap([]const u8) = undefined;
var resolver_cache: std.StringHashMap(u32) = undefined;

fn keyOf(bundle: ?usize, env: ?[]const u8, file: []const u8) BuildError![]const u8 {
    if (bundle == null) return std.fmt.allocPrint(alloc(), "external:{s}", .{file});
    const name = config.bundles[bundle.?].name;
    if (env) |e| return std.fmt.allocPrint(alloc(), "{s}:{s}::{s}", .{ name, e, file });
    return std.fmt.allocPrint(alloc(), "{s}::{s}", .{ name, file });
}

const ParsedKey = struct { bundle: ?usize, env: ?[]const u8, file: []const u8, external: bool };

fn parseKey(specifier: []const u8) ?ParsedKey {
    if (std.mem.startsWith(u8, specifier, "external:")) {
        const file = specifier["external:".len..];
        if (file.len == 0) return null;
        return .{ .bundle = null, .env = null, .file = file, .external = true };
    }
    const sep = std.mem.indexOf(u8, specifier, "::") orelse return null;
    const head = specifier[0..sep];
    const file = specifier[sep + 2 ..];
    if (head.len == 0 or file.len == 0) return null;
    if (std.mem.indexOfScalar(u8, head, '/') != null) return null;
    if (std.mem.indexOfScalar(u8, head, ':')) |colon| {
        const bundle_name = head[0..colon];
        const env = head[colon + 1 ..];
        if (bundle_name.len == 0 or env.len == 0) return null;
        if (std.mem.indexOfScalar(u8, env, ':') != null) return null;
        return .{ .bundle = bundleIndex(bundle_name) orelse return null, .env = env, .file = file, .external = false };
    }
    return .{ .bundle = bundleIndex(head) orelse return null, .env = null, .file = file, .external = false };
}

fn getOrCreateNode(bundle: ?usize, env: ?[]const u8, file: []const u8) BuildError!usize {
    const key = try keyOf(bundle, env, file);
    if (node_by_key.get(key)) |index| return index;
    const index = nodes.items.len;
    try nodes.append(alloc(), .{
        .key = key,
        .bundle = bundle,
        .env = env,
        .file = file,
        .kind = if (bundle == null) .external else .{ .module = .{
            .placeholders = std.AutoHashMap(NodeIndex, Placeholder).init(alloc()),
            .specifier_nodes = std.AutoHashMap(NodeIndex, usize).init(alloc()),
        } },
    });
    try node_by_key.put(key, index);
    return index;
}

fn modulePtr(index: usize) ?*Module {
    if (nodes.items[index].kind != .module) return null;
    return &nodes.items[index].kind.module;
}

/// Follow bare reference chains with a cycle guard (PORT.md §10.3).
fn followReference(index: usize) usize {
    var current = index;
    var seen = std.AutoHashMap(usize, void).init(alloc());
    while (true) {
        if (seen.contains(current)) return current;
        seen.put(current, {}) catch return current;
        switch (nodes.items[current].kind) {
            .client_entry, .server_entry => |target| {
                if (target >= nodes.items.len) return current;
                current = target;
            },
            else => return current,
        }
    }
}

fn linkDependents(source: usize, refs: []const ImportRef) BuildError!void {
    for (refs) |ref| {
        const list = if (ref.kind == .static)
            &nodes.items[ref.target].dependents_static
        else
            &nodes.items[ref.target].dependents_dynamic;
        try list.append(alloc(), source);
    }
}

/// Unlink exactly one occurrence per old ref, duplicates included
/// (PORT.md §10.2: port the invariant, not the bug).
fn unlinkDependents(source: usize, refs: []const ImportRef) void {
    for (refs) |ref| {
        const list = if (ref.kind == .static)
            &nodes.items[ref.target].dependents_static
        else
            &nodes.items[ref.target].dependents_dynamic;
        for (list.items, 0..) |dependent, i| {
            if (dependent == source) {
                _ = list.orderedRemove(i);
                break;
            }
        }
    }
}

fn setImports(index: usize, refs: []const ImportRef) BuildError!void {
    const module = modulePtr(index) orelse return;
    unlinkDependents(index, module.imports);
    modulePtr(index).?.imports = refs;
    try linkDependents(index, refs);
}

fn addToBundleList(list: *std.ArrayList(usize), index: usize) BuildError!void {
    for (list.items) |existing| {
        if (existing == index) return;
    }
    try list.append(alloc(), index);
}

fn markSplitPoint(index: usize) BuildError!void {
    const module = modulePtr(index) orelse
        return fail("Module {s} is not a module node", .{nodes.items[index].key});
    module.split_point = true;
}

fn markReference(index: usize, target: usize) BuildError!void {
    const module = modulePtr(index) orelse
        return fail("Module {s} is not a module node", .{nodes.items[index].key});
    module.reference_target = target;
}

/// resolveExport per PORT.md §1, with seen-set cycle protection and
/// the resolution chain (every hop is a live export for shaking).
const ResolvedExport = struct {
    node: usize,
    ref: ExportRef,
    chain: []const Hop,
    const Hop = struct { node: usize, name: []const u8 };
};

fn resolveExport(index: usize, name: []const u8) BuildError!?ResolvedExport {
    var seen = std.StringHashMap(void).init(alloc());
    return resolveExportInner(index, name, &seen, &.{});
}

fn resolveExportInner(
    index: usize,
    name: []const u8,
    seen: *std.StringHashMap(void),
    chain: []const ResolvedExport.Hop,
) BuildError!?ResolvedExport {
    const seen_key = try std.fmt.allocPrint(alloc(), "{s}#{s}", .{ nodes.items[index].key, name });
    if (seen.contains(seen_key)) return null;
    try seen.put(seen_key, {});
    var hops: std.ArrayList(ResolvedExport.Hop) = .empty;
    for (chain) |hop| try hops.append(alloc(), hop);
    try hops.append(alloc(), .{ .node = index, .name = name });

    const module = modulePtr(index) orelse return null;
    for (module.exports) |ref| {
        if (ref.type_only) continue;
        if (ref.name == null or !std.mem.eql(u8, ref.name.?, name)) continue;
        if (ref.kind == .re_export and ref.from != null and ref.from_name != null) {
            const target = followReference(ref.from.?);
            if (nodes.items[target].kind == .external) {
                return .{ .node = target, .ref = ref, .chain = hops.items };
            }
            var branch_seen = try seen.clone();
            return resolveExportInner(target, ref.from_name.?, &branch_seen, hops.items);
        }
        // Local binding that is a static import: recurse into the
        // defining module. A namespace import is the exception: the
        // namespace object is this module's own binding.
        if (ref.local) |local| {
            for (module.imports) |import_ref| {
                if (import_ref.kind != .static) continue;
                for (import_ref.bindings) |binding| {
                    if (binding.type_only) continue;
                    if (!std.mem.eql(u8, binding.local, local)) continue;
                    if (std.mem.eql(u8, binding.imported, "*")) continue;
                    const target = followReference(import_ref.target);
                    if (nodes.items[target].kind == .external) {
                        var synthesized = ref;
                        synthesized.kind = .re_export;
                        synthesized.local = null;
                        synthesized.from = import_ref.target;
                        synthesized.from_name = binding.imported;
                        synthesized.specifier = import_ref.specifier;
                        return .{ .node = target, .ref = synthesized, .chain = hops.items };
                    }
                    var branch_seen = try seen.clone();
                    return resolveExportInner(target, binding.imported, &branch_seen, hops.items);
                }
            }
        }
        return .{ .node = index, .ref = ref, .chain = hops.items };
    }
    if (!std.mem.eql(u8, name, "default")) {
        var external_fallback: ?ResolvedExport = null;
        for (module.exports) |ref| {
            if (ref.type_only or ref.kind != .star) continue;
            const from = ref.from orelse continue;
            const target = followReference(from);
            if (nodes.items[target].kind == .external) {
                if (external_fallback == null) {
                    var synthesized = ref;
                    synthesized.kind = .re_export;
                    synthesized.name = name;
                    synthesized.from_name = name;
                    external_fallback = .{ .node = target, .ref = synthesized, .chain = hops.items };
                }
                continue;
            }
            var branch_seen = try seen.clone();
            if (try resolveExportInner(target, name, &branch_seen, hops.items)) |found| {
                return found;
            }
        }
        if (external_fallback) |fallback| return fallback;
    }
    return null;
}

// ---------------------------------------------------------------------
// Host bindings
// ---------------------------------------------------------------------

fn hostLoad(path: []const u8) ?[]const u8 {
    if (load_cache.get(path)) |cached| return cached;
    var len: usize = 0;
    const ptr = loadFile(path.ptr, path.len, &len) orelse return null;
    const source = ptr[0..len];
    load_cache.put(path, source) catch {};
    return source;
}

fn hostPlugin(hook: []const u8, payload: []const u8) ?[]const u8 {
    var len: usize = 0;
    const ptr = runPluginHooks(hook.ptr, hook.len, payload.ptr, payload.len, &len) orelse return null;
    return ptr[0..len];
}

const BufWriter = struct {
    list: *std.ArrayList(u8),
    pub fn writeAll(self: BufWriter, bytes: []const u8) BuildError!void {
        self.list.appendSlice(alloc(), bytes) catch |err| return oom(err);
    }
    pub fn writeByte(self: BufWriter, byte: u8) BuildError!void {
        self.list.append(alloc(), byte) catch |err| return oom(err);
    }
    pub fn print(self: BufWriter, comptime fmt: []const u8, args: anytype) BuildError!void {
        const text = std.fmt.allocPrint(alloc(), fmt, args) catch |err| return oom(err);
        try self.writeAll(text);
    }
};

fn bufWriter(list: *std.ArrayList(u8)) BufWriter {
    return .{ .list = list };
}

fn jsonEscape(writer: anytype, s: []const u8) BuildError!void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => if (c < 0x20) {
                try writer.print("\\u{x:0>4}", .{c});
            } else {
                try writer.writeByte(c);
            },
        }
    }
    try writer.writeByte('"');
}

fn jsonStringLiteral(s: []const u8) BuildError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try jsonEscape(bufWriter(&out), s);
    return out.items;
}

const ModuleType = enum { module, commonjs, json, wasm, addon, text, external };

const Resolved = struct {
    external: bool,
    id: []const u8,
    module_type: ModuleType,
};

fn isManifestSpecifier(spec: []const u8) bool {
    return std.mem.eql(u8, spec, "jundle:ssr-manifest") or
        std.mem.eql(u8, spec, "jundle:server-functions-manifest");
}

fn isExternal(resolution: Resolution, spec: []const u8) BuildError!bool {
    for (resolution.externals) |external| {
        switch (external) {
            .package => |name| {
                if (std.mem.eql(u8, spec, name)) return true;
                if (spec.len > name.len and std.mem.startsWith(u8, spec, name) and
                    spec[name.len] == '/') return true;
            },
            .regex => |pattern| return fail(
                "RegExp externals are not supported by the Zig core yet: /{s}/",
                .{pattern},
            ),
        }
    }
    return false;
}

fn resolverFor(bundle: usize, env: ?[]const u8) BuildError!u32 {
    const b = &config.bundles[bundle];
    var resolution = b.resolution;
    if (env) |name| {
        if (b.env_resolver_ids.get(name)) |id| return id;
        for (b.environments) |environment| {
            if (std.mem.eql(u8, environment.name, name)) {
                resolution = environment.resolution;
                break;
            }
        }
    } else if (b.resolver_id) |id| {
        return id;
    }
    var key: std.ArrayList(u8) = .empty;
    for (resolution.conditions) |condition| {
        try key.appendSlice(alloc(), condition);
        try key.append(alloc(), 0);
    }
    const id = if (resolver_cache.get(key.items)) |cached| cached else blk: {
        var options: std.ArrayList(u8) = .empty;
        const writer = bufWriter(&options);
        try writer.writeAll("{\"conditionNames\":[");
        for (resolution.conditions, 0..) |condition, i| {
            if (i > 0) try writer.writeByte(',');
            try jsonEscape(writer, condition);
        }
        try writer.writeAll("]}");
        const created = createResolver(options.items.ptr, options.items.len);
        try resolver_cache.put(key.items, created);
        break :blk created;
    };
    if (env) |name| {
        try config.bundles[bundle].env_resolver_ids.put(name, id);
    } else {
        config.bundles[bundle].resolver_id = id;
    }
    return id;
}

fn resolutionFor(bundle: usize, env: ?[]const u8) Resolution {
    const b = &config.bundles[bundle];
    if (env) |name| {
        for (b.environments) |environment| {
            if (std.mem.eql(u8, environment.name, name)) return environment.resolution;
        }
    }
    return b.resolution;
}

/// Resolve order (PORT.md §0): externals, manifest virtuals, plugin
/// resolve hooks, oxc-resolver via host.
fn resolveSpecifier(
    bundle: usize,
    env: ?[]const u8,
    spec: []const u8,
    importer: []const u8,
) BuildError!Resolved {
    const resolution = resolutionFor(bundle, env);
    if (try isExternal(resolution, spec)) {
        return .{ .external = true, .id = spec, .module_type = .external };
    }
    if (isManifestSpecifier(spec)) {
        return .{ .external = false, .id = spec, .module_type = .module };
    }
    // Plugin resolve hooks (built-ins have none).
    {
        var payload: std.ArrayList(u8) = .empty;
        const writer = bufWriter(&payload);
        try writer.writeAll("{\"request\":");
        try jsonEscape(writer, spec);
        try writer.writeAll(",\"importer\":");
        try jsonEscape(writer, importer);
        try writer.writeByte('}');
        if (hostPlugin("resolve", payload.items)) |result| {
            const parsed = std.json.parseFromSlice(Json, alloc(), result, .{}) catch
                return fail("plugin resolve hook returned invalid JSON", .{});
            const id = jsonString(jsonGet(parsed.value, "id")) orelse
                return fail("plugin resolve hook result missing id", .{});
            const external = jsonBool(jsonGet(parsed.value, "external"), false);
            const type_name = jsonString(jsonGet(parsed.value, "moduleType")) orelse "module";
            return .{
                .external = external,
                .id = id,
                .module_type = std.meta.stringToEnum(ModuleType, type_name) orelse .module,
            };
        }
    }
    const resolver_id = try resolverFor(bundle, env);
    var len: usize = 0;
    const ptr = resolve(resolver_id, spec.ptr, spec.len, importer.ptr, importer.len, &len) orelse
        return fail("Failed to resolve \"{s}\" from \"{s}\".", .{ spec, importer });
    const result = ptr[0..len];
    const tab = std.mem.indexOfScalar(u8, result, '\t') orelse
        return fail("host resolve returned malformed result for \"{s}\"", .{spec});
    const type_name = result[0..tab];
    return .{
        .external = std.mem.eql(u8, type_name, "external"),
        .id = result[tab + 1 ..],
        .module_type = std.meta.stringToEnum(ModuleType, type_name) orelse .module,
    };
}

// ---------------------------------------------------------------------
// AST helpers
// ---------------------------------------------------------------------

fn bodyOf(tree: *ast.Tree) []const NodeIndex {
    return tree.extra(tree.data(tree.root).program.body);
}

fn setBody(tree: *ast.Tree, body: []const NodeIndex) BuildError!void {
    const program = tree.data(tree.root).program;
    tree.setData(tree.root, .{ .program = .{
        .source_type = program.source_type,
        .body = try tree.addExtra(body),
        .hashbang = program.hashbang,
    } });
}

fn nodeName(tree: *ast.Tree, index: NodeIndex) []const u8 {
    if (index == .null) return "";
    return switch (tree.data(index)) {
        inline .identifier_name, .identifier_reference, .binding_identifier => |id| tree.string(id.name),
        .string_literal => |lit| tree.string(lit.value),
        else => "",
    };
}

fn setStringLiteral(tree: *ast.Tree, index: NodeIndex, value: []const u8) BuildError!void {
    tree.setData(index, .{ .string_literal = .{ .value = try tree.addString(value) } });
}

/// Deep-copy a subtree from another tree into `tree`.
fn cloneSubtree(tree: *ast.Tree, src: *ast.Tree, index: NodeIndex) BuildError!NodeIndex {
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
                    } else if (Field == ast.IndexRange) {
                        const range = @field(payload, name);
                        var list: std.ArrayList(NodeIndex) = .empty;
                        for (src.extra(range)) |child| {
                            try list.append(alloc(), if (child == .null)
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

/// Parse generated source and clone its top-level statements into
/// `tree`, returning the cloned statement indices.
fn cloneGenerated(tree: *ast.Tree, source: []const u8) BuildError![]const NodeIndex {
    var generated = parser.parse(alloc(), source, .{
        .lang = .js,
        .source_type = .module,
        .preserve_parens = false,
    }) catch |err| return oom(err);
    var statements: std.ArrayList(NodeIndex) = .empty;
    for (bodyOf(&generated)) |stmt| {
        try statements.append(alloc(), try cloneSubtree(tree, &generated, stmt));
    }
    return statements.items;
}

fn prependGenerated(tree: *ast.Tree, source: []const u8) BuildError!void {
    const generated = try cloneGenerated(tree, source);
    var body: std.ArrayList(NodeIndex) = .empty;
    for (generated) |stmt| try body.append(alloc(), stmt);
    for (bodyOf(tree)) |stmt| try body.append(alloc(), stmt);
    try setBody(tree, body.items);
}

fn appendGenerated(tree: *ast.Tree, source: []const u8) BuildError!void {
    const generated = try cloneGenerated(tree, source);
    var body: std.ArrayList(NodeIndex) = .empty;
    for (bodyOf(tree)) |stmt| try body.append(alloc(), stmt);
    for (generated) |stmt| try body.append(alloc(), stmt);
    try setBody(tree, body.items);
}

fn isIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    const reserved = [_][]const u8{
        "break",     "case",      "catch",        "class",     "const",    "continue",   "debugger",
        "default",   "delete",    "do",           "else",      "export",   "extends",    "false",
        "finally",   "for",       "function",     "if",        "import",   "in",         "instanceof",
        "new",       "null",      "return",       "super",     "switch",   "this",       "throw",
        "true",      "try",       "typeof",       "var",       "void",     "while",      "with",
        "yield",     "let",       "static",       "enum",      "await",    "implements", "package",
        "protected", "interface", "private",      "public",    "abstract", "boolean",    "byte",
        "char",      "double",    "final",        "float",     "goto",     "int",        "long",
        "native",    "short",     "synchronized", "transient", "volatile",
    };
    for (reserved) |word| {
        if (std.mem.eql(u8, name, word)) return false;
    }
    for (name, 0..) |c, i| {
        const alpha = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            c == '_' or c == '$' or c >= 0x80;
        const digit = c >= '0' and c <= '9';
        if (!alpha and !(digit and i > 0)) return false;
    }
    return true;
}

/// `export <name> = <expr>;` binding form (PORT.md §6), with
/// reserved words routed to the string-export form.
fn exportBinding(
    out: *std.ArrayList(u8),
    name: []const u8,
    expr: []const u8,
    temp_counter: *usize,
) BuildError!void {
    const writer = bufWriter(out);
    if (std.mem.eql(u8, name, "default")) {
        try writer.print("export default {s};\n", .{expr});
    } else if (isIdentifier(name)) {
        try writer.print("export const {s} = {s};\n", .{ name, expr });
    } else {
        const temp = temp_counter.*;
        temp_counter.* += 1;
        try writer.print("const __ref_{d} = {s};\n", .{ temp, expr });
        try writer.print("export {{ __ref_{d} as {s} }};\n", .{ temp, try jsonStringLiteral(name) });
    }
}

// ---------------------------------------------------------------------
// Loading and linking
// ---------------------------------------------------------------------

fn analyzeRecords(tree: *ast.Tree) BuildError!parser.semantic.module_record.Records {
    const semantic = parser.semantic.analyze(tree, .{ .check = false }) catch |err| return oom(err);
    return parser.semantic.module_record.collect(tree, &semantic) catch |err| return oom(err);
}

/// Load (or return the in-flight/done node for) a module. Sequential
/// DFS; cycles return the placeholder node (back-edge).
fn loadAndTransform(
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    module_type: ModuleType,
    chain: []const usize,
) BuildError!usize {
    diag_context = null;
    const index = try getOrCreateNode(bundle, env, file);
    for (chain) |ancestor| {
        if (ancestor == index) return index;
    }
    if (modulePtr(index)) |module| {
        if (module.state != .empty) return index;
        module.state = .building;
    } else {
        return index; // bare reference node already installed
    }

    // Load source.
    var source: []const u8 = undefined;
    var effective_type = module_type;
    if (isManifestSpecifier(file)) {
        source = "export default {};\nexport const referenceExports = {};\n";
        effective_type = .module;
    } else {
        var loaded: ?[]const u8 = null;
        // Plugin load hooks.
        {
            var payload: std.ArrayList(u8) = .empty;
            const writer = bufWriter(&payload);
            try writer.writeAll("{\"id\":");
            try jsonEscape(writer, file);
            try writer.writeAll(",\"moduleType\":");
            try jsonEscape(writer, @tagName(module_type));
            try writer.writeByte('}');
            if (hostPlugin("load", payload.items)) |result| {
                const parsed = std.json.parseFromSlice(Json, alloc(), result, .{}) catch
                    return fail("plugin load hook returned invalid JSON", .{});
                loaded = jsonString(jsonGet(parsed.value, "content"));
                if (jsonString(jsonGet(parsed.value, "moduleType"))) |type_name| {
                    effective_type = std.meta.stringToEnum(ModuleType, type_name) orelse .module;
                }
            }
        }
        source = loaded orelse hostLoad(file) orelse
            return fail("Failed to load \"{s}\".", .{file});
    }

    // Non-JS module types get a synthesized ESM wrapper.
    if (effective_type == .json) {
        source = try std.fmt.allocPrint(alloc(), "export default {s};\n", .{source});
        effective_type = .module;
    } else if (effective_type == .text) {
        source = try std.fmt.allocPrint(alloc(), "export default {s};\n", .{try jsonStringLiteral(source)});
        effective_type = .module;
    } else if (std.mem.endsWith(u8, file, ".css")) {
        // Matches jundle-js today: CSS parses to an empty program.
        // A real CSS module type is future work (flagged in report).
        source = "";
        effective_type = .module;
    }

    const tree = try alloc().create(ast.Tree);
    tree.* = parser.parse(alloc(), source, .{
        .lang = .fromPath(file),
        .source_type = .module,
        .preserve_parens = false,
    }) catch |err| return oom(err);

    try checkParseDiagnostics(file, source, tree);

    // Define fold, core, before plugins (PORT.md §0/§2).
    _ = transforms.applyDefines(tree, config.bundles[bundle].define) catch |err| return oom(err);

    // Plugin pipeline in order. Built-ins run in Zig; unknown
    // plugins may provide a source transform via the host hook.
    for (config.plugins) |plugin| {
        if (std.mem.eql(u8, plugin.name, "jundle:cjs-to-esm")) {
            if (effective_type == .commonjs) {
                cjs.convert(tree) catch |err| return oom(err);
                effective_type = .module;
            }
        } else if (std.mem.eql(u8, plugin.name, "jundle:react")) {
            // Asset transforms run in buildParsedModule, where
            // directive/context are known.
        } else {
            var payload: std.ArrayList(u8) = .empty;
            const writer = bufWriter(&payload);
            try writer.writeAll("{\"id\":");
            try jsonEscape(writer, file);
            try writer.writeAll(",\"moduleType\":");
            try jsonEscape(writer, @tagName(effective_type));
            try writer.writeAll(",\"environment\":");
            if (env) |e| try jsonEscape(writer, e) else try writer.writeAll("null");
            try writer.writeAll(",\"bundleName\":");
            try jsonEscape(writer, config.bundles[bundle].name);
            try writer.writeAll("}\n");
            // Current source: printed tree (define already applied).
            const printed = parser.codegen.generate(alloc(), tree, .{}) catch |err| return oom(err);
            try writer.writeAll(printed.code);
            if (hostPlugin("transform", payload.items)) |transformed| {
                tree.* = parser.parse(alloc(), transformed, .{
                    .lang = .fromPath(file),
                    .source_type = .module,
                    .preserve_parens = false,
                }) catch |err| return oom(err);
                source = transformed;
            }
        }
    }

    if (effective_type != .module) {
        return fail("Module type {s} not supported for {s}", .{ @tagName(effective_type), file });
    }

    if (modulePtr(index)) |module| {
        module.tree = tree;
        module.source = source;
    }
    var child_chain: std.ArrayList(usize) = .empty;
    for (chain) |ancestor| try child_chain.append(alloc(), ancestor);
    try child_chain.append(alloc(), index);
    try buildParsedModule(index, bundle, env, file, child_chain.items, false);
    if (modulePtr(index)) |module| module.state = .done;
    return index;
}

/// Resolve + load an import/re-export target (PORT.md §2).
fn resolveAndLoad(
    bundle: usize,
    env: ?[]const u8,
    spec: []const u8,
    importer: []const u8,
    chain: []const usize,
) BuildError!usize {
    // Graph-ID fast path.
    if (parseKey(spec)) |parsed| {
        const key = try keyOf(parsed.bundle, parsed.env, parsed.file);
        if (node_by_key.get(key)) |existing| {
            if (nodes.items[existing].kind == .module and
                modulePtr(existing).?.state == .building and
                modulePtr(existing).?.tree == null)
            {
                return loadAndTransform(parsed.bundle.?, parsed.env, parsed.file, .module, chain);
            }
            return existing;
        }
    }
    const resolved = try resolveSpecifier(bundle, env, spec, importer);
    if (resolved.external) {
        return getOrCreateNode(null, null, resolved.id);
    }
    return loadAndTransform(bundle, env, resolved.id, resolved.module_type, chain);
}

fn manifestGate(spec: []const u8, bundle: usize, env: ?[]const u8) BuildError!void {
    if (!isManifestSpecifier(spec)) return;
    const ctx = contextFor(bundle, env);
    const client_ctx = if (bundleIndex(config.client_bundle)) |cb|
        contextFor(cb, null)
    else
        null;
    const server_ctx = if (bundleIndex(config.server_bundle)) |sb|
        contextFor(sb, null)
    else
        null;
    const is_client = ctx != null and client_ctx != null and std.mem.eql(u8, ctx.?, client_ctx.?);
    const is_server = ctx != null and server_ctx != null and std.mem.eql(u8, ctx.?, server_ctx.?);
    if (std.mem.eql(u8, spec, "jundle:ssr-manifest")) {
        if (!is_client and !is_server) {
            return fail(
                "\"jundle:ssr-manifest\" can only be imported from a client or server context graph.",
                .{},
            );
        }
    } else {
        if (!is_server) {
            return fail(
                "\"jundle:server-functions-manifest\" can only be imported from a server context graph.",
                .{},
            );
        }
    }
}

fn importAttributes(tree: *ast.Tree, decl_node: NodeIndex) ?[]const u8 {
    const decl = switch (tree.data(decl_node)) {
        .import_declaration => |d| d,
        .export_named_declaration => |d| return importAttributesFrom(tree, d.attributes),
        .export_all_declaration => |d| return importAttributesFrom(tree, d.attributes),
        else => return null,
    };
    return importAttributesFrom(tree, decl.attributes);
}

fn importAttributesFrom(tree: *ast.Tree, attributes: ast.IndexRange) ?[]const u8 {
    for (tree.extra(attributes)) |attr_node| {
        const attr = switch (tree.data(attr_node)) {
            .import_attribute => |a| a,
            else => continue,
        };
        if (std.mem.eql(u8, nodeName(tree, attr.key), "env")) {
            return nodeName(tree, attr.value);
        }
    }
    return null;
}

/// Namespace re-export desugar: `export * as ns from "m"` ->
/// `import * as ns from "m"; export { ns };` (PORT.md §2).
fn desugarNamespaceExports(tree: *ast.Tree) BuildError!void {
    var body: std.ArrayList(NodeIndex) = .empty;
    var changed = false;
    var counter: usize = 0;
    for (bodyOf(tree)) |stmt| {
        const decl = switch (tree.data(stmt)) {
            .export_all_declaration => |d| d,
            else => {
                try body.append(alloc(), stmt);
                continue;
            },
        };
        if (decl.exported == .null or decl.export_kind == .type) {
            try body.append(alloc(), stmt);
            continue;
        }
        changed = true;
        const exported_name = nodeName(tree, decl.exported);
        const local = if (isIdentifier(exported_name))
            exported_name
        else blk: {
            const generated = try std.fmt.allocPrint(alloc(), "__jundle_ns_export_{d}", .{counter});
            counter += 1;
            break :blk generated;
        };
        const span = tree.span(stmt);
        const namespace_spec = try tree.addNode(.{ .import_namespace_specifier = .{
            .local = try tree.addNode(.{ .binding_identifier = .{
                .name = try tree.addString(local),
            } }, span),
        } }, span);
        const import_decl = try tree.addNode(.{ .import_declaration = .{
            .specifiers = try tree.addExtra(&.{namespace_spec}),
            .source = decl.source,
            .attributes = decl.attributes,
            .phase = null,
        } }, span);
        const export_spec = try tree.addNode(.{ .export_specifier = .{
            .local = try tree.addNode(.{ .identifier_reference = .{
                .name = try tree.addString(local),
            } }, span),
            .exported = decl.exported,
        } }, span);
        const export_decl = try tree.addNode(.{ .export_named_declaration = .{
            .declaration = .null,
            .specifiers = try tree.addExtra(&.{export_spec}),
            .source = .null,
            .attributes = decl.attributes,
        } }, span);
        try body.append(alloc(), import_decl);
        try body.append(alloc(), export_decl);
    }
    if (changed) try setBody(tree, body.items);
}

const Directive = enum { client_entry, server_entry, client, server };

fn directiveOf(tree: *ast.Tree, stmt: NodeIndex) ?Directive {
    const directive = switch (tree.data(stmt)) {
        .directive => |d| d,
        else => return null,
    };
    const value = tree.string(directive.value);
    if (std.mem.eql(u8, value, "use client-entry")) return .client_entry;
    if (std.mem.eql(u8, value, "use server-entry")) return .server_entry;
    if (std.mem.eql(u8, value, "use client")) return .client;
    if (std.mem.eql(u8, value, "use server")) return .server;
    return null;
}

/// Only erasable TypeScript syntax is supported (Jacob decision):
/// enums, namespaces with bodies, and parameter properties are
/// detailed errors, never downlevel transforms.
fn checkErasable(index: usize, file: []const u8) BuildError!void {
    const tree = modulePtr(index).?.tree.?;
    const source = modulePtr(index).?.source;
    const count = tree.nodes.len;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const node_index: NodeIndex = @fromBackingInt(@intCast(i));
        const what: ?[]const u8 = switch (tree.data(node_index)) {
            .ts_enum_declaration => "enum declarations are not erasable TypeScript syntax",
            .ts_module_declaration => |decl| if (decl.body != .null)
                "namespace declarations with bodies are not erasable TypeScript syntax"
            else
                null,
            .ts_parameter_property => "parameter properties are not erasable TypeScript syntax",
            else => null,
        };
        if (what) |message| {
            return failAt(file, source, tree.span(node_index), "{s}; rewrite it as erasable syntax (only erasableSyntaxOnly is supported).", .{message});
        }
    }
}

fn buildParsedModule(
    index: usize,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    chain: []const usize,
    server_transformed: bool,
) BuildError!void {
    const tree = modulePtr(index).?.tree.?;
    try checkErasable(index, file);
    // JSX + desugar always both run (PORT.md §10.4 fix).
    _ = transforms.transformJsx(tree) catch |err| switch (err) {
        error.OutOfMemory => return oom(error.OutOfMemory),
        error.InvalidJsx => return fail("Invalid JSX in {s}", .{file}),
    };
    try desugarNamespaceExports(tree);

    // Directive scan: sequential, first routing directive wins.
    var is_client = false;
    var is_server = false;
    var is_server_entry = false;
    var strip = std.AutoHashMap(NodeIndex, void).init(alloc());
    for (bodyOf(tree)) |stmt| {
        if (tree.data(stmt) != .directive) break;
        const directive = directiveOf(tree, stmt) orelse continue;
        switch (directive) {
            .client_entry => {
                if (!std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle)) {
                    const client_bundle = bundleIndex(config.client_bundle) orelse
                        return fail("No client bundle \"{s}\" configured.", .{config.client_bundle});
                    const target = try loadAndTransform(client_bundle, null, file, .module, chain);
                    try addToBundleList(&config.bundles[client_bundle].entry_nodes, target);
                    // Install bare client-entry reference here.
                    nodes.items[index].kind = .{ .client_entry = target };
                    return;
                }
                try strip.put(stmt, {});
            },
            .server_entry => {
                if (std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle)) {
                    return failAt(file, modulePtr(index).?.source, tree.span(stmt), "Server module {s} imported in client bundle.", .{file});
                }
                is_server_entry = true;
                try addToBundleList(&config.bundles[bundle].server_entries, index);
                try strip.put(stmt, {});
            },
            .client, .server => {
                const routed = try routeCrossContext(
                    index,
                    bundle,
                    env,
                    file,
                    directive == .client,
                    chain,
                );
                if (routed) return;
                if (directive == .client) is_client = true else is_server = true;
                try strip.put(stmt, {});
            },
        }
    }
    if (strip.count() > 0) {
        var body: std.ArrayList(NodeIndex) = .empty;
        for (bodyOf(tree)) |stmt| {
            if (!strip.contains(stmt)) try body.append(alloc(), stmt);
        }
        try setBody(tree, body.items);
    }
    if (modulePtr(index)) |module| {
        module.client = is_client;
        module.server_entry = is_server_entry;
    }

    // React asset transforms (PORT.md §6).
    if (reactPlugin() != null) {
        if (is_server_entry) {
            try assetTransform(index, bundle, env, file, .server_entry);
        } else if (is_client and
            !std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle))
        {
            // SSR copy only: client-context graph outside client bundle.
            const ctx = contextFor(bundle, env);
            const client_ctx = if (bundleIndex(config.client_bundle)) |cb|
                contextFor(cb, null)
            else
                null;
            if (ctx != null and client_ctx != null and std.mem.eql(u8, ctx.?, client_ctx.?)) {
                try assetTransform(index, bundle, env, file, .client);
            }
        }
    }

    // In-place "use server" registration (PORT.md §2/§6). Unlike
    // jundle-js, registration is appended to the transformed tree,
    // not generated from original source text (§10.5).
    if (is_server and !server_transformed and reactPlugin() != null) {
        const ctx = contextFor(bundle, env);
        const server_ctx = if (bundleIndex(config.server_bundle)) |sb|
            contextFor(sb, null)
        else
            null;
        if (ctx != null and server_ctx != null and std.mem.eql(u8, ctx.?, server_ctx.?)) {
            try registerServerReferences(index);
            // Re-run parse-stage transforms on generated code is not
            // needed (plain JS, no JSX/desugar forms), but linking
            // below sees the appended import/registrations.
        }
    }

    try linkModule(index, bundle, env, file, chain);
}

/// Scan a tree for generated placeholder literals, record them in
/// the module side table, and blank the literal values so no
/// `jundle:` substring remains in the AST.
fn internPlaceholders(index: usize) BuildError!void {
    const module = modulePtr(index) orelse return;
    const tree = module.tree orelse return;
    const count = tree.nodes.len;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const node_index: NodeIndex = @fromBackingInt(@intCast(i));
        const lit = switch (tree.data(node_index)) {
            .string_literal => |l| l,
            else => continue,
        };
        const value = tree.string(lit.value);
        const placeholder: ?Placeholder = blk: {
            const prefixes = [_]struct { prefix: []const u8, kind: enum { client_ref, server_ref, entries, deps, preload } }{
                .{ .prefix = "jundle:client-reference:", .kind = .client_ref },
                .{ .prefix = "jundle:server-reference:", .kind = .server_ref },
                .{ .prefix = "jundle:client-entries:", .kind = .entries },
                .{ .prefix = "jundle:client-entry-deps:", .kind = .deps },
                .{ .prefix = "jundle:client-module-preload:", .kind = .preload },
            };
            for (prefixes) |entry| {
                if (!std.mem.startsWith(u8, value, entry.prefix)) continue;
                const rest = value[entry.prefix.len..];
                const hash = std.mem.lastIndexOfScalar(u8, rest, '#');
                const key = if (hash) |h| rest[0..h] else rest;
                const target = node_by_key.get(key) orelse index;
                break :blk switch (entry.kind) {
                    .client_ref => .{ .client_reference = .{
                        .target = target,
                        .export_name = if (hash) |h| rest[h + 1 ..] else null,
                    } },
                    .server_ref => .{ .server_reference = .{
                        .target = target,
                        .export_name = if (hash) |h| rest[h + 1 ..] else null,
                    } },
                    .entries => .{ .client_entries = target },
                    .deps => .{ .client_entry_deps = target },
                    .preload => .{ .client_module_preload = target },
                };
            }
            break :blk null;
        };
        if (placeholder) |ph| {
            try modulePtr(index).?.placeholders.put(node_index, ph);
            try setStringLiteral(tree, node_index, "");
        }
    }
}

fn registerServerReferences(index: usize) BuildError!void {
    const tree = modulePtr(index).?.tree.?;
    // Anonymous default export: bind it to a generated name so it
    // can be registered (Jacob decision).
    {
        var body: std.ArrayList(NodeIndex) = .empty;
        var changed = false;
        for (bodyOf(tree)) |stmt| {
            const decl = switch (tree.data(stmt)) {
                .export_default_declaration => |d| d,
                else => {
                    try body.append(alloc(), stmt);
                    continue;
                },
            };
            const named = switch (tree.data(decl.declaration)) {
                inline .function, .class => |d| d.id != .null,
                else => false,
            };
            if (named) {
                try body.append(alloc(), stmt);
                continue;
            }
            changed = true;
            const generated = try cloneGenerated(
                tree,
                "const __jundle_default_action = null; export default __jundle_default_action;",
            );
            // Point the generated declarator at the original expression.
            const var_decl = tree.data(generated[0]).variable_declaration;
            const declarator_node = tree.extra(var_decl.declarators)[0];
            var declarator = tree.data(declarator_node).variable_declarator;
            declarator.init = decl.declaration;
            tree.setData(declarator_node, .{ .variable_declarator = declarator });
            for (generated) |generated_stmt| try body.append(alloc(), generated_stmt);
        }
        if (changed) try setBody(tree, body.items);
    }
    const records = try analyzeRecords(tree);
    const semantic = parser.semantic.analyze(tree, .{ .check = false }) catch |err| return oom(err);
    const plugin = reactPlugin().?;
    var out: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&out);
    var registrations: std.ArrayList(u8) = .empty;
    const reg_writer = bufWriter(&registrations);
    for (records.exports) |record| {
        if (record.type_only) continue;
        const name = tree.string(record.name);
        if (name.len == 0 or record.symbol == .none) continue;
        const local = tree.string(semantic.symbols[@backingInt(record.symbol)].name);
        if (!isIdentifier(local)) continue;
        // Re-exports register in their defining module.
        if (record.kind == .re_export or record.kind == .star or record.kind == .namespace) continue;
        try reg_writer.print(
            "__registerServerReference({s}, {s}, {s});\n",
            .{
                local,
                try jsonStringLiteral(try std.fmt.allocPrint(
                    alloc(),
                    "jundle:server-reference:{s}",
                    .{nodes.items[index].key},
                )),
                try jsonStringLiteral(name),
            },
        );
    }
    if (registrations.items.len == 0) return;
    try writer.print(
        "import {{ registerServerReference as __registerServerReference }} from {s};\n",
        .{try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "{s}/server", .{plugin.server_dom}))},
    );
    try prependGenerated(tree, out.items);
    try appendGenerated(tree, registrations.items);
    try internPlaceholders(index);
}

/// Cross-context routing (PORT.md §2). Returns true if routed.
fn routeCrossContext(
    index: usize,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    is_client_directive: bool,
    chain: []const usize,
) BuildError!bool {
    const canonical_name = if (is_client_directive) config.client_bundle else config.server_bundle;
    const canonical = bundleIndex(canonical_name) orelse return false;
    const target_context = contextFor(canonical, null) orelse return false;
    const current_context = contextFor(bundle, env);
    if (current_context != null and std.mem.eql(u8, current_context.?, target_context)) {
        return false;
    }

    // findTargetGraph: current bundle root, its environments in
    // insertion order, canonical bundle root.
    var target_bundle: ?usize = null;
    var target_env: ?[]const u8 = null;
    if (contextFor(bundle, null)) |ctx| {
        if (std.mem.eql(u8, ctx, target_context)) {
            target_bundle = bundle;
        }
    }
    if (target_bundle == null) {
        for (config.bundles[bundle].environments) |environment| {
            if (contextFor(bundle, environment.name)) |ctx| {
                if (std.mem.eql(u8, ctx, target_context)) {
                    target_bundle = bundle;
                    target_env = environment.name;
                    break;
                }
            }
        }
    }
    if (target_bundle == null) {
        if (contextFor(canonical, null)) |ctx| {
            if (std.mem.eql(u8, ctx, target_context)) {
                target_bundle = canonical;
            }
        }
    }
    const tb = target_bundle orelse return fail(
        "No graph with context \"{s}\" for a \"{s}\" module: {s}",
        .{ target_context, if (is_client_directive) "use client" else "use server", file },
    );

    const split = try loadAndTransform(tb, target_env, file, .module, chain);
    try markSplitPoint(split);

    // Canonical copy (client asset / server copy).
    if (tb != canonical or target_env != null) {
        if (contextFor(canonical, null)) |ctx| {
            if (std.mem.eql(u8, ctx, target_context)) {
                const canonical_copy = try loadAndTransform(canonical, null, file, .module, chain);
                try markSplitPoint(canonical_copy);
            }
        }
    }

    // Reference module via react plugin, else bare reference node.
    if (reactPlugin()) |plugin| {
        const generated = if (is_client_directive)
            try clientReferenceSource(plugin, file, split)
        else
            try serverReferenceSource(plugin, file, split);
        const tree = try alloc().create(ast.Tree);
        tree.* = parser.parse(alloc(), generated, .{
            .lang = .js,
            .source_type = .module,
            .preserve_parens = false,
        }) catch |err| return oom(err);
        if (modulePtr(index)) |module| {
            module.tree = tree;
            module.source = generated;
            module.client = false;
        }
        // Generated code: JSX + desugar both run (§10.4 fix), no
        // directive scan / define / plugin pipeline.
        _ = transforms.transformJsx(tree) catch |err| switch (err) {
            error.OutOfMemory => return oom(error.OutOfMemory),
            error.InvalidJsx => return fail("Invalid JSX in generated reference for {s}", .{file}),
        };
        try desugarNamespaceExports(tree);
        try internPlaceholders(index);
        try linkModule(index, bundle, env, file, chain);
        try markReference(index, split);
        return true;
    }

    nodes.items[index].kind = if (is_client_directive)
        .{ .client_entry = split }
    else
        .{ .server_entry = split };
    return true;
}

fn targetExports(split: usize) []const ExportRef {
    const module = modulePtr(split) orelse return &.{};
    return module.exports;
}

/// Enumerate a module's export names following star/re-export
/// edges (Jacob decision: support RSC star/namespace re-exports by
/// enumeration instead of build errors where feasible).
fn collectExportNames(
    index: usize,
    seen: *std.AutoHashMap(usize, void),
    names: *std.ArrayList([]const u8),
) BuildError!void {
    if (seen.contains(index)) return;
    try seen.put(index, {});
    for (targetExports(index)) |ref| {
        if (ref.type_only) continue;
        switch (ref.kind) {
            .star => {
                if (ref.from) |from| {
                    const target = followReference(from);
                    if (nodes.items[target].kind == .module) {
                        try collectExportNames(target, seen, names);
                    }
                }
            },
            .named, .re_export => {
                const name = ref.name orelse continue;
                var exists = false;
                for (names.items) |existing| {
                    if (std.mem.eql(u8, existing, name)) exists = true;
                }
                if (!exists) try names.append(alloc(), name);
            },
            else => {},
        }
    }
}

fn enumeratedNames(index: usize) BuildError![]const []const u8 {
    var seen = std.AutoHashMap(usize, void).init(alloc());
    var names: std.ArrayList([]const u8) = .empty;
    try collectExportNames(index, &seen, &names);
    return names.items;
}

fn clientReferenceSource(plugin: Plugin, _: []const u8, split: usize) BuildError![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    var temp_counter: usize = 0;
    var needs_proxy = false;
    for (targetExports(split)) |ref| {
        if (ref.type_only) continue;
        if (ref.kind == .star) {
            // Enumerate the re-export target's names.
            const from = ref.from orelse continue;
            for (try enumeratedNames(followReference(from))) |name| {
                if (std.mem.eql(u8, name, "default")) continue;
                const expr = try std.fmt.allocPrint(
                    alloc(),
                    "registerClientReference(function () {{ throw new Error({s}); }}, {s}, {s})",
                    .{
                        try jsonStringLiteral(try std.fmt.allocPrint(
                            alloc(),
                            "Attempted to call {s}() from the server but {s} is on the client. It's not possible to invoke a client function from the server, it can only be rendered as a Component or passed to props of a Client Component.",
                            .{ name, name },
                        )),
                        try jsonStringLiteral(try std.fmt.allocPrint(
                            alloc(),
                            "jundle:client-reference:{s}",
                            .{nodes.items[split].key},
                        )),
                        try jsonStringLiteral(name),
                    },
                );
                try exportBinding(&body, name, expr, &temp_counter);
            }
            continue;
        }
        const name = ref.name orelse continue;
        if (ref.kind == .namespace) {
            needs_proxy = true;
            const expr = try std.fmt.allocPrint(
                alloc(),
                "createClientModuleProxy({s})",
                .{try jsonStringLiteral(try std.fmt.allocPrint(
                    alloc(),
                    "jundle:client-reference:{s}",
                    .{nodes.items[split].key},
                ))},
            );
            try exportBinding(&body, name, expr, &temp_counter);
        } else if (ref.kind == .named or ref.kind == .re_export or
            std.mem.eql(u8, name, "default"))
        {
            const message = if (std.mem.eql(u8, name, "default"))
                "Attempted to call the default export from the server but it is on the client. It's not possible to invoke a client function from the server, it can only be rendered as a Component or passed to props of a Client Component."
            else
                try std.fmt.allocPrint(
                    alloc(),
                    "Attempted to call {s}() from the server but {s} is on the client. It's not possible to invoke a client function from the server, it can only be rendered as a Component or passed to props of a Client Component.",
                    .{ name, name },
                );
            const expr = try std.fmt.allocPrint(
                alloc(),
                "registerClientReference(function () {{ throw new Error({s}); }}, {s}, {s})",
                .{
                    try jsonStringLiteral(message),
                    try jsonStringLiteral(try std.fmt.allocPrint(
                        alloc(),
                        "jundle:client-reference:{s}",
                        .{nodes.items[split].key},
                    )),
                    try jsonStringLiteral(name),
                },
            );
            try exportBinding(&body, name, expr, &temp_counter);
        }
        // equals/global non-default: skipped (flagged in report).
    }
    var out: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&out);
    try writer.writeAll("// Generated by the react plugin: client reference.\n");
    if (body.items.len > 0) {
        if (needs_proxy) {
            try writer.print(
                "import {{ createClientModuleProxy, registerClientReference }} from {s};\n",
                .{try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "{s}/server", .{plugin.server_dom}))},
            );
        } else {
            try writer.print(
                "import {{ registerClientReference }} from {s};\n",
                .{try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "{s}/server", .{plugin.server_dom}))},
            );
        }
        try writer.writeAll(body.items);
    }
    return out.items;
}

fn serverReferenceSource(plugin: Plugin, _: []const u8, split: usize) BuildError![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    var temp_counter: usize = 0;
    for (targetExports(split)) |ref| {
        if (ref.type_only) continue;
        if (ref.kind == .star) {
            const from = ref.from orelse continue;
            for (try enumeratedNames(followReference(from))) |name| {
                if (std.mem.eql(u8, name, "default")) continue;
                const expr = try std.fmt.allocPrint(
                    alloc(),
                    "createServerReference({s})",
                    .{try jsonStringLiteral(try std.fmt.allocPrint(
                        alloc(),
                        "jundle:server-reference:{s}#{s}",
                        .{ nodes.items[split].key, name },
                    ))},
                );
                try exportBinding(&body, name, expr, &temp_counter);
            }
            continue;
        }
        if (ref.kind == .namespace) {
            const name = ref.name orelse continue;
            const from = ref.from orelse continue;
            var object: std.ArrayList(u8) = .empty;
            const object_writer = bufWriter(&object);
            try object_writer.writeAll("{");
            var first = true;
            for (try enumeratedNames(followReference(from))) |action| {
                if (!first) try object_writer.writeAll(", ");
                first = false;
                try object_writer.print("{s}: createServerReference({s})", .{
                    try jsonStringLiteral(action),
                    try jsonStringLiteral(try std.fmt.allocPrint(
                        alloc(),
                        "jundle:server-reference:{s}#{s}",
                        .{ nodes.items[split].key, action },
                    )),
                });
            }
            try object_writer.writeAll("}");
            try exportBinding(&body, name, object.items, &temp_counter);
            continue;
        }
        const name = ref.name orelse continue;
        if (ref.kind != .named and ref.kind != .re_export and
            !std.mem.eql(u8, name, "default")) continue;
        const expr = try std.fmt.allocPrint(
            alloc(),
            "createServerReference({s})",
            .{try jsonStringLiteral(try std.fmt.allocPrint(
                alloc(),
                "jundle:server-reference:{s}#{s}",
                .{ nodes.items[split].key, name },
            ))},
        );
        try exportBinding(&body, name, expr, &temp_counter);
    }
    var out: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&out);
    try writer.writeAll("// Generated by the react plugin: server reference.\n");
    if (body.items.len > 0) {
        try writer.print(
            "import {{ createServerReference }} from {s};\n",
            .{try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "{s}/client", .{plugin.server_dom}))},
        );
        try writer.writeAll(body.items);
    }
    return out.items;
}

// ---------------------------------------------------------------------
// Asset preload/preinit transform (PORT.md §6)
// ---------------------------------------------------------------------

fn helperSuffix(file: []const u8) []const u8 {
    // hash*31 over UTF-16 code units; first 6 hex chars. File paths
    // here are root-relative; jundle-js hashes the module id.
    var hash: u32 = 0;
    var view = std.unicode.Utf8View.initUnchecked(file);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x10000) {
            hash = hash *% 31 +% cp;
        } else {
            const v = cp - 0x10000;
            hash = hash *% 31 +% (0xD800 + (v >> 10));
            hash = hash *% 31 +% (0xDC00 + (v & 0x3FF));
        }
    }
    const hex = std.fmt.allocPrint(alloc(), "{x:0>8}", .{hash}) catch "000000";
    return hex[0..6];
}

const Component = struct {
    body: NodeIndex, // function_body node (after wrapping arrows)
    call_arg: ?[]const u8, // props identifier or "{value, nonce}" reconstruction
};

fn collectComponents(tree: *ast.Tree) BuildError!struct {
    components: []Component,
    local_names: std.StringHashMap(void),
} {
    var components: std.ArrayList(Component) = .empty;
    var local_names = std.StringHashMap(void).init(alloc());
    for (bodyOf(tree)) |stmt| {
        var decl = stmt;
        switch (tree.data(stmt)) {
            .export_named_declaration => |d| {
                if (d.declaration != .null) decl = d.declaration;
            },
            .export_default_declaration => |d| decl = d.declaration,
            else => {},
        }
        switch (tree.data(decl)) {
            .function => |func| {
                if (func.id == .null or func.body == .null) continue;
                const name = nodeName(tree, func.id);
                if (name.len == 0 or !(name[0] >= 'A' and name[0] <= 'Z')) continue;
                try local_names.put(name, {});
                try components.append(alloc(), .{
                    .body = func.body,
                    .call_arg = try propsArg(tree, func.params),
                });
            },
            .variable_declaration => |var_decl| {
                for (tree.extra(var_decl.declarators)) |declarator_node| {
                    const declarator = tree.data(declarator_node).variable_declarator;
                    const name = nodeName(tree, declarator.id);
                    if (name.len == 0 or !(name[0] >= 'A' and name[0] <= 'Z')) continue;
                    if (declarator.init == .null) continue;
                    switch (tree.data(declarator.init)) {
                        .arrow_function_expression => |arrow| {
                            try local_names.put(name, {});
                            var body = arrow.body;
                            if (arrow.expression) {
                                // Wrap concise body in a return block.
                                const span = tree.span(arrow.body);
                                const return_stmt = try tree.addNode(.{ .return_statement = .{
                                    .argument = arrow.body,
                                } }, span);
                                body = try tree.addNode(.{ .function_body = .{
                                    .body = try tree.addExtra(&.{return_stmt}),
                                } }, span);
                                var updated = arrow;
                                updated.expression = false;
                                updated.body = body;
                                tree.setData(declarator.init, .{ .arrow_function_expression = updated });
                            }
                            try components.append(alloc(), .{
                                .body = body,
                                .call_arg = try propsArg(tree, arrow.params),
                            });
                        },
                        .function => |func| {
                            if (func.body == .null) continue;
                            try local_names.put(name, {});
                            try components.append(alloc(), .{
                                .body = func.body,
                                .call_arg = try propsArg(tree, func.params),
                            });
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
    }
    return .{ .components = components.items, .local_names = local_names };
}

fn propsArg(tree: *ast.Tree, params: NodeIndex) BuildError!?[]const u8 {
    if (params == .null) return null;
    const formal = switch (tree.data(params)) {
        .formal_parameters => |p| p,
        else => return null,
    };
    const items = tree.extra(formal.items);
    if (items.len == 0) return null;
    const pattern = switch (tree.data(items[0])) {
        .formal_parameter => |p| p.pattern,
        else => return null,
    };
    switch (tree.data(pattern)) {
        .binding_identifier => return nodeName(tree, pattern),
        .object_pattern => |object| {
            var fields: std.ArrayList([]const u8) = .empty;
            for (tree.extra(object.properties)) |prop_node| {
                const prop = switch (tree.data(prop_node)) {
                    .binding_property => |p| p,
                    else => continue,
                };
                const key = nodeName(tree, prop.key);
                if (!std.mem.eql(u8, key, "value") and !std.mem.eql(u8, key, "nonce")) continue;
                if (tree.data(prop.value) != .binding_identifier) continue;
                const local = nodeName(tree, prop.value);
                if (std.mem.eql(u8, local, key)) {
                    try fields.append(alloc(), key);
                } else {
                    try fields.append(alloc(), try std.fmt.allocPrint(alloc(), "{s}: {s}", .{ key, local }));
                }
            }
            if (fields.items.len == 0) return null;
            return try std.fmt.allocPrint(alloc(), "{{{s}}}", .{try std.mem.join(alloc(), ", ", fields.items)});
        },
        else => return null,
    }
}

fn assetTransform(
    index: usize,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    kind: enum { server_entry, client },
) BuildError!void {
    _ = bundle;
    _ = env;
    const tree = modulePtr(index).?.tree.?;
    const plugin = reactPlugin().?;
    const collected = try collectComponents(tree);

    // Uncollected capital export (client only).
    var uncollected = false;
    if (kind == .client) {
        const records = try analyzeRecords(tree);
        for (records.exports) |record| {
            if (record.type_only) continue;
            const name = tree.string(record.name);
            if (name.len == 0 or !(name[0] >= 'A' and name[0] <= 'Z')) continue;
            if (!collected.local_names.contains(name)) uncollected = true;
        }
    }
    if (collected.components.len == 0 and !uncollected) return;

    const suffix = helperSuffix(file);
    const helper = try std.fmt.allocPrint(alloc(), "preinitAssets{s}", .{suffix});
    const key = nodes.items[index].key;

    var helper_source: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&helper_source);
    switch (kind) {
        .server_entry => {
            try writer.print(
                "import {{ preinitModule as __jundle_preinitModule_{s}, preloadModule as __jundle_preloadModule_{s} }} from \"react-dom\";\n",
                .{ suffix, suffix },
            );
            try writer.print(
                "import {{ getNonceRef as __jundle_getNonceRef_{s} }} from {s};\n",
                .{ suffix, try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "{s}/server", .{plugin.server_dom})) },
            );
            try writer.print("function {s}() {{\n", .{helper});
            try writer.print("  const ref = __jundle_getNonceRef_{s}();\n", .{suffix});
            try writer.print(
                "  for (const clientEntry of [{s}]) {{\n    __jundle_preinitModule_{s}(clientEntry, {{ nonce: ref.nonce }});\n  }}\n",
                .{
                    try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:client-entries:{s}", .{key})),
                    suffix,
                },
            );
            try writer.print(
                "  for (const dep of [{s}]) {{\n    __jundle_preloadModule_{s}(dep, {{ as: \"script\", nonce: ref.nonce }});\n  }}\n}}\n",
                .{
                    try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:client-entry-deps:{s}", .{key})),
                    suffix,
                },
            );
        },
        .client => {
            try writer.print(
                "import {{ preloadModule as __jundle_preloadModule_{s} }} from \"react-dom\";\n",
                .{suffix},
            );
            if (collected.components.len > 0) {
                try writer.print(
                    "import {{ useNonce as __jundle_useNonce_{s} }} from {s};\n",
                    .{ suffix, try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "{s}/client", .{plugin.server_dom})) },
                );
                try writer.print("function {s}(props) {{\n", .{helper});
                try writer.print(
                    "  const nonce = __jundle_useNonce_{s}() ?? props?.value ?? props?.nonce;\n",
                    .{suffix},
                );
                try writer.print(
                    "  for (const chunk of [{s}]) {{\n    __jundle_preloadModule_{s}(chunk, {{ as: \"script\", nonce }});\n  }}\n}}\n",
                    .{
                        try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:client-module-preload:{s}", .{key})),
                        suffix,
                    },
                );
            }
            if (uncollected) {
                try writer.print("function {s}TopLevel() {{\n", .{helper});
                try writer.print(
                    "  for (const chunk of [{s}]) {{\n    __jundle_preloadModule_{s}(chunk, {{ as: \"script\" }});\n  }}\n}}\n{s}TopLevel();\n",
                    .{
                        try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:client-module-preload:{s}", .{key})),
                        suffix,
                        helper,
                    },
                );
            }
        },
    }
    try prependGenerated(tree, helper_source.items);

    // Inject helper call as first statement of each component body.
    // (Prepending generated statements does not move component body
    // nodes; indices stay valid.)
    for (collected.components) |component| {
        const call_source = if (component.call_arg) |arg|
            try std.fmt.allocPrint(alloc(), "{s}({s});", .{ helper, arg })
        else
            try std.fmt.allocPrint(alloc(), "{s}();", .{helper});
        const call_statements = try cloneGenerated(tree, call_source);
        const body_data = tree.data(component.body).function_body;
        var body: std.ArrayList(NodeIndex) = .empty;
        for (call_statements) |stmt| try body.append(alloc(), stmt);
        for (tree.extra(body_data.body)) |stmt| try body.append(alloc(), stmt);
        tree.setData(component.body, .{ .function_body = .{
            .body = try tree.addExtra(body.items),
        } });
    }
    try internPlaceholders(index);
}

// ---------------------------------------------------------------------
// Linking (PORT.md §2)
// ---------------------------------------------------------------------

fn linkModule(
    index: usize,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    chain: []const usize,
) BuildError!void {
    const tree = modulePtr(index).?.tree.?;
    const semantic = parser.semantic.analyze(tree, .{ .check = false }) catch |err| return oom(err);
    const records = parser.semantic.module_record.collect(tree, &semantic) catch |err| return oom(err);

    var refs: std.ArrayList(ImportRef) = .empty;
    var strip = std.AutoHashMap(NodeIndex, void).init(alloc());

    // Static import groups, in body order.
    for (bodyOf(tree)) |stmt| {
        const decl = switch (tree.data(stmt)) {
            .import_declaration => |d| d,
            else => continue,
        };
        const spec = nodeName(tree, decl.source);
        var bindings: std.ArrayList(Binding) = .empty;
        var all_type_only = true;
        var has_records = false;
        for (records.imports) |record| {
            if (record.kind == .augmentation or record.kind == .dynamic or
                record.kind == .require) continue;
            const matches = record.node == stmt or blk: {
                for (tree.extra(decl.specifiers)) |spec_node| {
                    if (spec_node == record.node) break :blk true;
                }
                break :blk false;
            };
            if (!matches) continue;
            has_records = true;
            if (!record.type_only) all_type_only = false;
            if (record.symbol != .none) {
                try bindings.append(alloc(), .{
                    .imported = if (record.kind == .namespace)
                        "*"
                    else
                        tree.string(record.name),
                    .local = tree.string(semantic.symbols[@backingInt(record.symbol)].name),
                    .type_only = record.type_only,
                });
            }
        }
        if (!has_records) continue;
        if (all_type_only) {
            try strip.put(stmt, {});
            continue;
        }
        const effective_env = importAttributes(tree, stmt) orelse env;
        diag_context = .{ .file = file, .source = modulePtr(index).?.source, .span = tree.span(decl.source) };
        try manifestGate(spec, bundle, effective_env);
        const target = try resolveAndLoad(bundle, effective_env, spec, file, chain);
        diag_context = null;
        // Side-effect client-entry erasure (non-client bundle).
        if (bindings.items.len == 0 and
            !std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle) and
            nodes.items[target].kind == .client_entry)
        {
            const entry = try client_entry_imports.getOrPut(index);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            var exists = false;
            for (entry.value_ptr.items) |existing| {
                if (existing == target) exists = true;
            }
            if (!exists) try entry.value_ptr.append(alloc(), target);
            try strip.put(stmt, {});
            continue;
        }
        if (nodes.items[target].kind != .external) {
            try setStringLiteral(tree, decl.source, nodes.items[target].key);
        }
        try refs.append(alloc(), .{
            .target = target,
            .kind = .static,
            .specifier = spec,
            .bindings = bindings.items,
            .phase = if (decl.phase) |phase| @tagName(phase) else null,
        });
    }

    // Dynamic import / require records.
    for (records.imports) |record| {
        if (record.kind != .dynamic and record.kind != .require) continue;
        const spec = tree.string(record.specifier);
        diag_context = .{ .file = file, .source = modulePtr(index).?.source, .span = tree.span(record.node) };
        const target = try resolveAndLoad(bundle, env, spec, file, chain);
        diag_context = null;
        // Record the specifier literal for emission rewriting, and
        // rewrite it to the graph key unless external.
        switch (tree.data(record.node)) {
            .import_expression => |expr| {
                if (tree.data(expr.source) == .string_literal) {
                    try modulePtr(index).?.specifier_nodes.put(expr.source, target);
                    if (nodes.items[target].kind != .external) {
                        try setStringLiteral(tree, expr.source, nodes.items[target].key);
                    }
                }
            },
            .call_expression => |call| {
                const args = tree.extra(call.arguments);
                if (args.len == 1 and tree.data(args[0]) == .string_literal) {
                    try modulePtr(index).?.specifier_nodes.put(args[0], target);
                    if (nodes.items[target].kind != .external) {
                        try setStringLiteral(tree, args[0], nodes.items[target].key);
                    }
                }
            },
            else => {},
        }
        try refs.append(alloc(), .{
            .target = target,
            .kind = if (record.kind == .dynamic) .dynamic else .static,
            .specifier = spec,
            .phase = if (record.phase) |phase| @tagName(phase) else null,
        });
    }

    // Exports + re-export edges.
    var exports: std.ArrayList(ExportRef) = .empty;
    for (records.exports) |record| {
        const name = tree.string(record.name);
        const from_name = tree.string(record.from_name);
        const specifier = tree.string(record.specifier);
        var ref: ExportRef = .{
            .kind = switch (record.kind) {
                .named => .named,
                .re_export => .re_export,
                .namespace => .namespace,
                .star => .star,
                .equals => .equals,
                .global => .global,
            },
            .name = if (name.len > 0) name else null,
            .local = if (record.symbol != .none)
                tree.string(semantic.symbols[@backingInt(record.symbol)].name)
            else
                null,
            .from_name = if (from_name.len > 0) from_name else null,
            .specifier = if (specifier.len > 0) specifier else null,
            .type_only = record.type_only,
        };
        if (!record.type_only and specifier.len > 0) {
            diag_context = .{ .file = file, .source = modulePtr(index).?.source, .span = tree.span(record.node) };
            const target = try resolveAndLoad(bundle, env, specifier, file, chain);
            diag_context = null;
            ref.from = target;
            try refs.append(alloc(), .{
                .target = target,
                .kind = .static,
                .specifier = specifier,
            });
            // Rewrite declaration source unless external.
            if (nodes.items[target].kind != .external) {
                for (bodyOf(tree)) |stmt| {
                    switch (tree.data(stmt)) {
                        .export_named_declaration => |decl| {
                            if (decl.source != .null and
                                std.mem.eql(u8, nodeName(tree, decl.source), specifier))
                            {
                                try setStringLiteral(tree, decl.source, nodes.items[target].key);
                            }
                        },
                        .export_all_declaration => |decl| {
                            if (std.mem.eql(u8, nodeName(tree, decl.source), specifier)) {
                                try setStringLiteral(tree, decl.source, nodes.items[target].key);
                            }
                        },
                        else => {},
                    }
                }
            }
        }
        try exports.append(alloc(), ref);
    }

    if (strip.count() > 0) {
        var body: std.ArrayList(NodeIndex) = .empty;
        for (bodyOf(tree)) |stmt| {
            if (!strip.contains(stmt)) try body.append(alloc(), stmt);
        }
        try setBody(tree, body.items);
    }
    if (modulePtr(index)) |module| module.exports = exports.items;
    try setImports(index, refs.items);
}

// ---------------------------------------------------------------------
// Tree-shaking (PORT.md §3)
//
// One worklist loop: entries seed it, live exports and live
// statements feed each other, each (module, export) flips dead ->
// live at most once. Dynamic imports and namespace imports are
// narrowed by actual usage; an opaque use marks all exports.
// Elimination then removes dead pure statements, de-exports dead
// exports, filters dead import specifiers, and reconciles the
// graph's import/export refs in the same walk. Dropped modules are
// flagged, not removed, so node indices stay stable.
//
// Purity is sound where jundle-js was not (Jacob decision): class
// heritage, decorators, and static blocks evaluate; member access
// can run a getter; destructuring patterns read properties and
// evaluate defaults; spread iterates; `delete` and `void` are not
// pure. None of those are dropped as pure.
// ---------------------------------------------------------------------

const Semantic = parser.semantic.Semantic;
const SymbolId = parser.semantic.SymbolId;
const ScopeId = parser.semantic.ScopeId;

const Analysis = struct {
    semantic: Semantic,
    root_scope: ScopeId,
    body: []const NodeIndex,
    /// Top-level statement -> root bindings it references (non-type).
    stmt_refs: std.AutoHashMap(NodeIndex, []const SymbolId),
    /// Root binding -> declaring top-level statements.
    binding_stmts: std.AutoHashMap(SymbolId, []const NodeIndex),
    /// Import binding -> index into the module's imports (pre-elimination).
    import_binding: std.AutoHashMap(SymbolId, usize),
    /// Static import ref index -> declaration statement.
    import_decl: std.AutoHashMap(usize, NodeIndex),
    /// Declaration statement -> static import ref index.
    decl_import: std.AutoHashMap(NodeIndex, usize),
    /// Top-level statement -> dynamic import expressions it contains.
    stmt_dynamics: std.AutoHashMap(NodeIndex, []const NodeIndex),
    /// Dynamic import expression -> target node.
    dynamic_target: std.AutoHashMap(NodeIndex, usize),
    default_export_stmt: ?NodeIndex,
    side_effect_free: ?bool = null,
};

var analyses: std.AutoHashMap(usize, *Analysis) = undefined;
var pkg_side_effects_cache: std.StringHashMap(?PkgSideEffects) = undefined;

const PkgSideEffects = struct {
    root: []const u8,
    /// null = package.json found but declares nothing.
    value: ?union(enum) { boolean: bool, globs: []const []const u8 },
};

fn topLevelStatementOf(
    tree: *ast.Tree,
    semantic: Semantic,
    body_set: *const std.AutoHashMap(NodeIndex, void),
    node: NodeIndex,
) ?NodeIndex {
    _ = tree;
    var current = node;
    while (true) {
        if (body_set.contains(current)) return current;
        current = semantic.parentOf(current) orelse return null;
    }
}

fn getAnalysis(index: usize) BuildError!?*Analysis {
    if (analyses.get(index)) |cached| return cached;
    const module = modulePtr(index) orelse return null;
    const tree = module.tree orelse return null;
    const semantic = parser.semantic.analyze(tree, .{ .check = false }) catch |err| return oom(err);
    const records = parser.semantic.module_record.collect(tree, &semantic) catch |err| return oom(err);
    const root_scope = semantic.scopeOf(tree.root);
    const body = bodyOf(tree);
    var body_set = std.AutoHashMap(NodeIndex, void).init(alloc());
    for (body) |stmt| try body_set.put(stmt, {});

    var binding_stmts_lists = std.AutoHashMap(SymbolId, std.ArrayList(NodeIndex)).init(alloc());
    var stmt_refs_lists = std.AutoHashMap(NodeIndex, std.ArrayList(SymbolId)).init(alloc());
    // Root bindings in first-declaration order (semantic.symbols
    // order); bindings(scope) iteration is unordered.
    for (semantic.symbols, 0..) |symbol, i| {
        if (symbol.scope != root_scope) continue;
        const id: SymbolId = @fromBackingInt(@intCast(i));
        for (semantic.decls(id)) |decl| {
            const stmt = topLevelStatementOf(tree, semantic, &body_set, decl) orelse continue;
            const entry = try binding_stmts_lists.getOrPut(id);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            var exists = false;
            for (entry.value_ptr.items) |existing| {
                if (existing == stmt) exists = true;
            }
            if (!exists) try entry.value_ptr.append(alloc(), stmt);
        }
        for (semantic.uses(id)) |use_id| {
            const reference = semantic.reference(use_id);
            if (reference.flags.type_position) continue;
            const stmt = topLevelStatementOf(tree, semantic, &body_set, reference.node) orelse continue;
            const entry = try stmt_refs_lists.getOrPut(stmt);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            var exists = false;
            for (entry.value_ptr.items) |existing| {
                if (existing == id) exists = true;
            }
            if (!exists) try entry.value_ptr.append(alloc(), id);
        }
    }

    var import_binding = std.AutoHashMap(SymbolId, usize).init(alloc());
    for (module.imports, 0..) |ref, ref_index| {
        for (ref.bindings) |binding| {
            if (semantic.binding(root_scope, binding.local)) |symbol| {
                try import_binding.put(symbol, ref_index);
            }
        }
    }

    // Match import declarations to static refs: source (original
    // specifier or graph key) plus distinct local names.
    var import_decl = std.AutoHashMap(usize, NodeIndex).init(alloc());
    var decl_import = std.AutoHashMap(NodeIndex, usize).init(alloc());
    var used_refs = std.AutoHashMap(usize, void).init(alloc());
    for (body) |stmt| {
        const decl = switch (tree.data(stmt)) {
            .import_declaration => |d| d,
            else => continue,
        };
        const source = nodeName(tree, decl.source);
        var locals: std.ArrayList([]const u8) = .empty;
        for (tree.extra(decl.specifiers)) |spec_node| {
            const local_node = switch (tree.data(spec_node)) {
                inline .import_specifier, .import_default_specifier, .import_namespace_specifier => |spec| spec.local,
                else => continue,
            };
            const local = nodeName(tree, local_node);
            var exists = false;
            for (locals.items) |existing| {
                if (std.mem.eql(u8, existing, local)) exists = true;
            }
            if (!exists) try locals.append(alloc(), local);
        }
        for (module.imports, 0..) |ref, ref_index| {
            if (ref.kind != .static or used_refs.contains(ref_index)) continue;
            if (!std.mem.eql(u8, ref.specifier, source) and
                !std.mem.eql(u8, nodes.items[ref.target].key, source)) continue;
            if (ref.bindings.len != locals.items.len) continue;
            var all_local = true;
            for (ref.bindings) |binding| {
                var found = false;
                for (locals.items) |local| {
                    if (std.mem.eql(u8, local, binding.local)) found = true;
                }
                if (!found) all_local = false;
            }
            if (!all_local) continue;
            try used_refs.put(ref_index, {});
            try import_decl.put(ref_index, stmt);
            try decl_import.put(stmt, ref_index);
            break;
        }
    }

    // Dynamic imports zip with dynamic refs by specifier, in order.
    var stmt_dynamics_lists = std.AutoHashMap(NodeIndex, std.ArrayList(NodeIndex)).init(alloc());
    var dynamic_target = std.AutoHashMap(NodeIndex, usize).init(alloc());
    var dynamic_used = std.StringHashMap(usize).init(alloc());
    for (records.imports) |record| {
        if (record.kind != .dynamic) continue;
        const specifier = tree.string(record.specifier);
        const nth = dynamic_used.get(specifier) orelse 0;
        try dynamic_used.put(specifier, nth + 1);
        var seen: usize = 0;
        var target: ?usize = null;
        for (module.imports) |ref| {
            if (ref.kind != .dynamic) continue;
            if (!std.mem.eql(u8, ref.specifier, specifier)) continue;
            if (seen == nth) {
                target = ref.target;
                break;
            }
            seen += 1;
        }
        const resolved_target = target orelse continue;
        const stmt = topLevelStatementOf(tree, semantic, &body_set, record.node) orelse continue;
        try dynamic_target.put(record.node, resolved_target);
        const entry = try stmt_dynamics_lists.getOrPut(stmt);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(alloc(), record.node);
    }

    var default_export_stmt: ?NodeIndex = null;
    for (body) |stmt| {
        if (tree.data(stmt) == .export_default_declaration) {
            default_export_stmt = stmt;
            break;
        }
    }

    const analysis = try alloc().create(Analysis);
    var binding_stmts = std.AutoHashMap(SymbolId, []const NodeIndex).init(alloc());
    var bs_it = binding_stmts_lists.iterator();
    while (bs_it.next()) |entry| try binding_stmts.put(entry.key_ptr.*, entry.value_ptr.items);
    var stmt_refs = std.AutoHashMap(NodeIndex, []const SymbolId).init(alloc());
    var sr_it = stmt_refs_lists.iterator();
    while (sr_it.next()) |entry| try stmt_refs.put(entry.key_ptr.*, entry.value_ptr.items);
    var stmt_dynamics = std.AutoHashMap(NodeIndex, []const NodeIndex).init(alloc());
    var sd_it = stmt_dynamics_lists.iterator();
    while (sd_it.next()) |entry| try stmt_dynamics.put(entry.key_ptr.*, entry.value_ptr.items);
    analysis.* = .{
        .semantic = semantic,
        .root_scope = root_scope,
        .body = body,
        .stmt_refs = stmt_refs,
        .binding_stmts = binding_stmts,
        .import_binding = import_binding,
        .import_decl = import_decl,
        .decl_import = decl_import,
        .stmt_dynamics = stmt_dynamics,
        .dynamic_target = dynamic_target,
        .default_export_stmt = default_export_stmt,
    };
    try analyses.put(index, analysis);
    return analysis;
}

// --- Purity -----------------------------------------------------------

fn patternPure(tree: *ast.Tree, pattern: NodeIndex) bool {
    // Destructuring reads properties (getters, iterators) and
    // evaluates defaults: only a plain binding identifier is pure.
    return switch (tree.data(pattern)) {
        .binding_identifier => |id| id.decorators.len == 0,
        else => false,
    };
}

fn paramsPure(tree: *ast.Tree, params: NodeIndex) bool {
    // Parameter decorators evaluate at definition time.
    if (params == .null) return true;
    const formal = switch (tree.data(params)) {
        .formal_parameters => |p| p,
        else => return true,
    };
    for (tree.extra(formal.items)) |item| {
        const pattern = switch (tree.data(item)) {
            .formal_parameter => |p| p.pattern,
            else => continue,
        };
        if (patternDecorated(tree, pattern)) return false;
    }
    if (formal.rest != .null and patternDecorated(tree, formal.rest)) return false;
    return true;
}

fn patternDecorated(tree: *ast.Tree, pattern: NodeIndex) bool {
    return switch (tree.data(pattern)) {
        inline .binding_identifier, .assignment_pattern, .binding_rest_element, .array_pattern, .object_pattern => |p| p.decorators.len != 0,
        else => false,
    };
}

fn classPure(tree: *ast.Tree, class: ast.Class) bool {
    if (class.declare) return true;
    if (class.decorators.len != 0) return false;
    // Heritage evaluates (and can throw / run proxies).
    if (class.super_class != .null) return false;
    const body = switch (tree.data(class.body)) {
        .class_body => |b| b,
        else => return false,
    };
    for (tree.extra(body.body)) |member| {
        switch (tree.data(member)) {
            .static_block => return false,
            .method_definition => |method| {
                if (method.decorators.len != 0) return false;
                if (method.computed) return false;
                const func = switch (tree.data(method.value)) {
                    .function => |f| f,
                    else => continue,
                };
                if (!paramsPure(tree, func.params)) return false;
            },
            .property_definition => |property| {
                if (property.decorators.len != 0) return false;
                if (property.computed) return false;
                // Static field initializers evaluate at class
                // definition; instance fields do not.
                if (property.static and property.value != .null and
                    !isPureExpression(tree, property.value, 0)) return false;
            },
            else => {},
        }
    }
    return true;
}

fn isPureStatement(tree: *ast.Tree, stmt: NodeIndex) bool {
    return switch (tree.data(stmt)) {
        .import_declaration, .export_all_declaration, .empty_statement => true,
        .export_named_declaration => |decl| if (decl.declaration != .null)
            isPureStatement(tree, decl.declaration)
        else
            true,
        .export_default_declaration => |decl| switch (tree.data(decl.declaration)) {
            .function => |func| paramsPure(tree, func.params),
            .class => |class| classPure(tree, class),
            .ts_interface_declaration => true,
            else => isPureExpression(tree, decl.declaration, 0),
        },
        .variable_declaration => |decl| blk: {
            if (decl.declare) break :blk true;
            if (decl.kind == .using or decl.kind == .await_using) break :blk false;
            for (tree.extra(decl.declarators)) |declarator_node| {
                const declarator = tree.data(declarator_node).variable_declarator;
                if (!patternPure(tree, declarator.id)) break :blk false;
                if (declarator.init != .null and
                    !isPureExpression(tree, declarator.init, 0)) break :blk false;
            }
            break :blk true;
        },
        .function => |func| func.declare or paramsPure(tree, func.params),
        .class => |class| classPure(tree, class),
        .expression_statement => |expr| isPureExpression(tree, expr.expression, 0),
        .ts_interface_declaration, .ts_type_alias_declaration => true,
        .ts_module_declaration => |decl| decl.body == .null,
        else => false,
    };
}

fn isPureExpression(tree: *ast.Tree, expr: NodeIndex, depth: usize) bool {
    if (depth > 512) return false;
    return switch (tree.data(expr)) {
        .string_literal,
        .numeric_literal,
        .bigint_literal,
        .boolean_literal,
        .null_literal,
        .regexp_literal,
        .identifier_reference,
        .this_expression,
        .super,
        .meta_property,
        => true,
        .template_literal => |template| blk: {
            for (tree.extra(template.expressions)) |sub| {
                if (!isPureExpression(tree, sub, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .array_expression => |array| blk: {
            for (tree.extra(array.elements)) |element| {
                if (element == .null) continue;
                // Spread iterates and reads properties.
                if (tree.data(element) == .spread_element) break :blk false;
                if (!isPureExpression(tree, element, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .object_expression => |object| blk: {
            for (tree.extra(object.properties)) |property_node| {
                const property = switch (tree.data(property_node)) {
                    .object_property => |p| p,
                    // Spread copies via getters.
                    else => break :blk false,
                };
                if (property.computed and
                    !isPureExpression(tree, property.key, depth + 1)) break :blk false;
                // Defining a getter/setter/method does not run it.
                if (property.method or property.kind != .init) {
                    const func = switch (tree.data(property.value)) {
                        .function => |f| f,
                        else => continue,
                    };
                    if (!paramsPure(tree, func.params)) break :blk false;
                    continue;
                }
                if (!isPureExpression(tree, property.value, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .unary_expression => |unary| unary.operator != .delete and
            unary.operator != .void and
            isPureExpression(tree, unary.argument, depth + 1),
        .binary_expression => |binary| isPureExpression(tree, binary.left, depth + 1) and
            isPureExpression(tree, binary.right, depth + 1),
        .logical_expression => |logical| isPureExpression(tree, logical.left, depth + 1) and
            isPureExpression(tree, logical.right, depth + 1),
        .conditional_expression => |conditional| isPureExpression(tree, conditional.@"test", depth + 1) and
            isPureExpression(tree, conditional.consequent, depth + 1) and
            isPureExpression(tree, conditional.alternate, depth + 1),
        .sequence_expression => |sequence| blk: {
            for (tree.extra(sequence.expressions)) |sub| {
                if (!isPureExpression(tree, sub, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .arrow_function_expression => |arrow| paramsPure(tree, arrow.params),
        .function => |func| paramsPure(tree, func.params),
        .class => |class| classPure(tree, class),
        .parenthesized_expression => |paren| isPureExpression(tree, paren.expression, depth + 1),
        inline .ts_as_expression, .ts_satisfies_expression, .ts_non_null_expression, .ts_type_assertion, .ts_instantiation_expression => |wrapper| isPureExpression(tree, wrapper.expression, depth + 1),
        // Member access can run a getter; calls/new/assignment/
        // update/await/yield/tagged templates/dynamic import/JSX/
        // optional chains all evaluate effects.
        else => false,
    };
}

// --- Side-effect freedom ----------------------------------------------

fn matchGlobSegment(pattern: []const u8, text: []const u8) bool {
    // `*` = [^/]*, `?` = [^/]; classic wildcard DP over bytes.
    var prev = alloc().alloc(bool, text.len + 1) catch return false;
    var curr = alloc().alloc(bool, text.len + 1) catch return false;
    @memset(prev, false);
    prev[0] = true;
    for (pattern) |pc| {
        @memset(curr, false);
        if (pc == '*') {
            curr[0] = prev[0];
            for (text, 0..) |tc, i| {
                curr[i + 1] = prev[i + 1] or (curr[i] and tc != '/');
            }
        } else if (pc == '?') {
            for (text, 0..) |tc, i| {
                curr[i + 1] = prev[i] and tc != '/';
            }
        } else {
            for (text, 0..) |tc, i| {
                curr[i + 1] = prev[i] and tc == pc;
            }
        }
        const swap = prev;
        prev = curr;
        curr = swap;
    }
    return prev[text.len];
}

fn matchGlobSegments(pattern: []const []const u8, path: []const []const u8) bool {
    if (pattern.len == 0) return path.len == 0;
    if (std.mem.eql(u8, pattern[0], "**")) {
        for (0..path.len + 1) |skip| {
            if (matchGlobSegments(pattern[1..], path[skip..])) return true;
        }
        return false;
    }
    if (path.len == 0) return false;
    return matchGlobSegment(pattern[0], path[0]) and
        matchGlobSegments(pattern[1..], path[1..]);
}

fn matchSideEffectsGlob(glob: []const u8, rel: []const u8) BuildError!bool {
    const normalized = if (std.mem.startsWith(u8, glob, "./")) glob[2..] else glob;
    const target = if (std.mem.indexOfScalar(u8, normalized, '/') != null)
        rel
    else
        std.fs.path.basename(rel);
    var pattern_parts: std.ArrayList([]const u8) = .empty;
    var pattern_it = std.mem.splitScalar(u8, normalized, '/');
    while (pattern_it.next()) |part| try pattern_parts.append(alloc(), part);
    var path_parts: std.ArrayList([]const u8) = .empty;
    var path_it = std.mem.splitScalar(u8, target, '/');
    while (path_it.next()) |part| try path_parts.append(alloc(), part);
    return matchGlobSegments(pattern_parts.items, path_parts.items);
}

fn packageSideEffects(file: []const u8) BuildError!?PkgSideEffects {
    var dir = std.fs.path.dirname(file) orelse "";
    var visited: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        if (pkg_side_effects_cache.get(dir)) |cached| {
            for (visited.items) |d| try pkg_side_effects_cache.put(d, cached);
            return cached;
        }
        try visited.append(alloc(), dir);
        const pkg_path = if (dir.len == 0)
            "package.json"
        else
            try std.fmt.allocPrint(alloc(), "{s}/package.json", .{dir});
        if (hostLoad(pkg_path)) |text| {
            const parsed = std.json.parseFromSlice(Json, alloc(), text, .{}) catch {
                // Unparseable package.json: keep walking up.
                dir = parentDir(dir);
                continue;
            };
            var result: PkgSideEffects = .{ .root = dir, .value = null };
            if (jsonGet(parsed.value, "sideEffects")) |value| {
                if (value == .bool) {
                    result.value = .{ .boolean = value.bool };
                } else if (value == .string) {
                    const globs = try alloc().alloc([]const u8, 1);
                    globs[0] = value.string;
                    result.value = .{ .globs = globs };
                } else if (value == .array) {
                    var globs: std.ArrayList([]const u8) = .empty;
                    for (value.array.items) |item| {
                        if (item == .string) try globs.append(alloc(), item.string);
                    }
                    result.value = .{ .globs = globs.items };
                }
            }
            for (visited.items) |d| try pkg_side_effects_cache.put(d, result);
            return result;
        }
        if (dir.len == 0) break;
        dir = parentDir(dir);
    }
    for (visited.items) |d| try pkg_side_effects_cache.put(d, null);
    return null;
}

fn parentDir(dir: []const u8) []const u8 {
    if (std.fs.path.dirname(dir)) |parent| return parent;
    if (dir.len == 0) return "..";
    return "";
}

/// Whether the module has side effects: config > plugin hook >
/// nearest package.json "sideEffects" > AST purity. A declared
/// `true` decides (jundle-js fell through to the AST; PORT.md
/// §10.12). The first package.json stops the walk even without the
/// field: it is the package boundary, and an outer package's
/// declaration must not apply to this package's files.
fn isSideEffectFree(index: usize) BuildError!bool {
    const analysis = (try getAnalysis(index)) orelse return true;
    if (analysis.side_effect_free) |cached| return cached;
    const file = nodes.items[index].file;
    var decided: ?bool = null; // has side effects
    if (config.module_side_effects) |configured| {
        decided = configured;
    } else {
        var payload: std.ArrayList(u8) = .empty;
        const writer = bufWriter(&payload);
        try writer.writeAll("{\"id\":");
        try jsonEscape(writer, file);
        try writer.writeByte('}');
        if (hostPlugin("moduleSideEffects", payload.items)) |result| {
            const parsed = std.json.parseFromSlice(Json, alloc(), result, .{}) catch
                return fail("plugin moduleSideEffects hook returned invalid JSON", .{});
            if (parsed.value == .bool) decided = parsed.value.bool;
        }
    }
    if (decided == null) {
        if (try packageSideEffects(file)) |pkg| {
            if (pkg.value) |value| {
                switch (value) {
                    .boolean => |b| decided = b,
                    .globs => |globs| {
                        const rel = if (pkg.root.len == 0)
                            file
                        else if (std.mem.startsWith(u8, file, pkg.root) and
                            file.len > pkg.root.len and file[pkg.root.len] == '/')
                            file[pkg.root.len + 1 ..]
                        else
                            file;
                        decided = false;
                        for (globs) |glob| {
                            if (try matchSideEffectsGlob(glob, rel)) decided = true;
                        }
                    },
                }
            }
        }
    }
    const free = if (decided) |has_effects| !has_effects else blk: {
        const tree = modulePtr(index).?.tree.?;
        for (analysis.body) |stmt| {
            if (!isPureStatement(tree, stmt)) break :blk false;
        }
        break :blk true;
    };
    analysis.side_effect_free = free;
    return free;
}

// --- Namespace / dynamic narrowing ------------------------------------

/// Export names a namespace binding's uses need; null = all (opaque).
fn namespaceUsedExports(
    tree: *ast.Tree,
    semantic: Semantic,
    symbol: SymbolId,
) BuildError!?[]const []const u8 {
    var used: std.ArrayList([]const u8) = .empty;
    for (semantic.uses(symbol)) |use_id| {
        const reference = semantic.reference(use_id);
        if (reference.flags.type_position) continue;
        if (reference.flags.write) return null;
        var current = reference.node;
        var parent = semantic.parentOf(current);
        if (parent) |p| {
            if (tree.data(p) == .chain_expression) {
                current = p;
                parent = semantic.parentOf(current);
            }
        }
        const parent_node = parent orelse return null;
        const member = switch (tree.data(parent_node)) {
            .member_expression => |m| m,
            else => return null,
        };
        if (member.object != current) return null;
        const name = if (!member.computed)
            nodeName(tree, member.property)
        else if (tree.data(member.property) == .string_literal)
            nodeName(tree, member.property)
        else
            return null;
        var exists = false;
        for (used.items) |existing| {
            if (std.mem.eql(u8, existing, name)) exists = true;
        }
        if (!exists) try used.append(alloc(), name);
    }
    return used.items;
}

fn patternExports(tree: *ast.Tree, pattern: NodeIndex) BuildError!?[]const []const u8 {
    const object = switch (tree.data(pattern)) {
        .object_pattern => |o| o,
        else => return null,
    };
    if (object.rest != .null) return null;
    var names: std.ArrayList([]const u8) = .empty;
    for (tree.extra(object.properties)) |property_node| {
        const property = switch (tree.data(property_node)) {
            .binding_property => |p| p,
            else => return null,
        };
        if (property.computed) return null;
        const name = switch (tree.data(property.key)) {
            .identifier_name, .string_literal => nodeName(tree, property.key),
            else => return null,
        };
        try names.append(alloc(), name);
    }
    return names.items;
}

/// Export names a dynamic import's result needs; null = all, empty = none.
fn dynamicImportExports(
    tree: *ast.Tree,
    semantic: Semantic,
    import_expr: NodeIndex,
) BuildError!?[]const []const u8 {
    var current = import_expr;
    var parent = semantic.parentOf(current);
    while (parent) |p| {
        switch (tree.data(p)) {
            .await_expression, .parenthesized_expression => {
                current = p;
                parent = semantic.parentOf(current);
            },
            else => break,
        }
    }
    const parent_node = parent orelse return null;
    switch (tree.data(parent_node)) {
        .member_expression => |member| {
            if (member.object != current) return null;
            if (!member.computed and std.mem.eql(u8, nodeName(tree, member.property), "then")) {
                const call_node = semantic.parentOf(parent_node) orelse return null;
                const call = switch (tree.data(call_node)) {
                    .call_expression => |c| c,
                    else => return null,
                };
                if (call.callee != parent_node) return null;
                const args = tree.extra(call.arguments);
                if (args.len == 0) return null;
                const fn_node = args[0];
                const params = switch (tree.data(fn_node)) {
                    .arrow_function_expression => |arrow| arrow.params,
                    .function => |func| func.params,
                    else => return null,
                };
                const formal = switch (tree.data(params)) {
                    .formal_parameters => |p| p,
                    else => return null,
                };
                const items = tree.extra(formal.items);
                if (items.len == 0) return null;
                const pattern = switch (tree.data(items[0])) {
                    .formal_parameter => |p| p.pattern,
                    else => return null,
                };
                return switch (tree.data(pattern)) {
                    .binding_identifier => blk: {
                        const symbol = semantic.symbolOf(pattern) orelse break :blk null;
                        break :blk try namespaceUsedExports(tree, semantic, symbol);
                    },
                    .object_pattern => try patternExports(tree, pattern),
                    else => null,
                };
            }
            if (!member.computed) {
                const names = try alloc().alloc([]const u8, 1);
                names[0] = nodeName(tree, member.property);
                return names;
            }
            if (tree.data(member.property) == .string_literal) {
                const names = try alloc().alloc([]const u8, 1);
                names[0] = nodeName(tree, member.property);
                return names;
            }
            return null;
        },
        .variable_declarator => |declarator| {
            if (declarator.init != current) return null;
            return switch (tree.data(declarator.id)) {
                .binding_identifier => blk: {
                    const symbol = semantic.symbolOf(declarator.id) orelse break :blk null;
                    break :blk try namespaceUsedExports(tree, semantic, symbol);
                },
                .object_pattern => try patternExports(tree, declarator.id),
                else => null,
            };
        },
        .assignment_expression => |assignment| {
            if (assignment.right != current) return null;
            return switch (tree.data(assignment.left)) {
                .identifier_reference => blk: {
                    const symbol = semantic.symbolOf(assignment.left) orelse break :blk null;
                    break :blk try namespaceUsedExports(tree, semantic, symbol);
                },
                else => null,
            };
        },
        .expression_statement => return &.{},
        else => return null,
    }
}

// --- Liveness ---------------------------------------------------------

const Shake = struct {
    live_modules: std.AutoHashMap(usize, void),
    live_exports: std.AutoHashMap(usize, std.StringHashMap(void)),
    live_all_exports: std.AutoHashMap(usize, void),
    live_stmts: std.AutoHashMap(usize, std.AutoHashMap(NodeIndex, void)),
    keep_modules: std.AutoHashMap(usize, void),
    work: std.ArrayList(Work),
    wi: usize = 0,

    const Work = union(enum) {
        module: usize,
        export_: struct { index: usize, name: []const u8 },
        all_exports: usize,
        stmt: struct { index: usize, stmt: NodeIndex },
    };

    fn markModule(self: *Shake, index: usize) BuildError!void {
        const target = followReference(index);
        if (self.live_modules.contains(target)) return;
        try self.live_modules.put(target, {});
        try self.work.append(alloc(), .{ .module = target });
    }

    fn markExport(self: *Shake, index: usize, name: []const u8) BuildError!void {
        const target = followReference(index);
        try self.markModule(target);
        const entry = try self.live_exports.getOrPut(target);
        if (!entry.found_existing) entry.value_ptr.* = std.StringHashMap(void).init(alloc());
        if (entry.value_ptr.contains(name)) return;
        try entry.value_ptr.put(name, {});
        try self.work.append(alloc(), .{ .export_ = .{ .index = target, .name = name } });
    }

    fn markAllExports(self: *Shake, index: usize) BuildError!void {
        const target = followReference(index);
        try self.markModule(target);
        if (self.live_all_exports.contains(target)) return;
        try self.live_all_exports.put(target, {});
        try self.work.append(alloc(), .{ .all_exports = target });
    }

    fn markStmt(self: *Shake, index: usize, stmt: NodeIndex) BuildError!void {
        const target = followReference(index);
        const entry = try self.live_stmts.getOrPut(target);
        if (!entry.found_existing) entry.value_ptr.* = std.AutoHashMap(NodeIndex, void).init(alloc());
        if (entry.value_ptr.contains(stmt)) return;
        try entry.value_ptr.put(stmt, {});
        try self.work.append(alloc(), .{ .stmt = .{ .index = target, .stmt = stmt } });
    }

    fn isLiveExport(self: *Shake, index: usize, name: ?[]const u8) bool {
        const export_name = name orelse return false;
        if (self.live_all_exports.contains(index)) return true;
        if (self.live_exports.get(index)) |names| return names.contains(export_name);
        return false;
    }
};

fn shake() BuildError!void {
    var state = Shake{
        .live_modules = std.AutoHashMap(usize, void).init(alloc()),
        .live_exports = std.AutoHashMap(usize, std.StringHashMap(void)).init(alloc()),
        .live_all_exports = std.AutoHashMap(usize, void).init(alloc()),
        .live_stmts = std.AutoHashMap(usize, std.AutoHashMap(NodeIndex, void)).init(alloc()),
        .keep_modules = std.AutoHashMap(usize, void).init(alloc()),
        .work = .empty,
    };

    // Seeds: bundle entries and server entries, all exports live.
    for (config.bundles) |*bundle| {
        for (bundle.entry_nodes.items) |entry| {
            try state.keep_modules.put(followReference(entry), {});
            try state.markModule(entry);
            try state.markAllExports(entry);
        }
        for (bundle.server_entries.items) |entry| {
            try state.keep_modules.put(followReference(entry), {});
            try state.markModule(entry);
            try state.markAllExports(entry);
        }
    }
    // Split points are chunk roots referenced by no graph edge (a
    // "use client" module's client-bundle copy), so they seed live
    // with all exports: the entry-point interface precision trade.
    for (nodes.items, 0..) |node, index| {
        const module = switch (node.kind) {
            .module => |m| m,
            else => continue,
        };
        if (!module.split_point) continue;
        try state.keep_modules.put(index, {});
        try state.markModule(index);
        try state.markAllExports(index);
    }

    while (state.wi < state.work.items.len) {
        const item = state.work.items[state.wi];
        state.wi += 1;
        switch (item) {
            .module => |index| try processModule(&state, index),
            .export_ => |export_| try processExport(&state, export_.index, export_.name),
            .all_exports => |index| try processAllExports(&state, index),
            .stmt => |stmt| try processStmt(&state, stmt.index, stmt.stmt),
        }
    }

    // Decide drops up front so elimination can remove imports of
    // dropped modules in its own walk.
    for (nodes.items, 0..) |node, index| {
        if (node.kind != .module) continue;
        if (state.keep_modules.contains(index)) continue;
        if (!state.live_modules.contains(index)) {
            modulePtr(index).?.dropped = true;
            continue;
        }
        // Parse errors already failed the build with a location;
        // a module with remaining diagnostics is kept whole.
        if (modulePtr(index).?.tree.?.diagnostics.items.len > 0) continue;
        const live = state.live_exports.get(index);
        const no_live_exports = (live == null or live.?.count() == 0) and
            !state.live_all_exports.contains(index);
        if (no_live_exports and try isSideEffectFree(index)) {
            modulePtr(index).?.dropped = true;
        }
    }

    for (nodes.items, 0..) |node, index| {
        if (node.kind != .module) continue;
        if (modulePtr(index).?.dropped) continue;
        if (!state.live_modules.contains(index) and !state.keep_modules.contains(index)) continue;
        try eliminate(&state, index);
    }
}

fn processModule(state: *Shake, index: usize) BuildError!void {
    const module = modulePtr(index) orelse return;
    const analysis = (try getAnalysis(index)) orelse return;
    const tree = module.tree.?;
    for (analysis.body) |stmt| {
        if (!isPureStatement(tree, stmt)) try state.markStmt(index, stmt);
    }
    for (module.imports, 0..) |ref, ref_index| {
        if (ref.kind != .static) continue;
        if (ref.bindings.len == 0) {
            // Side-effect import / re-export edge: the target's side
            // effects run, none of its exports are live.
            try state.markModule(ref.target);
            if (analysis.import_decl.get(ref_index)) |decl| {
                try state.markStmt(index, decl);
            }
        }
    }
}

fn processExport(state: *Shake, index: usize, name: []const u8) BuildError!void {
    if (modulePtr(index) == null) return;
    const analysis = (try getAnalysis(index)) orelse return;
    const resolved = (try resolveExport(index, name)) orelse return;
    // Every hop is a live export of its module, so elimination
    // keeps the re-export declarations emission resolves through.
    for (resolved.chain) |hop| {
        try state.markExport(hop.node, hop.name);
    }
    const ref = resolved.ref;
    if (ref.kind == .re_export and ref.from != null and ref.from_name != null) {
        try state.markExport(ref.from.?, ref.from_name.?);
        return;
    }
    if ((ref.kind == .namespace or ref.kind == .star) and ref.from != null) {
        try state.markAllExports(ref.from.?);
        return;
    }
    const def_index = resolved.node;
    try state.markExport(def_index, ref.name orelse name);
    const def_analysis = if (def_index == index) analysis else (try getAnalysis(def_index)) orelse return;
    if (ref.local == null) {
        if (ref.name != null and std.mem.eql(u8, ref.name.?, "default")) {
            if (def_analysis.default_export_stmt) |stmt| {
                try state.markStmt(def_index, stmt);
            }
        }
        return;
    }
    const binding = def_analysis.semantic.binding(def_analysis.root_scope, ref.local.?) orelse return;
    if (def_analysis.binding_stmts.get(binding)) |stmts| {
        for (stmts) |stmt| try state.markStmt(def_index, stmt);
    }
    // `export default <binding>` / `export { <binding> }`: the export
    // statement itself is live so the binding it references (often
    // an import) is marked used.
    const def_tree = modulePtr(def_index).?.tree.?;
    for (def_analysis.body) |stmt| {
        switch (def_tree.data(stmt)) {
            .export_default_declaration => {
                if (ref.name != null and std.mem.eql(u8, ref.name.?, "default")) {
                    try state.markStmt(def_index, stmt);
                }
            },
            .export_named_declaration => |decl| {
                if (decl.declaration == .null and decl.source == .null) {
                    for (def_tree.extra(decl.specifiers)) |spec_node| {
                        const spec = switch (def_tree.data(spec_node)) {
                            .export_specifier => |s| s,
                            else => continue,
                        };
                        if (ref.name != null and
                            std.mem.eql(u8, nodeName(def_tree, spec.exported), ref.name.?))
                        {
                            try state.markStmt(def_index, stmt);
                        }
                    }
                }
            },
            else => {},
        }
    }
}

fn processAllExports(state: *Shake, index: usize) BuildError!void {
    const module = modulePtr(index) orelse return;
    for (module.exports) |ref| {
        if (ref.name) |name| {
            try state.markExport(index, name);
        } else if ((ref.kind == .star or ref.kind == .namespace) and ref.from != null) {
            try state.markAllExports(ref.from.?);
        }
    }
}

fn processStmt(state: *Shake, index: usize, stmt: NodeIndex) BuildError!void {
    const module = modulePtr(index) orelse return;
    const analysis = (try getAnalysis(index)) orelse return;
    const tree = module.tree.?;
    if (analysis.stmt_refs.get(stmt)) |symbols| {
        for (symbols) |symbol| {
            if (analysis.import_binding.get(symbol)) |ref_index| {
                const ref = module.imports[ref_index];
                if (ref.kind == .dynamic) {
                    try state.markModule(ref.target);
                    continue;
                }
                const local_name = tree.string(analysis.semantic.symbols[@backingInt(symbol)].name);
                var imported: ?Binding = null;
                for (ref.bindings) |binding| {
                    if (std.mem.eql(u8, binding.local, local_name)) {
                        imported = binding;
                        break;
                    }
                }
                const binding = imported orelse continue;
                if (std.mem.eql(u8, binding.imported, "*")) {
                    if (try namespaceUsedExports(tree, analysis.semantic, symbol)) |used| {
                        for (used) |name| try state.markExport(ref.target, name);
                    } else {
                        try state.markAllExports(ref.target);
                    }
                } else {
                    try state.markExport(ref.target, binding.imported);
                }
            } else if (analysis.binding_stmts.get(symbol)) |stmts| {
                for (stmts) |decl_stmt| try state.markStmt(index, decl_stmt);
            }
        }
    }
    if (analysis.stmt_dynamics.get(stmt)) |dynamics| {
        for (dynamics) |dyn| {
            const target = analysis.dynamic_target.get(dyn) orelse continue;
            try state.keep_modules.put(followReference(target), {});
            try state.markModule(target);
            if (try dynamicImportExports(tree, analysis.semantic, dyn)) |used| {
                for (used) |name| try state.markExport(target, name);
            } else {
                try state.markAllExports(target);
            }
        }
    }
}

// --- Elimination ------------------------------------------------------

fn collectPatternNames(
    tree: *ast.Tree,
    pattern: NodeIndex,
    out: *std.ArrayList([]const u8),
) BuildError!void {
    switch (tree.data(pattern)) {
        .binding_identifier => try out.append(alloc(), nodeName(tree, pattern)),
        .object_pattern => |object| {
            for (tree.extra(object.properties)) |property_node| {
                const property = switch (tree.data(property_node)) {
                    .binding_property => |p| p,
                    else => continue,
                };
                try collectPatternNames(tree, property.value, out);
            }
            if (object.rest != .null) try collectPatternNames(tree, object.rest, out);
        },
        .array_pattern => |array| {
            for (tree.extra(array.elements)) |element| {
                if (element != .null) try collectPatternNames(tree, element, out);
            }
            if (array.rest != .null) try collectPatternNames(tree, array.rest, out);
        },
        .assignment_pattern => |assignment| try collectPatternNames(tree, assignment.left, out),
        .binding_rest_element => |rest| try collectPatternNames(tree, rest.argument, out),
        else => {},
    }
}

fn declaredNames(tree: *ast.Tree, decl: NodeIndex) BuildError![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    switch (tree.data(decl)) {
        .variable_declaration => |var_decl| {
            for (tree.extra(var_decl.declarators)) |declarator_node| {
                const declarator = tree.data(declarator_node).variable_declarator;
                try collectPatternNames(tree, declarator.id, &names);
            }
        },
        inline .function, .class => |d| {
            if (d.id != .null) try names.append(alloc(), nodeName(tree, d.id));
        },
        else => {},
    }
    return names.items;
}

fn eliminate(state: *Shake, index: usize) BuildError!void {
    const module = modulePtr(index) orelse return;
    const tree = module.tree.?;
    if (tree.diagnostics.items.len > 0) return;
    const analysis = (try getAnalysis(index)) orelse return;
    const live_stmts = state.live_stmts.get(index);
    var body_set = std.AutoHashMap(NodeIndex, void).init(alloc());
    for (analysis.body) |body_stmt| try body_set.put(body_stmt, {});
    const isLiveStmt = struct {
        fn check(live: ?std.AutoHashMap(NodeIndex, void), stmt: NodeIndex) bool {
            return live != null and live.?.contains(stmt);
        }
    }.check;

    var new_body: std.ArrayList(NodeIndex) = .empty;
    var new_imports: std.ArrayList(ImportRef) = .empty;
    var new_exports: std.ArrayList(ExportRef) = .empty;

    for (analysis.body) |stmt| {
        switch (tree.data(stmt)) {
            .import_declaration => |decl| {
                const ref_index = analysis.decl_import.get(stmt) orelse {
                    try new_body.append(alloc(), stmt);
                    continue;
                };
                const ref = module.imports[ref_index];
                const target = followReference(ref.target);
                if (modulePtr(target)) |target_module| {
                    if (target_module.dropped) continue;
                }
                if (decl.import_kind == .type) continue;
                if (ref.bindings.len == 0) {
                    if (!isLiveStmt(live_stmts, stmt)) continue;
                    try new_imports.append(alloc(), ref);
                    try new_body.append(alloc(), stmt);
                    continue;
                }
                var kept: std.ArrayList(Binding) = .empty;
                for (ref.bindings) |binding| {
                    if (binding.type_only) continue;
                    // Re-exported under a live name: used even when
                    // no live statement references it.
                    var reexported_live = false;
                    for (module.exports) |exp| {
                        if (exp.local != null and
                            std.mem.eql(u8, exp.local.?, binding.local) and
                            state.isLiveExport(index, exp.name))
                        {
                            reexported_live = true;
                        }
                    }
                    if (reexported_live) {
                        try kept.append(alloc(), binding);
                        continue;
                    }
                    const symbol = analysis.semantic.binding(
                        analysis.root_scope,
                        binding.local,
                    ) orelse continue;
                    var used = false;
                    for (analysis.semantic.uses(symbol)) |use_id| {
                        const reference = analysis.semantic.reference(use_id);
                        if (reference.flags.type_position) continue;
                        const use_stmt = topLevelStatementOf(
                            tree,
                            analysis.semantic,
                            &body_set,
                            reference.node,
                        ) orelse continue;
                        if (isLiveStmt(live_stmts, use_stmt)) used = true;
                    }
                    if (used) try kept.append(alloc(), binding);
                }
                if (kept.items.len == 0) continue;
                if (kept.items.len != ref.bindings.len) {
                    var specifiers: std.ArrayList(NodeIndex) = .empty;
                    for (tree.extra(decl.specifiers)) |spec_node| {
                        const local_node = switch (tree.data(spec_node)) {
                            inline .import_specifier, .import_default_specifier, .import_namespace_specifier => |spec| spec.local,
                            else => continue,
                        };
                        const local = nodeName(tree, local_node);
                        for (kept.items) |binding| {
                            if (std.mem.eql(u8, binding.local, local)) {
                                try specifiers.append(alloc(), spec_node);
                            }
                        }
                    }
                    var updated = decl;
                    updated.specifiers = try tree.addExtra(specifiers.items);
                    tree.setData(stmt, .{ .import_declaration = updated });
                    var new_ref = ref;
                    new_ref.bindings = kept.items;
                    try new_imports.append(alloc(), new_ref);
                } else {
                    try new_imports.append(alloc(), ref);
                }
                try new_body.append(alloc(), stmt);
            },
            .export_named_declaration => |decl| {
                if (decl.declaration != .null) {
                    const names = try declaredNames(tree, decl.declaration);
                    var any_live = false;
                    for (names) |name| {
                        if (state.isLiveExport(index, name)) any_live = true;
                    }
                    if (any_live) {
                        for (module.exports) |ref| {
                            if (ref.local == null) continue;
                            for (names) |name| {
                                if (std.mem.eql(u8, name, ref.local.?)) {
                                    try new_exports.append(alloc(), ref);
                                }
                            }
                        }
                        try new_body.append(alloc(), stmt);
                    } else if (isLiveStmt(live_stmts, stmt)) {
                        // Live as code, dead as export: de-export.
                        try new_body.append(alloc(), decl.declaration);
                    }
                    continue;
                }
                var kept_specifiers: std.ArrayList(NodeIndex) = .empty;
                for (tree.extra(decl.specifiers)) |spec_node| {
                    const spec = switch (tree.data(spec_node)) {
                        .export_specifier => |s| s,
                        else => continue,
                    };
                    if (state.isLiveExport(index, nodeName(tree, spec.exported))) {
                        try kept_specifiers.append(alloc(), spec_node);
                    }
                }
                if (kept_specifiers.items.len == 0) continue;
                if (kept_specifiers.items.len != tree.extra(decl.specifiers).len) {
                    var updated = decl;
                    updated.specifiers = try tree.addExtra(kept_specifiers.items);
                    tree.setData(stmt, .{ .export_named_declaration = updated });
                }
                for (module.exports) |ref| {
                    if (ref.name == null) continue;
                    for (kept_specifiers.items) |spec_node| {
                        const spec = tree.data(spec_node).export_specifier;
                        if (std.mem.eql(u8, nodeName(tree, spec.exported), ref.name.?)) {
                            try new_exports.append(alloc(), ref);
                        }
                    }
                }
                try new_body.append(alloc(), stmt);
            },
            .export_all_declaration => |decl| {
                const source = nodeName(tree, decl.source);
                var matched: ?ExportRef = null;
                for (module.exports) |ref| {
                    if (ref.kind != .star) continue;
                    if ((ref.specifier != null and std.mem.eql(u8, ref.specifier.?, source)) or
                        (ref.from != null and std.mem.eql(u8, nodes.items[ref.from.?].key, source)))
                    {
                        matched = ref;
                        break;
                    }
                }
                var target_live = false;
                if (matched) |ref| {
                    if (ref.from) |from| {
                        const target = followReference(from);
                        if (state.live_all_exports.contains(target)) target_live = true;
                        if (state.live_exports.get(target)) |names| {
                            if (names.count() > 0) target_live = true;
                        }
                    }
                }
                if (!state.live_all_exports.contains(index) and !target_live) continue;
                if (matched) |ref| try new_exports.append(alloc(), ref);
                try new_body.append(alloc(), stmt);
            },
            .export_default_declaration => |decl| {
                if (!state.isLiveExport(index, "default")) {
                    const pure = switch (tree.data(decl.declaration)) {
                        .function => |func| paramsPure(tree, func.params),
                        .class => |class| classPure(tree, class),
                        .ts_interface_declaration => true,
                        else => isPureExpression(tree, decl.declaration, 0),
                    };
                    if (pure) continue;
                    // Impure dead default: keep the side effect,
                    // drop the export. A class/function declaration
                    // cannot stand as an expression statement when
                    // anonymous, so bind it to a generated const
                    // (renaming deconflicts the name).
                    switch (tree.data(decl.declaration)) {
                        .function, .class => {
                            const generated = try cloneGenerated(
                                tree,
                                "const __jundle_dead_default = null;",
                            );
                            const var_decl = tree.data(generated[0]).variable_declaration;
                            const declarator_node = tree.extra(var_decl.declarators)[0];
                            var declarator = tree.data(declarator_node).variable_declarator;
                            var inner = tree.data(decl.declaration);
                            switch (inner) {
                                .function => |*func| func.type = .function_expression,
                                .class => |*class| class.type = .class_expression,
                                else => unreachable,
                            }
                            tree.setData(decl.declaration, inner);
                            declarator.init = decl.declaration;
                            tree.setData(declarator_node, .{ .variable_declarator = declarator });
                            try new_body.append(alloc(), generated[0]);
                        },
                        else => {
                            const expr_stmt = try tree.addNode(.{ .expression_statement = .{
                                .expression = decl.declaration,
                            } }, tree.span(stmt));
                            try new_body.append(alloc(), expr_stmt);
                        },
                    }
                    continue;
                }
                for (module.exports) |ref| {
                    if ((ref.name != null and std.mem.eql(u8, ref.name.?, "default")) or
                        ref.kind == .equals)
                    {
                        try new_exports.append(alloc(), ref);
                    }
                }
                try new_body.append(alloc(), stmt);
            },
            else => {
                if (isLiveStmt(live_stmts, stmt)) try new_body.append(alloc(), stmt);
            },
        }
    }

    // Dynamic refs whose import expression is in a live statement
    // (jundle-js kept every dynamic ref, emitting orphan chunks for
    // imports in dead code).
    var kept_dynamic = std.AutoHashMap(usize, void).init(alloc());
    var dynamics_it = analysis.stmt_dynamics.iterator();
    while (dynamics_it.next()) |entry| {
        if (!isLiveStmt(live_stmts, entry.key_ptr.*)) continue;
        for (entry.value_ptr.*) |dyn| {
            const target = analysis.dynamic_target.get(dyn) orelse continue;
            // Find the matching dynamic ref by target + specifier.
            const specifier = switch (tree.data(dyn)) {
                .import_expression => |expr| nodeName(tree, expr.source),
                else => continue,
            };
            for (module.imports, 0..) |ref, ref_index| {
                if (ref.kind != .dynamic or ref.target != target) continue;
                if (kept_dynamic.contains(ref_index)) continue;
                // The literal was rewritten to the graph key unless
                // external; either form identifies the ref.
                if (!std.mem.eql(u8, ref.specifier, specifier) and
                    !std.mem.eql(u8, nodes.items[ref.target].key, specifier)) continue;
                try kept_dynamic.put(ref_index, {});
                try new_imports.append(alloc(), ref);
                break;
            }
        }
    }
    // Re-export edges for kept re-exports, so chunking sees the
    // dependency.
    for (new_exports.items) |exp| {
        const from = exp.from orelse continue;
        var exists = false;
        for (new_imports.items) |ref| {
            if (ref.target == from) exists = true;
        }
        if (exists) continue;
        for (module.imports) |ref| {
            if (ref.kind == .static and ref.bindings.len == 0 and ref.target == from) {
                try new_imports.append(alloc(), ref);
                break;
            }
        }
    }
    for (module.exports) |ref| {
        if (ref.kind == .global) try new_exports.append(alloc(), ref);
    }

    try setBody(tree, new_body.items);
    modulePtr(index).?.exports = new_exports.items;
    try setImports(index, new_imports.items);
}

// ---------------------------------------------------------------------
// Manifest virtual modules + placeholder expansion (PORT.md §6)
// ---------------------------------------------------------------------

fn serverModuleId(file: []const u8) []const u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(file, &hash, .{});
    const base62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    var out: [8]u8 = undefined;
    for (0..8) |i| out[i] = base62[hash[i] % 62];
    return alloc().dupe(u8, &out) catch "00000000";
}

fn chunkFile(bundle: usize) []const u8 {
    // TEMPORARY one-chunk-per-bundle naming (shake/chunk/emit are
    // separate work): first entry stem, else bundle name.
    const b = &config.bundles[bundle];
    if (b.entries.len > 0) {
        const base = std.fs.path.basename(b.entries[0].request);
        const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot|
            base[0..dot]
        else
            base;
        return std.fmt.allocPrint(alloc(), "{s}.js", .{stem}) catch "bundle.js";
    }
    return std.fmt.allocPrint(alloc(), "{s}.js", .{b.name}) catch "bundle.js";
}

fn relativePath(from_dir: []const u8, to_path: []const u8) []const u8 {
    // Both root-relative, `/`-separated. Simple common-prefix walk.
    var from_parts: std.ArrayList([]const u8) = .empty;
    var to_parts: std.ArrayList([]const u8) = .empty;
    var from_it = std.mem.splitScalar(u8, from_dir, '/');
    while (from_it.next()) |part| {
        if (part.len > 0 and !std.mem.eql(u8, part, ".")) from_parts.append(alloc(), part) catch {};
    }
    var to_it = std.mem.splitScalar(u8, to_path, '/');
    while (to_it.next()) |part| {
        if (part.len > 0 and !std.mem.eql(u8, part, ".")) to_parts.append(alloc(), part) catch {};
    }
    var common: usize = 0;
    while (common < from_parts.items.len and common < to_parts.items.len and
        std.mem.eql(u8, from_parts.items[common], to_parts.items[common]))
    {
        common += 1;
    }
    var out: std.ArrayList(u8) = .empty;
    var i = common;
    while (i < from_parts.items.len) : (i += 1) {
        out.appendSlice(alloc(), "../") catch {};
    }
    for (to_parts.items[common..], 0..) |part, j| {
        if (j > 0) out.append(alloc(), '/') catch {};
        out.appendSlice(alloc(), part) catch {};
    }
    if (!std.mem.startsWith(u8, out.items, ".")) {
        const prefixed = std.fmt.allocPrint(alloc(), "./{s}", .{out.items}) catch out.items;
        return prefixed;
    }
    return out.items;
}

const ReferenceTarget = struct {
    target: usize,
    is_client: bool,
};

fn referenceTargets() BuildError![]ReferenceTarget {
    var list: std.ArrayList(ReferenceTarget) = .empty;
    var seen = std.AutoHashMap(usize, void).init(alloc());
    const client_ctx = if (bundleIndex(config.client_bundle)) |cb| contextFor(cb, null) else null;
    for (nodes.items) |node| {
        const module = switch (node.kind) {
            .module => |m| m,
            else => continue,
        };
        const target = module.reference_target orelse continue;
        if (seen.contains(target)) continue;
        try seen.put(target, {});
        const target_node = nodes.items[target];
        const ctx = if (target_node.bundle) |b| contextFor(b, target_node.env) else null;
        const is_client = ctx != null and client_ctx != null and
            std.mem.eql(u8, ctx.?, client_ctx.?);
        try list.append(alloc(), .{ .target = target, .is_client = is_client });
    }
    return list.items;
}

fn exportNames(target: usize) BuildError![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (targetExports(target)) |ref| {
        if (ref.type_only) continue;
        if (ref.name) |name| try names.append(alloc(), name);
    }
    return names.items;
}

/// Generate manifest virtual module bodies before emit.
fn generateManifestModules() BuildError!void {
    const targets = try referenceTargets();
    for (nodes.items, 0..) |node, index| {
        if (!isManifestSpecifier(node.file)) continue;
        const module = modulePtr(index) orelse continue;
        const is_ssr = std.mem.eql(u8, node.file, "jundle:ssr-manifest");
        const bundle = node.bundle orelse continue;

        const ManifestEntry = struct { id: []const u8, target: usize };
        var entries: std.ArrayList(ManifestEntry) = .empty;
        for (targets) |reference| {
            if (is_ssr != reference.is_client) continue;
            const target_node = nodes.items[reference.target];
            const id = if (is_ssr) blk: {
                const client_bundle = bundleIndex(config.client_bundle) orelse continue;
                break :blk try std.fmt.allocPrint(alloc(), "/{s}", .{chunkFile(client_bundle)});
            } else serverModuleId(target_node.file);
            var exists = false;
            for (entries.items) |entry| {
                if (std.mem.eql(u8, entry.id, id)) exists = true;
            }
            if (!exists) try entries.append(alloc(), .{ .id = id, .target = reference.target });
        }
        std.mem.sort(ManifestEntry, entries.items, {}, struct {
            fn lessThan(_: void, a: ManifestEntry, b: ManifestEntry) bool {
                return std.mem.order(u8, a.id, b.id) == .lt;
            }
        }.lessThan);

        var body: std.ArrayList(u8) = .empty;
        const writer = bufWriter(&body);
        try writer.writeAll("export default {");
        for (entries.items, 0..) |entry, i| {
            if (i > 0) try writer.writeAll(", ");
            const target_bundle = nodes.items[entry.target].bundle orelse bundle;
            const target_path = try std.fmt.allocPrint(
                alloc(),
                "{s}/{s}",
                .{ config.bundles[target_bundle].out_dir, chunkFile(target_bundle) },
            );
            const import_path = relativePath(config.bundles[bundle].out_dir, target_path);
            try writer.print("{s}: () => import({s})", .{
                try jsonStringLiteral(entry.id),
                try jsonStringLiteral(import_path),
            });
        }
        try writer.writeAll("};\nexport const referenceExports = {");
        for (entries.items, 0..) |entry, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.print("{s}: [", .{try jsonStringLiteral(entry.id)});
            for (try exportNames(entry.target), 0..) |name, j| {
                if (j > 0) try writer.writeAll(", ");
                try writer.writeAll(try jsonStringLiteral(name));
            }
            try writer.writeByte(']');
        }
        try writer.writeAll("};\n");

        const tree = try alloc().create(ast.Tree);
        tree.* = parser.parse(alloc(), body.items, .{
            .lang = .js,
            .source_type = .module,
            .preserve_parens = false,
        }) catch |err| return oom(err);
        module.tree = tree;
        module.source = body.items;
        // Dynamic deps for the generated loaders.
        var refs: std.ArrayList(ImportRef) = .empty;
        for (entries.items) |entry| {
            try refs.append(alloc(), .{
                .target = entry.target,
                .kind = .dynamic,
                .specifier = nodes.items[entry.target].key,
            });
        }
        try setImports(index, refs.items);
    }
}

/// Public IDs for placeholder expansion.
fn clientChunkId() []const u8 {
    const client_bundle = bundleIndex(config.client_bundle) orelse return "/browser.js";
    return std.fmt.allocPrint(alloc(), "/{s}", .{chunkFile(client_bundle)}) catch "/browser.js";
}

fn expandPlaceholders(index: usize, tree: *ast.Tree) BuildError!void {
    const module = modulePtr(index) orelse return;
    if (module.placeholders.count() == 0) return;
    const count = tree.nodes.len;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const node_index: NodeIndex = @fromBackingInt(@intCast(i));
        switch (tree.data(node_index)) {
            .string_literal => {
                const placeholder = module.placeholders.get(node_index) orelse continue;
                const replacement: []const u8 = switch (placeholder) {
                    .client_reference => clientChunkId(),
                    .server_reference => |ref| blk: {
                        const id = serverModuleId(nodes.items[ref.target].file);
                        break :blk if (ref.export_name) |name|
                            try std.fmt.allocPrint(alloc(), "{s}#{s}", .{ id, name })
                        else
                            id;
                    },
                    else => continue,
                };
                try setStringLiteral(tree, node_index, replacement);
            },
            .array_expression => |array| {
                var elements: std.ArrayList(NodeIndex) = .empty;
                var changed = false;
                for (tree.extra(array.elements)) |element| {
                    if (element != .null) {
                        if (module.placeholders.get(element)) |placeholder| {
                            changed = true;
                            const ids: []const []const u8 = switch (placeholder) {
                                .client_entries, .client_module_preload => blk: {
                                    if (bundleIndex(config.client_bundle) == null) break :blk &.{};
                                    const list = try alloc().alloc([]const u8, 1);
                                    list[0] = clientChunkId();
                                    break :blk list;
                                },
                                .client_entry_deps => &.{},
                                else => &.{},
                            };
                            for (ids) |id| {
                                try elements.append(alloc(), try tree.addNode(.{
                                    .string_literal = .{ .value = try tree.addString(id) },
                                }, tree.span(element)));
                            }
                            continue;
                        }
                    }
                    try elements.append(alloc(), element);
                }
                if (changed) {
                    tree.setData(node_index, .{ .array_expression = .{
                        .elements = try tree.addExtra(elements.items),
                    } });
                }
            },
            else => {},
        }
    }
}

// ---------------------------------------------------------------------
// TEMPORARY emit: one concatenated chunk per bundle.
// Shake/chunk/rename/facades are separate work; module inclusion
// (entries, server entries, split points, dynamic targets, and
// their reachable same-bundle dependencies) is correct here.
// ---------------------------------------------------------------------

fn collectBundleModules(bundle: usize) BuildError![]usize {
    var order: std.ArrayList(usize) = .empty;
    var seen = std.AutoHashMap(usize, void).init(alloc());
    var roots: std.ArrayList(usize) = .empty;
    for (config.bundles[bundle].entry_nodes.items) |entry| try roots.append(alloc(), entry);
    for (config.bundles[bundle].server_entries.items) |entry| try roots.append(alloc(), entry);
    for (nodes.items, 0..) |node, index| {
        if (node.bundle != bundle) continue;
        const module = switch (node.kind) {
            .module => |m| m,
            else => continue,
        };
        if (module.split_point) try roots.append(alloc(), index);
    }
    for (roots.items) |root| {
        try visitModule(bundle, root, &seen, &order);
    }
    return order.items;
}

fn visitModule(
    bundle: usize,
    index: usize,
    seen: *std.AutoHashMap(usize, void),
    order: *std.ArrayList(usize),
) BuildError!void {
    const target = followReference(index);
    if (seen.contains(target)) return;
    try seen.put(target, {});
    const node = nodes.items[target];
    if (node.bundle != bundle) return;
    const module = switch (node.kind) {
        .module => |m| m,
        else => return,
    };
    if (module.dropped) return;
    for (module.imports) |ref| {
        try visitModule(bundle, ref.target, seen, order);
    }
    try order.append(alloc(), target);
}

fn emitBundle(_: usize, modules: []usize) BuildError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&out);
    try writer.writeAll("// TEMPORARY concatenated chunk (shake/chunk/rename pending).\n");
    var external_imports = std.StringHashMap(void).init(alloc());
    for (modules) |index| {
        const module = modulePtr(index) orelse continue;
        const tree = module.tree orelse continue;
        // Keep external imports, strip internal import/export syntax.
        var body: std.ArrayList(NodeIndex) = .empty;
        for (bodyOf(tree)) |stmt| {
            switch (tree.data(stmt)) {
                .import_declaration => |decl| {
                    const spec = nodeName(tree, decl.source);
                    if (parseKey(spec) == null and !isManifestSpecifier(spec)) {
                        // External (or unresolved) import: keep once.
                        var single = [_]NodeIndex{stmt};
                        const saved = bodyOf(tree);
                        try setBody(tree, &single);
                        const printed = parser.codegen.generate(alloc(), tree, .{}) catch |err| return oom(err);
                        try setBody(tree, saved);
                        if (!external_imports.contains(printed.code)) {
                            try external_imports.put(printed.code, {});
                            try writer.writeAll(printed.code);
                        }
                    }
                },
                .export_all_declaration => {},
                .export_named_declaration => |decl| {
                    if (decl.declaration != .null) try body.append(alloc(), decl.declaration);
                },
                .export_default_declaration => |decl| {
                    switch (tree.data(decl.declaration)) {
                        .function, .class => try body.append(alloc(), decl.declaration),
                        else => {
                            const generated = try cloneGenerated(
                                tree,
                                "const __jundle_default = null;",
                            );
                            _ = generated;
                            try body.append(alloc(), decl.declaration);
                        },
                    }
                },
                else => try body.append(alloc(), stmt),
            }
        }
        try setBody(tree, body.items);
        transforms.stripTypes(tree) catch |err| return oom(err);
        try expandPlaceholders(index, tree);
        const printed = parser.codegen.generate(alloc(), tree, .{}) catch |err| return oom(err);
        try writer.writeAll(printed.code);
        try writer.writeByte('\n');
    }
    return out.items;
}

fn clientChunksByServerEntry(bundle: usize) BuildError!std.AutoHashMap(usize, []const []const u8) {
    var result = std.AutoHashMap(usize, []const []const u8).init(alloc());
    const client_bundle = bundleIndex(config.client_bundle);
    for (config.bundles[bundle].server_entries.items) |server_entry| {
        var chunks: std.ArrayList([]const u8) = .empty;
        if (client_bundle != null) {
            // Reachable split points / client-entry imports imply the
            // client chunk is needed (one chunk per bundle for now).
            var seen = std.AutoHashMap(usize, void).init(alloc());
            var stack: std.ArrayList(usize) = .empty;
            try stack.append(alloc(), server_entry);
            var needs_client = false;
            while (stack.pop()) |current| {
                if (seen.contains(current)) continue;
                try seen.put(current, {});
                if (client_entry_imports.get(current)) |imports| {
                    if (imports.items.len > 0) needs_client = true;
                }
                const module = modulePtr(current) orelse continue;
                if (module.split_point and nodes.items[current].bundle == client_bundle) {
                    needs_client = true;
                }
                if (module.reference_target) |target| {
                    if (nodes.items[target].bundle == client_bundle) needs_client = true;
                    try stack.append(alloc(), target);
                }
                for (module.imports) |ref| {
                    try stack.append(alloc(), followReference(ref.target));
                }
            }
            if (needs_client) {
                try chunks.append(alloc(), try std.fmt.allocPrint(
                    alloc(),
                    "{s}",
                    .{config.bundles[client_bundle.?].name},
                ));
            }
        }
        try result.put(server_entry, chunks.items);
    }
    return result;
}

// ---------------------------------------------------------------------
// Build entry
// ---------------------------------------------------------------------

pub fn build(config_json: []const u8) BuildError![]const u8 {
    if (arena_state) |*arena| arena.deinit();
    arena_state = std.heap.ArenaAllocator.init(std.heap.wasm_allocator);
    last_error = "";
    diag_context = null;
    nodes = .empty;
    node_by_key = std.StringHashMap(usize).init(alloc());
    client_entry_imports = std.AutoHashMap(usize, std.ArrayList(usize)).init(alloc());
    load_cache = std.StringHashMap([]const u8).init(alloc());
    resolver_cache = std.StringHashMap(u32).init(alloc());
    analyses = std.AutoHashMap(usize, *Analysis).init(alloc());
    pkg_side_effects_cache = std.StringHashMap(?PkgSideEffects).init(alloc());

    const parsed = std.json.parseFromSlice(Json, alloc(), config_json, .{}) catch
        return fail("invalid config JSON", .{});
    config = try parseConfig(parsed.value);

    // Entries, sequentially in bundle/insertion order (deterministic;
    // PORT.md §10.1).
    for (config.bundles, 0..) |*bundle, bundle_idx| {
        for (bundle.entries) |entry| {
            const resolved = try resolveSpecifier(bundle_idx, entry.environment, entry.request, "");
            if (resolved.external) {
                return fail(
                    "Entry \"{s}\" in bundle \"{s}\" must not resolve to an external module.",
                    .{ entry.request, bundle.name },
                );
            }
            const index = try loadAndTransform(
                bundle_idx,
                entry.environment,
                resolved.id,
                resolved.module_type,
                &.{},
            );
            try addToBundleList(&config.bundles[bundle_idx].entry_nodes, followReference(index));
        }
    }

    if (config.treeshake) try shake();

    try generateManifestModules();

    // Emit + manifest JSON.
    var manifest: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&manifest);
    try writer.writeAll("{\"bundles\":{");
    for (config.bundles, 0..) |*bundle, bundle_idx| {
        if (bundle_idx > 0) try writer.writeByte(',');
        const modules = try collectBundleModules(bundle_idx);
        const code = try emitBundle(bundle_idx, modules);
        const file = chunkFile(bundle_idx);
        const out_path = try std.fmt.allocPrint(alloc(), "{s}/{s}", .{ bundle.out_dir, file });
        writeFile(out_path.ptr, out_path.len, code.ptr, code.len);

        try jsonEscape(writer, bundle.name);
        try writer.writeAll(":{\"outDir\":");
        try jsonEscape(writer, bundle.out_dir);
        try writer.writeAll(",\"chunks\":[{");
        try writer.writeAll("\"id\":");
        try jsonEscape(writer, bundle.name);
        try writer.writeAll(",\"name\":");
        try jsonEscape(writer, file);
        try writer.writeAll(",\"file\":");
        try jsonEscape(writer, file);
        try writer.writeAll(",\"mapFile\":null,\"modules\":[");
        for (modules, 0..) |module_index, i| {
            if (i > 0) try writer.writeByte(',');
            try jsonEscape(writer, nodes.items[module_index].key);
        }
        const is_entry = bundle.entry_nodes.items.len > 0;
        var is_split = false;
        for (modules) |module_index| {
            if (modulePtr(module_index)) |module| {
                if (module.split_point) is_split = true;
            }
        }
        try writer.print(
            "],\"staticDeps\":[],\"dynamicDeps\":[],\"isEntry\":{},\"isSplitPoint\":{},\"clientEntryPoints\":[]}}]",
            .{ is_entry, is_split },
        );
        try writer.writeAll(",\"clientChunksByServerEntry\":{");
        var by_server_entry = try clientChunksByServerEntry(bundle_idx);
        var it = by_server_entry.iterator();
        var first = true;
        while (it.next()) |entry| {
            if (!first) try writer.writeByte(',');
            first = false;
            try jsonEscape(writer, nodes.items[entry.key_ptr.*].key);
            try writer.writeAll(":[");
            for (entry.value_ptr.*, 0..) |chunk_id, i| {
                if (i > 0) try writer.writeByte(',');
                try jsonEscape(writer, chunk_id);
            }
            try writer.writeByte(']');
        }
        try writer.writeAll("}}");
    }
    try writer.writeAll("}}");
    return manifest.items;
}
