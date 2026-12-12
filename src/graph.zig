//! Graph core: config, bundles/environments/contexts, directive
//! routing, split points, reference modules, RSC transforms,
//! manifest virtual modules, preload/preinit (PORT.md §0-2, §6).
//!
//! Host boundary (minimal transfer):
//! - build(configJson) -> manifestJson. Config JSON is documented
//!   in packages/jundle/src/mod.ts (serializeConfig).
//! - runPluginHooks(hook, payload) -> result | null. Payloads:
//!   "resolve"/"load": JSON; "transform": JSON header line + "\n" +
//!   source, result is replacement source.
//!
//! Module resolution and file I/O are native (src/resolver.zig,
//! src/host.zig loadFile/writeFile); the config carries the
//! canonical root so the core can resolve root-relative paths
//! against the filesystem directly. File loading is native-first:
//! plugin load hooks are the fallback for virtual ids and native
//! misses. Plugin resolve hooks still take precedence.
//!
//! Tree-shaking, chunking, renaming/deconfliction, facades, and
//! emission (PORT.md §3-5, §7) live below the graph builder.

const std = @import("std");
const parser = @import("parser");
const ast = parser.ast;
const transforms = @import("transforms.zig");
const cjs = @import("cjs.zig");
const css_mod = @import("css.zig");
const minify_mod = @import("minify.zig");
const regex = @import("regex.zig");
const resolver_mod = @import("resolver.zig");
const spin = @import("spin.zig");
const bump = @import("bump.zig");

const Allocator = std.mem.Allocator;
const NodeIndex = ast.NodeIndex;

const host = @import("host.zig");
const profile = @import("profile.zig");

// ---------------------------------------------------------------------
// Arena + errors
// ---------------------------------------------------------------------

threadlocal var last_error: []const u8 = "";

/// Everything a build allocates lives in the bump arena
/// (src/bump.zig): thread-safe, no per-module slab churn,
/// unmapped wholesale at the next build's reset.
fn alloc() Allocator {
    return bump.allocator();
}

fn memSnapshot(label: []const u8) void {
    if (!profile.enabled()) return;
    const s = bump.stats();
    profile.snapshot(label, .{
        .requested_bytes = s.requested_bytes,
        .alloc_calls = s.alloc_calls,
        .reserved_bytes = s.reserved_bytes,
        .chunks = s.chunks,
        .bucket_bytes = s.bucket_bytes,
        .bucket_calls = s.bucket_calls,
        .slack_bytes = s.slack_bytes,
        .resize_bytes = s.resize_bytes,
    });
}

/// Io handle for the discovery queue's condition futex
/// waits (the one place threads block waiting for work;
/// critical sections use spin.Mutex). Same global the host
/// file I/O uses; futex wake/wait is OS-level, so it works
/// across the discovery worker threads.
fn syncIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Run `func(ctx, index)` for index in [0, count) on a thread pool
/// (sequentially when threads=1). Tasks must write only disjoint
/// slots / per-module state; results are therefore identical to
/// the sequential loop regardless of scheduling. On error, the
/// lowest-index failure wins, matching sequential order.
fn parallelFor(
    count: usize,
    ctx: anytype,
    comptime func: fn (@TypeOf(ctx), usize) BuildError!void,
) BuildError!void {
    const workers = @min(workerCount(), count);
    if (workers <= 1) {
        for (0..count) |index| try func(ctx, index);
        return;
    }
    const errors = try alloc().alloc(?BuildError, count);
    @memset(errors, null);
    const messages = try alloc().alloc([]const u8, count);
    @memset(messages, "");
    const Shared = struct {
        ctx: @TypeOf(ctx),
        count: usize,
        next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        stopped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        errors: []?BuildError,
        messages: [][]const u8,

        fn run(shared: *@This()) void {
            defer profile.flushTls();
            defer bump.flushTls();
            // Grab work in batches: one atomic per item put all
            // workers on one cache line at 19k modules. Batch
            // size caps grabs at count/64 for load balance.
            const batch = @max(1, @min(64, shared.count / 64));
            while (!shared.stopped.load(.monotonic)) {
                const start = shared.next.fetchAdd(batch, .monotonic);
                if (start >= shared.count) return;
                const end = @min(start + batch, shared.count);
                for (start..end) |index| {
                    func(shared.ctx, index) catch |err| {
                        shared.errors[index] = err;
                        shared.messages[index] = last_error;
                        shared.stopped.store(true, .monotonic);
                        return;
                    };
                }
            }
        }
    };
    var shared = Shared{
        .ctx = ctx,
        .count = count,
        .errors = errors,
        .messages = messages,
    };
    const threads = try alloc().alloc(?std.Thread, workers - 1);
    for (threads) |*slot| {
        slot.* = std.Thread.spawn(.{}, Shared.run, .{&shared}) catch null;
    }
    // Main thread works too instead of idling at join; spawn
    // failures just mean fewer workers, queue still drains.
    Shared.run(&shared);
    for (threads) |thread| {
        if (thread) |t| t.join();
    }
    for (errors, 0..) |maybe_error, index| {
        if (maybe_error) |err| {
            last_error = messages[index];
            return err;
        }
    }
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
threadlocal var diag_context: ?DiagContext = null;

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

// Profiled wrappers around the hot yuku entry points.
fn parseTree(source: []const u8, options_in: parser.Options) Allocator.Error!ast.Tree {
    const start = profile.begin();
    defer profile.end(.parse, start);
    profile.addBytes(.parse, source.len);
    // Comments are never emitted (codegen only prints attached
    // comments, and nothing attaches them), so collecting them
    // is pure allocation retained in every tree arena.
    var options = options_in;
    options.comments = .none;
    return parser.parse(bump.treeAllocator(), source, options);
}

fn analyzeSemantic(tree: *ast.Tree) Allocator.Error!parser.semantic.Semantic {
    const start = profile.begin();
    defer profile.end(.semantic, start);
    return parser.semantic.analyze(tree, .{ .check = false });
}

fn generateCode(tree: *ast.Tree, options: parser.codegen.Options) Allocator.Error!parser.codegen.Result {
    const start = profile.begin();
    defer profile.end(.codegen, start);
    const result = try parser.codegen.generate(alloc(), tree, options);
    profile.addBytes(.codegen, result.code.len);
    return result;
}

// ---------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------

const Platform = enum { browser, neutral, node };

const External = union(enum) {
    package: []const u8,
    regex: regex.Compiled,
};

const Resolution = struct {
    conditions: []const []const u8,
    externals: []const External,
    /// Context set this graph belongs to. Null = absent (an
    /// environment inherits its bundle's); an empty slice is
    /// an explicit empty set. Matching is by intersection.
    contexts: ?[]const []const u8,
    extensions: []const []const u8 = &.{ ".js", ".json", ".node", ".css" },
    main_fields: []const []const u8 = &.{"main"},
    alias: []const resolver_mod.Alias = &.{},
    /// Package.json `browser` object maps apply; set from
    /// `platform == .browser` only (see parseResolution).
    browser_map: bool = false,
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
    /// Identifier mangling + safe compress + CSS minify.
    /// Defaults on in production mode, off in development;
    /// bundle config `minify` overrides the mode default.
    minify: bool = true,
    /// Entry chunk names carry a content hash. Defaults on
    /// for the browser platform, off otherwise (stable path
    /// for node/wrangler entry references); bundle config
    /// `fingerprintEntries` overrides. Split/shared chunks,
    /// CSS, and url assets are always fingerprinted.
    fingerprint_entries: bool = false,
    // Graph state (insertion-ordered, deduped by node index).
    entry_nodes: std.ArrayList(usize) = .empty,
    server_entries: std.ArrayList(usize) = .empty,
};

const Plugin = struct {
    name: []const u8,
    server_dom: []const u8 = "react-server-dom-jundle",
};

const Mode = enum { development, production };

const Config = struct {
    /// Root build mode: defines NODE_ENV and the per-bundle
    /// minify default. Defaults to production.
    mode: Mode = .production,
    /// Canonical absolute project root (host-computed), for the
    /// native resolver. Module ids are root-relative.
    root: []const u8 = "",
    node_path: []const []const u8 = &.{},
    client_bundle: []const u8,
    server_bundle: []const u8,
    bundles: []Bundle,
    plugins: []const Plugin,
    treeshake: bool,
    /// Include per-module graph + sizes in the manifest (Sonda).
    sonda: bool = false,
    /// Watch/dev session: include watchFiles/watchDirs in manifest.
    watch: bool = false,
    module_side_effects: ?bool = null,
    /// tsconfig compilerOptions.esModuleInterop (host-read).
    es_module_interop: bool = false,
    /// tsconfig compilerOptions.paths/baseUrl (host-read).
    tsconfig_paths: ?resolver_mod.TsConfigPaths = null,
    /// Cache resolver directory listings for this build run.
    /// False is the uncached mode for future dev/watch modes.
    cache_dir_listings: bool = true,
    // Internal only: file contents cached per build run;
    // uncached mode kept for future dev/watch modes.
    cache_file_loads: bool = true,
    // Internal only (JUNDLE_OPEN_CONCURRENCY): concurrent
    // openat cap; 0 = unlimited. Default max(1, cpus/2).
    // See host.acquireOpen.
    open_concurrency: usize = 0,
    /// Worker threads for independent stages; 0 = auto (CPU count).
    threads: usize = 0,
    /// Which user-plugin hooks exist; absent hooks never cross RPC.
    plugin_hooks: struct {
        resolve: bool = true,
        load: bool = true,
        transform: bool = true,
        module_side_effects: bool = true,
        transform_client: bool = false,
        transform_server_client: bool = false,
        transform_server_server: bool = false,
    } = .{},
};

var config: Config = undefined;
/// Directories walked by import.meta.glob this build (watch dirs).
var glob_dirs: std.ArrayList([]const u8) = .empty;

fn bundleIndex(name: []const u8) ?usize {
    for (config.bundles, 0..) |*bundle, i| {
        if (std.mem.eql(u8, bundle.name, name)) return i;
    }
    return null;
}

/// The context set of a graph: the environment's own when
/// configured (an explicit empty set included), else the
/// bundle root's, else empty.
fn contextsFor(bundle: usize, env: ?[]const u8) []const []const u8 {
    const b = &config.bundles[bundle];
    if (env) |name| {
        for (b.environments) |environment| {
            if (std.mem.eql(u8, environment.name, name)) {
                if (environment.resolution.contexts) |contexts| return contexts;
                break;
            }
        }
    }
    return b.resolution.contexts orelse &.{};
}

/// Whether two context sets share a context.
fn contextsIntersect(a: []const []const u8, b: []const []const u8) bool {
    for (a) |x| {
        for (b) |y| {
            if (std.mem.eql(u8, x, y)) return true;
        }
    }
    return false;
}

/// The client/server canonical context sets: the root
/// contexts of the client/server bundles.
fn canonicalContexts(bundle_name: []const u8) []const []const u8 {
    const bundle = bundleIndex(bundle_name) orelse return &.{};
    return contextsFor(bundle, null);
}

/// Write a context set as hook-arg JSON: one context as a
/// plain string (the historical shape), several as an array,
/// none as null.
fn writeContextsJson(writer: anytype, contexts: []const []const u8) BuildError!void {
    if (contexts.len == 0) {
        try writer.writeAll("null");
    } else if (contexts.len == 1) {
        try jsonEscape(writer, contexts[0]);
    } else {
        try writer.writeByte('[');
        for (contexts, 0..) |context, i| {
            if (i > 0) try writer.writeByte(',');
            try jsonEscape(writer, context);
        }
        try writer.writeByte(']');
    }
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

fn defaultConditions(platform: Platform, mode: Mode) []const []const u8 {
    // The mode condition selects development/production
    // export variants (esm-env's DEV, React, Svelte, ...).
    return switch (platform) {
        .node => if (mode == .development)
            &.{ "node", "development", "import", "default" }
        else
            &.{ "node", "production", "import", "default" },
        else => if (mode == .development)
            &.{ "development", "import", "default" }
        else
            &.{ "production", "import", "default" },
    };
}

/// Default mainFields per platform: browser bundles consult
/// the string `browser` field (and `module`) by default, as
/// webpack/esbuild do for web targets; other platforms keep
/// `["main"]`. An explicit `mainFields` config replaces this.
fn defaultMainFields(platform: Platform) []const []const u8 {
    return switch (platform) {
        .browser => &.{ "browser", "module", "main" },
        else => &.{"main"},
    };
}

fn defaultExternals(platform: Platform) BuildError![]const External {
    var list: std.ArrayList(External) = .empty;
    if (platform == .node) {
        for (node_builtins) |name| {
            try list.append(alloc(), .{ .package = name });
            try list.append(alloc(), .{ .package = try std.fmt.allocPrint(alloc(), "node:{s}", .{name}) });
        }
    }
    return list.items;
}

fn parseResolution(value: ?Json, platform: Platform, mode: Mode) BuildError!Resolution {
    const defaults = defaultConditions(platform, mode);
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
                const flags = jsonString(jsonGet(item, "flags")) orelse "";
                var diag: regex.Diagnostic = .{ .message = "", .offset = 0 };
                const compiled = regex.compile(alloc(), pattern, flags, &diag) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return fail(
                        "invalid RegExp external /{s}/{s}: {s} (at pattern offset {d})",
                        .{ pattern, flags, diag.message, diag.offset },
                    ),
                };
                try externals.append(alloc(), .{ .regex = compiled });
            }
        }
    } else {
        for (try defaultExternals(platform)) |external| {
            try externals.append(alloc(), external);
        }
    }

    var extensions: std.ArrayList([]const u8) = .empty;
    if (jsonGet(value orelse .null, "extensions")) |raw| {
        for (jsonArray(raw)) |item| {
            if (jsonString(item)) |extension| try extensions.append(alloc(), extension);
        }
    }
    var main_fields: std.ArrayList([]const u8) = .empty;
    if (jsonGet(value orelse .null, "mainFields")) |raw| {
        for (jsonArray(raw)) |item| {
            if (jsonString(item)) |field| try main_fields.append(alloc(), field);
        }
    }
    var alias: std.ArrayList(resolver_mod.Alias) = .empty;
    if (jsonGet(value orelse .null, "alias")) |raw| {
        for (jsonArray(raw)) |item| {
            const from = jsonString(jsonGet(item, "from")) orelse continue;
            const to_raw = jsonGet(item, "to");
            try alias.append(alloc(), .{
                .from = from,
                .to = if (to_raw != null and to_raw.? == .string) to_raw.?.string else null,
            });
        }
    }

    // Context set: a string, an array of strings, or absent.
    // The host validates and normalizes to an array; parse
    // both shapes here so the core never silently drops a
    // malformed context.
    var contexts: ?[]const []const u8 = null;
    if (jsonGet(value orelse .null, "context")) |raw| {
        var list: std.ArrayList([]const u8) = .empty;
        const items: []const Json = if (raw == .array) raw.array.items else &.{raw};
        for (items) |item| {
            const context = jsonString(item) orelse
                return fail("context must be a string or an array of strings.", .{});
            if (std.mem.trim(u8, context, " \t\r\n").len == 0) {
                return fail("context names must be non-empty strings.", .{});
            }
            var duplicate = false;
            for (list.items) |existing| {
                if (std.mem.eql(u8, existing, context)) duplicate = true;
            }
            if (!duplicate) try list.append(alloc(), context);
        }
        contexts = list.items;
    }

    return .{
        .conditions = conditions.items,
        .externals = externals.items,
        .contexts = contexts,
        .extensions = if (extensions.items.len > 0) extensions.items else &.{ ".js", ".json", ".node", ".css" },
        .main_fields = if (main_fields.items.len > 0) main_fields.items else defaultMainFields(platform),
        .alias = alias.items,
        .browser_map = platform == .browser,
    };
}

/// Default concurrent-openat cap: half the CPUs (the macOS
/// contention knee measured at 4 on an 8-cpu M1), at least 1.
fn defaultOpenConcurrency() usize {
    const cpus = std.Thread.getCpuCount() catch 1;
    return @max(1, cpus / 2);
}

fn parseConfig(root: Json) BuildError!Config {
    const mode: Mode = if (jsonString(jsonGet(root, "mode"))) |m|
        std.meta.stringToEnum(Mode, m) orelse
            return fail("Invalid mode \"{s}\": expected \"development\" or \"production\".", .{m})
    else
        .production;
    const output = jsonGet(root, "output");
    const output_dir = jsonString(jsonGet(output orelse .null, "dir")) orelse "dist";
    const output_maps = jsonGet(output orelse .null, "sourceMaps");

    var bundles: std.ArrayList(Bundle) = .empty;
    for (jsonArray(jsonGet(root, "bundles"))) |raw| {
        const name = jsonString(jsonGet(raw, "name")) orelse
            return fail("bundle without a name", .{});
        const platform: Platform = if (jsonString(jsonGet(raw, "platform"))) |p|
            std.meta.stringToEnum(Platform, p) orelse
                return fail("bundle \"{s}\": invalid platform \"{s}\": expected \"browser\", \"neutral\", or \"node\" (a Workers bundle is \"node\" with nodejs_compat or \"neutral\" for pure Workers).", .{ name, p })
        else if (std.mem.eql(u8, name, "browser"))
            .browser
        else if (std.mem.eql(u8, name, "node"))
            .node
        else
            .neutral;

        const graph = jsonGet(raw, "graph");
        var environments: std.ArrayList(Environment) = .empty;
        for (jsonArray(jsonGet(graph orelse .null, "environments"))) |env_raw| {
            try environments.append(alloc(), .{
                .name = jsonString(jsonGet(env_raw, "name")) orelse continue,
                .resolution = try parseResolution(env_raw, platform, mode),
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
        try define.put(
            "process.env.NODE_ENV",
            if (mode == .development) "\"development\"" else "\"production\"",
        );
        try define.put(
            "import.meta.env.MODE",
            if (mode == .development) "\"development\"" else "\"production\"",
        );
        try define.put(
            "import.meta.env.DEV",
            if (mode == .development) "true" else "false",
        );
        try define.put(
            "import.meta.env.PROD",
            if (mode == .development) "false" else "true",
        );
        try define.put(
            "import.meta.env",
            if (mode == .development)
                "({ MODE: \"development\", DEV: true, PROD: false })"
            else
                "({ MODE: \"production\", DEV: false, PROD: true })",
        );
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
            else if (mode == .development or platform != .browser)
                .on
            else
                .off;

        try bundles.append(alloc(), .{
            .name = name,
            .platform = platform,
            .entries = entries.items,
            .resolution = try parseResolution(jsonGet(graph orelse .null, "resolution"), platform, mode),
            .environments = environments.items,
            .define = define,
            .out_dir = jsonString(jsonGet(raw, "outDir")) orelse
                try std.fmt.allocPrint(alloc(), "{s}/{s}", .{ output_dir, name }),
            .source_maps = source_maps,
            .minify = jsonBool(jsonGet(raw, "minify"), mode == .production),
            .fingerprint_entries = if (jsonGet(raw, "fingerprintEntries")) |v|
                if (v == .bool)
                    v.bool
                else
                    return fail(
                        "bundle \"{s}\": fingerprintEntries must be a boolean.",
                        .{name},
                    )
            else
                platform == .browser,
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

    var node_path: std.ArrayList([]const u8) = .empty;
    for (jsonArray(jsonGet(root, "nodePath"))) |item| {
        if (jsonString(item)) |entry| try node_path.append(alloc(), entry);
    }

    var tsconfig_paths: ?resolver_mod.TsConfigPaths = null;
    if (jsonGet(root, "tsconfigPaths")) |raw| {
        if (jsonString(jsonGet(raw, "base"))) |base| {
            var patterns: std.ArrayList(resolver_mod.PathMapping) = .empty;
            for (jsonArray(jsonGet(raw, "patterns"))) |item| {
                const pattern = jsonString(jsonGet(item, "pattern")) orelse continue;
                var substitutions: std.ArrayList([]const u8) = .empty;
                for (jsonArray(jsonGet(item, "substitutions"))) |sub| {
                    if (jsonString(sub)) |text| try substitutions.append(alloc(), text);
                }
                if (substitutions.items.len > 0) {
                    try patterns.append(alloc(), .{
                        .pattern = pattern,
                        .substitutions = substitutions.items,
                    });
                }
            }
            tsconfig_paths = .{
                .base = base,
                .base_url = jsonBool(jsonGet(raw, "baseUrl"), false),
                .patterns = patterns.items,
            };
        }
    }

    return .{
        .mode = mode,
        .root = jsonString(jsonGet(root, "root")) orelse "",
        .node_path = node_path.items,
        .client_bundle = jsonString(jsonGet(root, "clientBundle")) orelse "browser",
        .server_bundle = jsonString(jsonGet(root, "serverBundle")) orelse "node",
        .bundles = bundles.items,
        .plugins = plugins.items,
        .treeshake = jsonBool(jsonGet(root, "treeshake"), true),
        .sonda = jsonBool(jsonGet(root, "sonda"), false),
        .watch = jsonBool(jsonGet(root, "watch"), false),
        .es_module_interop = jsonBool(jsonGet(root, "esModuleInterop"), false),
        .tsconfig_paths = tsconfig_paths,
        .cache_dir_listings = jsonBool(jsonGet(root, "internalCacheDirListings"), true),
        .cache_file_loads = jsonBool(jsonGet(root, "internalCacheFileLoads"), true),
        .open_concurrency = if (jsonGet(root, "internalOpenConcurrency")) |v|
            if (v == .integer and v.integer >= 0)
                @min(@as(usize, @intCast(v.integer)), 1024)
            else
                defaultOpenConcurrency()
        else
            defaultOpenConcurrency(),
        .threads = if (jsonGet(root, "threads")) |v|
            if (v == .integer and v.integer > 0) @intCast(v.integer) else 0
        else
            0,
        .plugin_hooks = blk: {
            const hooks = jsonGet(root, "pluginHooks");
            break :blk .{
                .resolve = jsonBool(jsonGet(hooks orelse .null, "resolve"), true),
                .load = jsonBool(jsonGet(hooks orelse .null, "load"), true),
                .transform = jsonBool(jsonGet(hooks orelse .null, "transform"), true),
                .module_side_effects = jsonBool(jsonGet(hooks orelse .null, "moduleSideEffects"), true),
                .transform_client = jsonBool(jsonGet(hooks orelse .null, "transformClientModuleForServerGraph"), false),
                .transform_server_client = jsonBool(jsonGet(hooks orelse .null, "transformServerModuleForClientGraph"), false),
                .transform_server_server = jsonBool(jsonGet(hooks orelse .null, "transformServerModuleForServerGraph"), false),
            };
        },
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

const ImportKind = enum { static, dynamic };

const ImportRef = struct {
    target: usize,
    kind: ImportKind,
    specifier: []const u8,
    bindings: []const Binding = &.{},
    phase: ?[]const u8 = null,
    /// Static import position in the importer, for CSS asset
    /// ordering (DFS import order across erased side-effect
    /// CSS imports and regular JS imports).
    order: usize = 0,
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
    /// Client chunk URL for the target file. `optional`
    /// (the `jundle:client-module-url:` form, e.g. Solid's
    /// `$$moduleUrl` injected on every server copy) expands
    /// to "" when the file has no client copy, instead of
    /// the loud error a real client reference gets.
    client_reference: struct { target: usize, export_name: ?[]const u8, optional: bool },
    server_reference: struct { target: usize, export_name: ?[]const u8 },
    client_entries: usize, // server-entry node
    client_entry_deps: usize,
    client_module_preload: usize,
    /// CSS asset files reachable from this root module
    /// (server entry or client component), DFS import order.
    css_assets: usize,
    /// type: "assets" import: script chunk / preload closure /
    /// styles for the target entry module in its bundle.
    assets_scripts: usize,
    assets_preloads: usize,
    assets_styles: usize,
};

/// A CSS module's asset side: the JS module synthesized for
/// it (empty for plain CSS, scoped class exports for
/// .module.css) is what linking/shaking/chunking see; the
/// stylesheet itself is extracted to a fingerprinted asset
/// in the client bundle (see generateCssAssets). @import
/// deps are graph nodes in the client bundle, inlined into
/// this module's asset in DFS order at generation time.
const CssDep = struct {
    target: usize,
    condition: []const u8,
};
const CssModule = struct {
    /// Final CSS after plugin transforms, before @import
    /// inlining, url() rewriting, and class scoping.
    source: []const u8,
    is_module: bool,
    classes: []const css_mod.Class = &.{},
    deps: []const CssDep = &.{},
    deps_loaded: bool = false,
    /// Fingerprinted asset file name once generated (client
    /// bundle copy only; other copies stay null).
    asset_file: ?[]const u8 = null,
    /// Module keys inlined into the asset (@import closure).
    asset_modules: []const []const u8 = &.{},
};

const Module = struct {
    placeholders: std.AutoHashMap(NodeIndex, Placeholder) = undefined,
    tree: ?*ast.Tree = null,
    source: []const u8 = "",
    imports: []const ImportRef = &.{},
    exports: []const ExportRef = &.{},
    client: bool = false,
    /// In-place "use server" module in the server context:
    /// addressable through the server-functions manifest even
    /// when no client graph imports it (a server component may
    /// pass its actions to a client component as props).
    server: bool = false,
    split_point: bool = false,
    reference_target: ?usize = null,
    server_entry: bool = false,
    /// Asset registrar modules declared by transform hook
    /// results for this module copy (per bundle/graph), in
    /// plugin order, deduped. Core generates the server-entry
    /// asset helper importing registerAssets from each.
    asset_registrars: []const []const u8 = &.{},
    dropped: bool = false,
    /// Converted from CommonJS by the cjs plugin (for interop
    /// diagnostics on missing default exports).
    was_commonjs: bool = false,
    /// JSON/text synthetic module (import attribute type, or a
    /// plugin-declared json/text module type): default export only.
    synthetic_type: ?ModuleType = null,
    /// type: "assets" synthetic module: the entry module in
    /// the target bundle whose assets it describes.
    assets_target: ?usize = null,
    /// CSS asset side, when this module is CSS (moduleType
    /// "css" after plugin transforms). The tree is the
    /// synthesized JS module.
    css: ?*CssModule = null,
    /// Dynamic-import / require specifier literal node -> target node,
    /// recorded at link time so emission can rewrite the literal to
    /// the target chunk's path without re-matching records.
    specifier_nodes: std.AutoHashMap(NodeIndex, usize) = undefined,
    /// Semantic model + module records computed once in
    /// prepareModule (on discovery workers) and reused by
    /// linking, shake analysis, and naming. Invalidated (null)
    /// when a later transform rewrites the tree shape (asset
    /// transform, server registration, reference routing);
    /// link-time literal rewrites and directive stripping do
    /// not invalidate symbols/references.
    semantic: ?parser.semantic.Semantic = null,
    records: ?parser.semantic.module_record.Records = null,
    /// JSX + namespace desugar already ran in prepareModule.
    jsx_done: bool = false,
    /// Partial shake analysis computed in prepareModule;
    /// import-dependent maps filled after linking.
    analysis: ?*Analysis = null,
    /// Link plan computed in prepareModule (discovery workers):
    /// static/dynamic/export groups with resolved targets, so
    /// main-thread linking is node creation + ref assignment
    /// only. Invalidated with semantic/records on tree rewrites.
    link_plan: ?*LinkPlan = null,
    /// Discovery already scanned/enqueued this module's static
    /// targets; linkModule need not rescan/resolve them.
    discovery_scanned: bool = false,
    /// Plugin source maps in application order; each maps that
    /// plugin's output back to its input. Composed into chunk
    /// maps (production) and dev module maps at emit.
    source_maps: []const []const u8 = &.{},
    /// A transform declared this module an HMR boundary
    /// (TransformResult.hot.boundary).
    hot_boundary: bool = false,
    state: enum { empty, building, done } = .empty,
};

/// Tagged owner (PORT.md §10.14): never stringly-typed.
const Owner = union(enum) {
    module: usize,
    /// A merged "use client" chunk group, keyed by the sorted
    /// server-entry signature its members share.
    group: []const u8,
    client_association: usize, // server-entry node index
};

const Node = struct {
    key: []const u8,
    bundle: ?usize,
    env: ?[]const u8,
    file: []const u8,
    /// Import-attribute type variant ("json"/"text"): the same file
    /// imported as JSON and as text is two distinct modules, as in
    /// the proposals (module identity includes attributes).
    variant: ?[]const u8 = null,
    kind: union(enum) {
        module: Module,
        external,
        client_entry: usize,
        server_entry: usize,
    },
    /// Resolved module type remembered on dev placeholder
    /// nodes so on-request loading prepares them correctly.
    module_type: ModuleType = .module,
    dependents_static: std.ArrayList(usize) = .empty,
    dependents_dynamic: std.ArrayList(usize) = .empty,
};

/// Dev: true shallow transform-on-request. devLoad creates
/// entry placeholders only; requesting a module transforms
/// that one module and links its edges to placeholders.
/// Identity is stable per resolved file/graph/context, so
/// discovering a new subpath import never invalidates
/// existing modules; no dependency pre-bundling.
var dev_shallow: bool = false;
var dev_loaded: bool = false;
/// Emitted dev module JSON by id: emit mutates the tree
/// (placeholder/token expansion, type stripping), so each
/// module emits once per dev graph epoch.
var dev_emitted: std.StringHashMap([]const u8) = undefined;
/// Profile-gated dev retention accounting: bytes of emitted
/// module JSON retained in dev_emitted, and bytes/calls of
/// devGraphJson serializations (each retained in the bump
/// arena for the generation's lifetime).
var dev_stat_emitted_bytes: u64 = 0;
var dev_stat_graph_bytes: u64 = 0;
var dev_stat_graph_calls: u64 = 0;
/// Dev graph delta tracking: module indices whose host-facing
/// metadata changed since the last graph serialization, plus
/// how much of the append-only asset/glob/reference lists the
/// host has already been sent. devLoad sends the full graph;
/// every later response sends only the delta. Sending the
/// full graph with every module made retention and host
/// parse/merge work quadratic in graph size (each emitted
/// module retained a full graph copy in dev_emitted).
var dev_dirty: std.AutoHashMap(usize, void) = undefined;
var dev_sent_url_assets: usize = 0;
var dev_sent_glob_dirs: usize = 0;
var dev_sent_references: std.AutoHashMap(u64, u64) = undefined;

fn markDevDirty(index: usize) void {
    if (!dev_shallow) return;
    dev_dirty.put(index, {}) catch {};
}

var nodes: std.ArrayList(Node) = .empty;
var node_by_key: std.StringHashMap(usize) = undefined;
var client_entry_imports: std.AutoHashMap(usize, std.ArrayList(usize)) = undefined;
/// Importer -> client-bundle CSS nodes it imports, for
/// imports erased/routed like client-entry (side-effect CSS
/// from a non-client bundle, and the asset side of a
/// bindings import whose JS copy lives in the importer).
const CssImport = struct { target: usize, order: usize = 0 };
var css_imports: std.AutoHashMap(usize, std.ArrayList(CssImport)) = undefined;
/// Emitted non-CSS asset files from CSS url() references,
/// deduped by resolved source path.
const UrlAsset = struct {
    source_path: []const u8,
    bundle: usize,
    file: []const u8,
    contents: []const u8,
};
var url_assets: std.ArrayList(UrlAsset) = .empty;
/// CSS nodes referenced by url imports: their transformed
/// asset is the url target (no duplicate raw copy), so shake
/// keeps them and generateCssAssets emits them into their
/// bundle even when it is not the client bundle.
var url_css_targets: std.ArrayList(usize) = .empty;
/// Sharded string cache with a thread-local front cache:
/// 128 independently spinlocked maps behind a direct-mapped
/// TLS cache, so repeat lookups on one worker (the common
/// case: sibling imports resolving/loading the same files)
/// take no lock at all, and shard contention is 128-way.
/// Buckets, keys, and values all live in the bump arena
/// until the next build reset; the generation counter
/// invalidates TLS entries across resets.
fn ShardedCache(comptime V: type) type {
    return struct {
        const Self = @This();
        const Shard = struct {
            mutex: spin.RwMutex = .init,
            map: std.StringHashMap(V) = undefined,
        };
        const TlsEntry = struct {
            generation: u64 = 0,
            hash: u64 = 0,
            key: []const u8 = "",
            value: ?V = null,
        };
        shards: [128]Shard = @splat(.{}),
        generation: std.atomic.Value(u64) = .init(1),
        const Adapted = struct { hash: u64, key: []const u8 };
        const AdaptedContext = struct {
            pub fn hash(_: AdaptedContext, adapted: Adapted) u64 {
                return adapted.hash;
            }
            pub fn eql(_: AdaptedContext, adapted: Adapted, key: []const u8) bool {
                return std.mem.eql(u8, adapted.key, key);
            }
        };
        threadlocal var tls: [1024]TlsEntry = @splat(.{});

        fn shardFor(self: *Self, hash: u64) *Shard {
            return &self.shards[@intCast(hash & 127)];
        }
        fn reset(self: *Self) void {
            // Old buckets are in the bump arena, already
            // unmapped by bump.reset(); just overwrite.
            // Presize shards so inserts do not rehash under
            // the exclusive shard lock while other workers
            // spin/yield on it (20k entries / 128 shards).
            _ = self.generation.fetchAdd(1, .release);
            for (&self.shards) |*shard| {
                shard.map = std.StringHashMap(V).init(alloc());
                shard.map.ensureTotalCapacity(256) catch {};
            }
        }
        fn tlsGet(self: *Self, key: []const u8, hash: u64) ?V {
            const generation = self.generation.load(.acquire);
            const home = @as(usize, @intCast(hash & (tls.len - 1)));
            for (0..4) |probe| {
                const entry = &tls[(home + probe) & (tls.len - 1)];
                if (entry.generation != generation) return null;
                if (entry.hash == hash and std.mem.eql(u8, entry.key, key)) {
                    return entry.value;
                }
            }
            return null;
        }
        fn tlsPut(self: *Self, key: []const u8, hash: u64, value: V) void {
            const generation = self.generation.load(.acquire);
            const home = @as(usize, @intCast(hash & (tls.len - 1)));
            for (0..4) |probe| {
                const entry = &tls[(home + probe) & (tls.len - 1)];
                if (entry.generation != generation or
                    (entry.hash == hash and std.mem.eql(u8, entry.key, key)))
                {
                    entry.* = .{
                        .generation = generation,
                        .hash = hash,
                        .key = key,
                        .value = value,
                    };
                    return;
                }
            }
            tls[home] = .{
                .generation = generation,
                .hash = hash,
                .key = key,
                .value = value,
            };
        }
        fn get(self: *Self, key: []const u8) ?V {
            const hash = std.hash.Wyhash.hash(0, key);
            if (self.tlsGet(key, hash)) |value| return value;
            const shard = self.shardFor(hash);
            shard.mutex.lockRead();
            const entry = shard.map.getEntryAdapted(Adapted{ .hash = hash, .key = key }, AdaptedContext{});
            const value = if (entry) |e| e.value_ptr.* else null;
            const stored_key = if (entry) |e| e.key_ptr.* else key;
            shard.mutex.unlockRead();
            if (value) |found| self.tlsPut(stored_key, hash, found);
            return value;
        }
        /// Insert if absent; returns the stored value (an
        /// existing entry wins a race).
        fn putIfAbsent(self: *Self, key: []const u8, value: V) V {
            const hash = std.hash.Wyhash.hash(0, key);
            if (self.tlsGet(key, hash)) |existing| return existing;
            const shard = self.shardFor(hash);
            shard.mutex.lock();
            const entry = shard.map.getOrPutAdapted(Adapted{ .hash = hash, .key = key }, AdaptedContext{}) catch {
                shard.mutex.unlock();
                return value;
            };
            if (!entry.found_existing) {
                entry.key_ptr.* = key;
                entry.value_ptr.* = value;
            }
            const stored = entry.value_ptr.*;
            const stored_key = entry.key_ptr.*;
            shard.mutex.unlock();
            self.tlsPut(stored_key, hash, stored);
            return stored;
        }
        /// Insert if absent; false only on allocation failure.
        fn putFirst(self: *Self, key: []const u8, value: V) bool {
            const hash = std.hash.Wyhash.hash(0, key);
            const shard = self.shardFor(hash);
            shard.mutex.lock();
            defer shard.mutex.unlock();
            const entry = shard.map.getOrPutAdapted(Adapted{ .hash = hash, .key = key }, AdaptedContext{}) catch return false;
            if (!entry.found_existing) {
                entry.key_ptr.* = key;
                entry.value_ptr.* = value;
            }
            self.tlsPut(entry.key_ptr.*, hash, entry.value_ptr.*);
            return true;
        }
        fn remove(self: *Self, key: []const u8) ?V {
            const hash = std.hash.Wyhash.hash(0, key);
            const generation = self.generation.load(.acquire);
            const home = @as(usize, @intCast(hash & (tls.len - 1)));
            for (0..4) |probe| {
                const entry = &tls[(home + probe) & (tls.len - 1)];
                if (entry.generation == generation and entry.hash == hash and
                    std.mem.eql(u8, entry.key, key))
                {
                    entry.generation = 0;
                    entry.value = null;
                }
            }
            const shard = self.shardFor(hash);
            shard.mutex.lock();
            defer shard.mutex.unlock();
            const entry = shard.map.fetchRemoveAdapted(Adapted{ .hash = hash, .key = key }, AdaptedContext{}) orelse return null;
            return entry.value;
        }
    };
}

var load_cache: ShardedCache([]const u8) = .{};
var resolve_cache: ShardedCache(Resolved) = .{};
var module_resolver: resolver_mod.Resolver = undefined;

fn keyOf(bundle: ?usize, env: ?[]const u8, file: []const u8) BuildError![]const u8 {
    return keyOfVariant(bundle, env, file, null);
}

/// Exact-size key concat: allocPrint format parsing per
/// node creation / discovery enqueue was serial main-thread
/// (and worker) work at 20k modules.
fn keyOfVariant(
    bundle: ?usize,
    env: ?[]const u8,
    file: []const u8,
    variant: ?[]const u8,
) BuildError![]const u8 {
    const parts = [_][]const u8{
        if (bundle) |b| config.bundles[b].name else "external",
        if (bundle != null and env != null) ":" else "",
        if (bundle != null) (env orelse "") else "",
        if (bundle != null) "::" else ":",
        file,
        if (bundle != null and variant != null) "?type=" else "",
        if (bundle != null) (variant orelse "") else "",
    };
    var total: usize = 0;
    for (parts) |part| total += part.len;
    const out = try alloc().alloc(u8, total);
    var at: usize = 0;
    for (parts) |part| {
        @memcpy(out[at .. at + part.len], part);
        at += part.len;
    }
    return out;
}

const ParsedKey = struct { bundle: ?usize, env: ?[]const u8, file: []const u8, external: bool, variant: ?[]const u8 = null };

fn parseKey(specifier: []const u8) ?ParsedKey {
    if (std.mem.startsWith(u8, specifier, "external:")) {
        const file = specifier["external:".len..];
        if (file.len == 0) return null;
        return .{ .bundle = null, .env = null, .file = file, .external = true };
    }
    const sep = std.mem.indexOf(u8, specifier, "::") orelse return null;
    const head = specifier[0..sep];
    var file = specifier[sep + 2 ..];
    var variant: ?[]const u8 = null;
    if (std.mem.indexOf(u8, file, "?type=")) |q| {
        const value = file[q + "?type=".len ..];
        if (std.mem.eql(u8, value, "json") or std.mem.eql(u8, value, "text") or
            std.mem.eql(u8, value, "empty"))
        {
            variant = value;
            file = file[0..q];
        }
    }
    if (head.len == 0 or file.len == 0) return null;
    if (std.mem.indexOfScalar(u8, head, '/') != null) return null;
    if (std.mem.indexOfScalar(u8, head, ':')) |colon| {
        const bundle_name = head[0..colon];
        const env = head[colon + 1 ..];
        if (bundle_name.len == 0 or env.len == 0) return null;
        if (std.mem.indexOfScalar(u8, env, ':') != null) return null;
        return .{ .bundle = bundleIndex(bundle_name) orelse return null, .env = env, .file = file, .external = false, .variant = variant };
    }
    return .{ .bundle = bundleIndex(head) orelse return null, .env = null, .file = file, .external = false, .variant = variant };
}

fn getOrCreateNode(bundle: ?usize, env: ?[]const u8, file: []const u8) BuildError!usize {
    return getOrCreateNodeVariant(bundle, env, file, null);
}

/// Node index for an identity, looked up with a stack-built
/// key: the common case (existing node, 25k+ lookups on the
/// main thread) allocates nothing. Null when absent or the
/// key does not fit the buffer (caller falls back to alloc).
fn nodeIndexFor(
    bundle: ?usize,
    env: ?[]const u8,
    file: []const u8,
    variant: ?[]const u8,
) ?usize {
    var buf: [1024]u8 = undefined;
    // Manual concat, matching keyOfVariant: bufPrint format
    // parsing per existing-node lookup was main-thread work.
    const parts = [_][]const u8{
        if (bundle) |b| config.bundles[b].name else "external",
        if (bundle != null and env != null) ":" else "",
        if (bundle != null) (env orelse "") else "",
        if (bundle != null) "::" else ":",
        file,
        if (bundle != null and variant != null) "?type=" else "",
        if (bundle != null) (variant orelse "") else "",
    };
    var total: usize = 0;
    for (parts) |part| total += part.len;
    if (total > buf.len) return null;
    var at: usize = 0;
    for (parts) |part| {
        @memcpy(buf[at .. at + part.len], part);
        at += part.len;
    }
    return node_by_key.get(buf[0..total]);
}

fn getOrCreateNodeVariant(
    bundle: ?usize,
    env: ?[]const u8,
    file: []const u8,
    variant: ?[]const u8,
) BuildError!usize {
    if (nodeIndexFor(bundle, env, file, variant)) |index| return index;
    const key = try keyOfVariant(bundle, env, file, variant);
    if (node_by_key.get(key)) |index| return index;
    const index = nodes.items.len;
    try nodes.append(alloc(), .{
        .key = key,
        .bundle = bundle,
        .env = env,
        .file = file,
        .variant = variant,
        .kind = if (bundle == null) .external else .{ .module = .{
            .placeholders = std.AutoHashMap(NodeIndex, Placeholder).init(alloc()),
            .specifier_nodes = std.AutoHashMap(NodeIndex, usize).init(alloc()),
        } },
    });
    try node_by_key.put(key, index);
    markDevDirty(index);
    return index;
}

fn modulePtr(index: usize) ?*Module {
    if (nodes.items[index].kind != .module) return null;
    return &nodes.items[index].kind.module;
}

/// Follow bare reference chains with a cycle guard (PORT.md §10.3).
fn followReference(index: usize) usize {
    // Fast path: modules/externals (the overwhelming majority of
    // calls) return without allocating a seen-set hash map.
    // Reference chains are bounded by node count, which doubles
    // as the cycle guard.
    var current = index;
    for (0..nodes.items.len) |_| {
        switch (nodes.items[current].kind) {
            .client_entry, .server_entry => |target| {
                if (target >= nodes.items.len) return current;
                current = target;
            },
            else => return current,
        }
    }
    return current;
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
    markDevDirty(index);
}

/// resolveExport per PORT.md §1, with seen-set cycle protection and
/// the resolution chain (every hop is a live export for shaking).
const ResolvedExport = struct {
    node: usize,
    ref: ExportRef,
    chain: []const Hop,
    const Hop = struct { node: usize, name: []const u8 };
};

/// Per-module export name index, built once before assign_names
/// (after manifest generation, when exports are final). Without
/// it, resolveExport linearly scans a barrel module's exports
/// per import: 9k icon exports x 10k importers is quadratic and
/// dominated assign_names on the react-10000 bench.
const ExportIndex = struct {
    by_name: std.StringHashMap(usize),
    stars: []const usize,
};
var export_indexes: []?ExportIndex = &.{};

fn buildExportIndexes() BuildError!void {
    if (export_indexes.len < nodes.items.len) {
        const grown = try alloc().alloc(?ExportIndex, nodes.items.len);
        @memset(grown, null);
        @memcpy(grown[0..export_indexes.len], export_indexes);
        export_indexes = grown;
    }
    const Ctx = struct {
        fn run(_: @This(), index: usize) BuildError!void {
            if (export_indexes[index] != null) return;
            const module = modulePtr(index) orelse return;
            if (module.exports.len < 8) return;
            var by_name = std.StringHashMap(usize).init(alloc());
            try by_name.ensureTotalCapacity(@intCast(@min(module.exports.len, 1 << 20)));
            var stars: std.ArrayList(usize) = .empty;
            for (module.exports, 0..) |ref, ref_index| {
                if (ref.type_only) continue;
                if (ref.kind == .star) try stars.append(alloc(), ref_index);
                const name = ref.name orelse continue;
                if (!by_name.contains(name)) by_name.putAssumeCapacity(name, ref_index);
            }
            export_indexes[index] = .{ .by_name = by_name, .stars = stars.items };
        }
    };
    try parallelFor(nodes.items.len, Ctx{}, Ctx.run);
}

fn resolveExport(index: usize, name: []const u8) BuildError!?ResolvedExport {
    // Seen set is the current resolution path (branch clones
    // in the old hashmap version): a backtracked stack list,
    // no per-call hashmap or key formatting. Paths are short;
    // linear scan beats hashing long module keys.
    var seen: std.ArrayList(ResolvedExport.Hop) = .empty;
    return resolveExportInner(index, name, &seen, &.{});
}

fn resolveExportInner(
    index: usize,
    name: []const u8,
    seen: *std.ArrayList(ResolvedExport.Hop),
    chain: []const ResolvedExport.Hop,
) BuildError!?ResolvedExport {
    for (seen.items) |hop| {
        if (hop.node == index and std.mem.eql(u8, hop.name, name)) return null;
    }
    const seen_len = seen.items.len;
    defer seen.shrinkRetainingCapacity(seen_len);
    try seen.append(alloc(), .{ .node = index, .name = name });
    var hops: std.ArrayList(ResolvedExport.Hop) = .empty;
    for (chain) |hop| try hops.append(alloc(), hop);
    try hops.append(alloc(), .{ .node = index, .name = name });

    const module = modulePtr(index) orelse return null;
    const export_index: ?ExportIndex = if (index < export_indexes.len)
        export_indexes[index]
    else
        null;
    var candidate_buf: [1]usize = undefined;
    const candidates: ?[]const usize = if (export_index) |ei|
        if (ei.by_name.get(name)) |ref_index| blk: {
            candidate_buf[0] = ref_index;
            break :blk candidate_buf[0..1];
        } else &.{}
    else
        null;
    const export_count = if (candidates) |c| c.len else module.exports.len;
    for (0..export_count) |candidate_pos| {
        const ref = module.exports[if (candidates) |c| c[candidate_pos] else candidate_pos];
        if (ref.type_only) continue;
        if (ref.name == null or !std.mem.eql(u8, ref.name.?, name)) continue;
        if (ref.kind == .re_export and ref.from != null and ref.from_name != null) {
            const target = followReference(ref.from.?);
            if (nodes.items[target].kind == .external) {
                return .{ .node = target, .ref = ref, .chain = hops.items };
            }
            return resolveExportInner(target, ref.from_name.?, seen, hops.items);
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
                    return resolveExportInner(target, binding.imported, seen, hops.items);
                }
            }
        }
        return .{ .node = index, .ref = ref, .chain = hops.items };
    }
    if (!std.mem.eql(u8, name, "default")) {
        var external_fallback: ?ResolvedExport = null;
        const star_count = if (export_index) |ei| ei.stars.len else module.exports.len;
        for (0..star_count) |star_pos| {
            const ref = module.exports[if (export_index) |ei| ei.stars[star_pos] else star_pos];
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
            if (try resolveExportInner(target, name, seen, hops.items)) |found| {
                return found;
            }
        }
        if (external_fallback) |fallback| return fallback;
    }
    // Browser-map `false` empty module: every named export
    // resolves to its undefined binding, like reading a
    // property of webpack's `module.exports = {}`. The
    // namespace still lists only `default` (exportNamesOf
    // reads the real exports).
    if (module.synthetic_type == .empty and
        !std.mem.eql(u8, name, "default"))
    {
        return .{
            .node = index,
            .ref = .{
                .kind = .named,
                .name = name,
                .local = "__jundle_empty_undefined",
            },
            .chain = hops.items,
        };
    }
    return null;
}

/// A default import (or re-export) from a CommonJS module with
/// no default export is an error unless esModuleInterop
/// synthesized one. Checked before shaking/chunking, which would
/// otherwise drop or mislink it (cross-chunk emission emitted
/// imports of the non-existent default). Other missing
/// exports fail loudly in validateNamedExports (Jacob
/// decision): no synthesized undefined exports, in dev or
/// production.
fn validateDefaultInterop() BuildError!void {
    if (config.es_module_interop) return;
    const Ctx = struct {
        fn run(_: @This(), index: usize) BuildError!void {
            try validateDefaultInteropFor(index);
        }
    };
    try parallelFor(nodes.items.len, Ctx{}, Ctx.run);
}

fn validateDefaultInteropFor(index: usize) BuildError!void {
    {
        const module = modulePtr(index) orelse return;
        if (module.tree == null) return;
        for (module.imports) |ref| {
            if (ref.kind != .static) continue;
            // Only a default binding can fail: check before the
            // CJS probe (a resolveExport) so hub imports pay it
            // once per default importer, not per import ref.
            var default_local: ?[]const u8 = null;
            for (ref.bindings) |binding| {
                if (binding.type_only) continue;
                if (std.mem.eql(u8, binding.imported, "default")) {
                    default_local = binding.local;
                    break;
                }
            }
            const local = default_local orelse continue;
            const target = followReference(ref.target);
            if (!isCommonjsWithoutDefault(target)) continue;
            return missingDefaultError(index, target, local);
        }
        for (module.exports) |ref| {
            if (ref.type_only or ref.kind != .re_export) continue;
            if (ref.from_name == null or
                !std.mem.eql(u8, ref.from_name.?, "default")) continue;
            const from = ref.from orelse continue;
            const target = followReference(from);
            if (!isCommonjsWithoutDefault(target)) continue;
            return missingDefaultError(index, target, null);
        }
    }
}

/// JSON/text synthetic modules export only `default` (both
/// proposals). Named imports/re-exports from them are errors,
/// checked before shaking so the diagnostic names the import.
fn validateSyntheticExports() BuildError!void {
    const Ctx = struct {
        fn run(_: @This(), index: usize) BuildError!void {
            try validateSyntheticExportsFor(index);
        }
    };
    try parallelFor(nodes.items.len, Ctx{}, Ctx.run);
}

fn validateSyntheticExportsFor(index: usize) BuildError!void {
    {
        const module = modulePtr(index) orelse return;
        if (module.tree == null) return;
        for (module.imports) |ref| {
            if (ref.kind != .static) continue;
            const target = followReference(ref.target);
            // CSS modules have no default export; plain CSS
            // has no exports at all. Named imports must name
            // a defined class.
            if (modulePtr(target)) |target_module| {
                if (target_module.css) |css| {
                    for (ref.bindings) |binding| {
                        if (binding.type_only) continue;
                        if (std.mem.eql(u8, binding.imported, "*")) continue;
                        var known = false;
                        for (css.classes) |class| {
                            if (std.mem.eql(u8, class.name, binding.imported)) known = true;
                        }
                        if (!known) {
                            const span = importBindingSpan(module, binding.local) orelse
                                ast.Span{ .start = 0, .end = 0 };
                            return failAt(
                                nodes.items[index].file,
                                module.source,
                                span,
                                "Cannot resolve export \"{s}\" of {s} imported by {s}: " ++
                                    "{s}.",
                                .{
                                    binding.imported,
                                    nodes.items[target].key,
                                    nodes.items[index].key,
                                    if (std.mem.eql(u8, binding.imported, "default"))
                                        "CSS modules have no default export; import the class names or the namespace"
                                    else if (css.is_module)
                                        "the CSS module defines no such class"
                                    else
                                        "plain CSS has no exports; use a side-effect import",
                                },
                            );
                        }
                    }
                    continue;
                }
            }
            const synthetic = syntheticTypeOf(target) orelse continue;
            // Empty modules accept any named import (undefined).
            if (synthetic == .empty) continue;
            for (ref.bindings) |binding| {
                if (binding.type_only) continue;
                if (std.mem.eql(u8, binding.imported, "default") or
                    std.mem.eql(u8, binding.imported, "*")) continue;
                const span = importBindingSpan(module, binding.local) orelse
                    ast.Span{ .start = 0, .end = 0 };
                return failAt(
                    nodes.items[index].file,
                    module.source,
                    span,
                    "Cannot resolve export \"{s}\" of {s} imported by {s}: " ++
                        "{s} modules have only a default export ({s}). " ++
                        "Import the default and read the property from it.",
                    .{
                        binding.imported,
                        nodes.items[target].key,
                        nodes.items[index].key,
                        @tagName(synthetic),
                        syntheticDescription(synthetic),
                    },
                );
            }
        }
        for (module.exports) |ref| {
            if (ref.type_only or ref.kind != .re_export) continue;
            const from_name = ref.from_name orelse continue;
            if (std.mem.eql(u8, from_name, "default")) continue;
            const from = ref.from orelse continue;
            const target = followReference(from);
            const synthetic = syntheticTypeOf(target) orelse continue;
            if (synthetic == .empty) continue;
            const span = importBindingSpan(module, null) orelse
                ast.Span{ .start = 0, .end = 0 };
            return failAt(
                nodes.items[index].file,
                module.source,
                span,
                "Cannot resolve export \"{s}\" of {s} re-exported by {s}: " ++
                    "{s} modules have only a default export ({s}). " ++
                    "Re-export the default instead.",
                .{
                    from_name,
                    nodes.items[target].key,
                    nodes.items[index].key,
                    @tagName(synthetic),
                    syntheticDescription(synthetic),
                },
            );
        }
    }
}

/// Missing named exports fail loudly (Jacob decision), in
/// production pre-shake and on dev module emit: static import
/// bindings and named re-exports must resolve. Type-only and
/// namespace bindings and external targets are skipped; the
/// browser-map `false` empty module resolves every named
/// export to undefined (resolveExportInner); CJS missing
/// default keeps the esModuleInterop diagnostic (checked
/// first in production).
fn validateNamedExports() BuildError!void {
    const Ctx = struct {
        fn run(_: @This(), index: usize) BuildError!void {
            try validateNamedExportsFor(index);
        }
    };
    try parallelFor(nodes.items.len, Ctx{}, Ctx.run);
}

fn validateNamedExportsFor(index: usize) BuildError!void {
    const module = modulePtr(index) orelse return;
    if (module.tree == null) return;
    for (module.imports) |ref| {
        if (ref.kind != .static) continue;
        const target = followReference(ref.target);
        if (nodes.items[target].kind == .external) continue;
        for (ref.bindings) |binding| {
            if (binding.type_only) continue;
            if (std.mem.eql(u8, binding.imported, "*")) continue;
            if (try resolveExport(target, binding.imported) != null) continue;
            const span = importBindingSpan(module, binding.local) orelse
                ast.Span{ .start = 0, .end = 0 };
            return failAt(
                nodes.items[index].file,
                module.source,
                span,
                "Cannot resolve export \"{s}\" of {s} imported by {s}",
                .{ binding.imported, nodes.items[target].key, nodes.items[index].key },
            );
        }
    }
    for (module.exports) |ref| {
        if (ref.type_only or ref.kind != .re_export) continue;
        const from_name = ref.from_name orelse continue;
        const from = ref.from orelse continue;
        const target = followReference(from);
        if (nodes.items[target].kind == .external) continue;
        if (try resolveExport(target, from_name) != null) continue;
        const span = importBindingSpan(module, null) orelse
            ast.Span{ .start = 0, .end = 0 };
        return failAt(
            nodes.items[index].file,
            module.source,
            span,
            "Cannot resolve export \"{s}\" of {s} re-exported by {s}",
            .{ from_name, nodes.items[target].key, nodes.items[index].key },
        );
    }
}

fn syntheticDescription(synthetic: ModuleType) []const u8 {
    return switch (synthetic) {
        .json => "the parsed JSON value",
        .url => "the asset URL",
        .assets => "the entry assets object",
        else => "the file contents as a string",
    };
}

fn syntheticTypeOf(target: usize) ?ModuleType {
    if (nodes.items[target].kind == .external) return null;
    const module = modulePtr(target) orelse return null;
    return module.synthetic_type;
}

fn isCommonjsWithoutDefault(target: usize) bool {
    if (nodes.items[target].kind == .external) return false;
    const module = modulePtr(target) orelse return false;
    if (!module.was_commonjs) return false;
    const resolved = resolveExport(target, "default") catch return false;
    return resolved == null;
}

fn missingDefaultError(importer: usize, target: usize, local: ?[]const u8) BuildError {
    const module = modulePtr(importer).?;
    const span = importBindingSpan(module, local) orelse ast.Span{ .start = 0, .end = 0 };
    return failAt(
        nodes.items[importer].file,
        module.source,
        span,
        "Cannot resolve export \"default\" of {s} imported by {s}: " ++
            "\"{s}\" is a CommonJS module with no default export, and " ++
            "esModuleInterop is not enabled. Set \"esModuleInterop\": true in " ++
            "tsconfig.json compilerOptions to import module.exports as the " ++
            "default, or use a named import.",
        .{ nodes.items[target].key, nodes.items[importer].key, nodes.items[target].file },
    );
}

/// Span of the import specifier binding `local` (for diagnostics),
/// or of the first re-export declaration when local is null.
fn importBindingSpan(module: *Module, local: ?[]const u8) ?ast.Span {
    const tree = module.tree orelse return null;
    for (bodyOf(tree)) |stmt| {
        switch (tree.data(stmt)) {
            .import_declaration => |decl| {
                if (local == null) continue;
                for (tree.extra(decl.specifiers)) |spec_node| {
                    const spec_local: NodeIndex = switch (tree.data(spec_node)) {
                        inline .import_specifier, .import_default_specifier, .import_namespace_specifier => |spec| spec.local,
                        else => continue,
                    };
                    if (std.mem.eql(u8, nodeName(tree, spec_local), local.?)) {
                        return tree.span(spec_node);
                    }
                }
            },
            .export_named_declaration => |decl| {
                if (local == null and decl.source != .null) return tree.span(stmt);
            },
            else => {},
        }
    }
    return null;
}

// ---------------------------------------------------------------------
// Host bindings
// ---------------------------------------------------------------------

/// Native file load (root-relative path), cached. This is the
/// fast path, attempted before plugin load hooks; a miss here
/// falls back to hooks at the call site. Safe to call from
/// discovery workers: the cache map is sharded/spinlocked and
/// the read itself happens outside the lock, so
/// reads proceed in parallel; racing readers of one file both
/// read and the first stored copy wins.
fn hostLoad(path: []const u8) BuildError!?[]const u8 {
    if (config.cache_file_loads) {
        if (load_cache.get(path)) |cached| return cached;
    }
    // No lock across the read: a striped single-flight lock
    // here serialized unrelated files sharing a stripe for
    // the whole open/read/close (64 stripes, 20k files, 8
    // workers -- open measured 111-161us/call regardless of
    // thread count). Racing readers of one file both read;
    // putIfAbsent keeps the first stored copy, so identity
    // is stable and duplicates are rare (same file in
    // several bundles/environments discovered concurrently).
    const source = host.loadFile(alloc(), config.root, path) orelse {
        if (host.takeError()) |message| return fail("{s}", .{message});
        return null;
    };
    if (!config.cache_file_loads) return source;
    return load_cache.putIfAbsent(path, source);
}

/// Plugin hooks may be async on the host; the core blocks on the
/// response frame. A hook throw/rejection arrives as an 'e' frame
/// and becomes a build error with the host's detailed message.
fn hostPlugin(hook: []const u8, payload: []const u8) BuildError!?[]const u8 {
    const present = if (std.mem.eql(u8, hook, "resolve"))
        config.plugin_hooks.resolve
    else if (std.mem.eql(u8, hook, "load"))
        config.plugin_hooks.load
    else if (std.mem.eql(u8, hook, "transform"))
        config.plugin_hooks.transform
    else if (std.mem.eql(u8, hook, "moduleSideEffects"))
        config.plugin_hooks.module_side_effects
    else
        true;
    if (!present) return null;
    const result = host.runPluginHooks(alloc(), hook, payload);
    if (host.takeError()) |message| return fail("{s}", .{message});
    return result;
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
    // Append unescaped runs as slices: source-map JSON escapes
    // ~22MB (mappings + sourcesContent) per build, and the old
    // byte-at-a-time append dominated emit's serial tail.
    try writer.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const escaped: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (escaped == null and c >= 0x20) continue;
        if (i > start) try writer.writeAll(s[start..i]);
        if (escaped) |text| {
            try writer.writeAll(text);
        } else {
            try writer.print("\\u{x:0>4}", .{c});
        }
        start = i + 1;
    }
    if (s.len > start) try writer.writeAll(s[start..]);
    try writer.writeByte('"');
}

fn jsonStringLiteral(s: []const u8) BuildError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try jsonEscape(bufWriter(&out), s);
    return out.items;
}

const ModuleType = enum { module, commonjs, json, wasm, addon, text, css, external, empty, url, assets, unknown };

const Resolved = struct {
    external: bool,
    id: []const u8,
    module_type: ModuleType,
    /// Resolved by a plugin hook: a plugin-declared json/text
    /// module type is explicit typing, unlike a bare .json file.
    from_plugin: bool = false,
};

/// Synthetic-module variant for a resolved module: a
/// plugin-declared json/text type and an import attribute
/// type are the same variant; a browser-map `false` empty
/// module is its own variant (distinct from the real file,
/// and it wins over a type attribute: there is no content).
fn variantFor(module_type: ModuleType, type_attr: ?[]const u8) ?[]const u8 {
    if (module_type == .empty) return "empty";
    return type_attr orelse switch (module_type) {
        .json => "json",
        .text => "text",
        else => null,
    };
}

/// Import attributes jundle understands: `env` (per-import
/// environment) and `type` ("json" / "text", per the TC39 JSON
/// modules and import-text proposals). Unknown attribute keys are
/// ignored, matching import-attributes host behavior; an unknown
/// `type` value is an error (see validateTypeAttr).
const ImportAttrs = struct {
    env: ?[]const u8 = null,
    type_: ?[]const u8 = null,
    type_span: ast.Span = .{ .start = 0, .end = 0 },
    /// `bundle` attribute: with type "url" / "assets", naming
    /// the bundle the asset / entry is emitted into (and
    /// whose URLs the import evaluates to). Defaults to the
    /// client bundle.
    bundle: ?[]const u8 = null,
    bundle_span: ast.Span = .{ .start = 0, .end = 0 },
};

/// Type attribute as passed to loadAndTransform / variant
/// derivation: url/assets imports encode their target
/// bundle ("url:browser" / "assets:browser") so module
/// identity includes it.
fn effectiveTypeAttr(attrs: ImportAttrs) ?[]const u8 {
    if (attrs.type_) |type_value| {
        if (std.mem.eql(u8, type_value, "url") or
            std.mem.eql(u8, type_value, "assets"))
        {
            return std.fmt.allocPrint(
                alloc(),
                "{s}:{s}",
                .{ type_value, attrs.bundle orelse config.client_bundle },
            ) catch type_value;
        }
    }
    return attrs.type_;
}

/// Precomputed linking work for one module, built in
/// prepareModule on discovery workers: import/export groups,
/// bindings, attributes, and resolved targets. Main-thread
/// linking then only creates/loads target nodes and assigns
/// refs/exports -- the records grouping, binding extraction,
/// and specifier resolution no longer serialize on the DFS.
/// `resolved` is null when speculative resolution failed or
/// was skipped (plugin resolve hooks, graph-id specifiers);
/// linking then resolves itself and reproduces any error in
/// sequential order.
const LinkStatic = struct {
    stmt: NodeIndex,
    spec: []const u8,
    bindings: []const Binding,
    all_type_only: bool,
    attrs: ImportAttrs,
    phase: ?[]const u8,
    source_span: ast.Span,
    resolved: ?Resolved = null,
    /// Target graph key pre-interned into the tree on the
    /// discovery worker, so main-thread linking rewrites the
    /// specifier literal with a plain setData instead of a
    /// hash-map intern per import.
    target_key: ?ast.String = null,
};
const LinkDynamic = struct {
    node: NodeIndex,
    kind: ImportKind,
    spec: []const u8,
    attrs: ImportAttrs,
    /// False when dynamicImportAttrs failed during planning;
    /// linking recomputes it to report the error in order.
    attrs_valid: bool = true,
    phase: ?[]const u8,
    resolved: ?Resolved = null,
    target_key: ?ast.String = null,
};
const LinkExport = struct {
    ref: ExportRef,
    decl_stmt: ?NodeIndex,
    attrs: ImportAttrs,
    record_node: NodeIndex,
    resolved: ?Resolved = null,
    target_key: ?ast.String = null,
};
const LinkPlan = struct {
    statics: []const LinkStatic,
    dynamics: []const LinkDynamic,
    exports: []const LinkExport,
};

/// Plugin virtual id: `\0`-prefixed or scheme (`virtual:thing`).
/// Bare virtual names are indistinguishable from root-relative
/// paths here; the host tracks those and load hooks see them
/// verbatim either way.
fn isVirtualId(id: []const u8) bool {
    if (id.len > 0 and id[0] == 0) return true;
    if (id.len == 0 or !std.ascii.isAlphabetic(id[0])) return false;
    for (id[1..]) |c| {
        if (c == ':') return true;
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '.' and c != '-') {
            return false;
        }
    }
    return false;
}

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
            .regex => |*compiled| {
                if (compiled.matches(spec)) return true;
            },
        }
    }
    return false;
}

/// Apply alias rewrites to a specifier (exact `$` match
/// wins over prefix, mirroring the resolver), for external
/// matching: an import aliased into an external package is
/// external under its aliased name. Null when no alias
/// applies or the target is a path/false.
fn aliasedSpecifier(resolution: Resolution, spec: []const u8) BuildError!?[]const u8 {
    var current = spec;
    var hops: usize = 0;
    while (hops < 8) : (hops += 1) {
        var rewritten: ?[]const u8 = null;
        for ([_]bool{ true, false }) |exact_pass| {
            for (resolution.alias) |alias| {
                const exact = std.mem.endsWith(u8, alias.from, "$");
                if (exact != exact_pass) continue;
                const from = if (exact) alias.from[0 .. alias.from.len - 1] else alias.from;
                const matched = if (exact)
                    std.mem.eql(u8, current, from)
                else
                    std.mem.eql(u8, current, from) or
                        (current.len > from.len and
                            std.mem.startsWith(u8, current, from) and
                            current[from.len] == '/');
                if (!matched) continue;
                const to = alias.to orelse return null;
                rewritten = try std.fmt.allocPrint(
                    alloc(),
                    "{s}{s}",
                    .{ to, current[from.len..] },
                );
                break;
            }
            if (rewritten != null) break;
        }
        const next = rewritten orelse
            return if (hops == 0) null else current;
        if (std.mem.startsWith(u8, next, "./") or
            std.mem.startsWith(u8, next, "../") or
            std.mem.startsWith(u8, next, "/")) return null;
        current = next;
    }
    return current;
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
/// resolve hooks, native resolver (src/resolver.zig).
fn resolveSpecifier(
    bundle: usize,
    env: ?[]const u8,
    spec: []const u8,
    importer: []const u8,
    attrs: ImportAttrs,
) BuildError!Resolved {
    // Without plugin resolve hooks resolution is pure within a
    // build; cache it (discovery workers + sequential DFS share
    // results in a sharded cache; resolution itself runs
    // concurrently on discovery workers).
    // Externals/manifests depend only on the specifier and the
    // native resolver only on the importer's directory, so the
    // key uses the importer directory: every file in a directory
    // importing `react` shares one entry. Importers whose final
    // segment is not a file name (`.`, `..`, empty) keep the
    // full importer in the key; the marker byte keeps the two
    // forms from colliding. Failures are not cached, so error
    // diagnostics still name the exact importer.
    if (config.plugin_hooks.resolve) {
        profile.count(.resolve_cache_bypass);
        return resolveSpecifierUncached(bundle, env, spec, importer, attrs);
    }
    const importer_base = std.fs.path.basename(importer);
    const by_directory = importer_base.len > 0 and
        !std.mem.eql(u8, importer_base, ".") and
        !std.mem.eql(u8, importer_base, "..") and
        !(importer.len >= 2 and importer[1] == ':') and
        std.mem.indexOf(u8, importer, "://") == null;
    // Exact-size key concat: allocPrint format parsing per
    // resolve was measurable at 20k+ unique specifiers.
    // Stack buffer on hits; duped only before insert.
    var stack_buf: [1024]u8 = undefined;
    const key = blk: {
        var bundle_buf: [20]u8 = undefined;
        const bundle_text = std.fmt.bufPrint(&bundle_buf, "{d}", .{bundle}) catch unreachable;
        const parts = [_][]const u8{
            bundle_text,
            "\x00",
            env orelse "",
            "\x00",
            spec,
            "\x00",
            if (by_directory) "\x02" else "\x01",
            if (by_directory)
                std.fs.path.dirname(importer) orelse ""
            else
                importer,
            "\x00",
            attrs.type_ orelse "",
            "\x00",
            attrs.bundle orelse "",
            "\x00",
            attrs.env orelse "",
        };
        var total: usize = 0;
        for (parts) |part| total += part.len;
        const out = if (total <= stack_buf.len) stack_buf[0..total] else try alloc().alloc(u8, total);
        var at: usize = 0;
        for (parts) |part| {
            @memcpy(out[at .. at + part.len], part);
            at += part.len;
        }
        break :blk out;
    };
    if (resolve_cache.get(key)) |cached| {
        profile.count(.resolve_cache_hit);
        return cached;
    }
    profile.count(.resolve_cache_miss);
    const resolved = try resolveSpecifierUncached(bundle, env, spec, importer, attrs);
    const owned_key = if (key.ptr == stack_buf[0..].ptr) try alloc().dupe(u8, key) else key;
    return resolve_cache.putIfAbsent(owned_key, resolved);
}

fn resolveSpecifierUncached(
    bundle: usize,
    env: ?[]const u8,
    spec: []const u8,
    importer: []const u8,
    attrs: ImportAttrs,
) BuildError!Resolved {
    const resolution = resolutionFor(bundle, env);
    if (try isExternal(resolution, spec)) {
        return .{ .external = true, .id = spec, .module_type = .external };
    }
    // Externals match the aliased specifier too: the Remix
    // plugin aliases react/jsx-runtime to
    // remix/component/jsx-runtime, and "remix" external must
    // keep it out of the bundle under its aliased name.
    if (try aliasedSpecifier(resolution, spec)) |aliased| {
        if (try isExternal(resolution, aliased)) {
            return .{ .external = true, .id = aliased, .module_type = .external };
        }
    }
    if (isManifestSpecifier(spec)) {
        return .{ .external = false, .id = spec, .module_type = .module };
    }
    // Plugin resolve hooks (built-ins have none).
    if (config.plugin_hooks.resolve) {
        var payload: std.ArrayList(u8) = .empty;
        const writer = bufWriter(&payload);
        try writer.writeAll("{\"request\":");
        try jsonEscape(writer, spec);
        try writer.writeAll(",\"importer\":");
        try jsonEscape(writer, importer);
        try writer.writeAll(",\"attributes\":{");
        var first_attr = true;
        if (attrs.type_) |type_value| {
            try writer.writeAll("\"type\":");
            try jsonEscape(writer, type_value);
            first_attr = false;
        }
        if (attrs.bundle) |bundle_value| {
            if (!first_attr) try writer.writeByte(',');
            try writer.writeAll("\"bundle\":");
            try jsonEscape(writer, bundle_value);
            first_attr = false;
        }
        if (attrs.env) |env_value| {
            if (!first_attr) try writer.writeByte(',');
            try writer.writeAll("\"env\":");
            try jsonEscape(writer, env_value);
        }
        try writer.writeAll("}}");
        if (try hostPlugin("resolve", payload.items)) |result| {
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
                .from_plugin = true,
            };
        }
    }
    const start = profile.begin();
    defer profile.end(.resolve, start);
    const result = module_resolver.resolve(.{
        .conditions = resolution.conditions,
        .extensions = resolution.extensions,
        .main_fields = resolution.main_fields,
        .alias = resolution.alias,
        .browser_map = resolution.browser_map,
    }, spec, importer) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // IoFailed (non-absence filesystem failure) is
        // reported exactly like ResolveFailed, with its
        // errno+path diagnostic.
        error.ResolveFailed, error.IoFailed => return fail(
            "Failed to resolve \"{s}\" from \"{s}\": {s}.",
            .{ spec, importer, resolver_mod.diagnosticText() },
        ),
    };
    return .{
        .external = result.external,
        .id = result.id,
        .module_type = std.meta.stringToEnum(ModuleType, @tagName(result.module_type)) orelse .module,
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
    var generated = parseTree(source, .{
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
        "native",    "short",     "synchronized", "transient", "volatile", "eval",       "arguments",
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
    const semantic = analyzeSemantic(tree) catch |err| return oom(err);
    return parser.semantic.module_record.collect(tree, &semantic) catch |err| return oom(err);
}

/// Validate JSON module source (ParseJSONModule is JSON.parse):
/// duplicate keys keep the last value, as JSON.parse does. On
/// error, rescan to locate the failure for a path:line:column
/// diagnostic.
fn validateJsonModule(file: []const u8, source: []const u8) BuildError!void {
    _ = std.json.parseFromSliceLeaky(Json, alloc(), source, .{
        .duplicate_field_behavior = .use_last,
    }) catch {
        var scanner = std.json.Scanner.initCompleteInput(alloc(), source);
        var diagnostics = std.json.Diagnostics{};
        scanner.enableDiagnostics(&diagnostics);
        while (true) {
            const token = scanner.next() catch {
                return fail(
                    "{s}:{d}:{d}: invalid JSON module: the file contents are not valid JSON " ++
                        "(JSON modules are parsed with JSON.parse semantics).",
                    .{ file, diagnostics.getLine(), diagnostics.getColumn() },
                );
            };
            if (token == .end_of_document) break;
        }
        return fail("{s}: invalid JSON module: the file contents are not valid JSON.", .{file});
    };
}

const Prepared = struct {
    tree: *ast.Tree,
    source: []const u8,
    effective_type: ModuleType,
    synthetic_type: ?ModuleType = null,
    css: ?*CssModule = null,
    was_commonjs: bool = false,
    semantic: ?parser.semantic.Semantic = null,
    records: ?parser.semantic.module_record.Records = null,
    jsx_done: bool = false,
    analysis: ?*Analysis = null,
    link_plan: ?*LinkPlan = null,
    asset_registrars: []const []const u8 = &.{},
    source_maps: []const []const u8 = &.{},
    hot_boundary: bool = false,
    scanned: bool = false,
    err: ?BuildError = null,
    message: []const u8 = "",
};

var prepared_cache: ShardedCache(Prepared) = .{};

/// Background discovery queue state (see scanAndEnqueueImports /
/// discoveryWorker below). prepared_cache is sharded with a
/// TLS front cache and discovery_seen is a lock-free set;
/// discovery_mutex only guards the queue and condition
/// waiters. All allocate from the bump arena.
const DiscoveryJob = struct {
    key: []const u8,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    module_type: ModuleType,
    type_attr: ?[]const u8,
};
/// Ring buffer (power-of-two capacity, presized in
/// startDiscovery): append/pop are O(batch) memcpy with no
/// ArrayList growth or compaction copies under the mutex.
var discovery_queue: []DiscoveryJob = &.{};
var discovery_queue_head: usize = 0;
var discovery_queue_count: usize = 0;
var discovery_seen: *ConcurrentStringSet = undefined;
var discovery_mutex: spin.Mutex = .init;
var discovery_work_cond: DiscoveryCond = .{};
var discovery_done_cond: DiscoveryCond = .{};

/// Condition variable on the discovery spinlock: futex sleep
/// on an epoch word, woken by signalers holding the lock.
/// `std.Io.Condition` requires `std.Io.Mutex`, whose
/// contended acquisitions were the largest remaining futex
/// source (every enqueue/pop/store/await locks it, ~100
/// futex pairs per 1000 modules in strace); the critical
/// sections are hash-map operations, so the lock spins and
/// only actual waiting sleeps. Signaling under the lock
/// makes the protocol simple: a waiter registers and reads
/// the epoch under the lock, so a signal after it unlocks
/// either wakes its futex sleep or changes the epoch first
/// (futex wait then returns immediately), and a signal
/// before it registers is not missed because the waiter
/// rechecks its condition under the lock before waiting.
const DiscoveryCond = struct {
    epoch: std.atomic.Value(u32) = .init(0),
    /// Under discovery_mutex.
    waiters: usize = 0,

    /// Bump the epoch under the lock; returns how many
    /// waiters to wake after unlocking (the futex wake
    /// syscall itself must not run inside the spinlock, or
    /// contenders spin/yield for its duration). Waking after
    /// unlock cannot miss: a waiter not yet asleep sees the
    /// changed epoch and its futex wait returns immediately.
    fn signalLocked(cond: *DiscoveryCond) u32 {
        return cond.signalManyLocked(1);
    }

    fn signalManyLocked(cond: *DiscoveryCond, max_waiters: usize) u32 {
        if (cond.waiters == 0 or max_waiters == 0) return 0;
        _ = cond.epoch.fetchAdd(1, .release);
        return @intCast(@min(@min(cond.waiters, max_waiters), std.math.maxInt(u32)));
    }

    fn broadcastLocked(cond: *DiscoveryCond) u32 {
        if (cond.waiters == 0) return 0;
        _ = cond.epoch.fetchAdd(1, .release);
        return @intCast(@min(cond.waiters, std.math.maxInt(u32)));
    }

    fn wake(cond: *DiscoveryCond, max_waiters: u32) void {
        if (max_waiters == 0) return;
        syncIo().futexWake(u32, &cond.epoch.raw, max_waiters);
    }

    /// Caller holds discovery_mutex; returns holding it.
    fn wait(cond: *DiscoveryCond) void {
        cond.waiters += 1;
        const epoch = cond.epoch.load(.acquire);
        discovery_mutex.unlock();
        syncIo().futexWaitUncancelable(u32, &cond.epoch.raw, epoch);
        discovery_mutex.lock();
        cond.waiters -= 1;
    }
};
/// Workers currently waiting on discovery_work_cond, and the
/// key the DFS is waiting on (null when it is not waiting),
/// both under discovery_mutex. They make done-cond wakeups
/// precise: signaling on every enqueue/store woke the DFS
/// (a futex wake/wait pair) for modules it was not waiting
/// for, and to help with queued jobs idle workers were
/// already waking for.
var discovery_idle_workers: usize = 0;
var discovery_await_key: ?[]const u8 = null;
/// Hash mirror of discovery_await_key (0 = not waiting), so
/// storeDiscoveryPrepared can skip the queue mutex entirely
/// unless it stored the awaited module: that lock was taken
/// once per module by every worker, contending with enqueue
/// and pop. The DFS registers the hash under the mutex
/// before rechecking the prepared cache, so a store either
/// sees the hash (and signals) or published before the
/// recheck (and is seen there) -- no missed wakeup.
var discovery_await_hash: std.atomic.Value(u64) = .init(0);

fn discoveryAwaitHash(key: []const u8) u64 {
    return std.hash.Wyhash.hash(0, key) | 1;
}
/// Lock-free mirrors of queue length / stopped, updated
/// under discovery_mutex, so an idle worker can spin briefly
/// for the next job (jobs arrive in bursts as scans enqueue
/// imports) instead of a futex sleep/wake pair per burst.
var discovery_queue_len: std.atomic.Value(usize) = .init(0);
var discovery_stopped_atomic: std.atomic.Value(bool) = .init(false);
var discovery_threads: std.ArrayList(std.Thread) = .empty;
/// Set by the main thread before spawning workers and cleared
/// after joining them; read by resolveSpecifier/scan on worker
/// and main threads while workers run (never written then).
var discovery_enabled: bool = false;
var discovery_stopped: bool = false;

/// One plugin transform hook call. Result is the new module
/// type + source, or null when the plugin declines.
const PluginTransformResult = struct {
    module_type: ModuleType,
    source: []const u8,
    /// TransformResult.assets.register, when declared.
    asset_registrar: ?[]const u8 = null,
    /// TransformResult.map (JSON text), when declared.
    source_map: ?[]const u8 = null,
    /// TransformResult.hot.boundary.
    hot_boundary: bool = false,
};

/// Parse a transform hook result: JSON header line
/// { moduleType, assets?: { register }, map?, hot? } + source.
fn parseTransformResult(result: []const u8, file: []const u8) BuildError!PluginTransformResult {
    const nl = std.mem.indexOfScalar(u8, result, '\n') orelse
        return fail("plugin transform hook returned malformed result for {s}", .{file});
    const header = std.json.parseFromSlice(Json, alloc(), result[0..nl], .{}) catch
        return fail("plugin transform hook returned malformed result for {s}", .{file});
    const type_name = jsonString(jsonGet(header.value, "moduleType")) orelse
        return fail("plugin transform hook returned malformed result for {s}", .{file});
    const result_type = std.meta.stringToEnum(ModuleType, type_name) orelse
        return fail("plugin transform hook returned unknown moduleType \"{s}\" for {s}", .{ type_name, file });
    const assets = jsonGet(header.value, "assets");
    const hot = jsonGet(header.value, "hot");
    return .{
        .module_type = result_type,
        .source = result[nl + 1 ..],
        .asset_registrar = if (assets) |a| jsonString(jsonGet(a, "register")) else null,
        .source_map = jsonString(jsonGet(header.value, "map")),
        .hot_boundary = if (hot) |h| jsonBool(jsonGet(h, "boundary"), false) else false,
    };
}

fn pluginTransform(
    plugin: Plugin,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    module_type: ModuleType,
    source: []const u8,
) BuildError!?PluginTransformResult {
    var payload: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&payload);
    try writer.writeAll("{\"plugin\":");
    try jsonEscape(writer, plugin.name);
    try writer.writeAll(",\"id\":");
    try jsonEscape(writer, file);
    try writer.writeAll(",\"moduleType\":");
    try jsonEscape(writer, @tagName(module_type));
    try writer.writeAll(",\"environment\":");
    if (env) |e| try jsonEscape(writer, e) else try writer.writeAll("null");
    try writer.writeAll(",\"bundleName\":");
    try jsonEscape(writer, config.bundles[bundle].name);
    try writer.writeAll("}\n");
    try writer.writeAll(source);
    const result = (try hostPlugin("transform", payload.items)) orelse return null;
    return try parseTransformResult(result, file);
}

/// One plugin transform hook over url asset bytes. Bytes
/// cross the RPC as base64 (the payload is text); the host
/// decodes to Uint8Array for the hook and encodes its
/// Uint8Array/string result back.
fn pluginTransformUrl(
    plugin: Plugin,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    bytes: []const u8,
) BuildError!?[]const u8 {
    var payload: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&payload);
    try writer.writeAll("{\"plugin\":");
    try jsonEscape(writer, plugin.name);
    try writer.writeAll(",\"id\":");
    try jsonEscape(writer, file);
    try writer.writeAll(",\"moduleType\":\"url\",\"environment\":");
    if (env) |e| try jsonEscape(writer, e) else try writer.writeAll("null");
    try writer.writeAll(",\"bundleName\":");
    try jsonEscape(writer, config.bundles[bundle].name);
    try writer.writeAll("}\n");
    const encoded = try alloc().alloc(
        u8,
        std.base64.standard.Encoder.calcSize(bytes.len),
    );
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    try writer.writeAll(encoded);
    const result = (try hostPlugin("transform", payload.items)) orelse return null;
    const nl = std.mem.indexOfScalar(u8, result, '\n') orelse
        return fail("plugin transform hook returned malformed result for {s}", .{file});
    const header = std.json.parseFromSlice(Json, alloc(), result[0..nl], .{}) catch
        return fail("plugin transform hook returned malformed result for {s}", .{file});
    const type_name = jsonString(jsonGet(header.value, "moduleType")) orelse "";
    if (!std.mem.eql(u8, type_name, "url")) {
        return fail(
            "plugin transform hook for url asset {s} must return moduleType \"url\", got \"{s}\".",
            .{ file, type_name },
        );
    }
    const body = result[nl + 1 ..];
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(body) catch
        return fail("plugin transform hook returned invalid asset bytes for {s}", .{file});
    const decoded = try alloc().alloc(u8, decoded_len);
    std.base64.standard.Decoder.decode(decoded, body) catch
        return fail("plugin transform hook returned invalid asset bytes for {s}", .{file});
    return decoded;
}

/// Plugin load fallback for a url asset the native loader
/// missed (virtual ids): hooks see moduleType "url" and
/// return bytes, base64 across the RPC.
fn pluginLoadUrl(file: []const u8) BuildError!?[]const u8 {
    if (!config.plugin_hooks.load) return null;
    var payload: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&payload);
    try writer.writeAll("{\"id\":");
    try jsonEscape(writer, file);
    try writer.writeAll(",\"moduleType\":\"url\"}");
    const result = (try hostPlugin("load", payload.items)) orelse return null;
    const parsed = std.json.parseFromSlice(Json, alloc(), result, .{}) catch
        return fail("plugin load hook returned invalid JSON", .{});
    const content = jsonString(jsonGet(parsed.value, "content")) orelse return null;
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(content) catch
        return fail("plugin load hook returned invalid asset bytes for {s}", .{file});
    const decoded = try alloc().alloc(u8, decoded_len);
    std.base64.standard.Decoder.decode(decoded, content) catch
        return fail("plugin load hook returned invalid asset bytes for {s}", .{file});
    return decoded;
}

fn addRegistrar(list: *std.ArrayList([]const u8), registrar: []const u8) BuildError!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, registrar)) return;
    }
    try list.append(alloc(), registrar);
}

/// Run plugins[start..] over raw (pre-parse) text of the
/// given type: CSS stylesheets and unknown-extension modules
/// (e.g. Vue SFCs). Hooks see that moduleType and the raw
/// source; returning the same type continues to the next
/// plugin (and, for CSS, to extraction), returning another
/// type hands the module to the normal pipeline at the next
/// plugin.
fn rawPluginPipeline(
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    start: usize,
    source_in: []const u8,
    initial_type: ModuleType,
    registrars: *std.ArrayList([]const u8),
    source_maps: *std.ArrayList([]const u8),
    hot_boundary: *bool,
) BuildError!struct { source: []const u8, effective_type: ModuleType, next: usize } {
    var source = source_in;
    var i = start;
    while (i < config.plugins.len) : (i += 1) {
        const plugin = config.plugins[i];
        if (std.mem.eql(u8, plugin.name, "jundle:cjs-to-esm") or
            std.mem.eql(u8, plugin.name, "jundle:react")) continue;
        if (!config.plugin_hooks.transform) continue;
        if (try pluginTransform(plugin, bundle, env, file, initial_type, source)) |result| {
            source = result.source;
            if (result.asset_registrar) |registrar| try addRegistrar(registrars, registrar);
            if (result.source_map) |map| try source_maps.append(alloc(), map);
            if (result.hot_boundary) hot_boundary.* = true;
            if (result.module_type != initial_type) {
                return .{ .source = source, .effective_type = result.module_type, .next = i + 1 };
            }
        }
    }
    return .{ .source = source, .effective_type = initial_type, .next = config.plugins.len };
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

/// Build the CssModule + synthesized JS source for final CSS
/// (after plugin transforms): plain CSS is an empty module,
/// .module.css exports each local class/keyframe's scoped
/// name. Kebab-case and reserved names are string-named
/// exports, reachable via the namespace or a string-named
/// import. No default export, ever: a `.default` class is
/// scoped in the asset but not exported (see css.zig).
fn makeCssModule(
    file: []const u8,
    css_source_in: []const u8,
) BuildError!struct { css: *CssModule, js_source: []const u8 } {
    const css_source = css_mod.stripBom(css_source_in);
    const is_module = css_mod.isModuleCss(file);
    const classes = if (is_module)
        css_mod.extractClasses(alloc(), css_source, file) catch |err| return oom(err)
    else
        &.{};
    const css = try alloc().create(CssModule);
    css.* = .{ .source = css_source, .is_module = is_module, .classes = classes };
    var js: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&js);
    for (classes, 0..) |class, i| {
        var reserved = false;
        for (reserved_words) |word| {
            if (std.mem.eql(u8, word, class.name)) reserved = true;
        }
        if (!reserved and isIdentifier(class.name)) {
            try writer.print(
                "export const {s} = {s};\n",
                .{ class.name, try jsonStringLiteral(class.scoped) },
            );
        } else {
            try writer.print(
                "const __css_{d} = {s};\nexport {{ __css_{d} as {s} }};\n",
                .{
                    i,
                    try jsonStringLiteral(class.scoped),
                    i,
                    try jsonStringLiteral(class.name),
                },
            );
        }
    }
    return .{ .css = css, .js_source = js.items };
}

/// import.meta.glob + new URL(spec, import.meta.url)
/// expansion, as source edits before the define/plugin
/// pipeline: glob becomes an object of dynamic imports (or
/// eager static imports), and a new URL asset reference
/// becomes a url-attribute import of the asset (bundle
/// defaults to the client bundle; images fingerprinted, CSS
/// transformed, JS bundled as its own chunk — see the url
/// branch of loadAndTransform). Returns rewritten source, or
/// null when neither pattern appears.
const MetaEdit = struct { start: u32, end: u32, text: []const u8 };

fn isImportMeta(tree: *ast.Tree, index: NodeIndex) bool {
    return switch (tree.data(index)) {
        .meta_property => |meta| std.mem.eql(
            u8,
            tree.string(tree.data(meta.meta).identifier_name.name),
            "import",
        ) and std.mem.eql(
            u8,
            tree.string(tree.data(meta.property).identifier_name.name),
            "meta",
        ),
        else => false,
    };
}

fn metaMember(tree: *ast.Tree, index: NodeIndex, name: []const u8) bool {
    return switch (tree.data(index)) {
        .member_expression => |member| !member.computed and
            isImportMeta(tree, member.object) and
            tree.data(member.property) == .identifier_name and
            std.mem.eql(
                u8,
                tree.string(tree.data(member.property).identifier_name.name),
                name,
            ),
        else => false,
    };
}

fn stringLiteralValue(tree: *ast.Tree, index: NodeIndex) ?[]const u8 {
    return switch (tree.data(index)) {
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

/// Glob match: `**` crosses `/`, `*`/`?` don't, `{a,b}`
/// alternates, `[...]` character classes.
fn globCharEq(a: u8, b: u8, case_sensitive: bool) bool {
    if (case_sensitive) return a == b;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

fn globMatch(pattern: []const u8, path: []const u8, case_sensitive: bool) bool {
    if (pattern.len == 0) return path.len == 0;
    if (std.mem.startsWith(u8, pattern, "**/")) {
        if (globMatch(pattern[3..], path, case_sensitive)) return true;
        var i: usize = 0;
        while (i < path.len) : (i += 1) {
            if (path[i] == '/' and globMatch(pattern[3..], path[i + 1 ..], case_sensitive)) return true;
        }
        return false;
    }
    if (std.mem.startsWith(u8, pattern, "**")) {
        var i: usize = 0;
        while (i <= path.len) : (i += 1) {
            if (globMatch(pattern[2..], path[i..], case_sensitive)) return true;
        }
        return false;
    }
    switch (pattern[0]) {
        '*' => {
            var i: usize = 0;
            while (i <= path.len) : (i += 1) {
                if (i > 0 and path[i - 1] == '/') break;
                if (globMatch(pattern[1..], path[i..], case_sensitive)) return true;
            }
            return false;
        },
        '?' => {
            if (path.len == 0 or path[0] == '/') return false;
            return globMatch(pattern[1..], path[1..], case_sensitive);
        },
        '{' => {
            const close = std.mem.indexOfScalar(u8, pattern, '}') orelse {
                if (path.len == 0 or path[0] != '{') return false;
                return globMatch(pattern[1..], path[1..], case_sensitive);
            };
            var it = std.mem.splitScalar(u8, pattern[1..close], ',');
            while (it.next()) |alt| {
                const joined = std.mem.concat(
                    alloc(),
                    u8,
                    &.{ alt, pattern[close + 1 ..] },
                ) catch return false;
                if (globMatch(joined, path, case_sensitive)) return true;
            }
            return false;
        },
        '[' => {
            if (path.len == 0) return false;
            const close = std.mem.indexOfScalar(u8, pattern, ']') orelse return false;
            var inner = pattern[1..close];
            var negate = false;
            if (inner.len > 0 and (inner[0] == '!' or inner[0] == '^')) {
                negate = true;
                inner = inner[1..];
            }
            var matched = false;
            var i: usize = 0;
            while (i < inner.len) : (i += 1) {
                if (i + 2 < inner.len and inner[i + 1] == '-') {
                    const c = if (case_sensitive) path[0] else std.ascii.toLower(path[0]);
                    const lo = if (case_sensitive) inner[i] else std.ascii.toLower(inner[i]);
                    const hi = if (case_sensitive) inner[i + 2] else std.ascii.toLower(inner[i + 2]);
                    if (c >= lo and c <= hi) matched = true;
                    i += 2;
                } else if (globCharEq(inner[i], path[0], case_sensitive)) matched = true;
            }
            if (matched == negate) return false;
            return globMatch(pattern[close + 1 ..], path[1..], case_sensitive);
        },
        else => {
            if (path.len == 0 or !globCharEq(path[0], pattern[0], case_sensitive))
                return false;
            return globMatch(pattern[1..], path[1..], case_sensitive);
        },
    }
}

fn globWalk(
    dir_path: []const u8,
    prefix: []const u8,
    exhaustive: bool,
    out: *std.ArrayList([]const u8),
) void {
    const dir = host.openDirAbsolute(dir_path) catch return;
    defer host.closeDir(dir);
    var entries = std.StringHashMap(std.Io.File.Kind).init(alloc());
    host.readDirEntries(alloc(), dir, &entries) catch return;
    var it = entries.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const rel = if (prefix.len == 0)
            name
        else
            std.fmt.allocPrint(alloc(), "{s}/{s}", .{ prefix, name }) catch continue;
        switch (entry.value_ptr.*) {
            .directory => {
                if (!exhaustive and (std.mem.eql(u8, name, "node_modules") or
                    std.mem.eql(u8, name, ".git"))) continue;
                const sub = std.fmt.allocPrint(
                    alloc(),
                    "{s}/{s}",
                    .{ dir_path, name },
                ) catch continue;
                globWalk(sub, rel, exhaustive, out);
            },
            .file, .sym_link, .unknown => out.append(alloc(), rel) catch {},
            else => {},
        }
    }
}

const GlobOptions = struct {
    eager: bool = false,
    import_name: ?[]const u8 = null,
    query: ?[]const u8 = null,
    as: ?[]const u8 = null,
    base: ?[]const u8 = null,
    exhaustive: bool = false,
    /// Per-import environment, same as the `env` import
    /// attribute on each expanded import.
    env: ?[]const u8 = null,
    case_sensitive: bool = true,
};

fn expandGlob(
    file: []const u8,
    source: []const u8,
    tree: *ast.Tree,
    call: ast.CallExpression,
    call_index: NodeIndex,
    edits: *std.ArrayList(MetaEdit),
    imports: *std.ArrayList(u8),
    counter: *usize,
) BuildError!void {
    const args = tree.extra(call.arguments);
    if (args.len == 0 or args.len > 2) {
        return failAt(
            file,
            source,
            tree.span(call_index),
            "import.meta.glob(pattern, options?) takes a pattern and optional options.",
            .{},
        );
    }
    var patterns: std.ArrayList([]const u8) = .empty;
    switch (tree.data(args[0])) {
        .array_expression => |arr| {
            for (tree.extra(arr.elements)) |el| {
                const pattern = stringLiteralValue(tree, el) orelse return failAt(
                    file,
                    source,
                    tree.span(el),
                    "import.meta.glob patterns must be string literals.",
                    .{},
                );
                try patterns.append(alloc(), pattern);
            }
        },
        else => {
            const pattern = stringLiteralValue(tree, args[0]) orelse return failAt(
                file,
                source,
                tree.span(args[0]),
                "import.meta.glob pattern must be a string literal or array of string literals.",
                .{},
            );
            try patterns.append(alloc(), pattern);
        },
    }
    var options: GlobOptions = .{};
    if (args.len == 2) {
        const obj = switch (tree.data(args[1])) {
            .object_expression => |o| o,
            else => return failAt(
                file,
                source,
                tree.span(args[1]),
                "import.meta.glob options must be an object literal.",
                .{},
            ),
        };
        for (tree.extra(obj.properties)) |prop_node| {
            const prop = switch (tree.data(prop_node)) {
                .object_property => |p| p,
                else => return failAt(
                    file,
                    source,
                    tree.span(prop_node),
                    "import.meta.glob options must be plain properties.",
                    .{},
                ),
            };
            if (prop.computed) {
                return failAt(
                    file,
                    source,
                    tree.span(prop.key),
                    "import.meta.glob option names must not be computed.",
                    .{},
                );
            }
            const key = nodeName(tree, prop.key);
            const bool_keys = [_][]const u8{ "eager", "exhaustive", "caseSensitive" };
            const string_keys = [_][]const u8{ "import", "as", "base", "env" };
            var handled = false;
            for (bool_keys) |bool_key| {
                if (!std.mem.eql(u8, key, bool_key)) continue;
                handled = true;
                if (tree.data(prop.value) != .boolean_literal) {
                    return failAt(
                        file,
                        source,
                        tree.span(prop.value),
                        "import.meta.glob option \"{s}\" must be a boolean literal.",
                        .{key},
                    );
                }
                const value = tree.data(prop.value).boolean_literal.value;
                if (std.mem.eql(u8, key, "eager")) options.eager = value;
                if (std.mem.eql(u8, key, "exhaustive")) options.exhaustive = value;
                if (std.mem.eql(u8, key, "caseSensitive"))
                    options.case_sensitive = value;
            }
            for (string_keys) |string_key| {
                if (!std.mem.eql(u8, key, string_key)) continue;
                handled = true;
                const value = stringLiteralValue(tree, prop.value) orelse
                    return failAt(
                        file,
                        source,
                        tree.span(prop.value),
                        "import.meta.glob option \"{s}\" must be a string literal.",
                        .{key},
                    );
                if (std.mem.eql(u8, key, "import")) options.import_name = value;
                if (std.mem.eql(u8, key, "as")) options.as = value;
                if (std.mem.eql(u8, key, "base")) options.base = value;
                if (std.mem.eql(u8, key, "env")) options.env = value;
            }
            if (std.mem.eql(u8, key, "query")) {
                handled = true;
                if (stringLiteralValue(tree, prop.value)) |q| {
                    options.query = q;
                } else if (tree.data(prop.value) == .object_expression) {
                    for (tree.extra(tree.data(prop.value).object_expression.properties)) |qp| {
                        if (tree.data(qp) != .object_property) continue;
                        const qkey = nodeName(tree, tree.data(qp).object_property.key);
                        options.query = try std.fmt.allocPrint(alloc(), "?{s}", .{qkey});
                    }
                } else {
                    return failAt(
                        file,
                        source,
                        tree.span(prop.value),
                        "import.meta.glob option \"query\" must be a string or object literal.",
                        .{},
                    );
                }
            }
            if (!handled) {
                return failAt(
                    file,
                    source,
                    tree.span(prop.key),
                    "unknown import.meta.glob option \"{s}\": supported options are " ++
                        "eager, import, query, as, base, exhaustive, caseSensitive, env.",
                    .{key},
                );
            }
        }
    }

    const importer_dir = std.fs.path.dirname(file) orelse "";
    var base_dir = importer_dir;
    if (options.base) |base| {
        if (std.mem.startsWith(u8, base, "/")) {
            base_dir = base[1..];
        } else {
            base_dir = try std.fs.path.join(alloc(), &.{ importer_dir, base });
        }
    }

    var keys: std.ArrayList([]const u8) = .empty;
    var specs: std.ArrayList([]const u8) = .empty;
    var seen = std.StringHashMap(void).init(alloc());
    for (patterns.items) |raw_pattern| {
        var pattern = raw_pattern;
        var negate = false;
        if (std.mem.startsWith(u8, pattern, "!")) {
            negate = true;
            pattern = pattern[1..];
        }
        const absolute = std.mem.startsWith(u8, pattern, "/");
        const pat = if (absolute) pattern[1..] else pattern;
        const pat_dir = if (absolute) "" else base_dir;
        var static_end: usize = 0;
        while (static_end < pat.len and
            std.mem.indexOfScalar(u8, "*?{[!\\", pat[static_end]) == null)
        {
            static_end += 1;
        }
        const static_prefix = pat[0..static_end];
        var walk_rel = if (std.mem.lastIndexOfScalar(u8, static_prefix, '/')) |slash|
            static_prefix[0..slash]
        else
            "";
        if (std.mem.startsWith(u8, walk_rel, "./")) walk_rel = walk_rel[2..];
        // Case-insensitive matching cannot trust the literal
        // static prefix as a directory name; walk from the
        // pattern directory instead.
        if (!options.case_sensitive) walk_rel = "";
        const walk_root_rel = if (pat_dir.len == 0)
            walk_rel
        else if (walk_rel.len == 0)
            pat_dir
        else
            try std.fmt.allocPrint(alloc(), "{s}/{s}", .{ pat_dir, walk_rel });
        const walk_abs = if (std.fs.path.isAbsolute(config.root))
            try std.fmt.allocPrint(alloc(), "{s}/{s}", .{ config.root, walk_root_rel })
        else
            walk_root_rel;
        var found: std.ArrayList([]const u8) = .empty;
        glob_dirs.append(alloc(), walk_root_rel) catch {};
        globWalk(walk_abs, walk_rel, options.exhaustive, &found);
        std.mem.sort([]const u8, found.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        for (found.items) |rel_to_pat_dir| {
            const candidate = if (std.mem.startsWith(u8, pat, "./"))
                try std.fmt.allocPrint(alloc(), "./{s}", .{rel_to_pat_dir})
            else
                rel_to_pat_dir;
            if (!globMatch(pat, candidate, options.case_sensitive)) continue;
            const root_rel = if (pat_dir.len == 0)
                rel_to_pat_dir
            else
                try std.fmt.allocPrint(alloc(), "{s}/{s}", .{ pat_dir, rel_to_pat_dir });
            const key = if (absolute)
                try std.fmt.allocPrint(alloc(), "/{s}", .{root_rel})
            else
                candidate;
            if (negate) {
                if (seen.remove(key)) {
                    var i: usize = 0;
                    while (i < keys.items.len) : (i += 1) {
                        if (std.mem.eql(u8, keys.items[i], key)) {
                            _ = keys.orderedRemove(i);
                            _ = specs.orderedRemove(i);
                            break;
                        }
                    }
                }
                continue;
            }
            if (seen.contains(key)) continue;
            try seen.put(key, {});
            try keys.append(alloc(), key);
            try specs.append(alloc(), relativePath(importer_dir, root_rel));
        }
    }

    var attr_parts: std.ArrayList([]const u8) = .empty;
    const query = options.query orelse if (options.as) |as|
        try std.fmt.allocPrint(alloc(), "?{s}", .{as})
    else
        null;
    if (query) |q| {
        if (std.mem.indexOf(u8, q, "url") != null or
            std.mem.indexOf(u8, q, "worker") != null)
        {
            try attr_parts.append(alloc(), "type: \"url\"");
        } else if (std.mem.indexOf(u8, q, "raw") != null) {
            try attr_parts.append(alloc(), "type: \"text\"");
        }
    }
    if (options.env) |env| {
        try attr_parts.append(
            alloc(),
            try std.fmt.allocPrint(
                alloc(),
                "env: {s}",
                .{try jsonStringLiteral(env)},
            ),
        );
    }
    const attrs_text = if (attr_parts.items.len > 0)
        try std.fmt.allocPrint(
            alloc(),
            " with {{ {s} }}",
            .{try std.mem.join(alloc(), ", ", attr_parts.items)},
        )
    else
        "";
    const dyn_attrs = if (attrs_text.len > 0)
        try std.fmt.allocPrint(
            alloc(),
            ", {{ with: {s} }}",
            .{attrs_text[" with ".len..]},
        )
    else
        "";

    var out: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&out);
    try writer.writeAll("({");
    for (keys.items, specs.items) |key, spec| {
        try writer.print("{s}: ", .{try jsonStringLiteral(key)});
        if (options.eager) {
            const binding = try std.fmt.allocPrint(
                alloc(),
                "__jundle_glob_{d}",
                .{counter.*},
            );
            counter.* += 1;
            const import_writer = bufWriter(imports);
            if (options.import_name) |import_name| {
                if (std.mem.eql(u8, import_name, "default")) {
                    try import_writer.print(
                        "import {s} from {s}{s};\n",
                        .{ binding, try jsonStringLiteral(spec), attrs_text },
                    );
                } else {
                    try import_writer.print(
                        "import {{ {s} as {s} }} from {s}{s};\n",
                        .{ import_name, binding, try jsonStringLiteral(spec), attrs_text },
                    );
                }
            } else {
                try import_writer.print(
                    "import * as {s} from {s}{s};\n",
                    .{ binding, try jsonStringLiteral(spec), attrs_text },
                );
            }
            try writer.writeAll(binding);
        } else {
            try writer.print(
                "() => import({s}{s})",
                .{ try jsonStringLiteral(spec), dyn_attrs },
            );
            if (options.import_name) |import_name| {
                try writer.print(
                    ".then((m) => m[{s}])",
                    .{try jsonStringLiteral(import_name)},
                );
            }
        }
        try writer.writeAll(", ");
    }
    try writer.writeAll("})");
    const span = tree.span(call_index);
    try edits.append(alloc(), .{ .start = span.start, .end = span.end, .text = out.items });
}

fn expandMetaTransforms(
    bundle: usize,
    file: []const u8,
    source: []const u8,
    tree: *ast.Tree,
) BuildError!?[]const u8 {
    _ = bundle;
    if (std.mem.indexOf(u8, source, "import.meta.glob") == null and
        std.mem.indexOf(u8, source, "import.meta.url") == null) return null;
    var edits: std.ArrayList(MetaEdit) = .empty;
    var imports: std.ArrayList(u8) = .empty;
    var counter: usize = 0;
    const importer_dir = std.fs.path.dirname(file) orelse "";
    for (tree.nodes.items(.data), 0..) |data, i| {
        const index: NodeIndex = @fromBackingInt(@intCast(i));
        switch (data) {
            .call_expression => |call| {
                if (metaMember(tree, call.callee, "glob")) {
                    try expandGlob(
                        file,
                        source,
                        tree,
                        call,
                        index,
                        &edits,
                        &imports,
                        &counter,
                    );
                }
            },
            .new_expression => |expr| {
                if (tree.data(expr.callee) != .identifier_reference) continue;
                const callee = tree.string(
                    tree.data(expr.callee).identifier_reference.name,
                );
                if (!std.mem.eql(u8, callee, "URL")) continue;
                const args = tree.extra(expr.arguments);
                if (args.len != 2) continue;
                if (!metaMember(tree, args[1], "url")) continue;
                const spec = stringLiteralValue(tree, args[0]) orelse continue;
                if (!std.mem.startsWith(u8, spec, "./") and
                    !std.mem.startsWith(u8, spec, "../") and
                    !std.mem.startsWith(u8, spec, "/")) continue;
                const clean_spec = if (std.mem.indexOfScalar(u8, spec, '?')) |q|
                    spec[0..q]
                else
                    spec;
                const import_spec = if (std.mem.startsWith(u8, clean_spec, "/"))
                    relativePath(importer_dir, clean_spec[1..])
                else
                    clean_spec;
                const binding = try std.fmt.allocPrint(
                    alloc(),
                    "__jundle_url_{d}",
                    .{counter},
                );
                counter += 1;
                const import_writer = bufWriter(&imports);
                try import_writer.print(
                    "import {s} from {s} with {{ type: \"url\" }};\n",
                    .{ binding, try jsonStringLiteral(import_spec) },
                );
                const span = tree.span(args[0]);
                try edits.append(alloc(), .{
                    .start = span.start,
                    .end = span.end,
                    .text = binding,
                });
            },
            else => {},
        }
    }
    if (edits.items.len == 0) return null;
    std.mem.sort(MetaEdit, edits.items, {}, struct {
        fn lessThan(_: void, a: MetaEdit, b: MetaEdit) bool {
            return a.start < b.start;
        }
    }.lessThan);
    // Generated imports go after the directive prologue:
    // prepending them would demote "use server-entry" /
    // "use client" out of directive position.
    var directive_end: usize = 0;
    for (bodyOf(tree)) |stmt| {
        if (tree.data(stmt) != .directive) break;
        directive_end = tree.span(stmt).end;
        if (directive_end < source.len and source[directive_end] == ';')
            directive_end += 1;
    }
    var result: std.ArrayList(u8) = .empty;
    try result.appendSlice(alloc(), source[0..directive_end]);
    try result.appendSlice(alloc(), "\n");
    try result.appendSlice(alloc(), imports.items);
    var cursor: usize = directive_end;
    for (edits.items) |edit| {
        if (edit.start < cursor) continue;
        try result.appendSlice(alloc(), source[cursor..edit.start]);
        try result.appendSlice(alloc(), edit.text);
        cursor = edit.end;
    }
    try result.appendSlice(alloc(), source[cursor..]);
    return result.items;
}

/// Parse + define + plugin pipeline for one module, without
/// touching graph state. Safe to run on a worker thread when no
/// user transform hook exists (the only RPC in the pipeline);
/// the discovery queue uses that to parallelize graph loading
/// while node creation/linking stays sequential DFS.
fn prepareModule(
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    variant: ?[]const u8,
    source_in: []const u8,
    effective_in: ModuleType,
) BuildError!Prepared {
    var source = source_in;
    var effective_type = effective_in;
    var synthetic_type_out: ?ModuleType = null;
    var css_out: ?*CssModule = null;
    var plugin_start: usize = 0;
    var registrars: std.ArrayList([]const u8) = .empty;
    var source_maps: std.ArrayList([]const u8) = .empty;
    var hot_boundary = false;
    var was_commonjs = false;
    var was_unknown = false;
    // JSON/text synthetic modules: default export only. The type
    // attribute wins over extension and resolved type; a plugin
    // load hook may also declare json/text. JSON goes through
    // JSON.parse at runtime so semantics match ParseJSONModule
    // exactly (e.g. "__proto__" is an own property, not a
    // prototype mutation, as an object literal would do).
    const synthetic: ?ModuleType = if (variant) |v|
        if (std.mem.startsWith(u8, v, "url:"))
            .url
        else if (std.mem.startsWith(u8, v, "assets:"))
            .assets
        else
            std.meta.stringToEnum(ModuleType, v)
    else if (effective_type == .json or effective_type == .text or
        effective_type == .empty)
        effective_type
    else
        null;
    if (synthetic) |synthetic_type| {
        synthetic_type_out = synthetic_type;
        if (synthetic_type == .empty) {
            // Browser-map `false`: webpack's empty module,
            // `module.exports = {}`. The default is that
            // object; any named import resolves to the
            // undefined binding (see resolveExportInner), and
            // the namespace is exactly `{ default }`. Plugin
            // transforms do not run on it.
            source = "const __jundle_empty = {};\n" ++
                "const __jundle_empty_undefined = undefined;\n" ++
                "export default __jundle_empty;\n";
            plugin_start = config.plugins.len;
        } else if (synthetic_type == .url or synthetic_type == .assets) {
            // Source is already the synthesized module
            // (export default "/<asset file>", or the assets
            // object with placeholder arrays), generated by
            // loadAndTransform after loading the target.
            plugin_start = config.plugins.len;
        } else if (synthetic_type == .json) {
            try validateJsonModule(file, source);
            source = try std.fmt.allocPrint(
                alloc(),
                "export default JSON.parse({s});\n",
                .{try jsonStringLiteral(source)},
            );
        } else {
            source = try std.fmt.allocPrint(
                alloc(),
                "export default {s};\n",
                .{try jsonStringLiteral(source)},
            );
        }
        effective_type = .module;
    } else if (effective_type == .css or effective_type == .unknown) {
        if (effective_type == .unknown) was_unknown = true;
        // CSS / unknown-extension modules: plugins transform
        // the raw text first, pre-parse. For CSS, core
        // scoping/extraction runs on the final stylesheet, so
        // class exports always match the emitted asset. An
        // unknown module no plugin claims is an error.
        const piped = try rawPluginPipeline(bundle, env, file, 0, source, effective_type, &registrars, &source_maps, &hot_boundary);
        source = piped.source;
        effective_type = piped.effective_type;
        plugin_start = piped.next;
        if (effective_type == .unknown) {
            return fail(
                "{s}:1:1: no plugin handled the \"{s}\" module type of \"{s}\": " ++
                    "jundle does not know how to parse this extension. " ++
                    "Add a plugin whose transform hook handles moduleType \"unknown\" " ++
                    "for this file and returns a known module type (e.g. \"module\").",
                .{ file, std.fs.path.extension(file), file },
            );
        }
        if (effective_type == .css) {
            // A plugin may hand an unknown module off as CSS;
            // remaining plugins still see the stylesheet.
            const css_piped = try rawPluginPipeline(
                bundle,
                env,
                file,
                plugin_start,
                source,
                .css,
                &registrars,
                &source_maps,
                &hot_boundary,
            );
            source = css_piped.source;
            effective_type = css_piped.effective_type;
            plugin_start = css_piped.next;
            if (effective_type == .css) {
                const made = try makeCssModule(file, source);
                css_out = made.css;
                source = made.js_source;
                effective_type = .module;
            }
        }
    }

    const tree = try alloc().create(ast.Tree);
    tree.* = parseTree(source, .{
        .lang = if (synthetic != null or css_out != null)
            .js
        else if (was_unknown)
            // Plugin-transformed unknown modules (e.g. Vue
            // SFCs) may retain TypeScript for strip-types.
            .ts
        else
            .fromPath(file),
        .source_type = .module,
        .preserve_parens = false,
    }) catch |err| return oom(err);

    try checkParseDiagnostics(file, source, tree);

    if (try expandMetaTransforms(bundle, file, source, tree)) |expanded| {
        source = expanded;
        tree.* = parseTree(source, .{
            .lang = if (synthetic != null or css_out != null)
                .js
            else if (was_unknown)
                // Plugin-transformed unknown modules (e.g. Vue
                // SFCs) may retain TypeScript for strip-types.
                .ts
            else
                .fromPath(file),
            .source_type = .module,
            .preserve_parens = false,
        }) catch |err| return oom(err);
        try checkParseDiagnostics(file, source, tree);
    }

    // Define fold, core, before plugins (PORT.md §0/§2).
    {
        const start = profile.begin();
        defer profile.end(.define, start);
        var define = config.bundles[bundle].define;
        if (std.mem.indexOf(u8, source, "import.meta.env") != null and
            !define.contains("import.meta.env.CONTEXT"))
        {
            // CONTEXT is per-graph: the resolution context(s)
            // of the graph this module is built for — a string
            // for one context, an array for several, undefined
            // for none.
            define = define.clone() catch |err| return oom(err);
            const contexts = contextsFor(bundle, env);
            const context_value = if (contexts.len == 0)
                "undefined"
            else if (contexts.len == 1)
                try jsonStringLiteral(contexts[0])
            else blk: {
                var list: std.ArrayList(u8) = .empty;
                try list.append(alloc(), '[');
                for (contexts, 0..) |context, i| {
                    if (i > 0) try list.appendSlice(alloc(), ", ");
                    try list.appendSlice(alloc(), try jsonStringLiteral(context));
                }
                try list.append(alloc(), ']');
                break :blk list.items;
            };
            define.put("import.meta.env.CONTEXT", context_value) catch |err|
                return oom(err);
            const bundle_value = try jsonStringLiteral(config.bundles[bundle].name);
            if (!define.contains("import.meta.env.BUNDLE")) {
                define.put("import.meta.env.BUNDLE", bundle_value) catch |err|
                    return oom(err);
            }
            if (!define.contains("import.meta.env")) unreachable;
            const mode = config.bundles[bundle].define.get("import.meta.env.MODE").?;
            const dev = config.bundles[bundle].define.get("import.meta.env.DEV").?;
            const prod = config.bundles[bundle].define.get("import.meta.env.PROD").?;
            const env_object = try std.fmt.allocPrint(
                alloc(),
                "({{ MODE: {s}, DEV: {s}, PROD: {s}, CONTEXT: {s}, BUNDLE: {s} }})",
                .{ mode, dev, prod, context_value, bundle_value },
            );
            // Only override the env object when the user did
            // not define it themselves: the bundle define map
            // always contains our default, so check whether it
            // still matches the mode-derived shape.
            const existing = define.get("import.meta.env").?;
            if (std.mem.indexOf(u8, existing, "CONTEXT") == null and
                std.mem.startsWith(u8, existing, "({ MODE:"))
            {
                define.put("import.meta.env", env_object) catch |err|
                    return oom(err);
            }
        }
        _ = transforms.applyDefines(tree, define) catch |err| return oom(err);
    }

    // Plugin pipeline in order. Built-ins run in Zig; unknown
    // plugins may provide a source transform via the host hook.
    var plugin_index = plugin_start;
    while (plugin_index < config.plugins.len) : (plugin_index += 1) {
        const plugin = config.plugins[plugin_index];
        if (std.mem.eql(u8, plugin.name, "jundle:cjs-to-esm")) {
            if (effective_type == .commonjs) {
                {
                    const start = profile.begin();
                    defer profile.end(.cjs, start);
                    var diagnostic: cjs.Diagnostic = undefined;
                    cjs.convert(tree, .{
                        .synthetic_default = config.es_module_interop,
                        .diagnostic = &diagnostic,
                    }) catch |err| switch (err) {
                        error.UnsupportedCommonJs => return failAt(
                            file,
                            source,
                            diagnostic.span,
                            "{s}",
                            .{diagnostic.message},
                        ),
                        error.OutOfMemory => return oom(err),
                    };
                }
                effective_type = .module;
                was_commonjs = true;
            }
        } else if (std.mem.eql(u8, plugin.name, "jundle:react") and
            !(dev_shallow and config.plugin_hooks.transform and
                std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle)))
        {
            // Asset transforms run in buildParsedModule, where
            // directive/context are known. In dev, the client
            // bundle copy falls through to the host transform
            // hook below (React Refresh); every other copy
            // stays native-only, so builds pay no RPC here.
        } else if (config.plugin_hooks.transform) {
            // Current source: printed tree (define already applied).
            const printed = generateCode(tree, .{}) catch |err| return oom(err);
            if (try pluginTransform(plugin, bundle, env, file, effective_type, printed.code)) |result| {
                effective_type = result.module_type;
                source = result.source;
                if (result.asset_registrar) |registrar| try addRegistrar(&registrars, registrar);
                if (result.source_map) |map| try source_maps.append(alloc(), map);
                if (result.hot_boundary) hot_boundary = true;
                if (effective_type == .css) {
                    // A JS module transformed into CSS: remaining
                    // plugins see CSS, then extraction takes over.
                    const piped = try rawPluginPipeline(
                        bundle,
                        env,
                        file,
                        plugin_index + 1,
                        source,
                        .css,
                        &registrars,
                        &source_maps,
                        &hot_boundary,
                    );
                    source = piped.source;
                    effective_type = piped.effective_type;
                    if (effective_type == .css) {
                        const made = try makeCssModule(file, source);
                        css_out = made.css;
                        source = made.js_source;
                        effective_type = .module;
                        break;
                    }
                    plugin_index = piped.next - 1;
                }
                tree.* = parseTree(source, .{
                    .lang = if (css_out != null) .js else .fromPath(file),
                    .source_type = .module,
                    .preserve_parens = false,
                }) catch |err| return oom(err);
            }
        }
    }

    // Plugin transforms may introduce import.meta.glob /
    // new URL asset references (e.g. the Remix plugin's
    // clientEntry rewrite); expand those too.
    if (try expandMetaTransforms(bundle, file, source, tree)) |expanded| {
        source = expanded;
        tree.* = parseTree(source, .{
            .lang = if (css_out != null) .js else .fromPath(file),
            .source_type = .module,
            .preserve_parens = false,
        }) catch |err| return oom(err);
        try checkParseDiagnostics(file, source, tree);
    }

    // JSX + namespace desugar + semantic
    // analysis run here, on discovery workers, instead of on
    // the sequential DFS in buildParsedModule/linkModule; the
    // semantic model and records are then reused by linking,
    // shake, and naming (one analysis per module, not two).
    // Only for modules that will actually be built: a CommonJS
    // module without the plugin errors before any of this.
    var semantic_out: ?parser.semantic.Semantic = null;
    var records_out: ?parser.semantic.module_record.Records = null;
    var jsx_done = false;
    var analysis_out: ?*Analysis = null;
    var link_plan_out: ?*LinkPlan = null;
    if (effective_type == .module) {
        {
            const start = profile.begin();
            defer profile.end(.jsx, start);
            _ = transforms.transformJsx(tree) catch |err| switch (err) {
                error.OutOfMemory => return oom(error.OutOfMemory),
                error.InvalidJsx => return fail("Invalid JSX in {s}", .{file}),
            };
        }
        try desugarNamespaceExports(tree);
        jsx_done = true;
        const semantic = analyzeSemantic(tree) catch |err| return oom(err);
        semantic_out = semantic;
        records_out = parser.semantic.module_record.collect(tree, &semantic) catch |err| return oom(err);
        // Shake analysis (import-independent part) here, on
        // discovery workers, overlapping graph_load instead
        // of in the shake phase. Invalidated wherever the
        // semantic model is (tree rewrites) or body strips.
        analysis_out = computePartialAnalysis(tree, semantic) catch |err| return oom(err);
        // Link plan here, on the worker: grouping/bindings/
        // resolution overlap graph_load instead of serializing
        // in linkModule. Failure (dynamic-attr errors, OOM)
        // leaves no plan; linking recomputes in order.
        link_plan_out = computeLinkPlan(
            bundle,
            env,
            file,
            source,
            tree,
            semantic,
            records_out.?,
        ) catch null;
    }

    return .{
        .tree = tree,
        .source = source,
        .effective_type = effective_type,
        .synthetic_type = synthetic_type_out,
        .css = css_out,
        .was_commonjs = was_commonjs,
        .semantic = semantic_out,
        .records = records_out,
        .jsx_done = jsx_done,
        .analysis = analysis_out,
        .link_plan = link_plan_out,
        .asset_registrars = registrars.items,
        .source_maps = source_maps.items,
        .hot_boundary = hot_boundary,
    };
}

/// Register every CSS node reachable from `root` as an
/// asset-generation target (like a CSS url import), so a
/// type: "assets" entry in a non-client bundle still emits
/// its styles into that bundle. Client-bundle CSS is
/// generated anyway; registering it again is deduped.
fn registerReachableCssTargets(root: usize) BuildError!void {
    var seen = std.AutoHashMap(usize, void).init(alloc());
    var stack: std.ArrayList(usize) = .empty;
    try stack.append(alloc(), root);
    while (stack.pop()) |current| {
        if (seen.contains(current)) continue;
        try seen.put(current, {});
        switch (nodes.items[current].kind) {
            .client_entry, .server_entry => |target| {
                try stack.append(alloc(), target);
                continue;
            },
            .external => continue,
            .module => {},
        }
        const module = modulePtr(current) orelse continue;
        if (module.css != null) {
            var known = false;
            for (url_css_targets.items) |existing| {
                if (existing == current) known = true;
            }
            if (!known) try url_css_targets.append(alloc(), current);
            continue;
        }
        if (module.assets_target) |target| try stack.append(alloc(), target);
        if (module.reference_target) |target| try stack.append(alloc(), target);
        for (module.imports) |ref| {
            if (ref.kind == .static) try stack.append(alloc(), ref.target);
        }
        if (css_imports.get(current)) |imports| {
            for (imports.items) |import| try stack.append(alloc(), import.target);
        }
        if (client_entry_imports.get(current)) |imports| {
            for (imports.items) |target| try stack.append(alloc(), target);
        }
    }
}

fn isJsExtension(file: []const u8) bool {
    const ext = std.fs.path.extension(file);
    for ([_][]const u8{
        ".js", ".mjs", ".cjs", ".jsx", ".ts", ".mts", ".cts", ".tsx",
    }) |known| {
        if (std.ascii.eqlIgnoreCase(ext, known)) return true;
    }
    return false;
}

/// Load (or return the in-flight/done node for) a module. Sequential
/// DFS; cycles return the placeholder node (back-edge).
/// `type_attr` is the import attribute `type` ("json"/"text") when
/// present: it is authoritative over the resolved module type and
/// the file extension, per the proposals — the host must parse the
/// contents as that type. Without it, a bare .json file is an error
/// (browser behavior), while plugin-declared json/text types are
/// explicit typing and load as synthetic modules.
fn loadAndTransform(
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    module_type: ModuleType,
    chain: []const usize,
    type_attr: ?[]const u8,
) BuildError!usize {
    // A plugin-declared json/text type (module_type) and an import
    // attribute type are the same synthetic-module variant.
    const variant = variantFor(module_type, type_attr);
    diag_context = null;
    const index = try getOrCreateNodeVariant(bundle, env, file, variant);
    for (chain) |ancestor| {
        if (ancestor == index) return index;
    }
    if (modulePtr(index)) |module| {
        if (module.state != .empty) return index;
        module.state = .building;
    } else {
        return index; // bare reference node already installed
    }

    if (type_attr != null and isManifestSpecifier(file)) {
        return fail(
            "\"{s}\" is a jundle manifest module and cannot be imported " ++
                "with {{ type: \"{s}\" }}; remove the type attribute.",
            .{ file, type_attr.? },
        );
    }
    if (type_attr == null and module_type == .json) {
        // Reached only for resolver-typed .json files: plugin
        // resolution rewrites module_type before calling here (see
        // resolveAndLoad), so this is the bare-import case.
        return fail(
            "\"{s}\" is a JSON module and must be imported with a type attribute: " ++
                "import data from \"{s}\" with {{ type: \"json\" }}. " ++
                "JSON modules have only a default export, the parsed JSON value.",
            .{ file, file },
        );
    }

    if (type_attr) |type_value| {
        if (std.mem.startsWith(u8, type_value, "assets:")) {
            const target_name = type_value["assets:".len..];
            const target_bundle = bundleIndex(target_name) orelse
                return fail(
                    "unknown bundle \"{s}\" in assets import of \"{s}\": " ++
                        "the bundle attribute must name a configured bundle.",
                    .{ target_name, file },
                );
            // The target becomes an entry in the target
            // bundle, like a client-entry target: entry
            // classification drives chunk naming
            // (fingerprintEntries), the build log, and Sonda.
            // It stays a split point too, so server-entry
            // client-entry-point association still sees it.
            // Its static deps are the preloads, and CSS it
            // reaches is the styles. A CSS target is
            // styles-only, never a JS entry. In dev the
            // target is a placeholder; the host expands the
            // placeholder arrays by crawling it.
            const target_index = if (dev_shallow) blk: {
                const placeholder = try getOrCreateNodeVariant(target_bundle, null, file, null);
                if (modulePtr(placeholder)) |m| {
                    if (m.state == .empty) nodes.items[placeholder].module_type = module_type;
                }
                break :blk placeholder;
            } else try loadAndTransform(
                target_bundle,
                null,
                file,
                module_type,
                chain,
                null,
            );
            const is_css = module_type == .css or
                (modulePtr(followReference(target_index)) != null and
                    modulePtr(followReference(target_index)).?.css != null);
            if (!is_css) {
                const root = followReference(target_index);
                if (modulePtr(root) != null) {
                    try markSplitPoint(root);
                    // Reference routing may land the root in a
                    // different bundle than the attribute named
                    // (e.g. a client-entry file); the entry
                    // belongs to the root's own bundle.
                    const root_bundle = nodes.items[root].bundle orelse target_bundle;
                    try addToBundleList(&config.bundles[root_bundle].entry_nodes, root);
                }
            }
            if (!dev_shallow) try registerReachableCssTargets(target_index);
            const target_key = nodes.items[target_index].key;
            const source = if (is_css)
                try std.fmt.allocPrint(
                    alloc(),
                    "export default {{ scripts: [], preloads: [], " ++
                        "styles: [{s}].map((href) => ({{ href }})) }};\n",
                    .{try jsonStringLiteral(try std.fmt.allocPrint(
                        alloc(),
                        "jundle:assets-styles:{s}",
                        .{target_key},
                    ))},
                )
            else
                try std.fmt.allocPrint(
                    alloc(),
                    "export default {{" ++
                        " scripts: [{s}].map((src) => ({{ src }}))," ++
                        " preloads: [{s}].map((href) => ({{ href }}))," ++
                        " styles: [{s}].map((href) => ({{ href }})) }};\n",
                    .{
                        try jsonStringLiteral(try std.fmt.allocPrint(
                            alloc(),
                            "jundle:assets-scripts:{s}",
                            .{target_key},
                        )),
                        try jsonStringLiteral(try std.fmt.allocPrint(
                            alloc(),
                            "jundle:assets-preloads:{s}",
                            .{target_key},
                        )),
                        try jsonStringLiteral(try std.fmt.allocPrint(
                            alloc(),
                            "jundle:assets-styles:{s}",
                            .{target_key},
                        )),
                    },
                );
            const prepared = try prepareModule(bundle, env, file, variant, source, .module);
            if (modulePtr(index)) |module| {
                module.synthetic_type = prepared.synthetic_type;
                module.assets_target = target_index;
                module.tree = prepared.tree;
                module.source = prepared.source;
                module.semantic = prepared.semantic;
                module.records = prepared.records;
                module.jsx_done = prepared.jsx_done;
                module.analysis = prepared.analysis;
                module.link_plan = prepared.link_plan;
                module.asset_registrars = prepared.asset_registrars;
                module.source_maps = prepared.source_maps;
                module.hot_boundary = prepared.hot_boundary;
            }
            try buildParsedModule(index, bundle, env, file, try childChain(chain, index), false);
            if (modulePtr(index)) |module| module.state = .done;
            markDevDirty(index);
            return index;
        }
        if (std.mem.startsWith(u8, type_value, "url:")) {
            const target_name = type_value["url:".len..];
            const target_bundle = bundleIndex(target_name) orelse
                return fail(
                    "unknown bundle \"{s}\" in url import of \"{s}\": " ++
                        "the bundle attribute must name a configured bundle.",
                    .{ target_name, file },
                );
            const is_js_asset = (module_type == .module or
                module_type == .commonjs) and isJsExtension(file);
            const url_value = if (is_js_asset) blk: {
                // A JS url import is the bundled chunk itself
                // (workers, JS assets): load it in the target
                // bundle as a split point and point at its
                // emitted chunk file via placeholder.
                const js_index = if (dev_shallow) js_blk: {
                    const placeholder = try getOrCreateNodeVariant(target_bundle, null, file, null);
                    if (modulePtr(placeholder)) |m| {
                        if (m.state == .empty) nodes.items[placeholder].module_type = module_type;
                    }
                    break :js_blk placeholder;
                } else try loadAndTransform(
                    target_bundle,
                    null,
                    file,
                    module_type,
                    chain,
                    null,
                );
                try markSplitPoint(js_index);
                break :blk try std.fmt.allocPrint(
                    alloc(),
                    "__jundle_url_js_{d}__",
                    .{js_index},
                );
            } else if (module_type == .css) blk: {
                // A CSS url import is the transformed CSS
                // asset itself: load the CSS module into the
                // target bundle (plugin transforms, scoping,
                // @import inlining, minification all apply)
                // and point at its generated asset file. The
                // filename is known only after CSS generation,
                // so the module carries a placeholder that
                // emission substitutes.
                const css_index = if (dev_shallow) css_blk: {
                    const placeholder = try getOrCreateNodeVariant(target_bundle, null, file, null);
                    if (modulePtr(placeholder)) |m| {
                        if (m.state == .empty) nodes.items[placeholder].module_type = .css;
                    }
                    break :css_blk placeholder;
                } else try loadAndTransform(
                    target_bundle,
                    null,
                    file,
                    .css,
                    chain,
                    null,
                );
                var known = false;
                for (url_css_targets.items) |existing| {
                    if (existing == css_index) known = true;
                }
                if (!known) try url_css_targets.append(alloc(), css_index);
                break :blk try std.fmt.allocPrint(
                    alloc(),
                    "__jundle_url_css_{d}__",
                    .{css_index},
                );
            } else blk: {
                var contents = host.loadFileBytes(alloc(), config.root, file);
                if (contents == null) {
                    _ = host.takeError();
                    contents = try pluginLoadUrl(file);
                }
                var bytes = contents orelse
                    return fail("Failed to load url asset \"{s}\".", .{file});
                // Image/asset transformation plugins: hooks
                // see the raw bytes (Uint8Array) with
                // moduleType "url" and the target bundle name.
                for (config.plugins) |plugin| {
                    if (std.mem.eql(u8, plugin.name, "jundle:cjs-to-esm") or
                        std.mem.eql(u8, plugin.name, "jundle:react")) continue;
                    if (!config.plugin_hooks.transform) continue;
                    if (try pluginTransformUrl(plugin, target_bundle, env, file, bytes)) |transformed| {
                        bytes = transformed;
                    }
                }
                const asset_file = try registerUrlAsset(target_bundle, file, bytes);
                break :blk try std.fmt.allocPrint(alloc(), "/{s}", .{asset_file});
            };
            const source = try std.fmt.allocPrint(
                alloc(),
                "export default {s};\n",
                .{try jsonStringLiteral(url_value)},
            );
            const prepared = try prepareModule(bundle, env, file, variant, source, .module);
            if (modulePtr(index)) |module| {
                module.synthetic_type = prepared.synthetic_type;
                module.tree = prepared.tree;
                module.source = prepared.source;
                module.semantic = prepared.semantic;
                module.records = prepared.records;
                module.jsx_done = prepared.jsx_done;
                module.analysis = prepared.analysis;
                module.link_plan = prepared.link_plan;
                module.asset_registrars = prepared.asset_registrars;
                module.source_maps = prepared.source_maps;
                module.hot_boundary = prepared.hot_boundary;
            }
            try buildParsedModule(index, bundle, env, file, try childChain(chain, index), false);
            if (modulePtr(index)) |module| module.state = .done;
            markDevDirty(index);
            return index;
        }
    }

    // Prepared by background discovery (or help/wait for it)?
    // Not seen: discoveryAwait marks the key seen and returns
    // null, and this thread loads/prepares the module itself.
    const prepared_key = nodes.items[index].key;
    if (try discoveryAwait(prepared_key)) |prepared| {
        if (prepared.err) |err| {
            last_error = prepared.message;
            return err;
        }
        if (modulePtr(index)) |module| {
            module.synthetic_type = prepared.synthetic_type;
            module.css = prepared.css;
            module.was_commonjs = prepared.was_commonjs;
            module.semantic = prepared.semantic;
            module.records = prepared.records;
            module.jsx_done = prepared.jsx_done;
            module.analysis = prepared.analysis;
            module.link_plan = prepared.link_plan;
            module.asset_registrars = prepared.asset_registrars;
            module.source_maps = prepared.source_maps;
            module.hot_boundary = prepared.hot_boundary;
            module.discovery_scanned = prepared.scanned;
            module.tree = prepared.tree;
            module.source = prepared.source;
        }
        if (prepared.effective_type == .commonjs) {
            return fail(
                "\"{s}\" is a CommonJS module, but the cjsToEsm plugin is not enabled. " ++
                    "Add cjsToEsm() from \"jundle/plugins/cjs-to-esm\" to the plugins array " ++
                    "to bundle CommonJS modules, or mark it external.",
                .{file},
            );
        }
        if (prepared.effective_type != .module) {
            return fail("Module type {s} not supported for {s}", .{ @tagName(prepared.effective_type), file });
        }
        try buildParsedModule(index, bundle, env, file, try childChain(chain, index), false);
        if (modulePtr(index)) |module| module.state = .done;
        markDevDirty(index);
        return index;
    }

    // Load source.
    var source: []const u8 = undefined;
    var effective_type = module_type;
    if (variant != null and std.mem.eql(u8, variant.?, "empty")) {
        // Browser-map `false`: no file is loaded (it may not
        // exist); prepareModule synthesizes the empty module.
        source = "";
        effective_type = .empty;
    } else if (isManifestSpecifier(file)) {
        source = "export default {};\nexport const referenceExports = {};\nexport const serverReferenceExports = {};\n";
        effective_type = .module;
    } else {
        // Native-first loading: plain files read directly in the
        // core; plugin load hooks are the fallback for virtual
        // ids and native misses (unknown/slow path second).
        var loaded: ?[]const u8 = if (isVirtualId(file)) null else try hostLoad(file);
        if (loaded == null) {
            // Plugin load hooks (fallback).
            {
                var payload: std.ArrayList(u8) = .empty;
                const writer = bufWriter(&payload);
                try writer.writeAll("{\"id\":");
                try jsonEscape(writer, file);
                try writer.writeAll(",\"moduleType\":");
                try jsonEscape(writer, variant orelse @tagName(module_type));
                try writer.writeByte('}');
                if (try hostPlugin("load", payload.items)) |result| {
                    const parsed = std.json.parseFromSlice(Json, alloc(), result, .{}) catch
                        return fail("plugin load hook returned invalid JSON", .{});
                    loaded = jsonString(jsonGet(parsed.value, "content"));
                    if (type_attr == null) {
                        if (jsonString(jsonGet(parsed.value, "moduleType"))) |type_name| {
                            effective_type = std.meta.stringToEnum(ModuleType, type_name) orelse .module;
                        }
                    }
                }
            }
        }
        source = loaded orelse {
            if (isVirtualId(file)) {
                return fail(
                    "Failed to load virtual module \"{s}\": no plugin load hook returned content for it. " ++
                        "The plugin that resolved this id must also provide a load hook.",
                    .{file},
                );
            }
            return fail("Failed to load \"{s}\".", .{file});
        };
    }

    const prepared = try prepareModule(bundle, env, file, variant, source, effective_type);
    source = prepared.source;
    effective_type = prepared.effective_type;
    const tree = prepared.tree;
    if (modulePtr(index)) |module| {
        module.synthetic_type = prepared.synthetic_type;
        module.css = prepared.css;
        module.was_commonjs = prepared.was_commonjs;
        module.semantic = prepared.semantic;
        module.records = prepared.records;
        module.jsx_done = prepared.jsx_done;
        module.analysis = prepared.analysis;
        module.link_plan = prepared.link_plan;
        module.asset_registrars = prepared.asset_registrars;
        module.source_maps = prepared.source_maps;
        module.hot_boundary = prepared.hot_boundary;
    }
    if (effective_type == .commonjs) {
        return fail(
            "\"{s}\" is a CommonJS module, but the cjsToEsm plugin is not enabled. " ++
                "Add cjsToEsm() from \"jundle/plugins/cjs-to-esm\" to the plugins array " ++
                "to bundle CommonJS modules, or mark it external.",
            .{file},
        );
    }
    if (effective_type != .module) {
        return fail("Module type {s} not supported for {s}", .{ @tagName(effective_type), file });
    }

    if (modulePtr(index)) |module| {
        module.tree = tree;
        module.source = source;
    }
    try buildParsedModule(index, bundle, env, file, try childChain(chain, index), false);
    if (modulePtr(index)) |module| module.state = .done;
    markDevDirty(index);
    return index;
}

/// DFS ancestor chain extended by one, exact-size: the
/// ArrayList version growth-allocated per module on the
/// main thread.
fn childChain(chain: []const usize, index: usize) BuildError![]const usize {
    const out = try alloc().alloc(usize, chain.len + 1);
    @memcpy(out[0..chain.len], chain);
    out[chain.len] = index;
    return out;
}

/// Load an already-resolved target (link plans carry the
/// resolution from discovery workers).
fn loadResolvedTarget(
    bundle: usize,
    env: ?[]const u8,
    resolved: Resolved,
    chain: []const usize,
    attrs: ImportAttrs,
) BuildError!usize {
    if (resolved.external) {
        return getOrCreateNode(null, null, resolved.id);
    }
    if (attrs.type_ == null and resolved.from_plugin and
        (resolved.module_type == .json or resolved.module_type == .text))
    {
        return loadAndTransform(
            bundle,
            env,
            resolved.id,
            .module,
            chain,
            @tagName(resolved.module_type),
        );
    }
    return loadAndTransform(bundle, env, resolved.id, resolved.module_type, chain, effectiveTypeAttr(attrs));
}

/// Resolve + load an import/re-export target (PORT.md §2).
fn resolveAndLoad(
    bundle: usize,
    env: ?[]const u8,
    spec: []const u8,
    importer: []const u8,
    chain: []const usize,
    attrs: ImportAttrs,
) BuildError!usize {
    // Graph-ID fast path.
    if (parseKey(spec)) |parsed| {
        if (nodeIndexFor(parsed.bundle, parsed.env, parsed.file, parsed.variant)) |existing| {
            if (nodes.items[existing].kind == .module and
                modulePtr(existing).?.state == .building and
                modulePtr(existing).?.tree == null)
            {
                return loadAndTransform(
                    parsed.bundle.?,
                    parsed.env,
                    parsed.file,
                    .module,
                    chain,
                    parsed.variant,
                );
            }
            return existing;
        }
    }
    const resolved = try resolveSpecifier(bundle, env, spec, importer, attrs);
    return loadResolvedTarget(bundle, env, resolved, chain, attrs);
}

/// Dev placeholder for a resolved target: identity node only,
/// no transform. Mirrors loadResolvedTarget's variant and
/// plugin json/text handling; the resolved module type is
/// remembered for on-request loading.
fn placeholderTarget(
    bundle: usize,
    env: ?[]const u8,
    resolved: Resolved,
    attrs: ImportAttrs,
) BuildError!usize {
    if (resolved.external) {
        return getOrCreateNode(null, null, resolved.id);
    }
    if (attrs.type_ == null and resolved.from_plugin and
        (resolved.module_type == .json or resolved.module_type == .text))
    {
        const index = try getOrCreateNodeVariant(
            bundle,
            env,
            resolved.id,
            @tagName(resolved.module_type),
        );
        if (modulePtr(index)) |module| {
            if (module.state == .empty) nodes.items[index].module_type = .module;
        }
        markDevDirty(index);
        return index;
    }
    const variant = variantFor(resolved.module_type, effectiveTypeAttr(attrs));
    const index = try getOrCreateNodeVariant(bundle, env, resolved.id, variant);
    if (modulePtr(index)) |module| {
        if (module.state == .empty) nodes.items[index].module_type = resolved.module_type;
    }
    markDevDirty(index);
    return index;
}

/// Resolve + placeholder (dev). A canonical graph id names
/// its node directly, creating the placeholder when the
/// module has not been discovered yet.
fn resolveAndPlaceholder(
    bundle: usize,
    env: ?[]const u8,
    spec: []const u8,
    importer: []const u8,
    attrs: ImportAttrs,
) BuildError!usize {
    if (parseKey(spec)) |parsed| {
        if (nodeIndexFor(parsed.bundle, parsed.env, parsed.file, parsed.variant)) |existing| {
            return existing;
        }
        if (parsed.external) return getOrCreateNode(null, null, parsed.file);
        const index = try getOrCreateNodeVariant(
            parsed.bundle.?,
            parsed.env,
            parsed.file,
            parsed.variant,
        );
        if (modulePtr(index)) |module| {
            if (module.state == .empty) {
                // Infer like the resolver: unknown extensions
                // (Vue SFCs, Svelte) must reach plugin
                // transforms pre-parse, not parse as JS.
                nodes.items[index].module_type = if (parsed.variant != null)
                    .module
                else if (std.mem.endsWith(u8, parsed.file, ".css"))
                    .css
                else if (std.mem.endsWith(u8, parsed.file, ".json"))
                    .json
                else if (std.mem.endsWith(u8, parsed.file, ".cjs") or
                    std.mem.endsWith(u8, parsed.file, ".cts"))
                    .commonjs
                else if (std.mem.endsWith(u8, parsed.file, ".js") or
                    std.mem.endsWith(u8, parsed.file, ".jsx") or
                    std.mem.endsWith(u8, parsed.file, ".mjs") or
                    std.mem.endsWith(u8, parsed.file, ".mts") or
                    std.mem.endsWith(u8, parsed.file, ".ts") or
                    std.mem.endsWith(u8, parsed.file, ".tsx") or
                    std.mem.indexOfScalar(u8, std.fs.path.basename(parsed.file), '.') == null)
                    .module
                else
                    .unknown;
            }
        }
        return index;
    }
    const resolved = try resolveSpecifier(bundle, env, spec, importer, attrs);
    return placeholderTarget(bundle, env, resolved, attrs);
}

/// Transform a dev placeholder shallowly (its own imports
/// link to placeholders). Reference/external nodes and
/// already-loaded modules return as-is.
fn devEnsureLoaded(index: usize) BuildError!usize {
    const node = nodes.items[index];
    const module = modulePtr(index) orelse return index;
    if (module.state != .empty) return index;
    const bundle = node.bundle orelse return index;
    return loadAndTransform(bundle, node.env, node.file, node.module_type, &.{}, node.variant);
}

/// Load the export-resolution closure of a module shallowly:
/// the module itself, star/re-export/namespace targets, and
/// local exports backed by a static import, recursively.
/// Ordinary imports are not followed, so barrels resolve
/// without transforming the whole graph.
fn ensureExportClosure(index: usize) BuildError!void {
    var seen = std.AutoHashMap(usize, void).init(alloc());
    try ensureExportClosureInner(index, &seen);
}

fn ensureExportClosureInner(
    index: usize,
    seen: *std.AutoHashMap(usize, void),
) BuildError!void {
    if (seen.contains(index)) return;
    try seen.put(index, {});
    const target = followReference(index);
    if (target != index) {
        if (seen.contains(target)) return;
        try seen.put(target, {});
    }
    if (nodes.items[target].kind == .external) return;
    _ = try devEnsureLoaded(target);
    const module = modulePtr(target) orelse return;
    // Capture slices before recursive loads append nodes
    // (the module pointer into nodes.items may dangle).
    const exports = module.exports;
    const imports = module.imports;
    for (exports) |ref| {
        if (ref.type_only) continue;
        if ((ref.kind == .star or ref.kind == .re_export or ref.kind == .namespace) and
            ref.from != null)
        {
            try ensureExportClosureInner(ref.from.?, seen);
            continue;
        }
        if (ref.local) |local| {
            for (imports) |import_ref| {
                if (import_ref.kind != .static) continue;
                for (import_ref.bindings) |binding| {
                    if (binding.type_only) continue;
                    if (!std.mem.eql(u8, binding.local, local)) continue;
                    if (std.mem.eql(u8, binding.imported, "*")) continue;
                    try ensureExportClosureInner(import_ref.target, seen);
                }
            }
        }
    }
}

/// Link target loading: full DFS in production, placeholder
/// in dev (true shallow transform-on-request).
fn loadTarget(
    bundle: usize,
    env: ?[]const u8,
    resolved: Resolved,
    chain: []const usize,
    attrs: ImportAttrs,
) BuildError!usize {
    if (dev_shallow) return placeholderTarget(bundle, env, resolved, attrs);
    return loadResolvedTarget(bundle, env, resolved, chain, attrs);
}

fn resolveTarget(
    bundle: usize,
    env: ?[]const u8,
    spec: []const u8,
    importer: []const u8,
    chain: []const usize,
    attrs: ImportAttrs,
) BuildError!usize {
    if (dev_shallow) return resolveAndPlaceholder(bundle, env, spec, importer, attrs);
    return resolveAndLoad(bundle, env, spec, importer, chain, attrs);
}

fn manifestGate(spec: []const u8, bundle: usize, env: ?[]const u8) BuildError!void {
    if (!isManifestSpecifier(spec)) return;
    const contexts = contextsFor(bundle, env);
    const is_client = contextsIntersect(contexts, canonicalContexts(config.client_bundle));
    const is_server = contextsIntersect(contexts, canonicalContexts(config.server_bundle));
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

fn importAttributes(tree: *ast.Tree, decl_node: NodeIndex) ImportAttrs {
    const decl = switch (tree.data(decl_node)) {
        .import_declaration => |d| d,
        .export_named_declaration => |d| return importAttributesFrom(tree, d.attributes),
        .export_all_declaration => |d| return importAttributesFrom(tree, d.attributes),
        else => return .{},
    };
    return importAttributesFrom(tree, decl.attributes);
}

fn importAttributesFrom(tree: *ast.Tree, attributes: ast.IndexRange) ImportAttrs {
    var attrs: ImportAttrs = .{};
    for (tree.extra(attributes)) |attr_node| {
        const attr = switch (tree.data(attr_node)) {
            .import_attribute => |a| a,
            else => continue,
        };
        const key = nodeName(tree, attr.key);
        if (std.mem.eql(u8, key, "env")) {
            attrs.env = nodeName(tree, attr.value);
        } else if (std.mem.eql(u8, key, "type")) {
            attrs.type_ = nodeName(tree, attr.value);
            attrs.type_span = tree.span(attr.value);
        } else if (std.mem.eql(u8, key, "bundle")) {
            attrs.bundle = nodeName(tree, attr.value);
            attrs.bundle_span = tree.span(attr.value);
        }
    }
    return attrs;
}

/// Only "json" and "text" type attributes are supported (the TC39
/// JSON modules and import-text proposals). Anything else is a
/// detailed error at the attribute value, as hosts reject unknown
/// type values rather than ignoring them.
fn validateTypeAttr(attrs: ImportAttrs, file: []const u8, source: []const u8) BuildError!void {
    const type_value = attrs.type_ orelse {
        if (attrs.bundle != null) {
            return failAt(
                file,
                source,
                attrs.bundle_span,
                "the \"bundle\" import attribute is only valid with " ++
                    "{{ type: \"url\", bundle: \"...\" }} or " ++
                    "{{ type: \"assets\", bundle: \"...\" }}.",
                .{},
            );
        }
        return;
    };
    if (std.mem.eql(u8, type_value, "json") or std.mem.eql(u8, type_value, "text")) {
        if (attrs.bundle != null) {
            return failAt(
                file,
                source,
                attrs.bundle_span,
                "the \"bundle\" import attribute is only valid with " ++
                    "{{ type: \"url\", bundle: \"...\" }} or " ++
                    "{{ type: \"assets\", bundle: \"...\" }}.",
                .{},
            );
        }
        return;
    }
    if (std.mem.eql(u8, type_value, "url") or
        std.mem.eql(u8, type_value, "assets"))
    {
        // bundle defaults to the client bundle.
        const bundle_name = attrs.bundle orelse return;
        if (bundleIndex(bundle_name) == null) {
            return failAt(
                file,
                source,
                attrs.bundle_span,
                "unknown bundle \"{s}\" in {s} import: the bundle " ++
                    "attribute must name a configured bundle.",
                .{ bundle_name, type_value },
            );
        }
        return;
    }
    return failAt(
        file,
        source,
        attrs.type_span,
        "unsupported import attribute type \"{s}\": supported types are \"json\" " ++
            "(JSON modules), \"text\" (import text), \"url\" (asset URL), " ++
            "and \"assets\" (entry assets). " ++
            "Remove the type attribute to import the module as JavaScript.",
        .{type_value},
    );
}

/// Attributes of a dynamic import's options argument:
/// import(spec, { with: { type: "json", env: "..." } }). The
/// options must be statically analyzable object literals — the
/// bundler has to know the module type at build time.
fn dynamicImportAttrs(
    tree: *ast.Tree,
    expr: ast.ImportExpression,
    file: []const u8,
    source: []const u8,
) BuildError!ImportAttrs {
    if (expr.options == .null) return .{};
    const options = switch (tree.data(expr.options)) {
        .object_expression => |o| o,
        else => return failAt(
            file,
            source,
            tree.span(expr.options),
            "dynamic import options must be an object literal so import " ++
                "attributes (with: {{ type: \"json\" }}) are known at build time.",
            .{},
        ),
    };
    var attrs: ImportAttrs = .{};
    for (tree.extra(options.properties)) |prop_node| {
        const prop = switch (tree.data(prop_node)) {
            .object_property => |prop| prop,
            else => return failAt(
                file,
                source,
                tree.span(prop_node),
                "dynamic import options must be a plain object literal " ++
                    "(no spread) so import attributes are known at build time.",
                .{},
            ),
        };
        if (prop.computed or !std.mem.eql(u8, nodeName(tree, prop.key), "with")) continue;
        const with_object = switch (tree.data(prop.value)) {
            .object_expression => |o| o,
            else => return failAt(
                file,
                source,
                tree.span(prop.value),
                "dynamic import \"with\" attributes must be an object literal " ++
                    "with string values, e.g. {{ with: {{ type: \"json\" }} }}.",
                .{},
            ),
        };
        for (tree.extra(with_object.properties)) |attr_node| {
            const attr = switch (tree.data(attr_node)) {
                .object_property => |a| a,
                else => return failAt(
                    file,
                    source,
                    tree.span(attr_node),
                    "dynamic import \"with\" attributes must be plain " ++
                        "key/value pairs with string values.",
                    .{},
                ),
            };
            if (attr.computed) continue;
            const key = nodeName(tree, attr.key);
            const is_env = std.mem.eql(u8, key, "env");
            const is_type = std.mem.eql(u8, key, "type");
            const is_bundle = std.mem.eql(u8, key, "bundle");
            if (!is_env and !is_type and !is_bundle) continue;
            if (tree.data(attr.value) != .string_literal) {
                return failAt(
                    file,
                    source,
                    tree.span(attr.value),
                    "import attribute \"{s}\" must be a string literal.",
                    .{key},
                );
            }
            if (is_env) {
                attrs.env = nodeName(tree, attr.value);
            } else if (is_bundle) {
                attrs.bundle = nodeName(tree, attr.value);
                attrs.bundle_span = tree.span(attr.value);
            } else {
                attrs.type_ = nodeName(tree, attr.value);
                attrs.type_span = tree.span(attr.value);
            }
        }
    }
    return attrs;
}

/// Remove the `with` property from a dynamic import's options once
/// the target is bundled internally: the emitted chunk is plain
/// JavaScript, so a leftover type attribute would fail at runtime.
fn stripDynamicImportAttrs(tree: *ast.Tree, expr_node: NodeIndex) BuildError!void {
    const expr = switch (tree.data(expr_node)) {
        .import_expression => |e| e,
        else => return,
    };
    if (expr.options == .null) return;
    const options = switch (tree.data(expr.options)) {
        .object_expression => |o| o,
        else => return,
    };
    var kept: std.ArrayList(NodeIndex) = .empty;
    for (tree.extra(options.properties)) |prop_node| {
        const prop = switch (tree.data(prop_node)) {
            .object_property => |prop| prop,
            else => {
                try kept.append(alloc(), prop_node);
                continue;
            },
        };
        if (!prop.computed and std.mem.eql(u8, nodeName(tree, prop.key), "with")) continue;
        try kept.append(alloc(), prop_node);
    }
    if (kept.items.len == 0) {
        var updated = expr;
        updated.options = .null;
        tree.setData(expr_node, .{ .import_expression = updated });
    } else {
        tree.setData(expr.options, .{ .object_expression = .{
            .properties = try tree.addExtra(kept.items),
        } });
    }
}

/// Namespace re-export desugar: `export * as ns from "m"` ->
/// `import * as ns from "m"; export { ns };` (PORT.md §2).
/// The desugared import must not reuse a name the module
/// already binds at the top level: `import * as X from "m";
/// export * as X from "m";` is legal ESM (the export
/// re-exports without binding X locally), but desugaring the
/// export into a second `import * as X` would be a duplicate
/// declaration. A colliding name gets a generated local
/// instead (`export { __jundle_ns_export_N as X };`).
fn desugarNamespaceExports(tree: *ast.Tree) BuildError!void {
    var bound = std.StringHashMap(void).init(alloc());
    for (bodyOf(tree)) |stmt| {
        switch (tree.data(stmt)) {
            .import_declaration => |decl| {
                for (tree.extra(decl.specifiers)) |spec_node| {
                    const local = switch (tree.data(spec_node)) {
                        inline .import_specifier, .import_default_specifier, .import_namespace_specifier => |spec| spec.local,
                        else => continue,
                    };
                    try bound.put(nodeName(tree, local), {});
                }
            },
            .export_named_declaration => |decl| {
                if (decl.declaration != .null) {
                    for (try declaredNames(tree, decl.declaration)) |name| try bound.put(name, {});
                }
            },
            .variable_declaration, .function, .class => {
                for (try declaredNames(tree, stmt)) |name| try bound.put(name, {});
            },
            else => {},
        }
    }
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
        const local = if (isIdentifier(exported_name) and !bound.contains(exported_name))
            exported_name
        else blk: {
            while (true) {
                const generated = try std.fmt.allocPrint(alloc(), "__jundle_ns_export_{d}", .{counter});
                counter += 1;
                if (!bound.contains(generated)) break :blk generated;
            }
        };
        try bound.put(local, {});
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

fn recordCssImport(importer: usize, target: usize, order: usize) BuildError!void {
    markDevDirty(importer);
    const assoc = try css_imports.getOrPut(importer);
    if (!assoc.found_existing) assoc.value_ptr.* = .empty;
    for (assoc.value_ptr.items) |existing| {
        if (existing.target == target) return;
    }
    try assoc.value_ptr.append(alloc(), .{ .target = target, .order = order });
}

/// Resolve a CSS module's @import deps through the graph:
/// each dep is a CSS node in the client bundle (asset
/// linking like client-entry), inlined into this module's
/// asset at generation. External @imports stay in the
/// stylesheet and are hoisted at generation.
fn loadCssDeps(
    index: usize,
    bundle: usize,
    file: []const u8,
    chain: []const usize,
) BuildError!void {
    const module = modulePtr(index) orelse return;
    const css = module.css orelse return;
    if (css.deps_loaded) return;
    css.deps_loaded = true;
    const imports = css_mod.scanImports(alloc(), css.source) catch |err| return oom(err);
    var deps: std.ArrayList(CssDep) = .empty;
    const client_bundle = bundleIndex(config.client_bundle) orelse bundle;
    for (imports) |import| {
        if (css_mod.isExternalUrl(import.spec)) continue;
        const target = try resolveTarget(client_bundle, null, import.spec, file, chain, .{});
        const target_module = modulePtr(target) orelse
            return fail("@import \"{s}\" in {s} did not resolve to a CSS module.", .{ import.spec, file });
        // In dev the dep is a placeholder; devCss loads the
        // closure and validates there.
        if (!dev_shallow and target_module.css == null) {
            return fail("@import \"{s}\" in {s} did not resolve to a CSS module.", .{ import.spec, file });
        }
        try deps.append(alloc(), .{ .target = target, .condition = import.condition });
        try recordCssImport(index, target, 0);
    }
    css.deps = deps.items;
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
    if (!modulePtr(index).?.jsx_done) {
        // JSX + desugar always both run (PORT.md §10.4 fix).
        {
            const start = profile.begin();
            defer profile.end(.jsx, start);
            _ = transforms.transformJsx(tree) catch |err| switch (err) {
                error.OutOfMemory => return oom(error.OutOfMemory),
                error.InvalidJsx => return fail("Invalid JSX in {s}", .{file}),
            };
        }
        try desugarNamespaceExports(tree);
        modulePtr(index).?.jsx_done = true;
        modulePtr(index).?.semantic = null;
        modulePtr(index).?.analysis = null;
        modulePtr(index).?.records = null;
        modulePtr(index).?.link_plan = null;
        modulePtr(index).?.discovery_scanned = false;
    }

    // Directive scan: sequential, first routing directive wins.
    var is_client = false;
    var is_server = false;
    var is_server_entry = false;
    // At most a handful of leading directives: a small list
    // beats a hash map allocated/put per module on the DFS.
    var strip: std.ArrayList(NodeIndex) = .empty;
    for (bodyOf(tree)) |stmt| {
        if (tree.data(stmt) != .directive) break;
        const directive = directiveOf(tree, stmt) orelse continue;
        switch (directive) {
            .client_entry => {
                if (!std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle)) {
                    const client_bundle = bundleIndex(config.client_bundle) orelse
                        return fail("No client bundle \"{s}\" configured.", .{config.client_bundle});
                    const target = if (dev_shallow) blk: {
                        const placeholder = try getOrCreateNodeVariant(client_bundle, null, file, null);
                        if (modulePtr(placeholder)) |m| {
                            if (m.state == .empty) nodes.items[placeholder].module_type = .module;
                        }
                        break :blk placeholder;
                    } else try loadAndTransform(client_bundle, null, file, .module, chain, null);
                    try addToBundleList(&config.bundles[client_bundle].entry_nodes, target);
                    // Install bare client-entry reference here.
                    nodes.items[index].kind = .{ .client_entry = target };
                    return;
                }
                try strip.append(alloc(), stmt);
            },
            .server_entry => {
                if (std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle)) {
                    return failAt(file, modulePtr(index).?.source, tree.span(stmt), "Server module {s} imported in client bundle.", .{file});
                }
                is_server_entry = true;
                try addToBundleList(&config.bundles[bundle].server_entries, index);
                try strip.append(alloc(), stmt);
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
                try strip.append(alloc(), stmt);
            },
        }
    }
    if (strip.items.len > 0) {
        var body: std.ArrayList(NodeIndex) = .empty;
        try body.ensureTotalCapacity(alloc(), bodyOf(tree).len);
        for (bodyOf(tree)) |stmt| {
            if (std.mem.indexOfScalar(NodeIndex, strip.items, stmt) == null)
                try body.append(alloc(), stmt);
        }
        try setBody(tree, body.items);
        modulePtr(index).?.analysis = null;
    }
    if (modulePtr(index)) |module| {
        module.client = is_client;
        module.server_entry = is_server_entry;
    }

    // React asset transforms (PORT.md §6). Style preinit
    // runs on BOTH server and client transforms: components
    // render in both places and both need their styles.
    if (is_server_entry and modulePtr(index).?.asset_registrars.len > 0) {
        try assetTransform(index, bundle, env, file, .framework_server_entry);
    } else if (reactPlugin() != null) {
        if (is_server_entry) {
            try assetTransform(index, bundle, env, file, .server_entry);
        } else if (is_client and
            !std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle))
        {
            // SSR copy: client-context graph outside client bundle.
            if (contextsIntersect(
                contextsFor(bundle, env),
                canonicalContexts(config.client_bundle),
            )) {
                try assetTransform(index, bundle, env, file, .client);
            }
        } else if (std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle) and
            (is_client or moduleImportsCss(index)))
        {
            // Client-bundle copy: same component rendering in
            // the browser loads its styles itself.
            try assetTransform(index, bundle, env, file, .client_bundle);
        }
    }

    // In-place "use server" registration (PORT.md §2/§6). Unlike
    // jundle-js, registration is appended to the transformed tree,
    // not generated from original source text (§10.5). Runs in
    // plugin order: react registers natively in Zig; generic
    // plugins chain transformServerModuleForServerGraph, each
    // seeing the previous result. Works without react present.
    if (is_server and !server_transformed) {
        const contexts = contextsFor(bundle, env);
        if (contextsIntersect(contexts, canonicalContexts(config.server_bundle))) {
            // Addressable like a cross-context split point: the
            // manifest loader must resolve its exports by name
            // from the chunk facade.
            modulePtr(index).?.server = true;
            try markSplitPoint(index);
            for (config.plugins) |plugin| {
                if (std.mem.eql(u8, plugin.name, "jundle:cjs-to-esm")) continue;
                if (std.mem.eql(u8, plugin.name, "jundle:react")) {
                    try registerServerReferences(index);
                    continue;
                }
                if (!config.plugin_hooks.transform_server_server) continue;
                const content = try printWithPlaceholders(index);
                var args: std.ArrayList(u8) = .empty;
                const writer = bufWriter(&args);
                try writer.writeAll("{\"plugin\":");
                try jsonEscape(writer, plugin.name);
                try writer.writeAll(",\"id\":");
                try jsonEscape(writer, file);
                try writer.writeAll(",\"key\":");
                try jsonEscape(writer, nodes.items[index].key);
                try writer.writeAll(",\"exports\":");
                try writeRecordExportsJson(index, writer);
                try writer.writeAll(",\"context\":");
                try writeContextsJson(writer, contexts);
                try writer.writeAll(",\"bundleName\":");
                try jsonEscape(writer, config.bundles[bundle].name);
                try writer.writeByte('}');
                const result = (try pluginCrossTransform(
                    "transformServerModuleForServerGraph",
                    args.items,
                    content,
                    file,
                )) orelse continue;
                try applyCrossResult(index, result);
                const new_tree = try alloc().create(ast.Tree);
                new_tree.* = parseTree(result.source, .{
                    .lang = .fromPath(file),
                    .source_type = .module,
                    .preserve_parens = false,
                }) catch |err| return oom(err);
                try checkParseDiagnostics(file, result.source, new_tree);
                if (modulePtr(index)) |module| {
                    module.tree = new_tree;
                    module.source = result.source;
                    module.semantic = null;
                    module.analysis = null;
                    module.records = null;
                    module.link_plan = null;
                    module.discovery_scanned = false;
                    module.placeholders.clearRetainingCapacity();
                }
                {
                    const start = profile.begin();
                    defer profile.end(.jsx, start);
                    _ = transforms.transformJsx(new_tree) catch |err| switch (err) {
                        error.OutOfMemory => return oom(error.OutOfMemory),
                        error.InvalidJsx => return fail("Invalid JSX in {s}", .{file}),
                    };
                }
                try desugarNamespaceExports(new_tree);
                try internPlaceholders(index);
                modulePtr(index).?.jsx_done = true;
            }
            modulePtr(index).?.semantic = null;
            modulePtr(index).?.analysis = null;
            modulePtr(index).?.records = null;
            modulePtr(index).?.link_plan = null;
            modulePtr(index).?.discovery_scanned = false;
            // Re-run parse-stage transforms on generated code is not
            // needed (plain JS, no JSX/desugar forms), but linking
            // below sees the appended import/registrations.
        }
    }

    // Plugin transforms may emit placeholder literals (e.g.
    // the Solid plugin's `$$moduleUrl` client reference) in
    // ordinary modules, not only in the asset/reference
    // modules core generates itself: intern them all here,
    // before linking. Already-interned literals are blanked,
    // so the earlier interns above stay authoritative. The
    // source check keeps the tree scan off modules that
    // cannot carry a placeholder literal.
    if (std.mem.indexOf(u8, modulePtr(index).?.source, "jundle:") != null) {
        try internPlaceholders(index);
    }
    try linkModule(index, bundle, env, file, chain);
    try loadCssDeps(index, bundle, file, chain);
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
            const prefixes = [_]struct { prefix: []const u8, kind: enum { client_ref, client_module_url, server_ref, entries, deps, preload, css_assets, assets_scripts, assets_preloads, assets_styles } }{
                .{ .prefix = "jundle:client-reference:", .kind = .client_ref },
                .{ .prefix = "jundle:client-module-url:", .kind = .client_module_url },
                .{ .prefix = "jundle:server-reference:", .kind = .server_ref },
                .{ .prefix = "jundle:client-entries:", .kind = .entries },
                .{ .prefix = "jundle:client-entry-deps:", .kind = .deps },
                .{ .prefix = "jundle:client-module-preload:", .kind = .preload },
                .{ .prefix = "jundle:css-assets:", .kind = .css_assets },
                .{ .prefix = "jundle:assets-scripts:", .kind = .assets_scripts },
                .{ .prefix = "jundle:assets-preloads:", .kind = .assets_preloads },
                .{ .prefix = "jundle:assets-styles:", .kind = .assets_styles },
            };
            for (prefixes) |entry| {
                if (!std.mem.startsWith(u8, value, entry.prefix)) continue;
                const rest = value[entry.prefix.len..];
                const hash = std.mem.lastIndexOfScalar(u8, rest, '#');
                const key = if (hash) |h| rest[0..h] else rest;
                const target = node_by_key.get(key) orelse index;
                break :blk switch (entry.kind) {
                    .client_ref, .client_module_url => .{ .client_reference = .{
                        .target = target,
                        .export_name = if (hash) |h| rest[h + 1 ..] else null,
                        .optional = entry.kind == .client_module_url,
                    } },
                    .server_ref => .{ .server_reference = .{
                        .target = target,
                        .export_name = if (hash) |h| rest[h + 1 ..] else null,
                    } },
                    .entries => .{ .client_entries = target },
                    .deps => .{ .client_entry_deps = target },
                    .preload => .{ .client_module_preload = target },
                    .css_assets => .{ .css_assets = target },
                    .assets_scripts => .{ .assets_scripts = target },
                    .assets_preloads => .{ .assets_preloads = target },
                    .assets_styles => .{ .assets_styles = target },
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
    const semantic = modulePtr(index).?.semantic orelse
        analyzeSemantic(tree) catch |err| return oom(err);
    const records = modulePtr(index).?.records orelse
        parser.semantic.module_record.collect(tree, &semantic) catch |err| return oom(err);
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

/// Export refs as JSON for cross-context hook args:
/// [{ name, kind, local }] (+ typeOnly for server-module args).
fn writeExportRefsJson(
    writer: anytype,
    refs: []const ExportRef,
    include_type_only: bool,
) BuildError!void {
    try writer.writeByte('[');
    for (refs, 0..) |ref, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        if (ref.name) |name| try jsonEscape(writer, name) else try writer.writeAll("null");
        try writer.writeAll(",\"kind\":");
        try jsonEscape(writer, @tagName(ref.kind));
        try writer.writeAll(",\"local\":");
        if (ref.local) |local| try jsonEscape(writer, local) else try writer.writeAll("null");
        if (include_type_only) {
            try writer.print(",\"typeOnly\":{}", .{ref.type_only});
        }
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

/// Exports of a not-yet-linked module from its parsed records
/// (server-module hook args), as JSON.
fn writeRecordExportsJson(index: usize, writer: anytype) BuildError!void {
    const module = modulePtr(index).?;
    const tree = module.tree.?;
    const semantic = module.semantic orelse blk: {
        const analyzed = analyzeSemantic(tree) catch |err| return oom(err);
        modulePtr(index).?.semantic = analyzed;
        break :blk analyzed;
    };
    const records = module.records orelse blk: {
        const collected = parser.semantic.module_record.collect(tree, &semantic) catch |err| return oom(err);
        modulePtr(index).?.records = collected;
        break :blk collected;
    };
    try writer.writeByte('[');
    for (records.exports, 0..) |record, i| {
        if (i > 0) try writer.writeByte(',');
        const name = tree.string(record.name);
        try writer.writeAll("{\"name\":");
        if (name.len > 0) try jsonEscape(writer, name) else try writer.writeAll("null");
        try writer.writeAll(",\"kind\":");
        try jsonEscape(writer, @tagName(record.kind));
        try writer.writeAll(",\"local\":");
        if (record.symbol != .none) {
            try jsonEscape(writer, tree.string(semantic.symbols[@backingInt(record.symbol)].name));
        } else {
            try writer.writeAll("null");
        }
        try writer.print(",\"typeOnly\":{}}}", .{record.type_only});
    }
    try writer.writeByte(']');
}

/// One generic cross-context hook call. Args JSON is the
/// first payload line; `content` (server-module hook only)
/// follows after the newline. Null when the plugin declines.
fn pluginCrossTransform(
    hook: []const u8,
    args_json: []const u8,
    content: ?[]const u8,
    file: []const u8,
) BuildError!?PluginTransformResult {
    var payload: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&payload);
    try writer.writeAll(args_json);
    if (content) |text| {
        try writer.writeByte('\n');
        try writer.writeAll(text);
    }
    const result = (try hostPlugin(hook, payload.items)) orelse return null;
    return try parseTransformResult(result, file);
}

/// Apply a cross-context result's declared metadata
/// (asset registrar, source map, HMR boundary) to a module.
fn applyCrossResult(index: usize, result: PluginTransformResult) BuildError!void {
    const module = modulePtr(index) orelse return;
    if (result.asset_registrar) |registrar| {
        var registrars: std.ArrayList([]const u8) = .empty;
        for (module.asset_registrars) |existing| try registrars.append(alloc(), existing);
        try addRegistrar(&registrars, registrar);
        modulePtr(index).?.asset_registrars = registrars.items;
    }
    if (result.source_map) |map| {
        var maps: std.ArrayList([]const u8) = .empty;
        for (modulePtr(index).?.source_maps) |existing| try maps.append(alloc(), existing);
        try maps.append(alloc(), map);
        modulePtr(index).?.source_maps = maps.items;
    }
    if (result.hot_boundary) modulePtr(index).?.hot_boundary = true;
}

/// Placeholder literal text for printing a tree faithfully
/// (interned placeholders are blanked in the AST).
fn placeholderLiteral(placeholder: Placeholder) BuildError![]const u8 {
    return switch (placeholder) {
        .client_reference => |ref| if (ref.export_name) |name|
            std.fmt.allocPrint(alloc(), "jundle:client-reference:{s}#{s}", .{ nodes.items[ref.target].key, name })
        else if (ref.optional)
            std.fmt.allocPrint(alloc(), "jundle:client-module-url:{s}", .{nodes.items[ref.target].key})
        else
            std.fmt.allocPrint(alloc(), "jundle:client-reference:{s}", .{nodes.items[ref.target].key}),
        .server_reference => |ref| if (ref.export_name) |name|
            std.fmt.allocPrint(alloc(), "jundle:server-reference:{s}#{s}", .{ nodes.items[ref.target].key, name })
        else
            std.fmt.allocPrint(alloc(), "jundle:server-reference:{s}", .{nodes.items[ref.target].key}),
        .client_entries => |root| std.fmt.allocPrint(alloc(), "jundle:client-entries:{s}", .{nodes.items[root].key}),
        .client_entry_deps => |root| std.fmt.allocPrint(alloc(), "jundle:client-entry-deps:{s}", .{nodes.items[root].key}),
        .client_module_preload => |target| std.fmt.allocPrint(alloc(), "jundle:client-module-preload:{s}", .{nodes.items[target].key}),
        .css_assets => |root| std.fmt.allocPrint(alloc(), "jundle:css-assets:{s}", .{nodes.items[root].key}),
        .assets_scripts => |target| std.fmt.allocPrint(alloc(), "jundle:assets-scripts:{s}", .{nodes.items[target].key}),
        .assets_preloads => |target| std.fmt.allocPrint(alloc(), "jundle:assets-preloads:{s}", .{nodes.items[target].key}),
        .assets_styles => |target| std.fmt.allocPrint(alloc(), "jundle:assets-styles:{s}", .{nodes.items[target].key}),
    };
}

/// Print a module tree with placeholder literals restored,
/// then blank them again in the AST.
fn printWithPlaceholders(index: usize) BuildError![]const u8 {
    const module = modulePtr(index).?;
    const tree = module.tree.?;
    var it = module.placeholders.iterator();
    while (it.next()) |entry| {
        try setStringLiteral(tree, entry.key_ptr.*, try placeholderLiteral(entry.value_ptr.*));
    }
    const printed = generateCode(tree, .{}) catch |err| return oom(err);
    var restore = modulePtr(index).?.placeholders.iterator();
    while (restore.next()) |entry| {
        try setStringLiteral(tree, entry.key_ptr.*, "");
    }
    return printed.code;
}

/// Install generated reference source as a module's tree and
/// link it (JSX + desugar both run, §10.4 fix; no directive
/// scan / define / plugin pipeline).
fn installReferenceModule(
    index: usize,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    chain: []const usize,
    generated: []const u8,
) BuildError!void {
    const tree = try alloc().create(ast.Tree);
    tree.* = parseTree(generated, .{
        .lang = .js,
        .source_type = .module,
        .preserve_parens = false,
    }) catch |err| return oom(err);
    try checkParseDiagnostics(file, generated, tree);
    if (modulePtr(index)) |module| {
        module.tree = tree;
        module.source = generated;
        module.client = false;
        // Cached semantic/records describe the original
        // tree; their string ids are meaningless here.
        module.semantic = null;
        module.analysis = null;
        module.records = null;
        module.link_plan = null;
        module.discovery_scanned = false;
        module.placeholders.clearRetainingCapacity();
    }
    {
        const start = profile.begin();
        defer profile.end(.jsx, start);
        _ = transforms.transformJsx(tree) catch |err| switch (err) {
            error.OutOfMemory => return oom(error.OutOfMemory),
            error.InvalidJsx => return fail("Invalid JSX in generated reference for {s}", .{file}),
        };
    }
    try desugarNamespaceExports(tree);
    try internPlaceholders(index);
    try linkModule(index, bundle, env, file, chain);
}

/// Cross-context routing (PORT.md §2). Returns true if routed.
/// Reference generation runs in plugin order: the react
/// plugin generates natively in Zig; generic plugins use
/// transformClientModuleForServerGraph /
/// transformServerModuleForClientGraph, first non-null wins.
/// No result leaves a bare reference node.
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
    // The canonical graph's context set defines the target
    // side; a graph sharing any of those contexts already
    // builds the module in place.
    const target_contexts = contextsFor(canonical, null);
    if (target_contexts.len == 0) return false;
    const current_contexts = contextsFor(bundle, env);
    if (contextsIntersect(current_contexts, target_contexts)) {
        return false;
    }

    // findTargetGraph: current bundle root, its environments in
    // insertion order, canonical bundle root — the first graph
    // sharing a context with the canonical set.
    var target_bundle: ?usize = null;
    var target_env: ?[]const u8 = null;
    if (contextsIntersect(contextsFor(bundle, null), target_contexts)) {
        target_bundle = bundle;
    }
    if (target_bundle == null) {
        for (config.bundles[bundle].environments) |environment| {
            if (contextsIntersect(
                contextsFor(bundle, environment.name),
                target_contexts,
            )) {
                target_bundle = bundle;
                target_env = environment.name;
                break;
            }
        }
    }
    if (target_bundle == null) {
        target_bundle = canonical;
    }
    const tb = target_bundle.?;

    const split = try loadAndTransform(tb, target_env, file, .module, chain, null);
    try markSplitPoint(split);

    // Canonical copy (client asset / server copy). In dev it
    // is a placeholder; the split point itself loaded
    // shallowly above for export enumeration.
    if (tb != canonical or target_env != null) {
        const canonical_copy = if (dev_shallow) blk: {
            const placeholder = try getOrCreateNodeVariant(canonical, null, file, null);
            if (modulePtr(placeholder)) |m| {
                if (m.state == .empty) nodes.items[placeholder].module_type = .module;
            }
            break :blk placeholder;
        } else try loadAndTransform(canonical, null, file, .module, chain, null);
        try markSplitPoint(canonical_copy);
    }
    if (dev_shallow) try ensureExportClosure(split);

    for (config.plugins) |plugin| {
        if (std.mem.eql(u8, plugin.name, "jundle:cjs-to-esm")) continue;
        if (std.mem.eql(u8, plugin.name, "jundle:react")) {
            const generated = if (is_client_directive)
                try clientReferenceSource(plugin, file, split)
            else
                try serverReferenceSource(plugin, file, split);
            try installReferenceModule(index, bundle, env, file, chain, generated);
            try markReference(index, split);
            return true;
        }
        const hook = if (is_client_directive)
            "transformClientModuleForServerGraph"
        else
            "transformServerModuleForClientGraph";
        const enabled = if (is_client_directive)
            config.plugin_hooks.transform_client
        else
            config.plugin_hooks.transform_server_client;
        if (!enabled) continue;
        var args: std.ArrayList(u8) = .empty;
        const writer = bufWriter(&args);
        try writer.writeAll("{\"plugin\":");
        try jsonEscape(writer, plugin.name);
        try writer.writeAll(",\"id\":");
        try jsonEscape(writer, file);
        try writer.writeAll(",\"target\":");
        try jsonEscape(writer, nodes.items[split].key);
        try writer.writeAll(",\"exports\":");
        try writeExportRefsJson(writer, targetExports(split), false);
        try writer.writeAll(",\"fromContext\":");
        try writeContextsJson(writer, current_contexts);
        try writer.writeAll(",\"toContext\":");
        try writeContextsJson(writer, target_contexts);
        try writer.writeAll(",\"bundleName\":");
        try jsonEscape(writer, config.bundles[bundle].name);
        try writer.writeByte('}');
        const result = (try pluginCrossTransform(hook, args.items, null, file)) orelse continue;
        try installReferenceModule(index, bundle, env, file, chain, result.source);
        try applyCrossResult(index, result);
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

fn collectComponents(tree: *ast.Tree, any_name: bool) BuildError!struct {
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
                if (name.len == 0 or (!any_name and !(name[0] >= 'A' and name[0] <= 'Z'))) continue;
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
                    if (name.len == 0 or (!any_name and !(name[0] >= 'A' and name[0] <= 'Z'))) continue;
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

fn moduleImportsCss(index: usize) bool {
    const module = modulePtr(index) orelse return false;
    if (module.link_plan) |plan| {
        for (plan.statics) |entry| {
            if (entryIsCss(entry.spec, entry.resolved)) return true;
        }
        return false;
    }
    const tree = module.tree orelse return false;
    for (bodyOf(tree)) |stmt| {
        switch (tree.data(stmt)) {
            .import_declaration => |decl| {
                if (std.mem.endsWith(u8, nodeName(tree, decl.source), ".css")) return true;
            },
            else => {},
        }
    }
    return false;
}

fn assetTransform(
    index: usize,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    kind: enum { server_entry, client, client_bundle, framework_server_entry },
) BuildError!void {
    _ = bundle;
    _ = env;
    const tree = modulePtr(index).?.tree.?;
    const plugin = reactPlugin();
    const collected = try collectComponents(tree, kind == .framework_server_entry);

    // Uncollected capital export (client only).
    var uncollected = false;
    if (kind == .client or kind == .client_bundle) {
        const records = modulePtr(index).?.records orelse try analyzeRecords(tree);
        for (records.exports) |record| {
            if (record.type_only) continue;
            const name = tree.string(record.name);
            if (name.len == 0 or !(name[0] >= 'A' and name[0] <= 'Z')) continue;
            if (!collected.local_names.contains(name)) uncollected = true;
        }
    }
    // Client-bundle modules importing CSS get a top-level
    // style helper even without a collected component.
    if (kind == .client_bundle and collected.components.len == 0) uncollected = true;
    // Framework server entries may export a router instead of
    // a render function (Remix); register assets at load.
    if (kind == .framework_server_entry and collected.components.len == 0)
        uncollected = true;
    if (collected.components.len == 0 and !uncollected) return;
    // Helper injection rewrites the tree: cached semantic
    // model/records no longer describe it.
    modulePtr(index).?.semantic = null;
    modulePtr(index).?.analysis = null;
    modulePtr(index).?.records = null;
    modulePtr(index).?.link_plan = null;
    modulePtr(index).?.discovery_scanned = false;

    const suffix = helperSuffix(file);
    const helper = try std.fmt.allocPrint(alloc(), "preinitAssets{s}", .{suffix});
    const key = nodes.items[index].key;

    var helper_source: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&helper_source);
    switch (kind) {
        .server_entry => {
            try writer.print(
                "import {{ preinitModule as __jundle_preinitModule_{s}, preloadModule as __jundle_preloadModule_{s}, preinit as __jundle_preinitStyle_{s} }} from \"react-dom\";\n",
                .{ suffix, suffix, suffix },
            );
            try writer.print(
                "import {{ getNonceRef as __jundle_getNonceRef_{s} }} from {s};\n",
                .{ suffix, try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "{s}/server", .{plugin.?.server_dom})) },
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
                "  for (const dep of [{s}]) {{\n    __jundle_preloadModule_{s}(dep, {{ as: \"script\", nonce: ref.nonce }});\n  }}\n",
                .{
                    try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:client-entry-deps:{s}", .{key})),
                    suffix,
                },
            );
            try writer.print(
                "  for (const style of [{s}]) {{\n    __jundle_preinitStyle_{s}(style, {{ as: \"style\", precedence: \"default\", nonce: ref.nonce }});\n  }}\n}}\n",
                .{
                    try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:css-assets:{s}", .{key})),
                    suffix,
                },
            );
        },
        .framework_server_entry => {
            // One registrar per transform result that declared
            // assets for this module copy; mixed frameworks in
            // one graph each get the same asset sets.
            const registrars = modulePtr(index).?.asset_registrars;
            for (registrars, 0..) |registrar, i| {
                try writer.print(
                    "import {{ registerAssets as __jundle_registerAssets_{s}_{d} }} from {s};\n",
                    .{ suffix, i, try jsonStringLiteral(registrar) },
                );
            }
            try writer.print("function {s}() {{\n", .{helper});
            for (registrars, 0..) |_, i| {
                try writer.print(
                    "  __jundle_registerAssets_{s}_{d}({{ scripts: [{s}], preloads: [{s}], styles: [{s}] }});\n",
                    .{
                        suffix,
                        i,
                        try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:client-entries:{s}", .{key})),
                        try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:client-entry-deps:{s}", .{key})),
                        try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:css-assets:{s}", .{key})),
                    },
                );
            }
            try writer.print("}}\n", .{});
            if (uncollected) try writer.print("{s}();\n", .{helper});
        },
        .client, .client_bundle => {
            try writer.print(
                "import {{ preloadModule as __jundle_preloadModule_{s}, preinit as __jundle_preinitStyle_{s} }} from \"react-dom\";\n",
                .{ suffix, suffix },
            );
            if (collected.components.len > 0) {
                try writer.print(
                    "import {{ useNonce as __jundle_useNonce_{s} }} from {s};\n",
                    .{ suffix, try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "{s}/client", .{plugin.?.server_dom})) },
                );
                try writer.print("function {s}(props) {{\n", .{helper});
                try writer.print(
                    "  const nonce = __jundle_useNonce_{s}() ?? props?.value ?? props?.nonce;\n",
                    .{suffix},
                );
                try writer.print(
                    "  for (const chunk of [{s}]) {{\n    __jundle_preloadModule_{s}(chunk, {{ as: \"script\", nonce }});\n  }}\n",
                    .{
                        try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:client-module-preload:{s}", .{key})),
                        suffix,
                    },
                );
                try writer.print(
                    "  for (const style of [{s}]) {{\n    __jundle_preinitStyle_{s}(style, {{ as: \"style\", precedence: \"default\", nonce }});\n  }}\n}}\n",
                    .{
                        try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:css-assets:{s}", .{key})),
                        suffix,
                    },
                );
            }
            if (uncollected) {
                try writer.print("function {s}TopLevel() {{\n", .{helper});
                try writer.print(
                    "  for (const chunk of [{s}]) {{\n    __jundle_preloadModule_{s}(chunk, {{ as: \"script\" }});\n  }}\n",
                    .{
                        try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:client-module-preload:{s}", .{key})),
                        suffix,
                    },
                );
                try writer.print(
                    "  for (const style of [{s}]) {{\n    __jundle_preinitStyle_{s}(style, {{ as: \"style\", precedence: \"default\" }});\n  }}\n}}\n{s}TopLevel();\n",
                    .{
                        try jsonStringLiteral(try std.fmt.allocPrint(alloc(), "jundle:css-assets:{s}", .{key})),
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

/// Background discovery queue: worker threads recursively
/// resolve/load/prepare modules ahead of the sequential DFS,
/// which remains the only thread creating nodes and linking, in
/// the same order as a sequential build — output (and error
/// order) is therefore identical regardless of scheduling.
/// Enabled only when workerCount() > 1 and no user plugin
/// resolve/load/transform hooks exist (hook call order is
/// observable, and hooks are RPC to the host). Workers are
/// spawned after config parse and stopped+joined after graph
/// loading, including on error paths (see build()).
///
/// A job is enqueued at most once per module key (discovery_seen).
/// Processing a job loads the file natively (hostLoad: parallel
/// reads, shared cache), prepares it, scans its top-level
/// import/re-export declarations, resolves each specifier
/// (resolver caches are internally sharded/locked), and enqueues
/// non-external, non-manifest, non-virtual, non-bare-JSON
/// targets. Scan/resolve failures are swallowed: the DFS
/// reproduces them in order with diagnostics (resolve failures
/// are not cached). Load/prepare failures are stored in
/// prepared_cache and surfaced by the DFS when it reaches the
/// module, preserving sequential error order.
///
/// The scan runs before the Prepared is published, so no other
/// thread can observe (and the DFS cannot mutate) the tree
/// while it is being scanned. linkModule additionally scans the
/// main-thread tree, which covers imports generated after
/// preparation (JSX runtime, asset transforms, reference
/// modules); seen-dedup makes the overlap a cache hit.
/// Enqueue a scan's worth of jobs under one mutex
/// acquisition: per-job locking put every worker on the
/// queue mutex for barrel modules importing thousands of
/// targets in one burst. Dedup (lock-free seen set) happens
/// before the lock; accepted jobs compact in place.
fn enqueueDiscoveryBatch(jobs: []DiscoveryJob) void {
    if (jobs.len == 0) return;
    if (discovery_stopped_atomic.load(.acquire)) return;
    // Lock-free dedup first: a seen key always gets a job
    // (or a Prepared) behind it, or is unmarked on failure:
    // the DFS waits on seen keys and must never wait on a
    // dropped job.
    var accepted: usize = 0;
    for (jobs) |job| {
        const existed = discovery_seen.insert(job.key) catch continue;
        if (existed) continue;
        jobs[accepted] = job;
        accepted += 1;
    }
    if (accepted == 0) return;
    const batch = jobs[0..accepted];
    var wake_work: u32 = 0;
    var wake_done: u32 = 0;
    discovery_mutex.lock();
    if (discovery_stopped) {
        discovery_mutex.unlock();
        for (batch) |job| discovery_seen.remove(job.key);
        return;
    }
    if (discovery_queue_count + accepted > discovery_queue.len) {
        // Grow the ring (rare: presized in startDiscovery).
        var new_cap: usize = @max(discovery_queue.len * 2, 8192);
        while (new_cap < discovery_queue_count + accepted) new_cap *= 2;
        const grown = alloc().alloc(DiscoveryJob, new_cap) catch {
            // Unmarking alone can strand the DFS: it may be
            // asleep on done_cond waiting for one of these
            // keys, with no job behind it. Signal under the
            // lock, unmark, then wake; the DFS rechecks seen
            // and loads the module itself.
            const wake = discovery_done_cond.broadcastLocked();
            discovery_mutex.unlock();
            for (batch) |job| discovery_seen.remove(job.key);
            discovery_done_cond.wake(wake);
            return;
        };
        if (discovery_queue_count > 0) {
            const first = @min(discovery_queue_count, discovery_queue.len - discovery_queue_head);
            @memcpy(grown[0..first], discovery_queue[discovery_queue_head..][0..first]);
            if (discovery_queue_count > first) {
                @memcpy(
                    grown[first..discovery_queue_count],
                    discovery_queue[0 .. discovery_queue_count - first],
                );
            }
        }
        discovery_queue = grown;
        discovery_queue_head = 0;
    }
    const mask = discovery_queue.len - 1;
    const tail = (discovery_queue_head + discovery_queue_count) & mask;
    const first = @min(accepted, discovery_queue.len - tail);
    @memcpy(discovery_queue[tail..][0..first], batch[0..first]);
    if (accepted > first) {
        @memcpy(discovery_queue[0 .. accepted - first], batch[first..accepted]);
    }
    discovery_queue_count += accepted;
    discovery_queue_len.store(discovery_queue_count, .release);
    // Wake up to one waiter per queued job (a barrel burst
    // should wake every idle worker, not one).
    wake_work = discovery_work_cond.signalManyLocked(accepted);
    // Wake the DFS to help only when no idle worker is
    // already waking for these jobs.
    if (discovery_idle_workers == 0) {
        wake_done = discovery_done_cond.signalLocked();
    }
    discovery_mutex.unlock();
    discovery_work_cond.wake(wake_work);
    discovery_done_cond.wake(wake_done);
}

/// Pop up to out.len oldest queued jobs. Caller holds
/// discovery_mutex. One queue-length store per batch.
fn popDiscoveryBatchLocked(out: []DiscoveryJob) usize {
    const count = @min(out.len, discovery_queue_count);
    if (count == 0) return 0;
    const first = @min(count, discovery_queue.len - discovery_queue_head);
    @memcpy(out[0..first], discovery_queue[discovery_queue_head..][0..first]);
    if (count > first) {
        @memcpy(out[first..count], discovery_queue[0 .. count - first]);
    }
    discovery_queue_head = (discovery_queue_head + count) & (discovery_queue.len - 1);
    discovery_queue_count -= count;
    if (discovery_queue_count == 0) discovery_queue_head = 0;
    discovery_queue_len.store(discovery_queue_count, .release);
    return count;
}

fn storeDiscoveryPrepared(key: []const u8, prepared: Prepared) void {
    if (!prepared_cache.putFirst(key, prepared)) {
        // Never leave a seen key with no Prepared behind it:
        // unmark it so the DFS loads the module itself.
        discovery_seen.remove(key);
    }
    // Fast path: DFS is not waiting on this module (the
    // common case) -- no queue mutex at all. Queued jobs
    // for the DFS to help with wake it via enqueue instead.
    if (discovery_await_hash.load(.acquire) != discoveryAwaitHash(key)) return;
    var wake_done: u32 = 0;
    discovery_mutex.lock();
    const awaited = if (discovery_await_key) |await_key|
        std.mem.eql(u8, await_key, key)
    else
        false;
    if (awaited) wake_done = discovery_done_cond.signalLocked();
    discovery_mutex.unlock();
    discovery_done_cond.wake(wake_done);
}

/// DFS side of discovery: return the Prepared for `key`,
/// helping process queued jobs (then waiting) while it is
/// seen/inflight. Returns null when discovery is disabled or
/// the key was not seen — in the latter case the key is marked
/// seen first, so workers will not duplicate the load this
/// thread is about to do itself.
fn discoveryAwait(key: []const u8) BuildError!?Prepared {
    if (!discovery_enabled) return null;
    while (true) {
        if (prepared_cache.remove(key)) |prepared| return prepared;
        // One seen-set probe: insert marks an unseen key
        // (load it here) and reports an inflight one.
        const existed = discovery_seen.insert(key) catch {
            last_error = "out of memory";
            return error.OutOfMemory;
        };
        if (!existed) return null;
        discovery_mutex.lock();
        // Register the await hash before rechecking the
        // cache: a store after this either sees the hash
        // and signals, or published before the recheck.
        discovery_await_key = key;
        discovery_await_hash.store(discoveryAwaitHash(key), .release);
        if (prepared_cache.remove(key)) |prepared| {
            discovery_await_key = null;
            discovery_await_hash.store(0, .release);
            discovery_mutex.unlock();
            return prepared;
        }
        if (!discovery_seen.contains(key)) {
            discovery_await_key = null;
            discovery_await_hash.store(0, .release);
            discovery_mutex.unlock();
            continue;
        }
        var job_buf: [1]DiscoveryJob = undefined;
        if (popDiscoveryBatchLocked(&job_buf) == 1) {
            discovery_await_key = null;
            discovery_await_hash.store(0, .release);
            discovery_mutex.unlock();
            const saved_diag = diag_context;
            const saved_error = last_error;
            processDiscoveryJob(job_buf[0]);
            diag_context = saved_diag;
            last_error = saved_error;
            continue;
        }
        if (discovery_stopped) {
            // Workers are gone (stop raced graph loading): load
            // it on this thread rather than waiting forever.
            discovery_await_key = null;
            discovery_await_hash.store(0, .release);
            discovery_mutex.unlock();
            return null;
        }
        discovery_done_cond.wait();
        discovery_await_key = null;
        discovery_await_hash.store(0, .release);
        discovery_mutex.unlock();
    }
}

fn processDiscoveryJob(job: DiscoveryJob) void {
    diag_context = null;
    const variant = variantFor(job.module_type, job.type_attr);
    var prepared: Prepared = blk: {
        const source = hostLoad(job.file) catch |err| break :blk .{
            .tree = undefined,
            .source = "",
            .effective_type = job.module_type,
            .err = err,
            .message = last_error,
        };
        const loaded = source orelse {
            // No load hooks while discovery runs, and virtual /
            // manifest ids are never enqueued, so a native miss
            // is exactly the DFS load failure.
            last_error = std.fmt.allocPrint(
                alloc(),
                "Failed to load \"{s}\".",
                .{job.file},
            ) catch "out of memory";
            break :blk .{
                .tree = undefined,
                .source = "",
                .effective_type = job.module_type,
                .err = error.BuildFailed,
                .message = last_error,
            };
        };
        break :blk prepareModule(
            job.bundle,
            job.env,
            job.file,
            variant,
            loaded,
            job.module_type,
        ) catch |err| .{
            .tree = undefined,
            .source = loaded,
            .effective_type = job.module_type,
            .err = err,
            .message = last_error,
        };
    };
    if (prepared.err == null) {
        scanAndEnqueueImports(job.bundle, job.env, job.file, prepared.tree, prepared.source, prepared.link_plan);
        prepared.scanned = true;
    }
    storeDiscoveryPrepared(job.key, prepared);
    diag_context = null;
}

/// Scan a tree's top-level import/re-export declarations and
/// enqueue their targets for discovery. Runs on workers (on a
/// not-yet-published prepared tree) and on the main thread in
/// linkModule (covering generated imports). All failures are
/// swallowed; the DFS reproduces them in order.
fn scanAndEnqueueImports(
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    tree: *ast.Tree,
    source: []const u8,
    plan: ?*LinkPlan,
) void {
    if (!discovery_enabled) return;
    // Collect the scan's jobs, then enqueue as one batch
    // under a single queue-mutex acquisition.
    var jobs: std.ArrayList(DiscoveryJob) = .empty;
    // Plan fast path: targets were resolved while computing
    // the plan; enqueue them without rescanning the body or
    // re-resolving every specifier.
    if (plan) |link_plan| {
        jobs.ensureTotalCapacity(
            alloc(),
            link_plan.statics.len + link_plan.dynamics.len + link_plan.exports.len,
        ) catch {};
        for (link_plan.statics) |entry| {
            if (entry.all_type_only) continue;
            const resolved = entry.resolved orelse continue;
            enqueueResolvedDiscovery(&jobs, bundle, entry.attrs.env orelse env, entry.attrs, resolved);
        }
        // Dynamic targets are linked (and loaded) by the DFS
        // too; without this they were prepared serially on
        // the main thread when linking reached them.
        for (link_plan.dynamics) |entry| {
            if (!entry.attrs_valid) continue;
            const resolved = entry.resolved orelse continue;
            enqueueResolvedDiscovery(&jobs, bundle, entry.attrs.env orelse env, entry.attrs, resolved);
        }
        var last_decl: ?NodeIndex = null;
        for (link_plan.exports) |entry| {
            if (entry.ref.type_only) continue;
            if (entry.decl_stmt != null and entry.decl_stmt == last_decl) continue;
            last_decl = entry.decl_stmt;
            const resolved = entry.resolved orelse continue;
            enqueueResolvedDiscovery(&jobs, bundle, entry.attrs.env orelse env, entry.attrs, resolved);
        }
        enqueueDiscoveryBatch(jobs.items);
        return;
    }
    const saved_diag = diag_context;
    const saved_error = last_error;
    defer {
        diag_context = saved_diag;
        last_error = saved_error;
    }
    for (bodyOf(tree)) |stmt| {
        switch (tree.data(stmt)) {
            .import_declaration => |decl| {
                if (decl.import_kind == .type) continue;
                // Skip all-type-only imports; an empty specifier
                // list is a side-effect import and is enqueued.
                const specifiers = tree.extra(decl.specifiers);
                var all_type_only = specifiers.len > 0;
                for (specifiers) |spec_node| {
                    switch (tree.data(spec_node)) {
                        .import_specifier => |spec| {
                            if (spec.import_kind != .type) all_type_only = false;
                        },
                        else => all_type_only = false,
                    }
                }
                if (all_type_only) continue;
                enqueueDiscoverySpecifier(
                    &jobs,
                    bundle,
                    env,
                    file,
                    source,
                    nodeName(tree, decl.source),
                    tree.span(decl.source),
                    importAttributes(tree, stmt),
                );
            },
            .export_named_declaration => |decl| {
                if (decl.export_kind == .type or decl.source == .null) continue;
                const specifiers = tree.extra(decl.specifiers);
                var all_type_only = specifiers.len > 0;
                for (specifiers) |spec_node| {
                    switch (tree.data(spec_node)) {
                        .export_specifier => |spec| {
                            if (spec.export_kind != .type) all_type_only = false;
                        },
                        else => all_type_only = false,
                    }
                }
                if (all_type_only) continue;
                enqueueDiscoverySpecifier(
                    &jobs,
                    bundle,
                    env,
                    file,
                    source,
                    nodeName(tree, decl.source),
                    tree.span(decl.source),
                    importAttributes(tree, stmt),
                );
            },
            .export_all_declaration => |decl| {
                if (decl.export_kind == .type) continue;
                enqueueDiscoverySpecifier(
                    &jobs,
                    bundle,
                    env,
                    file,
                    source,
                    nodeName(tree, decl.source),
                    tree.span(decl.source),
                    importAttributes(tree, stmt),
                );
            },
            else => {},
        }
    }
    enqueueDiscoveryBatch(jobs.items);
}

/// Collect an already-resolved discovery target (plan path).
fn enqueueResolvedDiscovery(
    jobs: *std.ArrayList(DiscoveryJob),
    bundle: usize,
    effective_env: ?[]const u8,
    attrs: ImportAttrs,
    resolved: Resolved,
) void {
    if (resolved.external or isManifestSpecifier(resolved.id) or
        isVirtualId(resolved.id)) return;
    // Empty (browser-map false) modules have no file to load;
    // the DFS synthesizes them.
    if (resolved.module_type == .empty) return;
    if (attrs.type_ == null and resolved.module_type == .json) return;
    // Url/assets synthetic modules are generated on the DFS
    // thread (they load their target in another bundle).
    if (attrs.type_ != null and
        (std.mem.eql(u8, attrs.type_.?, "url") or
            std.mem.eql(u8, attrs.type_.?, "assets"))) return;
    const variant = variantFor(resolved.module_type, effectiveTypeAttr(attrs));
    const key = keyOfVariant(bundle, effective_env, resolved.id, variant) catch return;
    jobs.append(alloc(), .{
        .key = key,
        .bundle = bundle,
        .env = effective_env,
        .file = resolved.id,
        .module_type = resolved.module_type,
        .type_attr = effectiveTypeAttr(attrs),
    }) catch {};
}

fn enqueueDiscoverySpecifier(
    jobs: *std.ArrayList(DiscoveryJob),
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    source: []const u8,
    spec: []const u8,
    span: ast.Span,
    attrs: ImportAttrs,
) void {
    if (parseKey(spec) != null) return;
    validateTypeAttr(attrs, file, source) catch return;
    const effective_env = attrs.env orelse env;
    manifestGate(spec, bundle, effective_env) catch return;
    diag_context = .{ .file = file, .source = source, .span = span };
    const resolved = resolveSpecifier(bundle, effective_env, spec, file, attrs) catch {
        diag_context = null;
        return;
    };
    diag_context = null;
    if (resolved.external or isManifestSpecifier(resolved.id) or
        isVirtualId(resolved.id)) return;
    if (resolved.module_type == .empty) return;
    // Bare .json (no type attribute) errors in the DFS; do not
    // prepare it as a synthetic module behind its back.
    if (attrs.type_ == null and resolved.module_type == .json) return;
    // Url/assets synthetic modules are generated on the DFS
    // thread (they load their target in another bundle).
    if (attrs.type_ != null and
        (std.mem.eql(u8, attrs.type_.?, "url") or
            std.mem.eql(u8, attrs.type_.?, "assets"))) return;
    const variant = variantFor(resolved.module_type, effectiveTypeAttr(attrs));
    const key = keyOfVariant(bundle, effective_env, resolved.id, variant) catch return;
    jobs.append(alloc(), .{
        .key = key,
        .bundle = bundle,
        .env = effective_env,
        .file = resolved.id,
        .module_type = resolved.module_type,
        .type_attr = effectiveTypeAttr(attrs),
    }) catch {};
}

fn discoveryWorker() void {
    defer profile.flushTls();
    defer bump.flushTls();
    while (true) {
        discovery_mutex.lock();
        while (!discovery_stopped and discovery_queue_count == 0) {
            // Spin briefly for the next burst before sleeping:
            // counted idle while spinning, so enqueue does not
            // wake the DFS to help with a job this worker is
            // about to take, and its work-cond signal finds no
            // waiter (no futex) when the spin wins.
            discovery_idle_workers += 1;
            discovery_mutex.unlock();
            var spins: usize = 0;
            while (spins < 64 and
                discovery_queue_len.load(.acquire) == 0 and
                !discovery_stopped_atomic.load(.acquire))
            {
                std.atomic.spinLoopHint();
                spins += 1;
            }
            discovery_mutex.lock();
            if (!discovery_stopped and discovery_queue_count == 0) {
                discovery_work_cond.wait();
            }
            discovery_idle_workers -= 1;
        }
        if (discovery_stopped) {
            discovery_mutex.unlock();
            return;
        }
        // Batch pop: one lock acquisition for up to 4 jobs.
        var batch: [4]DiscoveryJob = undefined;
        const batch_count = popDiscoveryBatchLocked(&batch);
        discovery_mutex.unlock();
        for (batch[0..batch_count]) |job| processDiscoveryJob(job);
    }
}

/// Spawn workerCount()-1 discovery workers. Spawn failures just
/// reduce parallelism: the DFS helps process the queue itself
/// whenever it waits on a seen module.
fn startDiscovery() void {
    if (workerCount() <= 1) return;
    if (config.plugin_hooks.resolve or config.plugin_hooks.load or
        config.plugin_hooks.transform) return;
    discovery_threads.ensureUnusedCapacity(
        alloc(),
        workerCount() - 1,
    ) catch return;
    if (discovery_queue.len == 0) {
        discovery_queue = alloc().alloc(DiscoveryJob, 16384) catch return;
        discovery_queue_head = 0;
        discovery_queue_count = 0;
    }
    discovery_stopped = false;
    discovery_stopped_atomic.store(false, .release);
    discovery_enabled = true;
    for (0..workerCount() - 1) |_| {
        const thread = std.Thread.spawn(.{}, discoveryWorker, .{}) catch continue;
        discovery_threads.appendAssumeCapacity(thread);
    }
}

/// Stop and join discovery workers. Workers finish their
/// current job, then exit without popping more; queued
/// speculative jobs are abandoned. Safe to call when discovery
/// never started.
fn stopDiscovery() void {
    if (!discovery_enabled and discovery_threads.items.len == 0) return;
    discovery_mutex.lock();
    discovery_stopped = true;
    discovery_stopped_atomic.store(true, .release);
    const wake_work = discovery_work_cond.broadcastLocked();
    const wake_done = discovery_done_cond.broadcastLocked();
    discovery_mutex.unlock();
    discovery_work_cond.wake(wake_work);
    discovery_done_cond.wake(wake_done);
    for (discovery_threads.items) |thread| thread.join();
    discovery_threads.clearRetainingCapacity();
    discovery_enabled = false;
}

/// Speculative resolution for a link-plan entry: failures
/// leave `resolved` null so linking reproduces the error in
/// sequential order. Plugin resolve hooks are observable, so
/// they are never called speculatively.
fn planResolve(
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    source: []const u8,
    spec: []const u8,
    span: ast.Span,
    attrs: ImportAttrs,
) ?Resolved {
    if (config.plugin_hooks.resolve) return null;
    if (parseKey(spec) != null) return null;
    validateTypeAttr(attrs, file, source) catch return null;
    const effective_env = attrs.env orelse env;
    manifestGate(spec, bundle, effective_env) catch return null;
    const saved_diag = diag_context;
    const saved_error = last_error;
    defer {
        diag_context = saved_diag;
        last_error = saved_error;
    }
    diag_context = .{ .file = file, .source = source, .span = span };
    return resolveSpecifier(bundle, effective_env, spec, file, attrs) catch null;
}

/// Pre-intern a resolved target's graph key into the tree
/// (worker side of computeLinkPlan). The key is exactly the
/// node key loadResolvedTarget/loadAndTransform will create:
/// same bundle, effective env, file, and variant derivation.
/// Null for externals (literal is not rewritten) and on OOM
/// (linking falls back to interning itself).
fn planTargetKey(
    tree: *ast.Tree,
    bundle: usize,
    env: ?[]const u8,
    attrs: ImportAttrs,
    resolved: ?Resolved,
) ?ast.String {
    const target = resolved orelse return null;
    if (target.external) return null;
    const variant = variantFor(target.module_type, effectiveTypeAttr(attrs));
    const key = keyOfVariant(bundle, attrs.env orelse env, target.id, variant) catch return null;
    return tree.addString(key) catch null;
}

/// Build the link plan for a prepared tree: group import
/// records by declaration, extract bindings/exports, and
/// resolve targets. Runs on discovery workers (prepareModule)
/// or, for modules prepared on the main thread / after tree
/// rewrites, in linkModule. Dynamic-attribute errors abort
/// the plan; linking recomputes and reports them in order.
/// Link-plan strings must be duped into the arena:
/// tree.string slices dangle when later addString grows the
/// tree's string storage (generated helpers, target-key
/// interning), which produced garbage export names.
fn dupePlanString(tree: *ast.Tree, text: []const u8) BuildError![]const u8 {
    // Source slices are stable (see stableTreeName); only
    // extra-buffer strings dangle when addString grows it.
    if (text.len == 0) return text;
    const base = @intFromPtr(tree.source.ptr);
    const at = @intFromPtr(text.ptr);
    if (at >= base and at + text.len <= base + tree.source.len) return text;
    return alloc().dupe(u8, text);
}

fn dupePlanOpt(text: ?[]const u8) BuildError!?[]const u8 {
    return if (text) |value| try alloc().dupe(u8, value) else null;
}

fn dupePlanAttrs(attrs: ImportAttrs) BuildError!ImportAttrs {
    var out = attrs;
    out.env = try dupePlanOpt(attrs.env);
    out.type_ = try dupePlanOpt(attrs.type_);
    out.bundle = try dupePlanOpt(attrs.bundle);
    return out;
}

fn computeLinkPlan(
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    source: []const u8,
    tree: *ast.Tree,
    semantic: parser.semantic.Semantic,
    records: parser.semantic.module_record.Records,
) BuildError!*LinkPlan {
    // Group import records by declaration statement once:
    // scanning all records per import declaration (and the
    // whole body per export record) was quadratic serial
    // work on the main thread for barrel/icon modules.
    var records_by_stmt = std.AutoHashMap(NodeIndex, std.ArrayList(usize)).init(alloc());
    try records_by_stmt.ensureTotalCapacity(@intCast(@min(records.imports.len, 1 << 20)));
    var specifier_stmt = std.AutoHashMap(NodeIndex, NodeIndex).init(alloc());
    try specifier_stmt.ensureTotalCapacity(@intCast(@min(bodyOf(tree).len * 2, 1 << 20)));
    var body_set = std.AutoHashMap(NodeIndex, void).init(alloc());
    const has_dynamic = for (records.imports) |record| {
        if (record.kind == .dynamic or record.kind == .require) break true;
    } else false;
    if (has_dynamic) try body_set.ensureTotalCapacity(@intCast(@min(bodyOf(tree).len, 1 << 20)));
    for (bodyOf(tree)) |stmt| {
        if (has_dynamic) try body_set.put(stmt, {});
        const specifiers = switch (tree.data(stmt)) {
            .import_declaration => |decl| decl.specifiers,
            .export_named_declaration => |decl| decl.specifiers,
            else => continue,
        };
        for (tree.extra(specifiers)) |spec_node| {
            try specifier_stmt.put(spec_node, stmt);
        }
    }
    for (records.imports, 0..) |record, record_index| {
        if (record.kind == .augmentation or record.kind == .dynamic or
            record.kind == .require) continue;
        const stmt = specifier_stmt.get(record.node) orelse record.node;
        const entry = try records_by_stmt.getOrPut(stmt);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(alloc(), record_index);
    }

    var statics: std.ArrayList(LinkStatic) = .empty;
    try statics.ensureTotalCapacity(alloc(), records.imports.len);
    for (bodyOf(tree)) |stmt| {
        const decl = switch (tree.data(stmt)) {
            .import_declaration => |d| d,
            else => continue,
        };
        const record_indexes = if (records_by_stmt.get(stmt)) |list| list.items else &.{};
        if (record_indexes.len == 0) continue;
        var bindings: std.ArrayList(Binding) = .empty;
        try bindings.ensureTotalCapacity(alloc(), record_indexes.len);
        var all_type_only = true;
        for (record_indexes) |record_index| {
            const record = records.imports[record_index];
            if (!record.type_only) all_type_only = false;
            if (record.symbol != .none) {
                try bindings.append(alloc(), .{
                    .imported = if (record.kind == .namespace)
                        "*"
                    else
                        try dupePlanString(tree, tree.string(record.name)),
                    .local = try dupePlanString(tree, tree.string(semantic.symbols[@backingInt(record.symbol)].name)),
                    .type_only = record.type_only,
                });
            }
        }
        const spec = try dupePlanString(tree, nodeName(tree, decl.source));
        const attrs = try dupePlanAttrs(importAttributes(tree, stmt));
        const resolved = if (all_type_only) null else planResolve(
            bundle,
            env,
            file,
            source,
            spec,
            tree.span(decl.source),
            attrs,
        );
        try statics.append(alloc(), .{
            .stmt = stmt,
            .spec = spec,
            .bindings = bindings.items,
            .all_type_only = all_type_only,
            .attrs = attrs,
            .phase = if (decl.phase) |phase| @tagName(phase) else null,
            .source_span = tree.span(decl.source),
            .resolved = resolved,
            .target_key = planTargetKey(tree, bundle, env, attrs, resolved),
        });
    }

    var dynamics: std.ArrayList(LinkDynamic) = .empty;
    try dynamics.ensureTotalCapacity(alloc(), records.imports.len);
    for (records.imports) |record| {
        if (record.kind != .dynamic and record.kind != .require) continue;
        // Records sweep every node in the tree, including
        // orphans left behind by define folding / CJS
        // conversion (the dead NODE_ENV branch's require).
        // Only nodes reachable from a top-level statement are
        // real edges; linking an orphan loads the dead module
        // and shake keeps it as a side-effect import, emitting
        // an unreferenced chunk (react/scheduler development
        // files in production builds).
        if (topLevelStatementOf(tree, semantic, &body_set, record.node) == null) continue;
        const spec = try dupePlanString(tree, tree.string(record.specifier));
        var attrs_valid = true;
        const attrs: ImportAttrs = try dupePlanAttrs(if (record.kind == .dynamic)
            switch (tree.data(record.node)) {
                .import_expression => |expr| dynamicImportAttrs(tree, expr, file, source) catch blk: {
                    attrs_valid = false;
                    break :blk .{};
                },
                else => .{},
            }
        else
            .{});
        const resolved = if (attrs_valid)
            planResolve(bundle, env, file, source, spec, tree.span(record.node), attrs)
        else
            null;
        try dynamics.append(alloc(), .{
            .node = record.node,
            .kind = if (record.kind == .dynamic) .dynamic else .static,
            .spec = spec,
            .attrs = attrs,
            .attrs_valid = attrs_valid,
            .phase = if (record.phase) |phase| @tagName(phase) else null,
            .resolved = resolved,
            .target_key = planTargetKey(tree, bundle, env, attrs, resolved),
        });
    }

    var exports: std.ArrayList(LinkExport) = .empty;
    try exports.ensureTotalCapacity(alloc(), records.exports.len);
    for (records.exports) |record| {
        const name = try dupePlanString(tree, tree.string(record.name));
        const from_name = try dupePlanString(tree, tree.string(record.from_name));
        const specifier = try dupePlanString(tree, tree.string(record.specifier));
        const ref: ExportRef = .{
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
                try dupePlanString(tree, tree.string(semantic.symbols[@backingInt(record.symbol)].name))
            else
                null,
            .from_name = if (from_name.len > 0) from_name else null,
            .specifier = if (specifier.len > 0) specifier else null,
            .type_only = record.type_only,
        };
        var attrs: ImportAttrs = .{};
        var decl_stmt: ?NodeIndex = null;
        var resolved: ?Resolved = null;
        if (!record.type_only and specifier.len > 0) {
            decl_stmt = specifier_stmt.get(record.node) orelse
                if (tree.data(record.node) == .export_all_declaration or
                    tree.data(record.node) == .export_named_declaration)
                    record.node
                else
                    null;
            if (decl_stmt) |stmt| attrs = try dupePlanAttrs(importAttributes(tree, stmt));
            resolved = planResolve(bundle, env, file, source, specifier, tree.span(record.node), attrs);
        }
        try exports.append(alloc(), .{
            .ref = ref,
            .decl_stmt = decl_stmt,
            .attrs = attrs,
            .record_node = record.node,
            .resolved = resolved,
            .target_key = planTargetKey(tree, bundle, env, attrs, resolved),
        });
    }

    const plan = try alloc().create(LinkPlan);
    plan.* = .{
        .statics = statics.items,
        .dynamics = dynamics.items,
        .exports = exports.items,
    };
    return plan;
}

/// Rewrite a specifier literal to the target graph key,
/// using the worker-pre-interned key when present.
fn setSpecifierLiteral(
    tree: *ast.Tree,
    node: NodeIndex,
    target: usize,
    preinterned: ?ast.String,
) BuildError!void {
    if (preinterned) |key| {
        tree.setData(node, .{ .string_literal = .{ .value = key } });
        return;
    }
    try setStringLiteral(tree, node, nodes.items[target].key);
}

/// Whether a link-plan entry targets CSS (resolved type, or
/// a .css specifier when resolution was speculative-skipped).
/// type: "url" / "assets" imports of CSS are synthetic
/// modules that load their target themselves; the normal
/// CSS client-copy association must not also run (it would
/// create a second synthetic copy in the client bundle).
fn isSyntheticAssetAttr(attrs: ImportAttrs) bool {
    const type_value = attrs.type_ orelse return false;
    return std.mem.eql(u8, type_value, "url") or
        std.mem.eql(u8, type_value, "assets");
}

fn entryIsCss(spec: []const u8, resolved: ?Resolved) bool {
    if (resolved) |r| return r.module_type == .css;
    return std.mem.endsWith(u8, spec, ".css");
}

/// Load the client-bundle copy of a CSS import and record
/// the asset association, client-entry style. Null when the
/// importer already is the client bundle (its own copy is
/// the asset) or no client bundle is configured.
fn loadCssClientTarget(
    index: usize,
    bundle: usize,
    spec: []const u8,
    importer: []const u8,
    resolved: ?Resolved,
    chain: []const usize,
    attrs: ImportAttrs,
    order: usize,
) BuildError!?usize {
    const client_bundle = bundleIndex(config.client_bundle) orelse return null;
    if (client_bundle == bundle) return null;
    const target = if (resolved) |r|
        try loadTarget(client_bundle, null, r, chain, attrs)
    else
        try resolveTarget(client_bundle, null, spec, importer, chain, attrs);
    const target_module = modulePtr(target) orelse return null;
    // In dev the client copy is a placeholder; its CSS-ness
    // is known from the resolved type at the call site.
    if (!dev_shallow and target_module.css == null) return null;
    try recordCssImport(index, target, order);
    return target;
}

fn linkModule(
    index: usize,
    bundle: usize,
    env: ?[]const u8,
    file: []const u8,
    chain: []const usize,
) BuildError!void {
    const tree = modulePtr(index).?.tree.?;
    const source = modulePtr(index).?.source;
    // Plan from prepareModule (worker) when present; compute
    // here only after tree rewrites invalidated it.
    const plan = modulePtr(index).?.link_plan orelse blk: {
        const semantic = modulePtr(index).?.semantic orelse inner: {
            const analyzed = analyzeSemantic(tree) catch |err| return oom(err);
            modulePtr(index).?.semantic = analyzed;
            break :inner analyzed;
        };
        const records = modulePtr(index).?.records orelse inner: {
            const collected = parser.semantic.module_record.collect(tree, &semantic) catch |err| return oom(err);
            modulePtr(index).?.records = collected;
            break :inner collected;
        };
        const computed = try computeLinkPlan(bundle, env, file, source, tree, semantic, records);
        modulePtr(index).?.link_plan = computed;
        break :blk computed;
    };
    // Enqueue static targets for background discovery, unless
    // discovery already scanned this module (the common case:
    // rescanning + re-resolving every specifier on the main
    // thread was pure serial duplication).
    if (!modulePtr(index).?.discovery_scanned) {
        scanAndEnqueueImports(bundle, env, file, tree, source, plan);
        modulePtr(index).?.discovery_scanned = true;
    }

    var refs: std.ArrayList(ImportRef) = .empty;
    try refs.ensureTotalCapacity(
        alloc(),
        plan.statics.len + plan.dynamics.len + plan.exports.len,
    );
    var strip: std.ArrayList(NodeIndex) = .empty;

    // Static import groups, in body order.
    for (plan.statics, 0..) |entry, entry_order| {
        if (entry.all_type_only) {
            try strip.append(alloc(), entry.stmt);
            continue;
        }
        // A resolved plan entry already passed type-attr
        // validation and the manifest gate in planResolve
        // (on the worker); only unresolved entries (plugin
        // hooks / speculative failure) re-check here, in
        // sequential error order.
        if (entry.resolved == null) try validateTypeAttr(entry.attrs, file, source);
        const effective_env = entry.attrs.env orelse env;
        diag_context = .{ .file = file, .source = source, .span = entry.source_span };
        if (entry.resolved == null) try manifestGate(entry.spec, bundle, effective_env);
        // CSS asset linking, like client-entry: the asset
        // copy lives in the client bundle; a side-effect
        // import from another bundle is erased there, a
        // bindings import also gets a JS copy in this bundle
        // (scoped class names for SSR).
        var css_client_target: ?usize = null;
        if (entryIsCss(entry.spec, entry.resolved) and !isSyntheticAssetAttr(entry.attrs)) {
            css_client_target = try loadCssClientTarget(
                index,
                bundle,
                entry.spec,
                file,
                entry.resolved,
                chain,
                entry.attrs,
                entry_order,
            );
            if (css_client_target != null and entry.bindings.len == 0) {
                diag_context = null;
                try strip.append(alloc(), entry.stmt);
                continue;
            }
        }
        const target = if (entry.resolved) |resolved|
            try loadTarget(bundle, effective_env, resolved, chain, entry.attrs)
        else
            try resolveTarget(bundle, effective_env, entry.spec, file, chain, entry.attrs);
        diag_context = null;
        // Side-effect client-entry erasure (non-client bundle).
        if (entry.bindings.len == 0 and
            !std.mem.eql(u8, config.bundles[bundle].name, config.client_bundle) and
            nodes.items[target].kind == .client_entry)
        {
            markDevDirty(index);
            const assoc = try client_entry_imports.getOrPut(index);
            if (!assoc.found_existing) assoc.value_ptr.* = .empty;
            var exists = false;
            for (assoc.value_ptr.items) |existing| {
                if (existing == target) exists = true;
            }
            if (!exists) try assoc.value_ptr.append(alloc(), target);
            try strip.append(alloc(), entry.stmt);
            continue;
        }
        if (nodes.items[target].kind != .external) {
            const decl = tree.data(entry.stmt).import_declaration;
            try setSpecifierLiteral(tree, decl.source, target, entry.target_key);
        }
        try refs.append(alloc(), .{
            .target = target,
            .kind = .static,
            .specifier = entry.spec,
            .bindings = entry.bindings,
            .phase = entry.phase,
            .order = entry_order,
        });
    }

    // Dynamic import / require records.
    for (plan.dynamics) |entry| {
        if (!entry.attrs_valid) {
            // Recompute to surface the planning-time error here,
            // in sequential order.
            const expr = tree.data(entry.node).import_expression;
            _ = try dynamicImportAttrs(tree, expr, file, source);
        }
        if (entry.resolved == null) try validateTypeAttr(entry.attrs, file, source);
        diag_context = .{ .file = file, .source = source, .span = tree.span(entry.node) };
        // Resolved entries passed the gate in planResolve;
        // unresolved (plugin hooks / speculative failure)
        // must gate here, as static entries do.
        if (entry.resolved == null)
            try manifestGate(entry.spec, bundle, entry.attrs.env orelse env);
        if (entryIsCss(entry.spec, entry.resolved) and !isSyntheticAssetAttr(entry.attrs)) {
            _ = try loadCssClientTarget(
                index,
                bundle,
                entry.spec,
                file,
                entry.resolved,
                chain,
                entry.attrs,
                std.math.maxInt(usize) / 2,
            );
        }
        const target = if (entry.resolved) |resolved|
            try loadTarget(bundle, entry.attrs.env orelse env, resolved, chain, entry.attrs)
        else
            try resolveTarget(bundle, entry.attrs.env orelse env, entry.spec, file, chain, entry.attrs);
        diag_context = null;
        // Record the specifier literal for emission rewriting, and
        // rewrite it to the graph key unless external.
        switch (tree.data(entry.node)) {
            .import_expression => |expr| {
                if (tree.data(expr.source) == .string_literal) {
                    try modulePtr(index).?.specifier_nodes.put(expr.source, target);
                    if (nodes.items[target].kind != .external) {
                        try setSpecifierLiteral(tree, expr.source, target, entry.target_key);
                        try stripDynamicImportAttrs(tree, entry.node);
                    }
                }
            },
            .call_expression => |call| {
                const args = tree.extra(call.arguments);
                if (args.len == 1 and tree.data(args[0]) == .string_literal) {
                    try modulePtr(index).?.specifier_nodes.put(args[0], target);
                    if (nodes.items[target].kind != .external) {
                        try setSpecifierLiteral(tree, args[0], target, entry.target_key);
                    }
                }
            },
            else => {},
        }
        try refs.append(alloc(), .{
            .target = target,
            .kind = entry.kind,
            .specifier = entry.spec,
            .phase = entry.phase,
        });
    }

    // Exports + re-export edges.
    var exports: std.ArrayList(ExportRef) = .empty;
    try exports.ensureTotalCapacity(alloc(), plan.exports.len);
    for (plan.exports) |entry| {
        var ref = entry.ref;
        if (!ref.type_only and ref.specifier != null) {
            const specifier = ref.specifier.?;
            if (entry.resolved == null) try validateTypeAttr(entry.attrs, file, source);
            diag_context = .{ .file = file, .source = source, .span = tree.span(entry.record_node) };
            if (entry.resolved == null)
                try manifestGate(specifier, bundle, entry.attrs.env orelse env);
            if (entryIsCss(specifier, entry.resolved) and !isSyntheticAssetAttr(entry.attrs)) {
                _ = try loadCssClientTarget(
                    index,
                    bundle,
                    specifier,
                    file,
                    entry.resolved,
                    chain,
                    entry.attrs,
                    std.math.maxInt(usize) / 2,
                );
            }
            const target = if (entry.resolved) |resolved|
                try loadTarget(bundle, entry.attrs.env orelse env, resolved, chain, entry.attrs)
            else
                try resolveTarget(bundle, entry.attrs.env orelse env, specifier, file, chain, entry.attrs);
            diag_context = null;
            ref.from = target;
            try refs.append(alloc(), .{
                .target = target,
                .kind = .static,
                .specifier = specifier,
            });
            // Rewrite declaration source unless external.
            if (nodes.items[target].kind != .external) {
                if (entry.decl_stmt) |stmt| {
                    switch (tree.data(stmt)) {
                        .export_named_declaration => |decl| {
                            if (decl.source != .null) {
                                try setSpecifierLiteral(tree, decl.source, target, entry.target_key);
                            }
                        },
                        .export_all_declaration => |decl| {
                            try setSpecifierLiteral(tree, decl.source, target, entry.target_key);
                        },
                        else => {},
                    }
                }
            }
        }
        try exports.append(alloc(), ref);
    }

    if (strip.items.len > 0) {
        var body: std.ArrayList(NodeIndex) = .empty;
        try body.ensureTotalCapacity(alloc(), bodyOf(tree).len);
        // Hash set past a handful: scanning the strip list
        // per body statement is quadratic for modules with
        // many type-only imports.
        var strip_set: ?std.AutoHashMap(NodeIndex, void) = null;
        if (strip.items.len > 8) {
            var set = std.AutoHashMap(NodeIndex, void).init(alloc());
            try set.ensureTotalCapacity(@intCast(@min(strip.items.len, 1 << 20)));
            for (strip.items) |strip_stmt| set.putAssumeCapacity(strip_stmt, {});
            strip_set = set;
        }
        for (bodyOf(tree)) |stmt| {
            const stripped = if (strip_set) |*set|
                set.contains(stmt)
            else blk: {
                var found = false;
                for (strip.items) |strip_stmt| {
                    if (strip_stmt == stmt) found = true;
                }
                break :blk found;
            };
            if (!stripped) try body.append(alloc(), stmt);
        }
        try setBody(tree, body.items);
        modulePtr(index).?.analysis = null;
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
    /// Body statements as a set (topLevelStatementOf lookups);
    /// built once with the partial analysis instead of rebuilt
    /// in fillAnalysisImports and eliminate per module.
    body_set: std.AutoHashMap(NodeIndex, void),
    /// Top-level statement -> root bindings it references (non-type).
    stmt_refs: std.AutoHashMap(NodeIndex, std.ArrayList(SymbolId)),
    /// Root binding -> declaring top-level statements.
    binding_stmts: std.AutoHashMap(SymbolId, std.ArrayList(NodeIndex)),
    /// Import binding -> index into the module's imports (pre-elimination).
    import_binding: std.AutoHashMap(SymbolId, usize),
    /// Static import ref index -> declaration statement.
    import_decl: std.AutoHashMap(usize, NodeIndex),
    /// Declaration statement -> static import ref index.
    decl_import: std.AutoHashMap(NodeIndex, usize),
    /// Top-level statement -> dynamic import expressions it contains.
    stmt_dynamics: std.AutoHashMap(NodeIndex, std.ArrayList(NodeIndex)),
    /// Dynamic import expression -> target node.
    dynamic_target: std.AutoHashMap(NodeIndex, usize),
    default_export_stmt: ?NodeIndex,
    side_effect_free: ?bool = null,
    /// Root-scope symbols in declaration order (naming/rename).
    root_symbols: []const SymbolId = &.{},
    /// Root binding name -> symbol. Built from symbol name
    /// offsets with stable keys: semantic.binding() cannot be
    /// trusted after analysis, because yuku's scope maps key
    /// on raw pointers into the tree's extra-string buffer,
    /// and a later addString can move that buffer and let the
    /// tree arena reuse the old bytes, so lookups for
    /// generated names (e.g. CJS `__cjs_ns_0`) silently miss.
    root_bindings: std.StringHashMap(SymbolId) = undefined,
    /// Names a chunk-wide rename must not take in this module.
    forbidden_names: std.StringHashMap(void) = undefined,
    imports_linked: bool = false,
};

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

/// Analysis already computed for a module, if any. It may be
/// the import-independent partial analysis from prepareModule
/// (imports_linked == false); naming readers only use those
/// fields, shake readers must go through getAnalysis.
fn cachedAnalysis(index: usize) ?*Analysis {
    if (modulePtr(index)) |module| {
        if (module.analysis) |analysis| return analysis;
    }
    return null;
}

/// A tree string slice that stays valid when the tree's
/// extra-string buffer later moves: source slices are stable,
/// generated (extra-buffer) names are duped into the arena.
fn stableTreeName(tree: *ast.Tree, name: ast.String) BuildError![]const u8 {
    const text = tree.string(name);
    if (name.start < tree.source.len) return text;
    return alloc().dupe(u8, text) catch return error.OutOfMemory;
}

/// Root-scope binding of `name`, resolved through symbol name
/// offsets. Never semantic.binding(): its scope maps key on
/// raw pointers into the tree's extra-string buffer, which a
/// later addString can invalidate (see Analysis.root_bindings),
/// making generated-name lookups silently miss. Prefer
/// analysis.root_bindings where an Analysis is at hand; this
/// scan is the fallback for modules without one.
fn rootBindingSymbol(
    tree: *ast.Tree,
    semantic: Semantic,
    root_scope: ScopeId,
    name: []const u8,
) ?SymbolId {
    for (semantic.symbols, 0..) |symbol, i| {
        if (symbol.scope != root_scope) continue;
        if (std.mem.eql(u8, tree.string(symbol.name), name)) {
            return @fromBackingInt(@intCast(i));
        }
    }
    return null;
}

/// Nearest binding of `name` visible in `space` from `scope`,
/// resolved through symbol name offsets for the same reason
/// rootBindingSymbol avoids semantic.binding(); the fast
/// semantic.lookup() result is kept unless a generated-name
/// binding in a nearer scope shadows it (the lookup can miss
/// those once the extra-string buffer has moved).
fn lookupBindingSymbol(
    tree: *ast.Tree,
    semantic: Semantic,
    scope: ScopeId,
    name: []const u8,
    space: parser.semantic.Reference.Space,
) ?SymbolId {
    const found = semantic.lookup(scope, name, space);
    var current = scope;
    while (current != .none) : (current = semantic.scopes.get(current).parent) {
        if (found) |symbol| {
            if (semantic.symbols[@backingInt(symbol)].scope == current) return found;
        }
        for (semantic.symbols, 0..) |symbol, i| {
            if (symbol.scope != current) continue;
            if (symbol.name.start < tree.source.len) continue;
            if (!symbol.flags.visibleIn(space)) continue;
            if (std.mem.eql(u8, tree.string(symbol.name), name)) {
                return @fromBackingInt(@intCast(i));
            }
        }
    }
    return found;
}

/// Analysis with import-dependent maps filled. Shake
/// precomputes every module before its parallel worklist
/// (sequentially at threads=1), so concurrent callers only
/// ever observe a linked analysis; the fill here covers
/// sequential callers and modules precompute skipped.
fn getAnalysis(index: usize) BuildError!?*Analysis {
    const module = modulePtr(index) orelse return null;
    if (module.tree == null) return null;
    if (module.analysis) |analysis| {
        if (!analysis.imports_linked) try fillAnalysisImports(index, analysis);
        return analysis;
    }
    return computeAnalysis(index);
}

/// Import-dependent analysis maps, filled once linking has
/// assigned module.imports (main thread / shake precompute).
fn fillAnalysisImports(index: usize, analysis: *Analysis) BuildError!void {
    const module = modulePtr(index).?;
    const tree = module.tree.?;
    const semantic = analysis.semantic;
    const records = module.records orelse
        parser.semantic.module_record.collect(tree, &semantic) catch |err| return oom(err);
    const body = analysis.body;
    const body_set = &analysis.body_set;
    var import_binding = std.AutoHashMap(SymbolId, usize).init(alloc());
    try import_binding.ensureTotalCapacity(@intCast(@min(module.imports.len * 2, 1 << 20)));
    for (module.imports, 0..) |ref, ref_index| {
        for (ref.bindings) |binding| {
            if (analysis.root_bindings.get(binding.local)) |symbol| {
                try import_binding.put(symbol, ref_index);
            }
        }
    }

    // Match import declarations to static refs: source (original
    // specifier or graph key) plus distinct local names.
    var import_decl = std.AutoHashMap(usize, NodeIndex).init(alloc());
    try import_decl.ensureTotalCapacity(@intCast(@min(module.imports.len, 1 << 20)));
    var decl_import = std.AutoHashMap(NodeIndex, usize).init(alloc());
    try decl_import.ensureTotalCapacity(@intCast(@min(module.imports.len, 1 << 20)));
    var used_refs = std.AutoHashMap(usize, void).init(alloc());
    try used_refs.ensureTotalCapacity(@intCast(@min(module.imports.len, 1 << 20)));
    for (body) |stmt| {
        const decl = switch (tree.data(stmt)) {
            .import_declaration => |d| d,
            else => continue,
        };
        const source = nodeName(tree, decl.source);
        var locals: std.ArrayList([]const u8) = .empty;
        try locals.ensureTotalCapacity(alloc(), tree.extra(decl.specifiers).len);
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
    try stmt_dynamics_lists.ensureTotalCapacity(@intCast(@min(records.imports.len, 1 << 20)));
    var dynamic_target = std.AutoHashMap(NodeIndex, usize).init(alloc());
    try dynamic_target.ensureTotalCapacity(@intCast(@min(records.imports.len, 1 << 20)));
    var dynamic_used = std.StringHashMap(usize).init(alloc());
    try dynamic_used.ensureTotalCapacity(@intCast(@min(records.imports.len, 1 << 20)));
    for (records.imports) |record| {
        if (record.kind != .dynamic) continue;
        const specifier = tree.string(record.specifier);
        const nth = dynamic_used.get(specifier) orelse 0;
        try dynamic_used.put(specifier, nth + 1);
        var seen: usize = 0;
        var target: ?usize = null;
        for (module.imports) |ref| {
            if (ref.kind != .dynamic) continue;
            // The record specifier is the literal as linked: the
            // graph key for internal targets, original for external.
            if (!std.mem.eql(u8, ref.specifier, specifier) and
                !std.mem.eql(u8, nodes.items[ref.target].key, specifier)) continue;
            if (seen == nth) {
                target = ref.target;
                break;
            }
            seen += 1;
        }
        const resolved_target = target orelse continue;
        const stmt = topLevelStatementOf(tree, semantic, body_set, record.node) orelse continue;
        try dynamic_target.put(record.node, resolved_target);
        const entry = try stmt_dynamics_lists.getOrPut(stmt);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(alloc(), record.node);
    }

    analysis.import_binding = import_binding;
    analysis.import_decl = import_decl;
    analysis.decl_import = decl_import;
    analysis.stmt_dynamics = stmt_dynamics_lists;
    analysis.dynamic_target = dynamic_target;
    analysis.imports_linked = true;
}

fn computeAnalysis(index: usize) BuildError!?*Analysis {
    const module = modulePtr(index) orelse return null;
    const tree = module.tree orelse return null;
    if (module.analysis) |partial| {
        if (!partial.imports_linked) try fillAnalysisImports(index, partial);
        return partial;
    }
    const semantic = module.semantic orelse
        analyzeSemantic(tree) catch |err| return oom(err);
    const analysis = try computePartialAnalysis(tree, semantic);
    modulePtr(index).?.analysis = analysis;
    try fillAnalysisImports(index, analysis);
    return analysis;
}

/// Import-independent shake analysis: safe in prepareModule
/// on discovery workers, before linking assigns import refs.
fn computePartialAnalysis(tree: *ast.Tree, semantic: Semantic) BuildError!*Analysis {
    const root_scope = semantic.scopeOf(tree.root);
    const body = bodyOf(tree);
    // Presize every map: geometric growth through the bump
    // arena was several alloc calls per map, ~10 maps/module.
    var body_set = std.AutoHashMap(NodeIndex, void).init(alloc());
    try body_set.ensureTotalCapacity(@intCast(@min(body.len, 1 << 20)));
    for (body) |stmt| body_set.putAssumeCapacity(stmt, {});

    var binding_stmts_lists = std.AutoHashMap(SymbolId, std.ArrayList(NodeIndex)).init(alloc());
    try binding_stmts_lists.ensureTotalCapacity(@intCast(@min(semantic.symbols.len, 1 << 20)));
    var stmt_refs_lists = std.AutoHashMap(NodeIndex, std.ArrayList(SymbolId)).init(alloc());
    try stmt_refs_lists.ensureTotalCapacity(@intCast(@min(body.len, 1 << 20)));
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

    var root_symbols: std.ArrayList(SymbolId) = .empty;
    var root_bindings = std.StringHashMap(SymbolId).init(alloc());
    for (semantic.symbols, 0..) |symbol, i| {
        if (symbol.scope != root_scope) continue;
        const id: SymbolId = @fromBackingInt(@intCast(i));
        try root_symbols.append(alloc(), id);
        // First declaration wins, matching scope-map lookup.
        const key = try stableTreeName(tree, symbol.name);
        if (!root_bindings.contains(key)) try root_bindings.put(key, id);
    }
    var forbidden_names = std.StringHashMap(void).init(alloc());
    for (semantic.symbols) |symbol| {
        if (symbol.scope == root_scope) continue;
        try forbidden_names.put(try stableTreeName(tree, symbol.name), {});
    }
    for (semantic.references) |reference| {
        if (reference.symbol == .none and !reference.flags.type_position) {
            try forbidden_names.put(try stableTreeName(tree, reference.name), {});
        }
    }
    var default_export_stmt: ?NodeIndex = null;
    for (body) |stmt| {
        if (tree.data(stmt) == .export_default_declaration) {
            default_export_stmt = stmt;
            break;
        }
    }

    const analysis = try alloc().create(Analysis);
    // The list maps are retained as-is: copying them into
    // slice-valued maps doubled the per-module hash-map
    // buckets retained in the bump arena for no benefit.
    analysis.* = .{
        .semantic = semantic,
        .root_scope = root_scope,
        .body = body,
        .body_set = body_set,
        .stmt_refs = stmt_refs_lists,
        .binding_stmts = binding_stmts_lists,
        .import_binding = std.AutoHashMap(SymbolId, usize).init(alloc()),
        .import_decl = std.AutoHashMap(usize, NodeIndex).init(alloc()),
        .decl_import = std.AutoHashMap(NodeIndex, usize).init(alloc()),
        .stmt_dynamics = std.AutoHashMap(NodeIndex, std.ArrayList(NodeIndex)).init(alloc()),
        .dynamic_target = std.AutoHashMap(NodeIndex, usize).init(alloc()),
        .default_export_stmt = default_export_stmt,
        .root_symbols = root_symbols.items,
        .root_bindings = root_bindings,
        .forbidden_names = forbidden_names,
    };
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
        if (try hostLoad(pkg_path)) |text| {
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
    if (modulePtr(index)) |module| {
        if (module.css != null) return false;
    }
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
        if (try hostPlugin("moduleSideEffects", payload.items)) |result| {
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

// --- Lock-free concurrent sets -------------------------------------
// Open-addressing sets with CAS slot publication and an
// overflow chain instead of growth/rehash (which would need
// coordination): presized generously, overflow tables double
// when a table fills. Used for shake liveness sets and chunk
// name claiming, replacing per-module / global mutexes.

const ConcurrentStringSet = struct {
    const SetEntry = struct {
        key: []const u8,
        /// Stored hash: probes compare it before touching
        /// the key bytes (overflow/full-table scans were
        /// string-compare storms at 20k discovery keys).
        hash: u64,
        removed: std.atomic.Value(bool) = .init(false),
    };
    slots: []std.atomic.Value(?*SetEntry),
    count_: std.atomic.Value(usize) = .init(0),
    overflow: std.atomic.Value(?*ConcurrentStringSet) = .init(null),

    fn init(capacity_hint: usize) BuildError!*ConcurrentStringSet {
        var cap: usize = 16;
        while (cap < capacity_hint * 2) cap *= 2;
        const self = try alloc().create(ConcurrentStringSet);
        const slots = try alloc().alloc(std.atomic.Value(?*SetEntry), cap);
        for (slots) |*slot| slot.* = .init(null);
        self.* = .{ .slots = slots };
        return self;
    }
    fn contains(self: *ConcurrentStringSet, key: []const u8) bool {
        const hash = std.hash.Wyhash.hash(0, key);
        const mask = self.slots.len - 1;
        var i = @as(usize, @intCast(hash)) & mask;
        for (0..self.slots.len) |_| {
            const entry = self.slots[i].load(.acquire) orelse break;
            if (entry.hash == hash and std.mem.eql(u8, entry.key, key) and
                !entry.removed.load(.acquire)) return true;
            i = (i + 1) & mask;
        }
        if (self.overflow.load(.acquire)) |next| return next.contains(key);
        return false;
    }
    /// Returns true when the key was already present.
    fn insert(self: *ConcurrentStringSet, key: []const u8) BuildError!bool {
        // Single probe pass (no contains pre-check): the
        // probe sequence is hash-determined, so an existing
        // entry is met before any empty slot past it, and
        // overflow exists only once this table is full.
        const hash = std.hash.Wyhash.hash(0, key);
        const mask = self.slots.len - 1;
        var i = @as(usize, @intCast(hash)) & mask;
        // Probe budget counts slots examined, not CAS
        // retries: a lost race retries the same slot for
        // free, or contention could spend the whole budget
        // and report a present key absent (duplicate insert).
        var probed: usize = 0;
        while (probed < self.slots.len) {
            const slot = &self.slots[i];
            if (slot.load(.acquire)) |entry| {
                if (entry.hash == hash and std.mem.eql(u8, entry.key, key)) {
                    if (!entry.removed.load(.acquire)) return true;
                    // Resurrect a tombstone.
                    if (entry.removed.cmpxchgStrong(true, false, .acq_rel, .acquire) == null) {
                        _ = self.count_.fetchAdd(1, .monotonic);
                        return false;
                    }
                    return true;
                }
            } else {
                const entry = try alloc().create(SetEntry);
                entry.* = .{ .key = key, .hash = hash };
                if (slot.cmpxchgStrong(null, entry, .acq_rel, .acquire) == null) {
                    _ = self.count_.fetchAdd(1, .monotonic);
                    return false;
                }
                continue;
            }
            i = (i + 1) & mask;
            probed += 1;
        }
        // Table full: overflow chain (quadruple capacity,
        // so a second overflow scan is unlikely).
        const next = self.overflow.load(.acquire) orelse blk: {
            const created = try ConcurrentStringSet.init(self.slots.len * 2);
            if (self.overflow.cmpxchgStrong(null, created, .acq_rel, .acquire)) |winner| {
                break :blk winner.?;
            }
            break :blk created;
        };
        return next.insert(key);
    }
    fn remove(self: *ConcurrentStringSet, key: []const u8) void {
        const hash = std.hash.Wyhash.hash(0, key);
        const mask = self.slots.len - 1;
        var i = @as(usize, @intCast(hash)) & mask;
        for (0..self.slots.len) |_| {
            const entry = self.slots[i].load(.acquire) orelse break;
            if (entry.hash == hash and std.mem.eql(u8, entry.key, key)) {
                if (!entry.removed.swap(true, .acq_rel)) {
                    _ = self.count_.fetchSub(1, .monotonic);
                }
                return;
            }
            i = (i + 1) & mask;
        }
        if (self.overflow.load(.acquire)) |next| next.remove(key);
    }
    fn count(self: *ConcurrentStringSet) usize {
        var total = self.count_.load(.monotonic);
        if (self.overflow.load(.acquire)) |next| total += next.count();
        return total;
    }
};

const ConcurrentNodeSet = struct {
    slots: []std.atomic.Value(u32),
    overflow: std.atomic.Value(?*ConcurrentNodeSet) = .init(null),
    const empty: u32 = std.math.maxInt(u32);

    fn init(capacity_hint: usize) BuildError!*ConcurrentNodeSet {
        var cap: usize = 16;
        while (cap < capacity_hint * 2) cap *= 2;
        const self = try alloc().create(ConcurrentNodeSet);
        const slots = try alloc().alloc(std.atomic.Value(u32), cap);
        for (slots) |*slot| slot.* = .init(empty);
        self.* = .{ .slots = slots };
        return self;
    }
    fn contains(self: *ConcurrentNodeSet, node: NodeIndex) bool {
        const value: u32 = @backingInt(node);
        const mask = self.slots.len - 1;
        var i = @as(usize, @intCast(std.hash.Wyhash.hash(0, std.mem.asBytes(&value)))) & mask;
        for (0..self.slots.len) |_| {
            const slot_value = self.slots[i].load(.acquire);
            if (slot_value == empty) break;
            if (slot_value == value) return true;
            i = (i + 1) & mask;
        }
        if (self.overflow.load(.acquire)) |next| return next.contains(node);
        return false;
    }
    fn insert(self: *ConcurrentNodeSet, node: NodeIndex) BuildError!bool {
        const value: u32 = @backingInt(node);
        const mask = self.slots.len - 1;
        var i = @as(usize, @intCast(std.hash.Wyhash.hash(0, std.mem.asBytes(&value)))) & mask;
        var probed: usize = 0; // slots examined; CAS retries are free
        while (probed < self.slots.len) {
            const slot = &self.slots[i];
            const slot_value = slot.load(.acquire);
            if (slot_value == value) return true;
            if (slot_value == empty) {
                if (slot.cmpxchgStrong(empty, value, .acq_rel, .acquire) == null) {
                    return false;
                }
                continue;
            }
            i = (i + 1) & mask;
            probed += 1;
        }
        const next = self.overflow.load(.acquire) orelse blk: {
            const created = try ConcurrentNodeSet.init(self.slots.len * 2);
            if (self.overflow.cmpxchgStrong(null, created, .acq_rel, .acquire)) |winner| {
                break :blk winner.?;
            }
            break :blk created;
        };
        return next.insert(node);
    }
};

/// Lock-free desired-name -> next suffix hint map for claim().
const ConcurrentSuffixMap = struct {
    const SuffixEntry = struct {
        key: []const u8,
        hash: u64,
        value: std.atomic.Value(usize) = .init(1),
    };
    slots: []std.atomic.Value(?*SuffixEntry),
    overflow: std.atomic.Value(?*ConcurrentSuffixMap) = .init(null),

    fn init(capacity_hint: usize) BuildError!*ConcurrentSuffixMap {
        var cap: usize = 16;
        while (cap < capacity_hint * 2) cap *= 2;
        const self = try alloc().create(ConcurrentSuffixMap);
        const slots = try alloc().alloc(std.atomic.Value(?*SuffixEntry), cap);
        for (slots) |*slot| slot.* = .init(null);
        self.* = .{ .slots = slots };
        return self;
    }
    fn getOrPut(self: *ConcurrentSuffixMap, key: []const u8) BuildError!*std.atomic.Value(usize) {
        const hash = std.hash.Wyhash.hash(0, key);
        const mask = self.slots.len - 1;
        var i = @as(usize, @intCast(hash)) & mask;
        var probed: usize = 0; // slots examined; CAS retries are free
        while (probed < self.slots.len) {
            const slot = &self.slots[i];
            if (slot.load(.acquire)) |entry| {
                if (entry.hash == hash and std.mem.eql(u8, entry.key, key)) return &entry.value;
            } else {
                const entry = try alloc().create(SuffixEntry);
                // Own the key: callers pass tree.string slices
                // whose buffer can move (see claimSets).
                entry.* = .{ .key = try alloc().dupe(u8, key), .hash = hash };
                if (slot.cmpxchgStrong(null, entry, .acq_rel, .acquire) == null) {
                    return &entry.value;
                }
                continue;
            }
            i = (i + 1) & mask;
            probed += 1;
        }
        const next = self.overflow.load(.acquire) orelse blk: {
            const created = try ConcurrentSuffixMap.init(self.slots.len * 2);
            if (self.overflow.cmpxchgStrong(null, created, .acq_rel, .acquire)) |winner| {
                break :blk winner.?;
            }
            break :blk created;
        };
        return next.getOrPut(key);
    }
};

// --- Liveness ---------------------------------------------------------

/// Per-thread spill stack for shake work that did not fit
/// the MPMC ring (see Shake.pushWork). Owned by generation:
/// leftovers from a stopped shake are dropped, never run
/// against a later build's state. Backed by page_allocator:
/// the list itself outlives builds, bump memory does not.
/// Live-export snapshot from the last shake, for facades and
/// manifest metadata after elimination. Empty when tree-shaking
/// is off (everything is live).
var shake_live_exports: []std.atomic.Value(?*ConcurrentStringSet) = &.{};
var shake_live_all_exports: []bool = &.{};
/// Same-file split-point siblings by file, built before the
/// shake worklist so reference-export liveness can propagate
/// to every copy (client bundle + SSR graph).
var split_siblings: std.StringHashMap([]const usize) = undefined;
var split_siblings_ready = false;

fn isLiveExportName(index: usize, name: []const u8) bool {
    if (shake_live_all_exports.len == 0) return true;
    if (index >= shake_live_all_exports.len) return true;
    if (shake_live_all_exports[index]) return true;
    const set = shake_live_exports[index].load(.acquire) orelse return false;
    return set.contains(name);
}

threadlocal var shake_overflow: std.ArrayList(Shake.Work) = .empty;
threadlocal var shake_overflow_owner: u64 = 0;
var shake_generation: std.atomic.Value(u64) = .init(0);

const Shake = struct {
    // Concurrent liveness state, fully lock-free: atomic flags
    // per node, lock-free per-module export/stmt sets, and an
    // MPMC ring work queue. Each (module, export, stmt) flips
    // dead -> live at most once, so workers only ever add
    // work; final live set is the least fixed point regardless
    // of scheduling (deterministic output).
    live_modules: []std.atomic.Value(bool),
    live_exports: []std.atomic.Value(?*ConcurrentStringSet),
    live_all_exports: []std.atomic.Value(bool),
    live_stmts: []std.atomic.Value(?*ConcurrentNodeSet),
    keep_modules: []std.atomic.Value(bool),
    // Vyukov MPMC ring: slot sequence numbers publish items.
    work_slots: []WorkSlot = &.{},
    work_head: std.atomic.Value(usize) = .init(0),
    work_tail: std.atomic.Value(usize) = .init(0),
    /// Items pushed but not yet finished; zero means done.
    /// Push increments before enqueue, finish decrements
    /// after processing (which may push more), so zero is
    /// only reached at the fixed point.
    pending: std.atomic.Value(usize) = .init(0),
    stopped: std.atomic.Value(bool) = .init(false),
    /// Distinguishes this shake from a previous build's at
    /// the same stack address (overflow owner check below).
    generation: u64 = 0,
    error_claimed: std.atomic.Value(bool) = .init(false),
    first_error: ?BuildError = null,
    first_message: []const u8 = "",

    const Work = union(enum) {
        module: usize,
        export_: struct { index: usize, name: []const u8 },
        all_exports: usize,
        stmt: struct { index: usize, stmt: NodeIndex },
    };
    const WorkSlot = struct {
        seq: std.atomic.Value(usize) = .init(0),
        item: Work = .{ .module = 0 },
    };

    fn initWork(self: *Shake, node_count: usize) BuildError!void {
        var cap: usize = 1024;
        while (cap < node_count * 4) cap *= 2;
        self.work_slots = try alloc().alloc(WorkSlot, cap);
        for (self.work_slots, 0..) |*slot, i| {
            slot.* = .{ .seq = .init(i) };
        }
    }

    /// Non-blocking Vyukov enqueue; false when the ring is
    /// full (the slot's previous cycle is unconsumed).
    fn tryPushWork(self: *Shake, item: Work) bool {
        const mask = self.work_slots.len - 1;
        var pos = self.work_tail.load(.acquire);
        while (true) {
            const slot = &self.work_slots[pos & mask];
            const seq = slot.seq.load(.acquire);
            if (seq == pos) {
                if (self.work_tail.cmpxchgWeak(pos, pos + 1, .acq_rel, .acquire)) |actual| {
                    pos = actual;
                    continue;
                }
                slot.item = item;
                slot.seq.store(pos + 1, .release);
                return true;
            }
            if (seq < pos) return false; // full
            // Another producer claimed ahead of our snapshot.
            pos = self.work_tail.load(.acquire);
        }
    }

    fn pushWork(self: *Shake, item: Work) BuildError!void {
        _ = self.pending.fetchAdd(1, .acq_rel);
        if (self.tryPushWork(item)) return;
        // Ring full: spill to this thread's local overflow
        // stack instead of waiting for a slot. Waiting here
        // deadlocks when every worker is a producer blocked
        // on a full ring and nobody is left consuming (and
        // on the error path, stopped consumers never drain).
        // runWork drains its own overflow before popping, so
        // pending still reaches zero exactly at the fixed
        // point. Overflow from a stopped shake is abandoned
        // (owner generation check in runWork).
        if (shake_overflow_owner != self.generation) {
            shake_overflow.clearRetainingCapacity();
            shake_overflow_owner = self.generation;
        }
        shake_overflow.append(std.heap.page_allocator, item) catch |err| {
            _ = self.pending.fetchSub(1, .acq_rel);
            return oom(err);
        };
    }

    fn popWork(self: *Shake) ?Work {
        const mask = self.work_slots.len - 1;
        while (true) {
            const pos = self.work_head.load(.acquire);
            const slot = &self.work_slots[pos & mask];
            const seq = slot.seq.load(.acquire);
            if (seq == pos + 1) {
                if (self.work_head.cmpxchgWeak(pos, pos + 1, .acq_rel, .acquire) == null) {
                    const item = slot.item;
                    slot.seq.store(pos + self.work_slots.len, .release);
                    return item;
                }
                continue;
            }
            if (seq < pos + 1) return null;
            // Another consumer is ahead; retry.
            std.atomic.spinLoopHint();
        }
    }

    fn markModule(self: *Shake, index: usize) BuildError!void {
        const target = followReference(index);
        if (self.live_modules[target].swap(true, .acq_rel)) return;
        try self.pushWork(.{ .module = target });
    }

    fn exportSet(self: *Shake, target: usize) BuildError!*ConcurrentStringSet {
        if (self.live_exports[target].load(.acquire)) |set| return set;
        const hint = if (modulePtr(target)) |module| module.exports.len else 0;
        const created = try ConcurrentStringSet.init(hint + 4);
        if (self.live_exports[target].cmpxchgStrong(null, created, .acq_rel, .acquire)) |winner| {
            return winner.?;
        }
        return created;
    }

    fn markExport(self: *Shake, index: usize, name: []const u8) BuildError!void {
        const target = followReference(index);
        try self.markModule(target);
        const set = try self.exportSet(target);
        if (try set.insert(name)) return;
        try self.pushWork(.{ .export_ = .{ .index = target, .name = name } });
    }

    fn markAllExports(self: *Shake, index: usize) BuildError!void {
        const target = followReference(index);
        try self.markModule(target);
        if (self.live_all_exports[target].swap(true, .acq_rel)) return;
        try self.pushWork(.{ .all_exports = target });
    }

    fn markStmt(self: *Shake, index: usize, stmt: NodeIndex) BuildError!void {
        const target = followReference(index);
        const set = if (self.live_stmts[target].load(.acquire)) |existing|
            existing
        else blk: {
            // Size from the module's body: live stmts are a
            // subset of it, so the set never overflows.
            const hint = if (modulePtr(target)) |module|
                if (module.analysis) |analysis| analysis.body.len else 32
            else
                32;
            const created = try ConcurrentNodeSet.init(hint);
            if (self.live_stmts[target].cmpxchgStrong(null, created, .acq_rel, .acquire)) |winner| {
                break :blk winner.?;
            }
            break :blk created;
        };
        if (try set.insert(stmt)) return;
        try self.pushWork(.{ .stmt = .{ .index = target, .stmt = stmt } });
    }

    fn isLiveExport(self: *Shake, index: usize, name: ?[]const u8) bool {
        const export_name = name orelse return false;
        if (self.live_all_exports[index].load(.acquire)) return true;
        const set = self.live_exports[index].load(.acquire) orelse return false;
        return set.contains(export_name);
    }

    fn liveExportCount(self: *Shake, index: usize) usize {
        const set = self.live_exports[index].load(.acquire) orelse return 0;
        return set.count();
    }

    fn runWork(self: *Shake) void {
        defer profile.flushTls();
        defer bump.flushTls();
        if (shake_overflow_owner != self.generation) {
            shake_overflow.clearRetainingCapacity();
            shake_overflow_owner = self.generation;
        }
        while (!self.stopped.load(.acquire)) {
            const item = shake_overflow.pop() orelse self.popWork() orelse {
                if (self.pending.load(.acquire) == 0) return;
                std.Thread.yield() catch {};
                continue;
            };
            const result = switch (item) {
                .module => |index| processModule(self, index),
                .export_ => |export_| processExport(self, export_.index, export_.name),
                .all_exports => |index| processAllExports(self, index),
                .stmt => |stmt| processStmt(self, stmt.index, stmt.stmt),
            };
            _ = self.pending.fetchSub(1, .acq_rel);
            result catch |err| {
                if (!self.error_claimed.swap(true, .acq_rel)) {
                    self.first_error = err;
                    self.first_message = last_error;
                }
                self.stopped.store(true, .release);
                return;
            };
        }
    }
};

fn shake() BuildError!void {
    // Precompute per-module analyses before the worklist:
    // parallel when workers exist, sequential at threads=1
    // (parallelFor degenerates). Skipping this at threads=1
    // left prepareModule's partial analyses unlinked, so
    // shake read empty import maps. Results live on the
    // module, so no serial collection brackets the stage.
    {
        const Ctx = struct {
            fn run(_: @This(), index: usize) BuildError!void {
                const module = modulePtr(index) orelse return;
                if (module.tree == null) return;
                _ = try computeAnalysis(index);
            }
        };
        try parallelFor(nodes.items.len, Ctx{}, Ctx.run);
    }
    const node_count = nodes.items.len;
    var state = Shake{
        .generation = shake_generation.fetchAdd(1, .monotonic) + 1,
        .live_modules = try alloc().alloc(std.atomic.Value(bool), node_count),
        .live_exports = try alloc().alloc(std.atomic.Value(?*ConcurrentStringSet), node_count),
        .live_all_exports = try alloc().alloc(std.atomic.Value(bool), node_count),
        .live_stmts = try alloc().alloc(std.atomic.Value(?*ConcurrentNodeSet), node_count),
        .keep_modules = try alloc().alloc(std.atomic.Value(bool), node_count),
    };
    try state.initWork(node_count);
    shake_live_exports = &.{};
    shake_live_all_exports = &.{};
    // One node loop: initialize liveness state, collect
    // same-file split-point siblings, and seed split points.
    // Split points are chunk roots referenced by no graph edge
    // (a "use client" module's client-bundle copy), so the
    // module seeds live. But "use client" modules are not entry
    // points: their exports go live only when referenced
    // (directly, via the generated reference module, or by an
    // untracked dynamic import), so unreferenced exports
    // tree-shake away.
    {
        var lists = std.StringHashMap(std.ArrayList(usize)).init(alloc());
        for (nodes.items, 0..) |node, index| {
            state.live_modules[index] = .init(false);
            state.live_all_exports[index] = .init(false);
            state.keep_modules[index] = .init(false);
            state.live_exports[index] = .init(null);
            state.live_stmts[index] = .init(null);
            if (node.kind != .module) continue;
            const module = node.kind.module;
            if (!module.split_point) continue;
            state.keep_modules[index].store(true, .release);
            try state.markModule(index);
            if (!module.client) try state.markAllExports(index);
            if (module.dropped) continue;
            const entry = try lists.getOrPut(node.file);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(alloc(), index);
        }
        split_siblings = std.StringHashMap([]const usize).init(alloc());
        var it = lists.iterator();
        while (it.next()) |entry| {
            try split_siblings.put(entry.key_ptr.*, entry.value_ptr.items);
        }
        split_siblings_ready = true;
    }

    // Seeds: bundle entries and server entries, all exports
    // live. CSS assets reachable from them seed live like split
    // points: side-effect CSS imports from non-client bundles
    // have no graph edge to mark them.
    for (config.bundles) |*bundle| {
        for (bundle.entry_nodes.items) |entry| {
            state.keep_modules[followReference(entry)].store(true, .release);
            try state.markModule(entry);
            try state.markAllExports(entry);
            for (try collectCssAssets(entry)) |css_node| {
                state.keep_modules[css_node].store(true, .release);
                try state.markModule(css_node);
                try state.markAllExports(css_node);
            }
        }
        for (bundle.server_entries.items) |entry| {
            state.keep_modules[followReference(entry)].store(true, .release);
            try state.markModule(entry);
            try state.markAllExports(entry);
            for (try collectCssAssets(entry)) |css_node| {
                state.keep_modules[css_node].store(true, .release);
                try state.markModule(css_node);
                try state.markAllExports(css_node);
            }
        }
    }

    for (url_css_targets.items) |css_node| {
        state.keep_modules[css_node].store(true, .release);
        try state.markModule(css_node);
        try state.markAllExports(css_node);
    }

    {
        const workers = workerCount();
        if (workers <= 1) {
            state.runWork();
        } else {
            const threads = try alloc().alloc(?std.Thread, workers - 1);
            for (threads) |*slot| {
                slot.* = std.Thread.spawn(.{}, Shake.runWork, .{&state}) catch null;
            }
            state.runWork();
            for (threads) |thread| {
                if (thread) |t| t.join();
            }
        }
        if (state.first_error) |err| {
            last_error = state.first_message;
            return err;
        }
    }
    shake_live_exports = state.live_exports;
    shake_live_all_exports = try alloc().alloc(bool, node_count);

    // One node loop: snapshot live-all-exports, decide drops up
    // front so elimination can remove imports of dropped modules
    // in its own walk, and collect elimination indices.
    var indices: std.ArrayList(usize) = .empty;
    try indices.ensureTotalCapacity(alloc(), nodes.items.len);
    for (nodes.items, 0..) |node, index| {
        shake_live_all_exports[index] = state.live_all_exports[index].load(.acquire);
        if (node.kind != .module) continue;
        if (!state.keep_modules[index].load(.acquire)) {
            if (!state.live_modules[index].load(.acquire)) {
                modulePtr(index).?.dropped = true;
            } else if (modulePtr(index).?.tree.?.diagnostics.items.len == 0) {
                // Parse errors already failed the build with a
                // location; a module with remaining diagnostics
                // is kept whole.
                const no_live_exports = state.liveExportCount(index) == 0 and
                    !shake_live_all_exports[index];
                if (no_live_exports and try isSideEffectFree(index)) {
                    modulePtr(index).?.dropped = true;
                }
            }
        }
        if (modulePtr(index).?.dropped) continue;
        if (!state.live_modules[index].load(.acquire) and !state.keep_modules[index].load(.acquire)) continue;
        try indices.append(alloc(), index);
    }

    {
        const deferred = try alloc().alloc([]const ImportRef, indices.items.len);
        const Ctx = struct {
            state: *Shake,
            indices: []const usize,
            deferred: [][]const ImportRef,
            fn run(ctx: @This(), i: usize) BuildError!void {
                try eliminate(ctx.state, ctx.indices[i], &ctx.deferred[i]);
            }
        };
        try parallelFor(
            indices.items.len,
            Ctx{ .state = &state, .indices = indices.items, .deferred = deferred },
            Ctx.run,
        );
        // Batched dependents relink: per-module setImports scans
        // and ordered-removes from each target's dependents list,
        // quadratic for a target imported by most of the graph
        // (react: 10k importers x 10k-long list). Filter changed
        // sources out of every dependents list in parallel
        // (disjoint per node, order preserved), then append the
        // new edges in node order. Final order matches the old
        // sequential unlink/relink: unchanged sources keep their
        // relative order, changed sources follow in node order.
        const changed = try alloc().alloc(bool, nodes.items.len);
        @memset(changed, false);
        for (indices.items) |index| changed[index] = true;
        const FilterCtx = struct {
            changed: []const bool,
            fn run(ctx: @This(), node_index: usize) BuildError!void {
                const node = &nodes.items[node_index];
                inline for (.{ &node.dependents_static, &node.dependents_dynamic }) |list| {
                    var write: usize = 0;
                    for (list.items) |dependent| {
                        if (ctx.changed[dependent]) continue;
                        list.items[write] = dependent;
                        write += 1;
                    }
                    list.shrinkRetainingCapacity(write);
                }
            }
        };
        try parallelFor(nodes.items.len, FilterCtx{ .changed = changed }, FilterCtx.run);
        for (indices.items, deferred) |index, imports| {
            modulePtr(index).?.imports = imports;
            try linkDependents(index, imports);
        }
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
    const module = modulePtr(index) orelse return;
    // A live export of a generated reference module makes the
    // same export live on every same-file split-point copy
    // (client bundle + SSR graph). A name the target does not
    // export is a namespace proxy: usage is untracked, so all
    // exports go live.
    if (module.reference_target) |target| {
        if (split_siblings_ready) {
            if (split_siblings.get(nodes.items[target].file)) |siblings| {
                var known = false;
                var has_star = false;
                for (targetExports(target)) |ref| {
                    if (ref.type_only) continue;
                    if (ref.kind == .star) has_star = true;
                    if (ref.name) |ref_name| {
                        if (std.mem.eql(u8, ref_name, name)) known = true;
                    }
                }
                for (siblings) |sibling| {
                    state.keep_modules[sibling].store(true, .release);
                    if (known or has_star) {
                        try state.markExport(sibling, name);
                    } else {
                        try state.markAllExports(sibling);
                    }
                }
            }
        }
    }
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
    const binding = def_analysis.root_bindings.get(ref.local.?) orelse return;
    if (def_analysis.binding_stmts.get(binding)) |stmts_list| {
        const stmts = stmts_list.items;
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
    if (analysis.stmt_refs.get(stmt)) |symbols_list| {
        const symbols = symbols_list.items;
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
            } else if (analysis.binding_stmts.get(symbol)) |stmts_list| {
                const stmts = stmts_list.items;
                for (stmts) |decl_stmt| try state.markStmt(index, decl_stmt);
            }
        }
    }
    if (analysis.stmt_dynamics.get(stmt)) |dynamics_list| {
        const dynamics = dynamics_list.items;
        for (dynamics) |dyn| {
            const target = analysis.dynamic_target.get(dyn) orelse continue;
            state.keep_modules[followReference(target)].store(true, .release);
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

fn eliminate(state: *Shake, index: usize, deferred_imports: ?*[]const ImportRef) BuildError!void {
    const module = modulePtr(index) orelse return;
    if (deferred_imports) |slot| slot.* = module.imports;
    const tree = module.tree.?;
    if (tree.diagnostics.items.len > 0) return;
    const analysis = (try getAnalysis(index)) orelse return;
    const live_stmts = state.live_stmts[index].load(.acquire);
    const body_set = &analysis.body_set;
    const isLiveStmt = struct {
        fn check(live: ?*ConcurrentNodeSet, stmt: NodeIndex) bool {
            const set = live orelse return false;
            return set.contains(stmt);
        }
    }.check;

    var new_body: std.ArrayList(NodeIndex) = .empty;
    var new_imports: std.ArrayList(ImportRef) = .empty;
    var new_exports: std.ArrayList(ExportRef) = .empty;
    try new_body.ensureTotalCapacity(alloc(), analysis.body.len);
    try new_imports.ensureTotalCapacity(alloc(), module.imports.len);
    try new_exports.ensureTotalCapacity(alloc(), module.exports.len);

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
                    const symbol = analysis.root_bindings.get(binding.local) orelse continue;
                    var used = false;
                    for (analysis.semantic.uses(symbol)) |use_id| {
                        const reference = analysis.semantic.reference(use_id);
                        if (reference.flags.type_position) continue;
                        const use_stmt = topLevelStatementOf(
                            tree,
                            analysis.semantic,
                            body_set,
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
                        if (state.live_all_exports[target].load(.acquire)) target_live = true;
                        if (state.liveExportCount(target) > 0) target_live = true;
                    }
                }
                if (!state.live_all_exports[index].load(.acquire) and !target_live) continue;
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
        for (entry.value_ptr.items) |dyn| {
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
    if (deferred_imports) |slot| {
        slot.* = new_imports.items;
    } else {
        try setImports(index, new_imports.items);
    }
}

// ---------------------------------------------------------------------
// Manifest ids and paths (PORT.md §6)
// ---------------------------------------------------------------------

fn serverModuleId(file: []const u8) []const u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(file, &hash, .{});
    const base62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    var out: [8]u8 = undefined;
    for (0..8) |i| out[i] = base62[hash[i] % 62];
    return alloc().dupe(u8, &out) catch "00000000";
}

fn sourceMapSource(out_dir: []const u8, file: []const u8) []const u8 {
    // Absolute paths, URLs, and virtual ids are already
    // unambiguous; root-relative files need rebasing onto the
    // map's directory.
    if (std.mem.startsWith(u8, file, "/") or
        std.mem.startsWith(u8, file, "\x00") or
        std.mem.indexOf(u8, file, "://") != null)
    {
        return file;
    }
    return relativePath(out_dir, file);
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

// ---------------------------------------------------------------------
// Chunking (PORT.md §4)
//
// Roots are bundle entries, split points, and dynamic-import
// targets; a "use server-entry" module is a marker, not a root.
// Kosaraju SCCs over static edges (a cycle shares a chunk) in
// importers-first order, then one ownership walk: one real owner
// joins that chunk, several go to a shared chunk keyed by the
// sorted owner set, none is an unreachable chunk. Client-entry-
// point associations are tagged owners, never real owners.
// Chunk ids are identity keys. Entry chunks hash per the
// bundle's fingerprintEntries; split-point and shared chunks
// always carry a content hash in their filename, computed
// after emission (see finalizeChunkNames) so any content
// change invalidates the
// name. Until then their name is a placeholder token.
// ---------------------------------------------------------------------

const Chunk = struct {
    id: []const u8,
    /// Final filename; a placeholder token until
    /// finalizeChunkNames runs for hashed chunks.
    name: []const u8,
    /// Filename stem the content hash is appended to.
    base_name: []const u8 = "",
    hashed: bool = false,
    bundle: usize,
    modules: []const usize,
    static_deps: []const usize = &.{},
    dynamic_deps: []const usize = &.{},
    is_entry: bool = false,
    is_split_point: bool = false,
    client_entry_points: []const usize = &.{},
};

var chunks: std.ArrayList(Chunk) = .empty;
var module_chunk: std.AutoHashMap(usize, usize) = undefined;

fn dependenciesOf(index: usize) BuildError![]const usize {
    var deps: std.ArrayList(usize) = .empty;
    const module = modulePtr(index) orelse return deps.items;
    for (module.imports) |ref| {
        var exists = false;
        for (deps.items) |existing| {
            if (existing == ref.target) exists = true;
        }
        if (!exists) try deps.append(alloc(), ref.target);
    }
    return deps.items;
}

/// Split-point node -> server-entry nodes whose client entry point
/// it belongs to (itself and same-file split-point siblings).
fn computeClientEntryPoints() BuildError!std.AutoHashMap(usize, []const usize) {
    var result_lists = std.AutoHashMap(usize, std.ArrayList(usize)).init(alloc());
    for (config.bundles) |*bundle| {
        for (bundle.server_entries.items) |entry| {
            var seen = std.AutoHashMap(usize, void).init(alloc());
            var stack: std.ArrayList(usize) = .empty;
            try stack.append(alloc(), entry);
            while (stack.pop()) |current| {
                if (seen.contains(current)) continue;
                try seen.put(current, {});
                const node = nodes.items[current];
                if (node.kind == .module and node.kind.module.split_point and
                    !node.kind.module.dropped)
                {
                    for (nodes.items, 0..) |sibling, sibling_index| {
                        if (!std.mem.eql(u8, sibling.file, node.file)) continue;
                        if (sibling.kind != .module) continue;
                        if (!sibling.kind.module.split_point) continue;
                        if (sibling.kind.module.dropped) continue;
                        const list_entry = try result_lists.getOrPut(sibling_index);
                        if (!list_entry.found_existing) list_entry.value_ptr.* = .empty;
                        var exists = false;
                        for (list_entry.value_ptr.items) |existing| {
                            if (existing == entry) exists = true;
                        }
                        if (!exists) try list_entry.value_ptr.append(alloc(), entry);
                    }
                }
                for (try dependenciesOf(current)) |dep| {
                    try stack.append(alloc(), dep);
                }
                switch (node.kind) {
                    .client_entry, .server_entry => |target| try stack.append(alloc(), target),
                    .module => |module| {
                        if (module.reference_target) |target| {
                            try stack.append(alloc(), target);
                        }
                    },
                    .external => {},
                }
            }
        }
    }
    var result = std.AutoHashMap(usize, []const usize).init(alloc());
    var it = result_lists.iterator();
    while (it.next()) |entry| try result.put(entry.key_ptr.*, entry.value_ptr.items);
    return result;
}

fn shortHash(value: []const u8) []const u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &hash, .{});
    const hex = std.fmt.allocPrint(alloc(), "{x}", .{hash}) catch "00000000";
    return hex[0..8];
}

fn replaceExt(file: []const u8, ext: []const u8) BuildError![]const u8 {
    var base = std.fs.path.basename(file);
    if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| {
        if (dot > 0) base = base[0..dot];
    }
    // Virtual ids (`virtual:thing`, `\0thing`) must yield a plain
    // filename: keep [A-Za-z0-9._-], fold the rest to '-', and
    // drop leading separators.
    var out: std.ArrayList(u8) = .empty;
    for (base) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
        const folded: u8 = if (ok) c else '-';
        if (out.items.len == 0 and (folded == '-' or folded == '.')) continue;
        try out.append(alloc(), folded);
    }
    if (out.items.len == 0) try out.appendSlice(alloc(), "chunk");
    return std.fmt.allocPrint(alloc(), "{s}{s}", .{ out.items, ext });
}

fn chunkAll() BuildError!void {
    const client_entry_points = try computeClientEntryPoints();
    // A dynamic import in any graph (e.g. a server entry
    // dynamically importing a client component) is a lazy
    // boundary for every same-file copy, not just the graph
    // containing the import. Computed once here, not per bundle.
    var dynamic_files = std.StringHashMap(void).init(alloc());
    for (nodes.items) |node| {
        if (node.kind != .module) continue;
        for (node.kind.module.imports) |ref| {
            if (ref.kind != .dynamic) continue;
            const target = followReference(ref.target);
            try dynamic_files.put(nodes.items[target].file, {});
            if (modulePtr(ref.target)) |target_module| {
                if (target_module.reference_target) |split| {
                    try dynamic_files.put(nodes.items[split].file, {});
                }
            }
        }
    }
    for (config.bundles, 0..) |_, bundle_index| {
        try chunkBundle(
            bundle_index,
            client_entry_points,
            dynamic_files,
        );
    }
    // Chunk deps from module edges, cross-bundle included.
    for (chunks.items, 0..) |*chunk, chunk_index| {
        var static_deps: std.ArrayList(usize) = .empty;
        var dynamic_deps: std.ArrayList(usize) = .empty;
        for (chunk.modules) |module_index| {
            const module = modulePtr(module_index) orelse continue;
            for (module.imports) |ref| {
                const target = followReference(ref.target);
                const target_chunk = module_chunk.get(target) orelse continue;
                if (target_chunk == chunk_index) continue;
                const list = if (ref.kind == .static) &static_deps else &dynamic_deps;
                var exists = false;
                for (list.items) |existing| {
                    if (existing == target_chunk) exists = true;
                }
                if (!exists) try list.append(alloc(), target_chunk);
            }
        }
        chunk.static_deps = static_deps.items;
        chunk.dynamic_deps = dynamic_deps.items;
    }
}

fn chunkBundle(
    bundle_index: usize,
    client_entry_points: std.AutoHashMap(usize, []const usize),
    dynamic_files: std.StringHashMap(void),
) BuildError!void {
    var modules: std.ArrayList(usize) = .empty;
    var position = std.AutoHashMap(usize, usize).init(alloc());
    for (nodes.items, 0..) |node, index| {
        if (node.bundle != bundle_index) continue;
        if (node.kind != .module) continue;
        if (node.kind.module.dropped) continue;
        try position.put(index, modules.items.len);
        try modules.append(alloc(), index);
    }
    if (modules.items.len == 0) return;

    var entries = std.AutoHashMap(usize, void).init(alloc());
    for (config.bundles[bundle_index].entry_nodes.items) |entry| {
        try entries.put(followReference(entry), {});
    }
    // One modules scan: split points, dynamic targets, and
    // client groups. "use client" split points merge into one
    // chunk per server-entry signature: components used by
    // exactly the same server-entry graphs share a chunk root.
    // Server actions, dynamic-import targets (covered by
    // dynamic_files), entries, and client components no server
    // entry reaches keep individual roots.
    var split_points = std.AutoHashMap(usize, void).init(alloc());
    var dynamic_targets = std.AutoHashMap(usize, void).init(alloc());
    var client_group = std.AutoHashMap(usize, []const u8).init(alloc());
    for (modules.items) |index| {
        const module = modulePtr(index).?;
        if (module.split_point) try split_points.put(index, {});
        for (module.imports) |ref| {
            if (ref.kind == .dynamic) {
                try dynamic_targets.put(followReference(ref.target), {});
            }
        }
        if (!module.split_point or !module.client) continue;
        if (entries.contains(index)) continue;
        if (dynamic_files.contains(nodes.items[index].file)) continue;
        const ceps = client_entry_points.get(index) orelse continue;
        if (ceps.len == 0) continue;
        var cep_keys: std.ArrayList([]const u8) = .empty;
        for (ceps) |cep| try cep_keys.append(alloc(), nodes.items[cep].key);
        std.mem.sort([]const u8, cep_keys.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        const group_id = try std.fmt.allocPrint(
            alloc(),
            "client-group:{s}",
            .{try std.mem.join(alloc(), "|", cep_keys.items)},
        );
        try client_group.put(index, group_id);
    }

    // Forward/reverse static adjacency, intra-bundle, duplicates
    // and self-edges preserved in import order.
    const count = modules.items.len;
    var forward = try alloc().alloc(std.ArrayList(usize), count);
    var reverse = try alloc().alloc(std.ArrayList(usize), count);
    @memset(forward, .empty);
    @memset(reverse, .empty);
    for (modules.items, 0..) |index, i| {
        const module = modulePtr(index).?;
        for (module.imports) |ref| {
            if (ref.kind != .static) continue;
            const target = followReference(ref.target);
            const target_pos = position.get(target) orelse continue;
            try forward[i].append(alloc(), target_pos);
            try reverse[target_pos].append(alloc(), i);
        }
    }

    const sccs = try kosaraju(count, forward, reverse);
    var scc_of = try alloc().alloc(usize, count);
    for (sccs, 0..) |scc, i| {
        for (scc) |pos| scc_of[pos] = i;
    }
    var scc_owners = try alloc().alloc(std.ArrayList(Owner), sccs.len);
    @memset(scc_owners, .empty);

    const ChunkBuilder = struct {
        id: []const u8,
        modules: std.ArrayList(usize),
        is_entry: bool = false,
        is_split_point: bool = false,
        client_entry_points: std.ArrayList(usize),
    };
    var builders: std.ArrayList(ChunkBuilder) = .empty;
    var builder_by_id = std.StringHashMap(usize).init(alloc());
    const ensureChunk = struct {
        fn ensure(
            list: *std.ArrayList(ChunkBuilder),
            by_id: *std.StringHashMap(usize),
            id: []const u8,
        ) BuildError!usize {
            if (by_id.get(id)) |existing| return existing;
            const index = list.items.len;
            try list.append(alloc(), .{
                .id = id,
                .modules = .empty,
                .client_entry_points = .empty,
            });
            try by_id.put(id, index);
            return index;
        }
    }.ensure;

    for (sccs, 0..) |scc, scc_index| {
        var roots: std.ArrayList(usize) = .empty;
        for (scc) |pos| {
            const index = modules.items[pos];
            if (entries.contains(index) or split_points.contains(index) or
                dynamic_targets.contains(index))
            {
                try roots.append(alloc(), index);
            }
        }
        const owners = &scc_owners[scc_index];
        var real_owners: std.ArrayList([]const u8) = .empty;
        for (owners.items) |owner| {
            switch (owner) {
                .module => |owner_index| try real_owners.append(
                    alloc(),
                    nodes.items[owner_index].key,
                ),
                .group => |group_id| try real_owners.append(alloc(), group_id),
                .client_association => {},
            }
        }
        // The root owner: a grouped client split point roots its
        // signature group's chunk, but an entry/dynamic/other
        // root in the same SCC wins over the group.
        var root_owner: ?Owner = null;
        for (roots.items) |root| {
            const owner: Owner = if (client_group.get(root)) |group_id|
                .{ .group = group_id }
            else
                .{ .module = root };
            if (root_owner == null) root_owner = owner;
            if (owner == .module) {
                root_owner = owner;
                break;
            }
        }
        var chunk_id: []const u8 = undefined;
        if (root_owner) |owner| {
            chunk_id = switch (owner) {
                .module => |owner_index| nodes.items[owner_index].key,
                .group => |group_id| group_id,
                .client_association => unreachable,
            };
            try addOwner(owners, owner);
        } else if (real_owners.items.len == 1) {
            chunk_id = real_owners.items[0];
        } else if (real_owners.items.len == 0) {
            chunk_id = nodes.items[modules.items[scc[0]]].key;
            try addOwner(owners, .{ .module = modules.items[scc[0]] });
        } else {
            std.mem.sort([]const u8, real_owners.items, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lessThan);
            chunk_id = try std.fmt.allocPrint(
                alloc(),
                "shared:{s}",
                .{try std.mem.join(alloc(), ",", real_owners.items)},
            );
        }
        const builder_index = try ensureChunk(&builders, &builder_by_id, chunk_id);
        for (scc) |pos| {
            const index = modules.items[pos];
            try builders.items[builder_index].modules.append(alloc(), index);
            if (entries.contains(index)) builders.items[builder_index].is_entry = true;
            if (split_points.contains(index)) {
                builders.items[builder_index].is_split_point = true;
                if (client_entry_points.get(index)) |ceps| {
                    for (ceps) |cep| {
                        try addUniqueUsize(
                            &builders.items[builder_index].client_entry_points,
                            cep,
                        );
                    }
                }
            }
        }
        for (owners.items) |owner| {
            switch (owner) {
                .client_association => |cep| try addUniqueUsize(
                    &builders.items[builder_index].client_entry_points,
                    cep,
                ),
                .module, .group => {},
            }
        }

        // Propagate owners to static successors. A root is an
        // ownership boundary: only its own key (and its client
        // entry points) propagate forward.
        var propagate: std.ArrayList(Owner) = .empty;
        if (root_owner) |owner| {
            try propagate.append(alloc(), owner);
        } else {
            for (owners.items) |owner| try propagate.append(alloc(), owner);
        }
        for (scc) |pos| {
            const index = modules.items[pos];
            if (split_points.contains(index)) {
                if (client_entry_points.get(index)) |ceps| {
                    for (ceps) |cep| {
                        try addOwner(&propagate, .{ .client_association = cep });
                    }
                }
            }
        }
        for (scc) |pos| {
            for (forward[pos].items) |target_pos| {
                const target_scc = scc_of[target_pos];
                if (target_scc == scc_index) continue;
                for (propagate.items) |owner| {
                    try addOwner(&scc_owners[target_scc], owner);
                }
            }
        }
    }

    var used_names = std.StringHashMap(void).init(alloc());
    for (builders.items) |builder| {
        // Plain CSS with no owning JS chunk (CSS url/assets
        // imports): the JS stub is empty and the stylesheet
        // is extracted as an asset, so emitting a chunk would
        // produce an empty .js file. Keep it only when some
        // importer binds from it (namespace import).
        if (!builder.is_entry and !builder.is_split_point) {
            var all_plain_css = builder.modules.items.len > 0;
            for (builder.modules.items) |index| {
                const module = modulePtr(index).?;
                if (module.css == null or module.exports.len != 0) all_plain_css = false;
            }
            if (all_plain_css) {
                var bound = false;
                for (nodes.items) |node| {
                    if (node.kind != .module) continue;
                    for (node.kind.module.imports) |ref| {
                        if (ref.bindings.len == 0) continue;
                        for (builder.modules.items) |index| {
                            if (followReference(ref.target) == index) bound = true;
                        }
                    }
                }
                if (!bound) continue;
            }
        }
        var base_name: []const u8 = undefined;
        var hashed = true;
        if (builder.is_entry) {
            var entry_index = builder.modules.items[0];
            for (builder.modules.items) |index| {
                if (entries.contains(index)) {
                    entry_index = index;
                    break;
                }
            }
            const file = nodes.items[entry_index].file;
            base_name = try replaceExt(file, "");
            // Entry naming is per-bundle config: fingerprinted
            // by default on browser, stable elsewhere.
            hashed = config.bundles[bundle_index].fingerprint_entries;
        } else if (std.mem.startsWith(u8, builder.id, "shared:")) {
            base_name = "shared";
        } else if (std.mem.startsWith(u8, builder.id, "client-group:")) {
            base_name = "client";
        } else {
            const file = nodes.items[builder.modules.items[0]].file;
            base_name = try replaceExt(file, "");
        }
        // Hashed chunks emit under a placeholder token naming
        // the chunk identity; finalizeChunkNames swaps in
        // "<base>-<content hash>.js" once contents are known.
        var name = if (hashed)
            try std.fmt.allocPrint(
                alloc(),
                "__jundle_chunk_{d}_{s}__.js",
                .{ bundle_index, shortHash(builder.id) },
            )
        else
            try std.fmt.allocPrint(alloc(), "{s}.js", .{base_name});
        var unique = name;
        var n: usize = 2;
        while (used_names.contains(unique)) {
            const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
            unique = try std.fmt.allocPrint(
                alloc(),
                "{s}-{d}{s}",
                .{ name[0..dot], n, name[dot..] },
            );
            n += 1;
        }
        try used_names.put(unique, {});

        const ceps = builder.client_entry_points.items;
        std.mem.sort(usize, ceps, {}, struct {
            fn lessThan(_: void, a: usize, b: usize) bool {
                return std.mem.order(u8, nodes.items[a].key, nodes.items[b].key) == .lt;
            }
        }.lessThan);
        const chunk_index = chunks.items.len;
        try chunks.append(alloc(), .{
            .id = builder.id,
            .name = unique,
            .base_name = base_name,
            .hashed = hashed,
            .bundle = bundle_index,
            .modules = builder.modules.items,
            .is_entry = builder.is_entry,
            .is_split_point = builder.is_split_point,
            .client_entry_points = ceps,
        });
        for (builder.modules.items) |index| {
            try module_chunk.put(index, chunk_index);
        }
    }
}

fn addOwner(list: *std.ArrayList(Owner), owner: Owner) BuildError!void {
    for (list.items) |existing| {
        const same = switch (existing) {
            .module => |index| owner == .module and owner.module == index,
            .group => |group_id| owner == .group and
                std.mem.eql(u8, owner.group, group_id),
            .client_association => |cep| owner == .client_association and
                owner.client_association == cep,
        };
        if (same) return;
    }
    try list.append(alloc(), owner);
}

fn addUniqueUsize(list: *std.ArrayList(usize), value: usize) BuildError!void {
    for (list.items) |existing| {
        if (existing == value) return;
    }
    try list.append(alloc(), value);
}

/// Kosaraju's algorithm, iterative. SCCs in importers-first order;
/// member order is observable and matches jundle-js exactly.
fn kosaraju(
    count: usize,
    forward: []std.ArrayList(usize),
    reverse: []std.ArrayList(usize),
) BuildError![]const []const usize {
    var visited = try alloc().alloc(bool, count);
    @memset(visited, false);
    var finish: std.ArrayList(usize) = .empty;
    const Frame = struct { pos: usize, next: usize };
    for (0..count) |start| {
        if (visited[start]) continue;
        var stack: std.ArrayList(Frame) = .empty;
        visited[start] = true;
        try stack.append(alloc(), .{ .pos = start, .next = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.next < forward[top.pos].items.len) {
                const next = forward[top.pos].items[top.next];
                top.next += 1;
                if (!visited[next]) {
                    visited[next] = true;
                    try stack.append(alloc(), .{ .pos = next, .next = 0 });
                }
            } else {
                try finish.append(alloc(), top.pos);
                _ = stack.pop();
            }
        }
    }
    var assigned = try alloc().alloc(bool, count);
    @memset(assigned, false);
    var sccs: std.ArrayList([]const usize) = .empty;
    var i = finish.items.len;
    while (i > 0) {
        i -= 1;
        const start = finish.items[i];
        if (assigned[start]) continue;
        var scc: std.ArrayList(usize) = .empty;
        var stack: std.ArrayList(usize) = .empty;
        assigned[start] = true;
        try stack.append(alloc(), start);
        while (stack.pop()) |pos| {
            try scc.append(alloc(), pos);
            for (reverse[pos].items) |next| {
                if (!assigned[next]) {
                    assigned[next] = true;
                    try stack.append(alloc(), next);
                }
            }
        }
        try sccs.append(alloc(), scc.items);
    }
    return sccs.items;
}

fn relativeChunkPath(from_chunk: usize, to_chunk: usize) []const u8 {
    const from = chunks.items[from_chunk];
    const to = chunks.items[to_chunk];
    const target_path = std.fmt.allocPrint(
        alloc(),
        "{s}/{s}",
        .{ config.bundles[to.bundle].out_dir, to.name },
    ) catch to.name;
    return relativePath(config.bundles[from.bundle].out_dir, target_path);
}

fn clientChunkForFile(file: []const u8) ?usize {
    const client_bundle = bundleIndex(config.client_bundle) orelse return null;
    var fallback: ?usize = null;
    for (nodes.items, 0..) |node, index| {
        if (node.bundle != client_bundle) continue;
        if (!std.mem.eql(u8, node.file, file)) continue;
        if (node.kind != .module or node.kind.module.dropped) continue;
        if (fallback == null) fallback = index;
        if (node.kind.module.split_point) {
            return module_chunk.get(index);
        }
    }
    const index = fallback orelse return null;
    return module_chunk.get(index);
}

/// Every export name a module provides, following `export *`
/// (excluding its default), type-only exports excluded.
fn exportNamesOf(index: usize) BuildError![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var seen = std.AutoHashMap(usize, void).init(alloc());
    var present = std.StringHashMap(void).init(alloc());
    try collectExportNamesOf(index, &seen, &names, &present);
    return names.items;
}

fn collectExportNamesOf(
    index: usize,
    seen: *std.AutoHashMap(usize, void),
    names: *std.ArrayList([]const u8),
    present: *std.StringHashMap(void),
) BuildError!void {
    if (seen.contains(index)) return;
    try seen.put(index, {});
    const module = modulePtr(index) orelse return;
    for (module.exports) |ref| {
        if (ref.type_only) continue;
        if (ref.name) |name| {
            // Hash dedupe, order preserved: linear scan was
            // O(names^2) on barrel modules.
            if (!present.contains(name)) {
                try present.put(name, {});
                try names.append(alloc(), name);
            }
        }
        if (ref.kind == .star) {
            if (ref.from) |from| {
                var sub_names: std.ArrayList([]const u8) = .empty;
                var sub_present = std.StringHashMap(void).init(alloc());
                try collectExportNamesOf(
                    followReference(from),
                    seen,
                    &sub_names,
                    &sub_present,
                );
                for (sub_names.items) |name| {
                    if (std.mem.eql(u8, name, "default")) continue;
                    if (!present.contains(name)) {
                        try present.put(name, {});
                        try names.append(alloc(), name);
                    }
                }
            }
        }
    }
}

// ---------------------------------------------------------------------
// Chunk-wide naming and renaming (PORT.md §5)
//
// Every chunk's names are assigned before any chunk is emitted: a
// cross-chunk import specifier is rewritten to the defining
// binding's chunk-wide name in the target chunk. Phases per chunk
// in module order: export bindings, import bindings (same-chunk
// imports alias the defining binding's wide name directly),
// remaining root bindings. Claims suffix $2, $3, ... and avoid
// names that would capture or be shadowed in the modules where
// the binding is declared or used (nested bindings and unresolved
// globals), so valid code does not fail renaming.
// ---------------------------------------------------------------------

const BindingKey = struct { module: usize, symbol: SymbolId };
/// Emit-time namespace-object property import claimed in
/// assign (see assignChunkNames phase 4).
const NamespaceKey = struct {
    module: usize,
    local: []const u8,
    export_name: []const u8,
};
const NamespaceKeyContext = struct {
    pub fn hash(_: NamespaceKeyContext, key: NamespaceKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&key.module));
        hasher.update(key.local);
        hasher.update(&.{0});
        hasher.update(key.export_name);
        return hasher.final();
    }
    pub fn eql(_: NamespaceKeyContext, a: NamespaceKey, b: NamespaceKey) bool {
        return a.module == b.module and
            std.mem.eql(u8, a.local, b.local) and
            std.mem.eql(u8, a.export_name, b.export_name);
    }
};

const ChunkNames = struct {
    chunk_index: usize,
    claimed: *ConcurrentStringSet,
    by_binding: std.AutoHashMap(BindingKey, []const u8),
    by_name: std.AutoHashMap(usize, std.StringHashMap([]const u8)),
    default_names: std.AutoHashMap(usize, []const u8),
    import_by_local: std.AutoHashMap(usize, std.StringHashMap(usize)),
    namespace_names: std.HashMap(
        NamespaceKey,
        []const u8,
        NamespaceKeyContext,
        std.hash_map.default_max_load_percentage,
    ),
    in_chunk: std.AutoHashMap(usize, void),
    /// Names a rename must not take in each module: nested binding
    /// names and unresolved reference names.
    forbidden: std.AutoHashMap(usize, std.StringHashMap(void)),
    /// Next candidate index to try per desired name (1 is the bare
    /// name, k >= 2 is `desired$k`). Invariant: every candidate
    /// below the hint is already claimed, and claimed names are
    /// never released, so starting the scan at the hint picks
    /// exactly the name a scan from 1 would. Without it, claiming
    /// the same desired name in N modules (e.g. `Component` in
    /// 10k generated components) rescans $2..$N for each module.
    next_suffix: *ConcurrentSuffixMap,
    last_record_module: ?usize = null,
    last_record_map: ?*std.StringHashMap([]const u8) = null,

    const AvoidSets = []const ?*const std.StringHashMap(void);

    fn claim(
        self: *ChunkNames,
        desired: []const u8,
        avoid_modules: []const usize,
    ) BuildError![]const u8 {
        // Rare path (emit-time namespace synthesis); assign
        // phases pass precomputed sets via claimSets.
        const sets = try alloc().alloc(?*const std.StringHashMap(void), avoid_modules.len);
        for (avoid_modules, sets) |module_index, *set| {
            set.* = self.forbidden.getPtr(module_index);
        }
        return self.claimSets(desired, sets);
    }

    fn claimSets(
        self: *ChunkNames,
        desired: []const u8,
        avoid_sets: AvoidSets,
    ) BuildError![]const u8 {
        // Lock-free: candidate uniqueness is the claimed
        // set's CAS insert; the suffix hint is an atomic
        // counter per desired name. All assign phases claim
        // sequentially in chunk order, so names are identical
        // regardless of scheduling; the lock-free set only
        // keeps the emit fallback claim safe.
        const hint = try self.next_suffix.getOrPut(desired);
        var n: usize = hint.load(.acquire);
        // Smallest candidate seen in this scan that is not claimed
        // (it was skipped only for being forbidden in an avoid
        // module, so a later claim with different avoid modules
        // may still take it; the hint must not pass it).
        var first_unclaimed: ?usize = null;
        var candidate_buf: [256]u8 = undefined;
        const name = while (true) {
            // Format suffixed candidates on the stack; only the
            // claimed name is allocated (scanning claimed/forbidden
            // sets previously allocated every rejected candidate).
            const candidate = if (n == 1)
                desired
            else if (std.fmt.bufPrint(&candidate_buf, "{s}${d}", .{ desired, n })) |text| blk: {
                break :blk text;
            } else |_| try std.fmt.allocPrint(alloc(), "{s}${d}", .{ desired, n });
            if (self.claimed.contains(candidate)) {
                n += 1;
                continue;
            }
            if (first_unclaimed == null) first_unclaimed = n;
            var blocked = false;
            for (avoid_sets) |maybe_set| {
                if (maybe_set) |set| {
                    if (set.contains(candidate)) {
                        blocked = true;
                        break;
                    }
                }
            }
            if (blocked) {
                n += 1;
                continue;
            }
            // Always own the claimed name: `desired` is often
            // a tree.string slice into the extra-string
            // buffer, which a later addString can move and
            // let the arena reuse, corrupting facade exports.
            const owned = try alloc().dupe(u8, candidate);
            if (try self.claimed.insert(owned)) {
                // Lost a race for this candidate; try the next.
                n += 1;
                continue;
            }
            break owned;
        };
        // Candidates below first_unclaimed are claimed; when the
        // claimed candidate is first_unclaimed itself, the hint
        // advances past it, otherwise it stays at the gap.
        const new_hint = if (first_unclaimed.? == n) n + 1 else first_unclaimed.?;
        var current_hint = hint.load(.acquire);
        while (current_hint < new_hint) {
            if (hint.cmpxchgWeak(current_hint, new_hint, .acq_rel, .acquire)) |actual| {
                current_hint = actual;
            } else break;
        }
        return name;
    }

    fn record(self: *ChunkNames, module_index: usize, original: []const u8, wide: []const u8) BuildError!void {
        const map = if (self.last_record_module == module_index)
            self.last_record_map.?
        else blk: {
            const entry = try self.by_name.getOrPut(module_index);
            if (!entry.found_existing) entry.value_ptr.* = std.StringHashMap([]const u8).init(alloc());
            self.last_record_module = module_index;
            self.last_record_map = entry.value_ptr;
            break :blk entry.value_ptr;
        };
        // Own the key: `original` may slice the tree's
        // extra-string buffer (see claimSets).
        const entry = try map.getOrPut(original);
        if (!entry.found_existing) entry.key_ptr.* = try alloc().dupe(u8, original);
        entry.value_ptr.* = wide;
    }

    fn assignBinding(
        self: *ChunkNames,
        module_index: usize,
        symbol: SymbolId,
        desired: []const u8,
        avoid_sets: AvoidSets,
    ) BuildError!void {
        const key: BindingKey = .{ .module = module_index, .symbol = symbol };
        const entry = try self.by_binding.getOrPut(key);
        if (entry.found_existing) return;
        const wide = try self.claimSets(desired, avoid_sets);
        entry.value_ptr.* = wide;
        const semantic = moduleSemantic(module_index).?;
        const original = modulePtr(module_index).?.tree.?.string(
            semantic.symbols[@backingInt(symbol)].name,
        );
        try self.record(module_index, original, wide);
    }

    fn wideName(self: *ChunkNames, module_index: usize, original: []const u8) ?[]const u8 {
        const map = self.by_name.get(module_index) orelse return null;
        return map.get(original);
    }

    fn defaultExportName(self: *ChunkNames, module_index: usize) ?[]const u8 {
        return self.default_names.get(module_index);
    }

    /// Chunk-wide name of the binding defining a module's export,
    /// when that binding is in this chunk; null when defined in
    /// another chunk or an external.
    fn wideForModuleExport(
        self: *ChunkNames,
        module_index: usize,
        name: []const u8,
    ) BuildError!?[]const u8 {
        const resolved = (try resolveExport(module_index, name)) orelse return null;
        if (!self.in_chunk.contains(resolved.node)) return null;
        if (resolved.ref.local == null) {
            return self.default_names.get(resolved.node);
        }
        return self.wideName(resolved.node, resolved.ref.local.?);
    }
};

var chunk_names: []*ChunkNames = &.{};
var emit_semantics: []?Semantic = &.{};
var emit_root_scopes: []?ScopeId = &.{};
var emit_root_symbols: []?[]const SymbolId = &.{};

/// Semantic model for naming/renaming. Reuses the shake analysis
/// when present (node indices are stable under elimination; stale
/// entries for removed statements are never consulted), otherwise
/// analyzes fresh. Manifest modules are re-analyzed after their
/// generated body replaces the placeholder (see below).
fn moduleSemantic(index: usize) ?Semantic {
    return if (index < emit_semantics.len) emit_semantics[index] else null;
}

fn ensureSemantic(index: usize) BuildError!Semantic {
    if (emit_semantics[index]) |semantic| return semantic;
    const module = modulePtr(index).?;
    const tree = module.tree.?;
    const semantic = if (cachedAnalysis(index)) |analysis|
        analysis.semantic
    else if (module.semantic) |cached|
        cached
    else
        analyzeSemantic(tree) catch |err| return oom(err);
    emit_semantics[index] = semantic;
    emit_root_scopes[index] = semantic.scopeOf(tree.root);
    return semantic;
}

fn rootSymbols(index: usize, semantic: Semantic) BuildError![]const SymbolId {
    if (index < emit_root_symbols.len) {
        if (emit_root_symbols[index]) |cached| return cached;
        if (cachedAnalysis(index)) |analysis| {
            emit_root_symbols[index] = analysis.root_symbols;
            return analysis.root_symbols;
        }
    }
    const root_scope = emit_root_scopes[index].?;
    var count: usize = 0;
    for (semantic.symbols) |symbol| {
        if (symbol.scope == root_scope) count += 1;
    }
    const symbols = try alloc().alloc(SymbolId, count);
    var at: usize = 0;
    for (semantic.symbols, 0..) |symbol, i| {
        if (symbol.scope != root_scope) continue;
        symbols[at] = @fromBackingInt(@intCast(i));
        at += 1;
    }
    if (index < emit_root_symbols.len) emit_root_symbols[index] = symbols;
    return symbols;
}

fn assignChunkNames(chunk_index: usize) BuildError!void {
    const chunk = chunks.items[chunk_index];
    const names = try alloc().create(ChunkNames);
    names.* = .{
        .chunk_index = chunk_index,
        // Resized from the real root-binding count after prep.
        .claimed = try ConcurrentStringSet.init(16),
        .by_binding = std.AutoHashMap(BindingKey, []const u8).init(alloc()),
        .by_name = std.AutoHashMap(usize, std.StringHashMap([]const u8)).init(alloc()),
        .default_names = std.AutoHashMap(usize, []const u8).init(alloc()),
        .import_by_local = std.AutoHashMap(usize, std.StringHashMap(usize)).init(alloc()),
        .in_chunk = std.AutoHashMap(usize, void).init(alloc()),
        .forbidden = std.AutoHashMap(usize, std.StringHashMap(void)).init(alloc()),
        .namespace_names = std.HashMap(
            NamespaceKey,
            []const u8,
            NamespaceKeyContext,
            std.hash_map.default_max_load_percentage,
        ).init(alloc()),
        .next_suffix = try ConcurrentSuffixMap.init(16),
    };
    const module_cap: u32 = @intCast(@min(chunk.modules.len, 1 << 20));
    try names.by_binding.ensureTotalCapacity(module_cap * 4);
    try names.by_name.ensureTotalCapacity(module_cap);
    try names.default_names.ensureTotalCapacity(module_cap);
    try names.import_by_local.ensureTotalCapacity(module_cap);
    try names.in_chunk.ensureTotalCapacity(module_cap);
    try names.forbidden.ensureTotalCapacity(module_cap);
    {
        const Prep = struct {
            forbidden: std.StringHashMap(void),
            by_local: std.StringHashMap(usize),
            by_name: std.StringHashMap([]const u8),
            root_count: usize,
        };
        const slots = try alloc().alloc(Prep, chunk.modules.len);
        const Ctx = struct {
            modules: []const usize,
            slots: []Prep,
            fn run(ctx: @This(), slot: usize) BuildError!void {
                const index = ctx.modules[slot];
                const semantic = try ensureSemantic(index);
                const tree = modulePtr(index).?.tree.?;
                const forbidden = if (cachedAnalysis(index)) |analysis|
                    analysis.forbidden_names
                else blk: {
                    const root_scope = emit_root_scopes[index].?;
                    var set = std.StringHashMap(void).init(alloc());
                    for (semantic.symbols) |symbol| {
                        if (symbol.scope == root_scope) continue;
                        try set.put(try stableTreeName(tree, symbol.name), {});
                    }
                    for (semantic.references) |reference| {
                        if (reference.symbol == .none and !reference.flags.type_position) {
                            try set.put(try stableTreeName(tree, reference.name), {});
                        }
                    }
                    break :blk set;
                };
                var by_local = std.StringHashMap(usize).init(alloc());
                for (modulePtr(index).?.imports, 0..) |ref, ref_index| {
                    for (ref.bindings) |binding| {
                        try by_local.put(binding.local, ref_index);
                    }
                }
                const roots = try rootSymbols(index, semantic);
                var by_name = std.StringHashMap([]const u8).init(alloc());
                try by_name.ensureTotalCapacity(@intCast(@min(roots.len, 1 << 20)));
                ctx.slots[slot] = .{
                    .forbidden = forbidden,
                    .by_local = by_local,
                    .by_name = by_name,
                    .root_count = roots.len,
                };
            }
        };
        const ctx = Ctx{ .modules = chunk.modules, .slots = slots };
        if (chunks.items.len == 1 and chunk.modules.len > 64) {
            try parallelFor(chunk.modules.len, ctx, Ctx.run);
        } else {
            for (0..chunk.modules.len) |slot| try Ctx.run(ctx, slot);
        }
        var root_total: usize = 0;
        for (chunk.modules, slots) |index, prep| {
            root_total += prep.root_count;
            names.in_chunk.putAssumeCapacity(index, {});
            names.forbidden.putAssumeCapacity(index, prep.forbidden);
            names.import_by_local.putAssumeCapacity(index, prep.by_local);
            names.by_name.putAssumeCapacity(index, prep.by_name);
        }
        // Size the lock-free claim structures from the real
        // root-binding count (claims are a subset, plus
        // defaults/namespace properties), not a per-module
        // guess that overflows into chained scans.
        names.claimed = try ConcurrentStringSet.init(root_total + chunk.modules.len);
        names.next_suffix = try ConcurrentSuffixMap.init(root_total);
    }
    chunk_names[chunk_index] = names;

    // Same-chunk importers per target module: an export binding's
    // wide name must be safe where it is aliased, not just where
    // it is declared. Modules are visited in chunk order and each
    // module is appended to a target's list at most once (the
    // generation marks dedupe a module's repeated imports of one
    // target), so each list is in chunk order with no duplicates.
    // Deduping by scanning the target's list instead is quadratic
    // for a module imported by most of the chunk (react).
    // Node-indexed arrays, not hash maps: this loop touches
    // every import edge in the chunk on one thread.
    //
    // A named import also registers the importer against the
    // module defining the binding, not just the module it is
    // imported from: through a re-export chain (a barrel), the
    // aliasing module is not a direct importer of the definer,
    // and a nested binding there can shadow the wide name at
    // the alias's use sites (`import { shift as floatingShift }`
    // used inside a function with its own `shift` parameter).
    // Resolution mirrors phase 2's aliasing, prepared in
    // parallel and merged in chunk order below.
    const parallel_prep = chunks.items.len == 1 and chunk.modules.len > 64;
    const importers_of = try alloc().alloc(std.ArrayList(usize), nodes.items.len);
    @memset(importers_of, .empty);
    const in_chunk_flags = try alloc().alloc(bool, nodes.items.len);
    @memset(in_chunk_flags, false);
    for (chunk.modules) |index| in_chunk_flags[index] = true;
    const alias_targets = try alloc().alloc([]const usize, chunk.modules.len);
    {
        const Ctx = struct {
            modules: []const usize,
            in_chunk_flags: []const bool,
            slots: [][]const usize,
            fn run(ctx: @This(), slot: usize) BuildError!void {
                const index = ctx.modules[slot];
                var targets: std.ArrayList(usize) = .empty;
                for (modulePtr(index).?.imports) |ref| {
                    if (ref.kind != .static) continue;
                    const target = followReference(ref.target);
                    if (!ctx.in_chunk_flags[target]) continue;
                    for (ref.bindings) |binding| {
                        if (binding.type_only) continue;
                        if (std.mem.eql(u8, binding.imported, "*")) continue;
                        const resolved = (try resolveExport(target, binding.imported)) orelse continue;
                        if (resolved.node == target) continue;
                        if (!ctx.in_chunk_flags[resolved.node]) continue;
                        try targets.append(alloc(), resolved.node);
                    }
                }
                ctx.slots[slot] = targets.items;
            }
        };
        const ctx = Ctx{
            .modules = chunk.modules,
            .in_chunk_flags = in_chunk_flags,
            .slots = alias_targets,
        };
        if (parallel_prep) {
            try parallelFor(chunk.modules.len, ctx, Ctx.run);
        } else {
            for (0..chunk.modules.len) |slot| try Ctx.run(ctx, slot);
        }
    }
    const target_marks = try alloc().alloc(u32, nodes.items.len);
    @memset(target_marks, 0);
    var target_generation: u32 = 0;
    for (chunk.modules, alias_targets) |index, extra_targets| {
        target_generation += 1;
        for (modulePtr(index).?.imports) |ref| {
            if (ref.kind != .static) continue;
            const target = followReference(ref.target);
            if (!in_chunk_flags[target]) continue;
            if (target_marks[target] == target_generation) continue;
            target_marks[target] = target_generation;
            try importers_of[target].append(alloc(), index);
        }
        for (extra_targets) |target| {
            if (target_marks[target] == target_generation) continue;
            target_marks[target] = target_generation;
            try importers_of[target].append(alloc(), index);
        }
    }

    // Claim requests are prepared per module in parallel
    // (binding lookups, avoid-set collection, desired names);
    // claim application stays sequential in chunk order, so
    // assigned names are identical regardless of scheduling.
    const ClaimReq = struct { symbol: SymbolId, original: []const u8 };

    // 1. Export bindings, then expression defaults.
    {
        const Slot = struct {
            requests: []const ClaimReq,
            defaults: []const []const u8,
            avoid_sets: ChunkNames.AvoidSets,
        };
        const slots = try alloc().alloc(Slot, chunk.modules.len);
        const Ctx = struct {
            names: *ChunkNames,
            modules: []const usize,
            importers_of: []const std.ArrayList(usize),
            slots: []Slot,
            fn run(ctx: @This(), slot: usize) BuildError!void {
                const index = ctx.modules[slot];
                const module = modulePtr(index).?;
                const semantic = moduleSemantic(index).?;
                const root_scope = emit_root_scopes[index].?;
                // The module itself, then its importers (already
                // unique, in chunk order; may import itself).
                var avoid: std.ArrayList(?*const std.StringHashMap(void)) = .empty;
                const importers = ctx.importers_of[index].items;
                try avoid.ensureTotalCapacity(alloc(), importers.len + 1);
                avoid.appendAssumeCapacity(ctx.names.forbidden.getPtr(index));
                for (importers) |importer| {
                    if (importer != index) {
                        avoid.appendAssumeCapacity(ctx.names.forbidden.getPtr(importer));
                    }
                }
                var requests: std.ArrayList(ClaimReq) = .empty;
                var defaults: std.ArrayList([]const u8) = .empty;
                for (module.exports) |ref| {
                    if (ref.type_only) continue;
                    if (ref.local) |local| {
                        const symbol = (if (cachedAnalysis(index)) |analysis|
                            analysis.root_bindings.get(local)
                        else
                            null) orelse rootBindingSymbol(
                            module.tree.?,
                            semantic,
                            root_scope,
                            local,
                        ) orelse continue;
                        const original = module.tree.?.string(semantic.symbols[@backingInt(symbol)].name);
                        try requests.append(alloc(), .{ .symbol = symbol, .original = original });
                    } else if (ref.name != null and std.mem.eql(u8, ref.name.?, "default")) {
                        const base = try sanitizedBase(nodes.items[index].file);
                        try defaults.append(alloc(), try std.fmt.allocPrint(alloc(), "{s}$default", .{base}));
                    }
                }
                // Empty modules: the undefined binding backs
                // every named import (resolveExportInner
                // synthesizes those exports), so claim it with
                // the export bindings, before import bindings
                // alias it.
                if (module.synthetic_type == .empty) {
                    if (rootBindingSymbol(
                        module.tree.?,
                        semantic,
                        root_scope,
                        "__jundle_empty_undefined",
                    )) |symbol| {
                        try requests.append(alloc(), .{
                            .symbol = symbol,
                            .original = "__jundle_empty_undefined",
                        });
                    }
                }
                // Hub: union avoid sets when cheaper than
                // scanning every importer's set per claim.
                var avoid_sets: ChunkNames.AvoidSets = avoid.items;
                const claims = requests.items.len + defaults.items.len;
                if (avoid.items.len > 64 and claims > 0) {
                    var total: usize = 0;
                    for (avoid.items) |set| {
                        if (set) |map| total += map.count();
                    }
                    if (total < avoid.items.len * claims) {
                        const united = try alloc().create(std.StringHashMap(void));
                        united.* = std.StringHashMap(void).init(alloc());
                        try united.ensureTotalCapacity(@intCast(@min(total, 1 << 20)));
                        for (avoid.items) |set| {
                            if (set) |map| {
                                var it = map.keyIterator();
                                while (it.next()) |key| try united.put(key.*, {});
                            }
                        }
                        const single = try alloc().alloc(?*const std.StringHashMap(void), 1);
                        single[0] = united;
                        avoid_sets = single;
                    }
                }
                ctx.slots[slot] = .{
                    .requests = requests.items,
                    .defaults = defaults.items,
                    .avoid_sets = avoid_sets,
                };
            }
        };
        const ctx = Ctx{
            .names = names,
            .modules = chunk.modules,
            .importers_of = importers_of,
            .slots = slots,
        };
        if (parallel_prep) {
            try parallelFor(chunk.modules.len, ctx, Ctx.run);
        } else {
            for (0..chunk.modules.len) |slot| try Ctx.run(ctx, slot);
        }
        for (chunk.modules, slots) |index, slot| {
            for (slot.requests) |req| {
                try names.assignBinding(index, req.symbol, req.original, slot.avoid_sets);
            }
            for (slot.defaults) |desired| {
                const wide = try names.claimSets(desired, slot.avoid_sets);
                try names.default_names.put(index, wide);
            }
        }
    }

    // 2. Import bindings. Prep (binding lookup, export
    // resolution) in parallel; apply sequentially in chunk
    // order so claims and errors match the sequential loop.
    // Invariant: prep only reads phase 1's name tables
    // (by_binding/by_name/default_names via
    // wideForModuleExport) -- every write happens in apply,
    // after prep joins. Do not add table writes to prep.
    {
        const ImportReq = struct {
            symbol: SymbolId,
            original: []const u8,
            action: enum { claim, alias, unresolved, no_wide } = .claim,
            wide: []const u8 = "",
            imported: []const u8 = "",
            target: usize = 0,
            resolved_node: usize = 0,
            decl_span: ast.Span = .{ .start = 0, .end = 0 },
        };
        const slots = try alloc().alloc([]const ImportReq, chunk.modules.len);
        const Ctx = struct {
            names: *ChunkNames,
            chunk_index: usize,
            modules: []const usize,
            slots: [][]const ImportReq,
            fn run(ctx: @This(), slot: usize) BuildError!void {
                const index = ctx.modules[slot];
                const module = modulePtr(index).?;
                const semantic = moduleSemantic(index).?;
                const tree = module.tree.?;
                var requests: std.ArrayList(ImportReq) = .empty;
                const by_local = ctx.names.import_by_local.get(index) orelse {
                    ctx.slots[slot] = requests.items;
                    return;
                };
                for (try rootSymbols(index, semantic)) |symbol| {
                    const original = tree.string(semantic.symbols[@backingInt(symbol)].name);
                    const ref_index = by_local.get(original) orelse continue;
                    const ref = module.imports[ref_index];
                    var imported: ?Binding = null;
                    for (ref.bindings) |binding| {
                        if (std.mem.eql(u8, binding.local, original)) {
                            imported = binding;
                            break;
                        }
                    }
                    const binding = imported orelse continue;
                    if (binding.type_only) continue;
                    if (std.mem.eql(u8, binding.imported, "*")) {
                        try requests.append(alloc(), .{ .symbol = symbol, .original = original });
                        continue;
                    }
                    const target = followReference(ref.target);
                    if (module_chunk.get(target) != ctx.chunk_index) {
                        try requests.append(alloc(), .{ .symbol = symbol, .original = original });
                        continue;
                    }
                    if (try ctx.names.wideForModuleExport(target, binding.imported)) |wide| {
                        try requests.append(alloc(), .{
                            .symbol = symbol,
                            .original = original,
                            .action = .alias,
                            .wide = wide,
                        });
                        continue;
                    }
                    const resolved = try resolveExport(target, binding.imported);
                    const decl_span = if (semantic.decls(symbol).len > 0)
                        tree.span(semantic.decls(symbol)[0])
                    else
                        ast.Span{ .start = 0, .end = 0 };
                    if (resolved == null) {
                        try requests.append(alloc(), .{
                            .symbol = symbol,
                            .original = original,
                            .action = .unresolved,
                            .imported = binding.imported,
                            .target = target,
                            .decl_span = decl_span,
                        });
                    } else if (ctx.names.in_chunk.contains(resolved.?.node)) {
                        try requests.append(alloc(), .{
                            .symbol = symbol,
                            .original = original,
                            .action = .no_wide,
                            .imported = binding.imported,
                            .target = target,
                            .resolved_node = resolved.?.node,
                            .decl_span = decl_span,
                        });
                    } else {
                        try requests.append(alloc(), .{ .symbol = symbol, .original = original });
                    }
                }
                ctx.slots[slot] = requests.items;
            }
        };
        const ctx = Ctx{
            .names = names,
            .chunk_index = chunk_index,
            .modules = chunk.modules,
            .slots = slots,
        };
        if (parallel_prep) {
            try parallelFor(chunk.modules.len, ctx, Ctx.run);
        } else {
            for (0..chunk.modules.len) |slot| try Ctx.run(ctx, slot);
        }
        for (chunk.modules, slots) |index, requests| {
            const module = modulePtr(index).?;
            const own_sets: ChunkNames.AvoidSets = &.{names.forbidden.getPtr(index)};
            for (requests) |req| {
                switch (req.action) {
                    .claim => try names.assignBinding(index, req.symbol, req.original, own_sets),
                    .alias => {
                        try names.by_binding.put(.{ .module = index, .symbol = req.symbol }, req.wide);
                        try names.record(index, req.original, req.wide);
                    },
                    .unresolved => return failAt(
                        nodes.items[index].file,
                        module.source,
                        req.decl_span,
                        "Cannot resolve export \"{s}\" of {s} imported by {s}",
                        .{ req.imported, nodes.items[req.target].key, nodes.items[index].key },
                    ),
                    .no_wide => return failAt(
                        nodes.items[index].file,
                        module.source,
                        req.decl_span,
                        "Internal error: export \"{s}\" of {s} resolves to {s} in the same chunk but has no chunk-wide name",
                        .{ req.imported, nodes.items[req.target].key, nodes.items[req.resolved_node].key },
                    ),
                }
            }
        }
    }

    // 3. Every other top-level value binding.
    {
        const slots = try alloc().alloc([]const ClaimReq, chunk.modules.len);
        const Ctx = struct {
            modules: []const usize,
            slots: [][]const ClaimReq,
            names: *ChunkNames,
            fn run(ctx: @This(), slot: usize) BuildError!void {
                const index = ctx.modules[slot];
                const semantic = moduleSemantic(index).?;
                const tree = modulePtr(index).?.tree.?;
                var requests: std.ArrayList(ClaimReq) = .empty;
                for (try rootSymbols(index, semantic)) |symbol| {
                    if (ctx.names.by_binding.contains(.{ .module = index, .symbol = symbol })) continue;
                    const flags = semantic.symbols[@backingInt(symbol)].flags;
                    if (!flags.visibleIn(.value)) continue;
                    const original = tree.string(semantic.symbols[@backingInt(symbol)].name);
                    try requests.append(alloc(), .{ .symbol = symbol, .original = original });
                }
                ctx.slots[slot] = requests.items;
            }
        };
        const ctx = Ctx{ .modules = chunk.modules, .slots = slots, .names = names };
        if (parallel_prep) {
            try parallelFor(chunk.modules.len, ctx, Ctx.run);
        } else {
            for (0..chunk.modules.len) |slot| try Ctx.run(ctx, slot);
        }
        for (chunk.modules, slots) |index, requests| {
            const own_sets: ChunkNames.AvoidSets = &.{names.forbidden.getPtr(index)};
            for (requests) |req| {
                try names.assignBinding(index, req.symbol, req.original, own_sets);
            }
        }
    }

    // 4. Namespace-object property imports, pre-claimed
    // sequentially in chunk/import/export order. Emit
    // synthesizes these while rewriting modules in parallel;
    // claiming there raced on suffix choice, so identical
    // input could emit different names run to run. This
    // mirrors rewriteDeclarations' conditions: same-chunk
    // namespace import whose export resolves outside the
    // chunk (another chunk or an external).
    for (chunk.modules) |index| {
        const module = modulePtr(index).?;
        for (module.imports) |ref| {
            if (ref.kind != .static) continue;
            const target = followReference(ref.target);
            if (module_chunk.get(target) != chunk_index) continue;
            for (ref.bindings) |binding| {
                if (!std.mem.eql(u8, binding.imported, "*")) continue;
                for (try exportNamesOf(target)) |name| {
                    const resolved = (try resolveExport(target, name)) orelse continue;
                    const def_chunk = module_chunk.get(resolved.node);
                    if (def_chunk != null and def_chunk.? == chunk_index) continue;
                    const key: NamespaceKey = .{
                        .module = index,
                        .local = binding.local,
                        .export_name = name,
                    };
                    if (names.namespace_names.contains(key)) continue;
                    const desired = try std.fmt.allocPrint(
                        alloc(),
                        "{s}${s}",
                        .{ binding.local, try sanitizedBase(name) },
                    );
                    const claimed = try names.claim(desired, &.{index});
                    try names.namespace_names.put(key, claimed);
                }
            }
        }
    }
}

// --- Minify: identifier mangling --------------------------------------
//
// Root bindings already have chunk-wide names (assignChunkNames);
// mangling remaps those wide names to short names by reference
// frequency, then renames nested bindings per module with
// scope-aware reuse. Never renamed: export/facade names (the
// facade keeps `binding as exportName`), globals/unresolved
// references, property names, labels, private names, bindings
// in modules using eval/with (eval can name locals, `with` can
// capture renamed references), exported function/class/arrow
// bindings and any binding observed through `.name` (renaming
// would change the observed name), and named function/class
// expression name bindings. JSX component bindings never get a
// lowercase-first name (that would read as an intrinsic tag).

/// One node scan collecting everything mangling needs from
/// a module: whether it bails (unresolved `eval` or `with`:
/// eval can name locals, `with` can capture renamed
/// references), symbols observed through `.name` /
/// `["name"]` (sorted by symbol id for binary search,
/// usually empty), and optionally label names. Bailing
/// exits early; observed/labels are only read when not
/// bailing, so they may be incomplete then.
const MangleScan = struct {
    bail: bool,
    observed: []const SymbolId = &.{},
    labels: []const []const u8 = &.{},
};

fn scanModuleForMangling(
    allocator: Allocator,
    index: usize,
    collect_labels: bool,
) BuildError!MangleScan {
    const module = modulePtr(index) orelse return .{ .bail = true };
    const tree = module.tree orelse return .{ .bail = true };
    const semantic = moduleSemantic(index);
    var observed: std.ArrayList(SymbolId) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < tree.nodes.len) : (i += 1) {
        const node: NodeIndex = @fromBackingInt(@intCast(i));
        switch (tree.data(node)) {
            .with_statement => return .{ .bail = true },
            .identifier_reference => |id| {
                const name = tree.string(id.name);
                if (name.len != 4 or !std.mem.eql(u8, name, "eval")) continue;
                if (semantic) |sem| {
                    if (i < sem.node_links.len and sem.symbolOf(node) != null) continue;
                }
                return .{ .bail = true };
            },
            .member_expression => |member| {
                const sem = semantic orelse continue;
                const prop_name: ?[]const u8 = switch (tree.data(member.property)) {
                    .identifier_name => |id| tree.string(id.name),
                    .string_literal => |lit| tree.string(lit.value),
                    else => null,
                };
                if (prop_name == null or prop_name.?.len != 4 or
                    !std.mem.eql(u8, prop_name.?, "name")) continue;
                if (tree.data(member.object) != .identifier_reference) continue;
                if (@backingInt(member.object) >= sem.node_links.len) continue;
                if (sem.symbolOf(member.object)) |symbol| {
                    try observed.append(allocator, symbol);
                }
            },
            .label_identifier => {
                if (collect_labels) {
                    try labels.append(allocator, nodeName(tree, node));
                }
            },
            else => {},
        }
    }
    std.mem.sort(SymbolId, observed.items, {}, struct {
        fn lessThan(_: void, a: SymbolId, b: SymbolId) bool {
            return @backingInt(a) < @backingInt(b);
        }
    }.lessThan);
    // Dedupe in place.
    var write: usize = 0;
    for (observed.items) |symbol| {
        if (write == 0 or observed.items[write - 1] != symbol) {
            observed.items[write] = symbol;
            write += 1;
        }
    }
    return .{
        .bail = false,
        .observed = observed.items[0..write],
        .labels = labels.items,
    };
}

fn symbolInSorted(list: []const SymbolId, symbol: SymbolId) bool {
    var low: usize = 0;
    var high: usize = list.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (@backingInt(list[mid]) < @backingInt(symbol)) {
            low = mid + 1;
        } else if (@backingInt(list[mid]) > @backingInt(symbol)) {
            high = mid;
        } else return true;
    }
    return false;
}

/// Root symbols whose `.name` is observable through the
/// module's exports: an exported function/class declaration,
/// or an exported binding initialized with a
/// function/arrow/class (name inference from the binding).
/// Sorted by symbol id (symbols are visited in id order).
fn exportedObservableSymbols(index: usize) BuildError![]const SymbolId {
    var result: std.ArrayList(SymbolId) = .empty;
    const module = modulePtr(index) orelse return result.items;
    const tree = module.tree orelse return result.items;
    const semantic = moduleSemantic(index) orelse return result.items;
    // Most modules export a handful of names: scanning them
    // per symbol beats building a hash map per module. Only
    // barrel-sized export lists get the map.
    var exported_map: ?std.StringHashMap(void) = null;
    if (module.exports.len > 16) {
        var map = std.StringHashMap(void).init(alloc());
        for (module.exports) |ref| {
            if (ref.type_only) continue;
            if (ref.local) |local| try map.put(local, {});
        }
        if (map.count() == 0) return result.items;
        exported_map = map;
    }
    for (semantic.symbols, 0..) |symbol, symbol_index| {
        const original = tree.string(symbol.name);
        const is_exported = if (exported_map) |map|
            map.contains(original)
        else blk: {
            for (module.exports) |ref| {
                if (ref.type_only) continue;
                if (ref.local != null and
                    std.mem.eql(u8, ref.local.?, original)) break :blk true;
            }
            break :blk false;
        };
        if (!is_exported) continue;
        const symbol_id: SymbolId = @fromBackingInt(@intCast(symbol_index));
        if (symbol.flags.function or symbol.flags.class) {
            try result.append(alloc(), symbol_id);
            continue;
        }
        for (semantic.decls(symbol_id)) |decl| {
            const parent = semantic.parentOf(decl) orelse continue;
            if (tree.data(parent) != .variable_declarator) continue;
            const init = tree.data(parent).variable_declarator.init;
            if (init == .null) continue;
            switch (tree.data(init)) {
                .function, .arrow_function_expression, .class => {
                    try result.append(alloc(), symbol_id);
                    break;
                },
                else => {},
            }
        }
    }
    return result.items;
}

fn symbolHasJsxUse(index: usize, symbol: SymbolId) bool {
    const module = modulePtr(index) orelse return false;
    const tree = module.tree orelse return false;
    const semantic = moduleSemantic(index) orelse return false;
    for (semantic.uses(symbol)) |use_id| {
        const reference = semantic.reference(use_id);
        if (tree.data(reference.node) == .jsx_identifier) return true;
    }
    return false;
}

/// Per-module mangling inputs, computed once per chunk
/// (in parallel for a single-chunk build) instead of
/// rescanning the module for every binding.
const ManglePrep = struct {
    bail: bool = true,
    observed: []const SymbolId = &.{},
    exported_observable: []const SymbolId = &.{},
    /// Short-name indices this module forbids (nested binding
    /// and unresolved names that are generatable short
    /// names); a root candidate in this list would capture
    /// or collide inside the module.
    forbidden_indices: []const usize = &.{},
};

fn manglePrep(names: *ChunkNames, index: usize) BuildError!ManglePrep {
    var forbidden: std.ArrayList(usize) = .empty;
    if (names.forbidden.getPtr(index)) |set| {
        var it = set.keyIterator();
        while (it.next()) |name| {
            if (minify_mod.shortNameIndex(name.*)) |candidate| {
                try forbidden.append(alloc(), candidate);
            }
        }
    }
    const scan = try scanModuleForMangling(alloc(), index, false);
    return .{
        .bail = scan.bail,
        .observed = scan.observed,
        .exported_observable = try exportedObservableSymbols(index),
        .forbidden_indices = forbidden.items,
    };
}

/// Free short-name indices as two disjoint-set "next free"
/// structures (all names, and the JSX-safe subsequence).
/// `find` returns the smallest free index at or after the
/// start; `remove` unions an index into its successor.
/// This replaces rescanning candidates from index 0 for
/// every binding, which was quadratic in chunk bindings
/// (and allocated a string per probe).
const FreeShortNames = struct {
    general: std.ArrayList(usize) = .empty,
    jsx: std.ArrayList(usize) = .empty,
    /// Indices handed out as chosen names (vs removed as
    /// reserved/kept), for the keep-wide collision check.
    taken: std.ArrayList(bool) = .empty,

    fn reserve(self: *FreeShortNames, capacity: usize) BuildError!void {
        try self.general.ensureTotalCapacity(alloc(), capacity);
        try self.jsx.ensureTotalCapacity(alloc(), capacity);
        try self.taken.ensureTotalCapacity(alloc(), capacity);
    }

    fn ensure(self: *FreeShortNames, index: usize) BuildError!void {
        while (self.general.items.len <= index) {
            const i = self.general.items.len;
            try self.general.append(alloc(), i);
            try self.jsx.append(
                alloc(),
                if (minify_mod.shortNameJsxSafe(i)) i else i + 1,
            );
            try self.taken.append(alloc(), false);
        }
    }

    fn markTaken(self: *FreeShortNames, index: usize) BuildError!void {
        try self.ensure(index);
        self.taken.items[index] = true;
    }

    fn isTaken(self: *FreeShortNames, index: usize) bool {
        return index < self.taken.items.len and self.taken.items[index];
    }

    fn findIn(
        self: *FreeShortNames,
        parents: *std.ArrayList(usize),
        start: usize,
    ) BuildError!usize {
        var root = start;
        while (true) {
            try self.ensure(root);
            const parent = parents.items[root];
            if (parent == root) break;
            root = parent;
        }
        var current = start;
        while (current != root) {
            try self.ensure(current);
            const next = parents.items[current];
            parents.items[current] = root;
            current = next;
        }
        return root;
    }

    fn find(self: *FreeShortNames, jsx: bool, start: usize) BuildError!usize {
        return self.findIn(
            if (jsx) &self.jsx else &self.general,
            start,
        );
    }

    fn remove(self: *FreeShortNames, index: usize) BuildError!void {
        // Compute successors before assigning: find may grow
        // (and reallocate) the parent lists, so an assignment
        // whose left side is evaluated first would write
        // into the stale buffer and lose the removal.
        const next_general = try self.find(false, index + 1);
        const next_jsx = try self.find(true, index + 1);
        try self.ensure(index);
        self.general.items[index] = next_general;
        self.jsx.items[index] = next_jsx;
    }
};

/// Remap a chunk's wide names to short names. Runs after
/// assignChunkNames, before facades (facade bindings read the
/// remapped tables) and before applyRenames. Allocation
/// picks exactly the name a scan from candidate 0 would
/// (smallest free, non-reserved, not kept, JSX-safe when
/// needed, not forbidden in any module using the binding),
/// in near-linear time via FreeShortNames.
fn mangleChunkNames(chunk_index: usize) BuildError!void {
    const chunk = chunks.items[chunk_index];
    if (!config.bundles[chunk.bundle].minify) return;
    const start = profile.begin();
    defer profile.end(.minify_root, start);
    const names = chunk_names[chunk_index];

    const prep_start = profile.begin();
    const prep = try alloc().alloc(ManglePrep, chunk.modules.len);
    const PrepCtx = struct {
        names: *ChunkNames,
        modules: []const usize,
        prep: []ManglePrep,
        fn run(ctx: @This(), slot: usize) BuildError!void {
            ctx.prep[slot] = try manglePrep(ctx.names, ctx.modules[slot]);
        }
    };
    const prep_ctx = PrepCtx{
        .names = names,
        .modules = chunk.modules,
        .prep = prep,
    };
    // Multi-chunk builds already parallelize across chunks.
    if (chunks.items.len == 1 and chunk.modules.len > 64) {
        try parallelFor(chunk.modules.len, prep_ctx, PrepCtx.run);
    } else {
        for (0..chunk.modules.len) |slot| try PrepCtx.run(prep_ctx, slot);
    }
    profile.end(.minify_root_prep, prep_start);
    const entries_start = profile.begin();
    const slot_of = try alloc().alloc(usize, emit_semantics.len);
    @memset(slot_of, std.math.maxInt(usize));
    for (chunk.modules, 0..) |index, slot| slot_of[index] = slot;

    const MangleEntry = struct {
        wide: []const u8,
        freq: usize = 0,
        keep: bool = false,
        jsx: bool = false,
        /// Prep slots of modules using this binding; the
        /// candidate must not be forbidden in any of them.
        /// Inline for the common one/two-module case: a list
        /// allocation per entry dominated entry building.
        avoid_inline: [2]usize = .{ 0, 0 },
        avoid_rest: std.ArrayList(usize) = .empty,
        avoid_len: usize = 0,

        /// Union of forbidden indices, built only for
        /// entries used by many modules (shared imports),
        /// where scanning every module per probe is costly.
        blocked_set: ?*std.AutoHashMap(usize, void) = null,
        chosen: ?[]const u8 = null,

        fn appendAvoid(self: *@This(), slot: usize) BuildError!void {
            if (self.avoid_len < 2) {
                self.avoid_inline[self.avoid_len] = slot;
            } else {
                try self.avoid_rest.append(alloc(), slot);
            }
            self.avoid_len += 1;
        }

        fn avoidSlot(self: *const @This(), at: usize) usize {
            return if (at < 2)
                self.avoid_inline[at]
            else
                self.avoid_rest.items[at - 2];
        }

        fn setAvoidSlot(self: *@This(), at: usize, slot: usize) void {
            if (at < 2) {
                self.avoid_inline[at] = slot;
            } else {
                self.avoid_rest.items[at - 2] = slot;
            }
        }

        fn truncateAvoid(self: *@This(), len: usize) void {
            self.avoid_len = len;
            if (len > 2) {
                self.avoid_rest.shrinkRetainingCapacity(len - 2);
            } else {
                self.avoid_rest.clearRetainingCapacity();
            }
        }
    };
    var entries: std.ArrayList(MangleEntry) = .empty;
    var by_wide = std.StringHashMap(usize).init(alloc());
    {
        const binding_total = names.by_binding.count() +
            names.default_names.count() + names.namespace_names.count();
        try entries.ensureTotalCapacity(alloc(), binding_total);
        try by_wide.ensureTotalCapacity(binding_total);
    }
    const entryFor = struct {
        fn get(
            list: *std.ArrayList(MangleEntry),
            map: *std.StringHashMap(usize),
            wide: []const u8,
        ) BuildError!*MangleEntry {
            const slot = try map.getOrPut(wide);
            if (!slot.found_existing) {
                slot.value_ptr.* = list.items.len;
                try list.append(alloc(), .{ .wide = wide });
            }
            return &list.items[slot.value_ptr.*];
        }
    }.get;

    // Parallel per-binding record prep; sequential merge.
    const BindingRecord = struct {
        wide: []const u8,
        slot: usize,
        freq: usize = 0,
        keep: bool = false,
        jsx: bool = false,
    };
    const records = try alloc().alloc(BindingRecord, names.by_binding.count());
    const record_keys = try alloc().alloc(BindingKey, records.len);
    {
        var i: usize = 0;
        var binding_it = names.by_binding.iterator();
        while (binding_it.next()) |kv| : (i += 1) {
            records[i] = .{
                .wide = kv.value_ptr.*,
                .slot = slot_of[kv.key_ptr.module],
            };
            record_keys[i] = kv.key_ptr.*;
        }
    }
    const RecordCtx = struct {
        records: []BindingRecord,
        keys: []const BindingKey,
        prep: []const ManglePrep,
        fn run(ctx: @This(), i: usize) BuildError!void {
            const key = ctx.keys[i];
            const slot = ctx.records[i].slot;
            const semantic = moduleSemantic(key.module).?;
            ctx.records[i].freq = semantic.uses(key.symbol).len + semantic.decls(key.symbol).len;
            ctx.records[i].keep = ctx.prep[slot].bail or
                symbolInSorted(ctx.prep[slot].observed, key.symbol) or
                symbolInSorted(ctx.prep[slot].exported_observable, key.symbol);
            ctx.records[i].jsx = symbolHasJsxUse(key.module, key.symbol);
        }
    };
    const record_ctx = RecordCtx{ .records = records, .keys = record_keys, .prep = prep };
    if (chunks.items.len == 1 and records.len > 64) {
        try parallelFor(records.len, record_ctx, RecordCtx.run);
    } else {
        for (0..records.len) |i| try RecordCtx.run(record_ctx, i);
    }
    for (records) |record| {
        const entry = try entryFor(&entries, &by_wide, record.wide);
        entry.freq += record.freq;
        try entry.appendAvoid(record.slot);
        if (record.keep) entry.keep = true;
        if (record.jsx) entry.jsx = true;
    }
    var default_it = names.default_names.iterator();
    while (default_it.next()) |kv| {
        const slot = slot_of[kv.key_ptr.*];
        const entry = try entryFor(&entries, &by_wide, kv.value_ptr.*);
        entry.freq += 2;
        try entry.appendAvoid(slot);
        if (prep[slot].bail) entry.keep = true;
    }
    var namespace_it = names.namespace_names.iterator();
    while (namespace_it.next()) |kv| {
        const slot = slot_of[kv.key_ptr.module];
        const entry = try entryFor(&entries, &by_wide, kv.value_ptr.*);
        entry.freq += 2;
        try entry.appendAvoid(slot);
        if (prep[slot].bail) entry.keep = true;
    }

    profile.end(.minify_root_entries, entries_start);
    const sort_start = profile.begin();
    // Allocation order: frequency descending, wide name
    // ascending on ties. Sorting indices keeps by_wide
    // valid for the remap phase and avoids moving entries.
    // Sort compact keys by value: comparing through entry
    // indices pointer-chases on every comparison.
    const SortKey = struct {
        freq: usize,
        wide: []const u8,
        index: usize,
    };
    const keys = try alloc().alloc(SortKey, entries.items.len);
    for (keys, entries.items, 0..) |*key, entry, i| {
        key.* = .{ .freq = entry.freq, .wide = entry.wide, .index = i };
    }
    const KeyOrder = struct {
        fn lessThan(_: void, a: SortKey, b: SortKey) bool {
            if (a.freq != b.freq) return a.freq > b.freq;
            return std.mem.order(u8, a.wide, b.wide) == .lt;
        }
    };
    // Single-chunk builds have no chunk parallelism to hide
    // behind, so sort runs in parallel and merge pairwise.
    // The order is total (wide names are unique), so the
    // result is identical at any worker count.
    var sorted_keys = keys;
    const sort_workers = if (chunks.items.len == 1 and keys.len > 8192)
        @min(workerCount(), 16)
    else
        1;
    if (sort_workers <= 1) {
        std.mem.sort(SortKey, keys, {}, KeyOrder.lessThan);
    } else {
        const run_len = (keys.len + sort_workers - 1) / sort_workers;
        const SortCtx = struct {
            keys: []SortKey,
            run_len: usize,
            fn run(ctx: @This(), at: usize) BuildError!void {
                const run_start = at * ctx.run_len;
                if (run_start >= ctx.keys.len) return;
                const end = @min(run_start + ctx.run_len, ctx.keys.len);
                std.mem.sort(
                    SortKey,
                    ctx.keys[run_start..end],
                    {},
                    KeyOrder.lessThan,
                );
            }
        };
        try parallelFor(
            sort_workers,
            SortCtx{ .keys = keys, .run_len = run_len },
            SortCtx.run,
        );
        var src = keys;
        var dst = try alloc().alloc(SortKey, keys.len);
        var width = run_len;
        while (width < keys.len) : (width *= 2) {
            const merges = (keys.len + 2 * width - 1) / (2 * width);
            const MergeCtx = struct {
                src: []SortKey,
                dst: []SortKey,
                width: usize,
                fn run(ctx: @This(), at: usize) BuildError!void {
                    const merge_start = at * 2 * ctx.width;
                    const mid = @min(merge_start + ctx.width, ctx.src.len);
                    const end = @min(merge_start + 2 * ctx.width, ctx.src.len);
                    var a = merge_start;
                    var b = mid;
                    var w = merge_start;
                    while (a < mid and b < end) {
                        if (KeyOrder.lessThan({}, ctx.src[b], ctx.src[a])) {
                            ctx.dst[w] = ctx.src[b];
                            b += 1;
                        } else {
                            ctx.dst[w] = ctx.src[a];
                            a += 1;
                        }
                        w += 1;
                    }
                    while (a < mid) : (a += 1) {
                        ctx.dst[w] = ctx.src[a];
                        w += 1;
                    }
                    while (b < end) : (b += 1) {
                        ctx.dst[w] = ctx.src[b];
                        w += 1;
                    }
                }
            };
            try parallelFor(
                merges,
                MergeCtx{ .src = src, .dst = dst, .width = width },
                MergeCtx.run,
            );
            const swap = src;
            src = dst;
            dst = swap;
        }
        sorted_keys = src;
    }
    const order = try alloc().alloc(usize, entries.items.len);
    for (order, sorted_keys) |*slot, key| slot.* = key.index;

    // Dedupe avoid slots (a shared wide name appends once
    // per using binding) and build blocked unions for the
    // widely-shared entries.
    const stamps = try alloc().alloc(u32, chunk.modules.len);
    @memset(stamps, 0);
    var stamp: u32 = 0;
    for (entries.items) |*entry| {
        if (entry.avoid_len <= 1) continue;
        stamp += 1;
        var write: usize = 0;
        for (0..entry.avoid_len) |read| {
            const slot = entry.avoidSlot(read);
            if (stamps[slot] == stamp) continue;
            stamps[slot] = stamp;
            entry.setAvoidSlot(write, slot);
            write += 1;
        }
        entry.truncateAvoid(write);
        if (write > 4) {
            const set = try alloc().create(std.AutoHashMap(usize, void));
            set.* = std.AutoHashMap(usize, void).init(alloc());
            try set.ensureTotalCapacity(@intCast(@min(write * 8, 1 << 20)));
            for (0..entry.avoid_len) |at| {
                const slot = entry.avoidSlot(at);
                for (prep[slot].forbidden_indices) |candidate| {
                    try set.put(candidate, {});
                }
            }
            entry.blocked_set = set;
        }
    }

    const Blocked = struct {
        fn check(
            entry: *const MangleEntry,
            prep_: []const ManglePrep,
            candidate: usize,
        ) bool {
            if (entry.blocked_set) |set| return set.contains(candidate);
            for (0..entry.avoid_len) |at| {
                const slot = entry.avoidSlot(at);
                for (prep_[slot].forbidden_indices) |forbidden| {
                    if (forbidden == candidate) return true;
                }
            }
            return false;
        }
    };

    profile.end(.minify_root_sort, sort_start);
    const alloc_start = profile.begin();
    defer profile.end(.minify_root_alloc, alloc_start);
    var free: FreeShortNames = .{};
    try free.reserve(entries.items.len + 1024);
    var any_chosen = false;
    // Kept and already-short names reserve themselves first,
    // so a generated name never collides with a binding that
    // keeps its (short) original name.
    var kept_indices = std.AutoHashMap(usize, void).init(alloc());
    try kept_indices.ensureTotalCapacity(@intCast(@min(entries.items.len, 1 << 20)));
    for (entries.items) |entry| {
        if (entry.keep or entry.wide.len <= 2) {
            if (minify_mod.shortNameIndex(entry.wide)) |candidate| {
                try kept_indices.put(candidate, {});
            }
        }
    }
    for (order) |entry_index| {
        const entry = &entries.items[entry_index];
        if (entry.keep or entry.wide.len <= 2) continue;
        var candidate = try free.find(entry.jsx, 0);
        var chosen_index: ?usize = null;
        while (true) {
            profile.count(.minify_candidate_probes);
            if (minify_mod.shortNameLen(candidate) >= entry.wide.len) break;
            if (minify_mod.isReservedIndex(candidate) or
                kept_indices.contains(candidate))
            {
                try free.remove(candidate);
                candidate = try free.find(entry.jsx, candidate);
                continue;
            }
            if (Blocked.check(entry, prep, candidate)) {
                candidate = try free.find(entry.jsx, candidate + 1);
                continue;
            }
            chosen_index = candidate;
            break;
        }
        if (chosen_index == null) {
            // No shorter name is available: keep the wide
            // name, unless an earlier entry already took it
            // as its candidate (possible once short names
            // run out), in which case take the smallest
            // available name of any length instead of
            // redeclaring it.
            const wide_index = minify_mod.shortNameIndex(entry.wide);
            if (wide_index == null or !free.isTaken(wide_index.?)) {
                if (wide_index) |candidate_index| {
                    try kept_indices.put(candidate_index, {});
                }
                continue;
            }
            while (true) {
                profile.count(.minify_candidate_probes);
                if (minify_mod.isReservedIndex(candidate) or
                    kept_indices.contains(candidate))
                {
                    try free.remove(candidate);
                    candidate = try free.find(entry.jsx, candidate);
                    continue;
                }
                if (Blocked.check(entry, prep, candidate)) {
                    candidate = try free.find(entry.jsx, candidate + 1);
                    continue;
                }
                chosen_index = candidate;
                break;
            }
        }
        const index = chosen_index.?;
        try free.remove(index);
        try free.markTaken(index);
        const chosen = try minify_mod.shortName(alloc(), index);
        entry.chosen = chosen;
        any_chosen = true;
        _ = try names.claimed.insert(chosen);
    }
    if (!any_chosen) return;
    const Remap = struct {
        fn apply(
            list: []MangleEntry,
            map: *std.StringHashMap(usize),
            value: *[]const u8,
        ) void {
            if (map.get(value.*)) |entry_index| {
                if (list[entry_index].chosen) |chosen| value.* = chosen;
            }
        }
    };

    var remap_binding = names.by_binding.iterator();
    while (remap_binding.next()) |kv| {
        Remap.apply(entries.items, &by_wide, kv.value_ptr);
    }
    var by_name_it = names.by_name.iterator();
    while (by_name_it.next()) |kv| {
        var inner = kv.value_ptr.iterator();
        while (inner.next()) |entry_kv| {
            Remap.apply(entries.items, &by_wide, entry_kv.value_ptr);
        }
    }
    var remap_default = names.default_names.iterator();
    while (remap_default.next()) |kv| {
        Remap.apply(entries.items, &by_wide, kv.value_ptr);
    }
    var remap_namespace = names.namespace_names.iterator();
    while (remap_namespace.next()) |kv| {
        Remap.apply(entries.items, &by_wide, kv.value_ptr);
    }
}

/// Rename one module's nested (non-root) bindings to short
/// names, reusing names across sibling scopes. A candidate is
/// rejected when it is reserved, a global/label/root-final name
/// in this module, JSX-unsafe for a JSX-used binding, or used
/// by another binding whose scope overlaps this one.
///
/// Near-linear: overlap queries are O(scope depth) hash
/// lookups (direct uses plus per-ancestor subtree counts)
/// instead of scanning every recorded scope for the name,
/// and each scope remembers how far its candidate scan has
/// proven unavailable (rejections are permanent as uses only
/// grow), instead of rescanning from candidate 0 — and
/// allocating its string — for every binding. Both preserve
/// exactly the names a scan from 0 would pick.
fn mangleNestedModule(names: *ChunkNames, index: usize) BuildError!void {
    const start = profile.begin();
    defer profile.end(.minify_nested, start);
    // All allocations here are per-module scratch (maps,
    // candidate lists); chosen names are copied into the
    // tree via addString before returning.
    const scratch = bump.scratchReset();
    const scan = try scanModuleForMangling(scratch, index, true);
    if (scan.bail) return;
    const module = modulePtr(index) orelse return;
    const tree = module.tree orelse return;
    const semantic = moduleSemantic(index) orelse return;
    const root_scope = emit_root_scopes[index].?;
    const observed = scan.observed;

    var avoid = std.StringHashMap(void).init(scratch);
    try avoid.ensureTotalCapacity(32);
    for (semantic.references) |reference| {
        if (reference.symbol == .none and !reference.flags.type_position) {
            try avoid.put(tree.string(reference.name), {});
        }
    }
    if (names.by_name.get(index)) |by_name| {
        var it = by_name.iterator();
        while (it.next()) |kv| try avoid.put(kv.value_ptr.*, {});
    }
    for (scan.labels) |label| try avoid.put(label, {});
    var blocked_indices: std.ArrayList(usize) = .empty;
    {
        var it = avoid.keyIterator();
        while (it.next()) |name| {
            if (minify_mod.shortNameIndex(name.*)) |candidate| {
                try blocked_indices.append(scratch, candidate);
            }
        }
    }

    const NameScope = struct {
        name: []const u8,
        hash: u64,
        scope: ScopeId,
    };
    const NameScopeContext = struct {
        pub fn hash(_: @This(), key: NameScope) u64 {
            const scope_int = @backingInt(key.scope);
            var hasher = std.hash.Wyhash.init(key.hash);
            hasher.update(std.mem.asBytes(&scope_int));
            return hasher.final();
        }
        pub fn eql(_: @This(), a: NameScope, b: NameScope) bool {
            return a.scope == b.scope and std.mem.eql(u8, a.name, b.name);
        }
    };
    const UsedNames = struct {
        /// Names used directly in a scope.
        direct: std.HashMap(
            NameScope,
            void,
            NameScopeContext,
            std.hash_map.default_max_load_percentage,
        ),
        /// Per (name, scope): uses in that scope's subtree.
        /// A name overlaps a scope iff its subtree count for
        /// the scope is nonzero (use at or below it) or it is
        /// used directly in a strict ancestor.
        subtree: std.HashMap(
            NameScope,
            u32,
            NameScopeContext,
            std.hash_map.default_max_load_percentage,
        ),

        fn record(
            self: *@This(),
            sem: Semantic,
            name: []const u8,
            scope: ScopeId,
        ) BuildError!void {
            const name_hash = std.hash.Wyhash.hash(0, name);
            try self.direct.put(
                .{ .name = name, .hash = name_hash, .scope = scope },
                {},
            );
            if (scope == .none) return;
            var current = scope;
            while (true) {
                const entry = try self.subtree.getOrPut(.{
                    .name = name,
                    .hash = name_hash,
                    .scope = current,
                });
                if (!entry.found_existing) entry.value_ptr.* = 0;
                entry.value_ptr.* += 1;
                const parent = sem.scopes.get(current).parent;
                if (parent == .none) break;
                current = parent;
            }
        }

        fn overlaps(
            self: *@This(),
            sem: Semantic,
            name: []const u8,
            scope: ScopeId,
        ) bool {
            const name_hash = std.hash.Wyhash.hash(0, name);
            if (scope == .none) {
                return self.direct.contains(.{
                    .name = name,
                    .hash = name_hash,
                    .scope = scope,
                });
            }
            if (self.subtree.get(.{
                .name = name,
                .hash = name_hash,
                .scope = scope,
            })) |count| {
                if (count > 0) return true;
            }
            var parent = sem.scopes.get(scope).parent;
            while (parent != .none) {
                if (self.direct.contains(.{
                    .name = name,
                    .hash = name_hash,
                    .scope = parent,
                })) return true;
                parent = sem.scopes.get(parent).parent;
            }
            return false;
        }
    };
    var used: UsedNames = .{
        .direct = .init(scratch),
        .subtree = .init(scratch),
    };
    try used.direct.ensureTotalCapacity(
        @intCast(@min(semantic.symbols.len, 1 << 16)),
    );
    try used.subtree.ensureTotalCapacity(
        @intCast(@min(semantic.symbols.len * 4, 1 << 18)),
    );

    const Candidate = struct {
        symbol: SymbolId,
        original: []const u8,
        freq: usize,
        jsx: bool,
    };
    var candidates: std.ArrayList(Candidate) = .empty;
    for (semantic.symbols, 0..) |symbol, symbol_index| {
        const symbol_id: SymbolId = @fromBackingInt(@intCast(symbol_index));
        if (symbol.scope == root_scope) continue;
        const original = tree.string(symbol.name);
        const scope_kind = semantic.scopes.get(symbol.scope).kind;
        const mangleable = symbol.flags.visibleIn(.value) and
            !symbol.flags.ambient and
            scope_kind != .global and scope_kind != .ts_module and
            scope_kind != .class and scope_kind != .expression_name and
            !std.mem.eql(u8, original, "eval") and
            !std.mem.eql(u8, original, "arguments") and
            !symbolInSorted(observed, symbol_id);
        if (!mangleable) {
            if (symbol.flags.visibleIn(.value)) {
                try used.record(semantic, original, symbol.scope);
            }
            continue;
        }
        try candidates.append(scratch, .{
            .symbol = symbol_id,
            .original = original,
            .freq = semantic.uses(symbol_id).len + semantic.decls(symbol_id).len,
            .jsx = symbolHasJsxUse(index, symbol_id),
        });
    }
    std.mem.sort(Candidate, candidates.items, {}, struct {
        fn lessThan(_: void, a: Candidate, b: Candidate) bool {
            if (a.freq != b.freq) return a.freq > b.freq;
            return @backingInt(a.symbol) < @backingInt(b.symbol);
        }
    }.lessThan);

    // Per-scope candidate scan pointers (general and JSX):
    // every index below the pointer is permanently
    // unavailable for that kind of candidate in that scope.
    const next_general = try scratch.alloc(usize, semantic.scopes.list.len);
    @memset(next_general, 0);
    const next_jsx = try scratch.alloc(usize, semantic.scopes.list.len);
    @memset(next_jsx, 0);

    for (candidates.items) |candidate| {
        const scope = semantic.symbols[@backingInt(candidate.symbol)].scope;
        if (candidate.original.len <= 2 and
            !avoid.contains(candidate.original) and
            !used.overlaps(semantic, candidate.original, scope))
        {
            try used.record(semantic, candidate.original, scope);
            continue;
        }
        const pointers = if (candidate.jsx) next_jsx else next_general;
        var candidate_index = pointers[@backingInt(scope)];
        const chosen_index = while (true) {
            profile.count(.minify_candidate_probes);
            const index_ = candidate_index;
            candidate_index += 1;
            if (minify_mod.isReservedIndex(index_)) continue;
            var blocked = false;
            for (blocked_indices.items) |forbidden| {
                if (forbidden == index_) {
                    blocked = true;
                    break;
                }
            }
            if (blocked) continue;
            if (candidate.jsx and !minify_mod.shortNameJsxSafe(index_)) {
                continue;
            }
            var buf: [16]u8 = undefined;
            const name = minify_mod.shortNameBuf(index_, &buf) orelse
                try minify_mod.shortName(scratch, index_);
            if (used.overlaps(semantic, name, scope)) continue;
            break index_;
        };
        pointers[@backingInt(scope)] = chosen_index + 1;
        const chosen = try minify_mod.shortName(scratch, chosen_index);
        try used.record(semantic, chosen, scope);
        if (std.mem.eql(u8, chosen, candidate.original)) continue;
        const name_string = try tree.addString(chosen);
        for (semantic.decls(candidate.symbol)) |decl| {
            switch (tree.data(decl)) {
                .binding_identifier, .identifier_name, .string_literal => tree.setName(decl, name_string),
                else => {},
            }
        }
        for (semantic.uses(candidate.symbol)) |use_id| {
            const reference = semantic.reference(use_id);
            switch (tree.data(reference.node)) {
                .identifier_reference, .jsx_identifier, .identifier_name => tree.setName(reference.node, name_string),
                else => {},
            }
        }
    }
}

fn sanitizedBase(file: []const u8) BuildError![]const u8 {
    var base = std.fs.path.basename(file);
    if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| {
        if (dot + 1 < base.len) base = base[0..dot];
    }
    var out: std.ArrayList(u8) = .empty;
    for (base) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '_' or c == '$';
        try out.append(alloc(), if (ok) c else '_');
    }
    if (out.items.len > 0 and out.items[0] >= '0' and out.items[0] <= '9') {
        var prefixed: std.ArrayList(u8) = .empty;
        try prefixed.append(alloc(), '_');
        try prefixed.appendSlice(alloc(), out.items);
        return prefixed.items;
    }
    return out.items;
}

/// Apply a chunk's renames directly on declaration and reference
/// identifier nodes, after validation. Batch application makes
/// rename ordering irrelevant (two imports may take each other's
/// names; a wide name may still be occupied by a binding scheduled
/// to move).
fn applyRenames(chunk_index: usize) BuildError!void {
    const chunk = chunks.items[chunk_index];
    const names = chunk_names[chunk_index];
    // Per-module renames are disjoint (own tree, read-only name
    // tables). Parallelize within the chunk only when emission
    // is not already parallel across chunks.
    if (chunks.items.len == 1 and chunk.modules.len > 64) {
        const Ctx = struct {
            names: *ChunkNames,
            modules: []const usize,
            minify: bool,
            fn run(ctx: @This(), i: usize) BuildError!void {
                try renameModule(ctx.names, ctx.modules[i]);
                if (ctx.minify) try mangleNestedModule(ctx.names, ctx.modules[i]);
            }
        };
        try parallelFor(chunk.modules.len, Ctx{
            .names = names,
            .modules = chunk.modules,
            .minify = config.bundles[chunk.bundle].minify,
        }, Ctx.run);
        return;
    }
    for (chunk.modules) |index| {
        try renameModule(names, index);
        if (config.bundles[chunk.bundle].minify) {
            try mangleNestedModule(names, index);
        }
    }
}

fn renameModule(names: *ChunkNames, index: usize) BuildError!void {
    const module = modulePtr(index).?;
    const tree = module.tree.?;
    const semantic = moduleSemantic(index).?;
    const root_scope = emit_root_scopes[index].?;

    const Pending = struct {
        symbol: SymbolId,
        wide: []const u8,
        original: []const u8,
        is_import: bool,
    };
    var pending: std.ArrayList(Pending) = .empty;
    for (try rootSymbols(index, semantic)) |symbol| {
        const wide = names.by_binding.get(.{ .module = index, .symbol = symbol }) orelse continue;
        const original = tree.string(semantic.symbols[@backingInt(symbol)].name);
        if (std.mem.eql(u8, wide, original)) continue;
        try pending.append(alloc(), .{
            .symbol = symbol,
            .wide = wide,
            .original = original,
            .is_import = entryIsImport(names, index, original),
        });
    }
    if (pending.items.len == 0) return;

    // Duplicate final names are allowed only when every entry
    // is an import aliasing one defining binding (jsx/jsxs).
    for (pending.items) |entry| {
        var duplicates = false;
        var all_imports = entry.is_import;
        for (pending.items) |other| {
            if (other.symbol == entry.symbol) continue;
            if (!std.mem.eql(u8, other.wide, entry.wide)) continue;
            duplicates = true;
            if (!other.is_import) all_imports = false;
        }
        if (duplicates and !all_imports) {
            return fail(
                "Failed to rename {s} to {s} in {s}: renaming would redeclare '{s}'",
                .{ entry.original, entry.wide, nodes.items[index].key, entry.wide },
            );
        }
    }
    // A final name must not collide with a root binding that
    // keeps its name (import aliases excepted).
    for (try rootSymbols(index, semantic)) |symbol| {
        const original = tree.string(semantic.symbols[@backingInt(symbol)].name);
        var is_pending = false;
        for (pending.items) |entry| {
            if (entry.symbol == symbol) is_pending = true;
        }
        if (is_pending) continue;
        for (pending.items) |entry| {
            if (!std.mem.eql(u8, entry.wide, original)) continue;
            if (entry.is_import) continue;
            return fail(
                "Failed to rename {s} to {s} in {s}: renaming would redeclare '{s}'",
                .{ entry.original, entry.wide, nodes.items[index].key, entry.wide },
            );
        }
    }

    for (pending.items) |entry| {
        if ((std.mem.eql(u8, entry.wide, "eval") or
            std.mem.eql(u8, entry.wide, "arguments")) and
            semantic.decls(entry.symbol).len > 0)
        {
            return fail(
                "Failed to rename {s} to {s} in {s}: renaming would declare '{s}' in strict mode code",
                .{ entry.original, entry.wide, nodes.items[index].key, entry.wide },
            );
        }
        for (semantic.uses(entry.symbol)) |use_id| {
            const reference = semantic.reference(use_id);
            if (tree.data(reference.node) == .jsx_identifier and
                entry.wide.len > 0 and
                !(entry.wide[0] >= 'A' and entry.wide[0] <= 'Z') and
                entry.wide[0] != '_' and entry.wide[0] != '$')
            {
                return fail(
                    "Failed to rename {s} to {s} in {s}: renaming would read this tag as an intrinsic element",
                    .{ entry.original, entry.wide, nodes.items[index].key },
                );
            }
            // Shadow: a nested binding with the wide name would
            // capture this use after renaming.
            if (lookupBindingSymbol(tree, semantic, reference.scope, entry.wide, reference.flags.space)) |found| {
                const found_scope = semantic.symbols[@backingInt(found)].scope;
                if (found != entry.symbol and found_scope != root_scope and
                    scopeContains(semantic, root_scope, found_scope))
                {
                    return failAt(
                        nodes.items[index].file,
                        module.source,
                        tree.span(reference.node),
                        "Failed to rename {s} to {s}: renaming would let another '{s}' shadow this use",
                        .{ entry.original, entry.wide, entry.wide },
                    );
                }
            }
        }
        // Capture: an unresolved use of the wide name would
        // become bound to the renamed declaration. The
        // forbidden set contains every unresolved name, so
        // absence there proves the scan would find nothing.
        if (cachedAnalysis(index)) |analysis| {
            if (!analysis.forbidden_names.contains(entry.wide)) continue;
        }
        for (semantic.references) |reference| {
            if (reference.symbol != .none) continue;
            if (reference.flags.type_position) continue;
            if (!std.mem.eql(u8, tree.string(reference.name), entry.wide)) continue;
            if (!scopeContains(semantic, root_scope, reference.scope)) continue;
            return failAt(
                nodes.items[index].file,
                module.source,
                tree.span(reference.node),
                "Failed to rename {s} to {s}: renaming would capture this use of '{s}'",
                .{ entry.original, entry.wide, entry.wide },
            );
        }
    }

    for (pending.items) |entry| {
        const wide_string = try tree.addString(entry.wide);
        for (semantic.decls(entry.symbol)) |decl| {
            switch (tree.data(decl)) {
                .binding_identifier, .identifier_name, .string_literal => tree.setName(decl, wide_string),
                else => {},
            }
        }
        for (semantic.uses(entry.symbol)) |use_id| {
            const reference = semantic.reference(use_id);
            switch (tree.data(reference.node)) {
                .identifier_reference, .jsx_identifier, .identifier_name => tree.setName(reference.node, wide_string),
                else => {},
            }
        }
    }
}

fn entryIsImport(names: *ChunkNames, index: usize, original: []const u8) bool {
    const by_local = names.import_by_local.get(index) orelse return false;
    return by_local.contains(original);
}

fn scopeContains(semantic: Semantic, ancestor: ScopeId, scope: ScopeId) bool {
    var current: ?ScopeId = scope;
    while (current) |id| {
        if (id == ancestor) return true;
        const parent = semantic.scopes.get(id).parent;
        if (parent == .none) return false;
        current = parent;
    }
    return false;
}

// --- Facades ----------------------------------------------------------

const FacadeEntry = struct { name: []const u8, binding: ?[]const u8 };
var facades: std.ArrayList(std.ArrayList(FacadeEntry)) = .empty;
var facade_index: std.ArrayList(std.StringHashMap(usize)) = .empty;

fn facadeSet(chunk_index: usize, name: []const u8, binding: ?[]const u8) BuildError!void {
    const list = &facades.items[chunk_index];
    const entry = try facade_index.items[chunk_index].getOrPut(name);
    if (entry.found_existing) {
        list.items[entry.value_ptr.*].binding = binding;
        return;
    }
    entry.value_ptr.* = list.items.len;
    try list.append(alloc(), .{ .name = name, .binding = binding });
}

fn facadeHas(chunk_index: usize, name: []const u8) bool {
    return facade_index.items[chunk_index].contains(name);
}

/// A facade entry with no binding is provided by a kept
/// re-export declaration. An entry with a binding is already
/// provided by the facade export itself; keeping a re-export
/// of the same name would duplicate the export.
fn facadeNeedsProvided(chunk_index: usize, name: []const u8) bool {
    const at = facade_index.items[chunk_index].get(name) orelse return false;
    return facades.items[chunk_index].items[at].binding == null;
}

/// Provide a module export from a chunk. Internal cross-chunk
/// imports use the defining binding's wide name (several modules
/// in one chunk can export the same original name); original
/// names are for outside consumers (entry, split point, dynamic,
/// namespace). Defined outside the chunk: a kept re-export
/// declaration provides the original name (null binding).
fn facadeAddExport(
    chunk_index: usize,
    module_index: usize,
    name: []const u8,
    original: bool,
) BuildError!void {
    const names = chunk_names[chunk_index];
    if (try names.wideForModuleExport(module_index, name)) |wide| {
        try facadeSet(chunk_index, if (original) name else wide, wide);
        return;
    }
    // Defined in another chunk/external, but re-exported
    // through a local import binding (`import { x } from
    // "./lib"; export { x };` — including a module that
    // became a root via a type: "assets" self-import):
    // there is no re-export declaration to keep, so the
    // facade exports the imported binding itself.
    if (modulePtr(module_index)) |module| {
        for (module.exports) |ref| {
            if (ref.type_only or ref.name == null) continue;
            if (!std.mem.eql(u8, ref.name.?, name)) continue;
            const local = ref.local orelse continue;
            if (names.wideName(module_index, local)) |wide| {
                if (!facadeHas(chunk_index, name) or
                    facadeNeedsProvided(chunk_index, name))
                {
                    try facadeSet(chunk_index, name, wide);
                }
                return;
            }
        }
    }
    if (!facadeHas(chunk_index, name)) {
        try facadeSet(chunk_index, name, null);
    }
}

fn computeFacades() BuildError!void {
    for (chunks.items) |_| {
        try facades.append(alloc(), .empty);
        try facade_index.append(alloc(), std.StringHashMap(usize).init(alloc()));
    }
    for (chunks.items, 0..) |chunk, chunk_index| {
        for (chunk.modules) |index| {
            const module = modulePtr(index).?;
            for (module.imports) |ref| {
                const target = followReference(ref.target);
                const target_chunk = module_chunk.get(target) orelse continue;
                if (target_chunk == chunk_index) continue;
                if (modulePtr(target) == null) continue;
                if (ref.kind == .dynamic) {
                    // Only live exports: a tracked dynamic import
                    // narrows usage; an untracked one marked all
                    // exports live during shake.
                    for (try exportNamesOf(target)) |name| {
                        if (!isLiveExportName(target, name)) continue;
                        try facadeAddExport(target_chunk, target, name, true);
                    }
                    continue;
                }
                for (ref.bindings) |binding| {
                    if (binding.type_only) continue;
                    if (std.mem.eql(u8, binding.imported, "*")) {
                        for (try exportNamesOf(target)) |name| {
                            if (!isLiveExportName(target, name)) continue;
                            try facadeAddExport(target_chunk, target, name, true);
                        }
                    } else {
                        try facadeAddExport(target_chunk, target, binding.imported, false);
                    }
                }
            }
            for (module.exports) |ref| {
                if (ref.type_only) continue;
                const from = ref.from orelse continue;
                const target = followReference(from);
                const target_chunk = module_chunk.get(target) orelse continue;
                if (target_chunk == chunk_index) continue;
                if (modulePtr(target) == null) continue;
                if (ref.kind == .star) {
                    for (try exportNamesOf(target)) |name| {
                        if (std.mem.eql(u8, name, "default")) continue;
                        try facadeAddExport(target_chunk, target, name, false);
                    }
                } else if (ref.from_name) |from_name| {
                    try facadeAddExport(target_chunk, target, from_name, false);
                }
            }
        }
        if (chunk.is_entry) {
            for (chunk.modules) |index| {
                var is_entry_module = false;
                for (config.bundles[chunk.bundle].entry_nodes.items) |entry| {
                    if (followReference(entry) == index) is_entry_module = true;
                }
                if (!is_entry_module) continue;
                for (try exportNamesOf(index)) |name| {
                    try facadeAddExport(chunk_index, index, name, true);
                }
            }
        }
        if (chunk.is_split_point) {
            for (chunk.modules) |index| {
                const module = modulePtr(index).?;
                if (!module.split_point) continue;
                for (try exportNamesOf(index)) |name| {
                    // "use client" modules are not entry points:
                    // only referenced exports reach the facade.
                    if (module.client and !isLiveExportName(index, name)) continue;
                    try facadeAddExport(chunk_index, index, name, true);
                }
            }
        }
    }
}

// ---------------------------------------------------------------------
// Emission (PORT.md §5, §7)
//
// Manifest virtual module bodies are generated after chunking and
// before naming. Then every chunk's names are assigned, facades
// computed, and chunks emitted bundle by bundle: renames applied
// once, modules in reverse chunk order (dependencies first),
// declarations rewritten, types stripped, placeholders expanded,
// printed minified per module and joined, facade export appended,
// source maps merged by line offset.
// ---------------------------------------------------------------------

fn referenceTargets() BuildError![]ReferenceTarget {
    var list: std.ArrayList(ReferenceTarget) = .empty;
    var seen = std.AutoHashMap(usize, void).init(alloc());
    const client_contexts = canonicalContexts(config.client_bundle);
    const server_contexts = canonicalContexts(config.server_bundle);
    for (nodes.items, 0..) |node, index| {
        const module = switch (node.kind) {
            .module => |m| m,
            else => continue,
        };
        if (module.dropped) continue;
        // Cross-context reference targets, plus in-place
        // "use server" modules themselves.
        const candidates = [_]?usize{
            module.reference_target,
            if (module.server) index else null,
        };
        for (candidates) |candidate| {
            const target = candidate orelse continue;
            if (seen.contains(target)) continue;
            try seen.put(target, {});
            const target_node = nodes.items[target];
            if (target_node.kind == .module and target_node.kind.module.dropped) continue;
            const contexts = if (target_node.bundle) |b|
                contextsFor(b, target_node.env)
            else
                &.{};
            const is_client = contextsIntersect(contexts, client_contexts);
            const is_server = contextsIntersect(contexts, server_contexts);
            if (!is_client and !is_server) continue;
            try list.append(alloc(), .{ .target = target, .is_client = is_client });
        }
    }
    return list.items;
}

/// Generate manifest virtual module bodies once chunk assignment
/// is known, before naming, so their bindings rename like any
/// module's. ssr-manifest maps each client chunk's public id to a
/// dynamic import of the SSR-equivalent chunk; server-functions-
/// manifest maps each server module's obfuscated id to its chunk.
/// Both also export `referenceExports`; ssr-manifest additionally
/// exports `serverReferenceExports` (server module id -> export
/// names, no loaders) so the SSR consumer manifest can resolve
/// server references serialized into the flight payload.
fn liveExportNamesOf(index: usize) BuildError![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (try exportNamesOf(index)) |name| {
        if (isLiveExportName(index, name)) try names.append(alloc(), name);
    }
    return names.items;
}

fn generateManifestModules() BuildError!void {
    const targets = try referenceTargets();
    for (chunks.items, 0..) |chunk, chunk_index| {
        for (chunk.modules) |index| {
            const node = nodes.items[index];
            if (!isManifestSpecifier(node.file)) continue;
            const module = modulePtr(index) orelse continue;
            const is_ssr = std.mem.eql(u8, node.file, "jundle:ssr-manifest");
            const client_contexts = canonicalContexts(config.client_bundle);

            const ManifestEntry = struct {
                id: []const u8,
                target_chunk: usize,
                target_module: usize,
                names: []const []const u8,
            };
            var entries: std.ArrayList(ManifestEntry) = .empty;
            for (targets) |reference| {
                if (is_ssr != reference.is_client) continue;
                const target_node = nodes.items[reference.target];
                var entry: ManifestEntry = undefined;
                if (is_ssr) {
                    const client_chunk = clientChunkForFile(target_node.file) orelse continue;
                    // SSR equivalent: same file, client-context
                    // graph outside the client bundle, split point
                    // preferred; else the client chunk itself.
                    var ssr_module: ?usize = null;
                    for (nodes.items, 0..) |candidate, candidate_index| {
                        if (!std.mem.eql(u8, candidate.file, target_node.file)) continue;
                        if (candidate.bundle == bundleIndex(config.client_bundle)) continue;
                        if (candidate.kind != .module or candidate.kind.module.dropped) continue;
                        const contexts = if (candidate.bundle) |b|
                            contextsFor(b, candidate.env)
                        else
                            &.{};
                        if (!contextsIntersect(contexts, client_contexts)) continue;
                        if (ssr_module == null) ssr_module = candidate_index;
                        if (candidate.kind.module.split_point) {
                            ssr_module = candidate_index;
                            break;
                        }
                    }
                    const loader_module = ssr_module orelse reference.target;
                    entry = .{
                        .id = try std.fmt.allocPrint(
                            alloc(),
                            "/{s}",
                            .{chunks.items[client_chunk].name},
                        ),
                        .target_chunk = module_chunk.get(loader_module) orelse client_chunk,
                        .target_module = loader_module,
                        .names = try liveExportNamesOf(reference.target),
                    };
                } else {
                    const target_chunk = module_chunk.get(reference.target) orelse continue;
                    entry = .{
                        .id = serverModuleId(target_node.file),
                        .target_chunk = target_chunk,
                        .target_module = reference.target,
                        .names = try liveExportNamesOf(reference.target),
                    };
                }
                // Merged client chunks share one id across
                // several reference targets: union their names.
                var merged = false;
                for (entries.items) |*existing| {
                    if (!std.mem.eql(u8, existing.id, entry.id)) continue;
                    var names: std.ArrayList([]const u8) = .empty;
                    for (existing.names) |name| try names.append(alloc(), name);
                    for (entry.names) |name| {
                        var dup = false;
                        for (names.items) |have| {
                            if (std.mem.eql(u8, have, name)) dup = true;
                        }
                        if (!dup) try names.append(alloc(), name);
                    }
                    existing.names = names.items;
                    merged = true;
                }
                if (!merged) try entries.append(alloc(), entry);
            }
            // Byte order, not localeCompare (PORT.md §10.9).
            std.mem.sort(ManifestEntry, entries.items, {}, struct {
                fn lessThan(_: void, a: ManifestEntry, b: ManifestEntry) bool {
                    return std.mem.order(u8, a.id, b.id) == .lt;
                }
            }.lessThan);

            var body: std.ArrayList(u8) = .empty;
            const writer = bufWriter(&body);
            try writer.writeAll("export default {");
            var refs: std.ArrayList(ImportRef) = .empty;
            for (entries.items, 0..) |entry, i| {
                if (i > 0) try writer.writeAll(", ");
                const import_path = relativeChunkPath(chunk_index, entry.target_chunk);
                try writer.print("{s}: () => import({s})", .{
                    try jsonStringLiteral(entry.id),
                    try jsonStringLiteral(import_path),
                });
                try refs.append(alloc(), .{
                    .target = entry.target_module,
                    .kind = .dynamic,
                    .specifier = import_path,
                });
                if (entry.target_chunk != chunk_index) {
                    var deps: std.ArrayList(usize) = .empty;
                    for (chunks.items[chunk_index].dynamic_deps) |dep| {
                        try deps.append(alloc(), dep);
                    }
                    try addUniqueUsize(&deps, entry.target_chunk);
                    chunks.items[chunk_index].dynamic_deps = deps.items;
                }
            }
            try writer.writeAll("};\nexport const referenceExports = {");
            for (entries.items, 0..) |entry, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("{s}: [", .{try jsonStringLiteral(entry.id)});
                for (entry.names, 0..) |name, j| {
                    if (j > 0) try writer.writeAll(", ");
                    try writer.writeAll(try jsonStringLiteral(name));
                }
                try writer.writeByte(']');
            }
            try writer.writeAll("};\n");
            if (is_ssr) {
                // Server reference metadata for the consumer
                // manifest: ids and export names only.
                const ServerEntry = struct {
                    id: []const u8,
                    names: []const []const u8,
                };
                var server_entries: std.ArrayList(ServerEntry) = .empty;
                for (targets) |reference| {
                    if (reference.is_client) continue;
                    const id = serverModuleId(nodes.items[reference.target].file);
                    var exists = false;
                    for (server_entries.items) |existing| {
                        if (std.mem.eql(u8, existing.id, id)) exists = true;
                    }
                    if (!exists) {
                        try server_entries.append(alloc(), .{
                            .id = id,
                            .names = try liveExportNamesOf(reference.target),
                        });
                    }
                }
                std.mem.sort(ServerEntry, server_entries.items, {}, struct {
                    fn lessThan(_: void, a: ServerEntry, b: ServerEntry) bool {
                        return std.mem.order(u8, a.id, b.id) == .lt;
                    }
                }.lessThan);
                try writer.writeAll("export const serverReferenceExports = {");
                for (server_entries.items, 0..) |entry, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try writer.print("{s}: [", .{try jsonStringLiteral(entry.id)});
                    for (entry.names, 0..) |name, j| {
                        if (j > 0) try writer.writeAll(", ");
                        try writer.writeAll(try jsonStringLiteral(name));
                    }
                    try writer.writeByte(']');
                }
                try writer.writeAll("};\n");
            }

            const tree = try alloc().create(ast.Tree);
            tree.* = parseTree(body.items, .{
                .lang = .js,
                .source_type = .module,
                .preserve_parens = false,
            }) catch |err| return oom(err);
            module.tree = tree;
            module.source = body.items;
            module.semantic = null;
            module.analysis = null;
            module.records = null;
            module.placeholders.clearRetainingCapacity();
            module.specifier_nodes.clearRetainingCapacity();
            try setImports(index, refs.items);
            // The shake analysis describes the placeholder stub;
            // naming must analyze the generated body.
            emit_semantics[index] = null;
            emit_root_scopes[index] = null;
            if (index < emit_root_symbols.len) emit_root_symbols[index] = null;
        }
    }
}

/// Client-bundle CSS asset nodes reachable from `root`, in
/// DFS import order, deduped. Follows JS imports (merged with
/// erased side-effect CSS associations by import position),
/// client-entry associations, and cross-context references.
/// @import deps are inlined into their importer's asset, so
/// they are not listed separately.
///
/// Server-entry roots also take the CSS directly imported by
/// a module that imports the server entry, mirroring
/// clientEntryChunks: when A imports both a "use server-entry"
/// B and CSS C (like the fixture's server.tsx importing
/// browser.tsx, styles.css, and page.tsx), C is a dependency
/// of B. Only A's direct CSS imports count — A's graph is
/// not walked, so CSS reached through another of A's imports
/// is not attributed to B.
fn collectCssAssets(root: usize) BuildError![]const usize {
    return collectCssAssetsFor(root, null);
}

/// collectCssAssets for a type: "assets" target: CSS copies
/// in the target bundle count (not only the client bundle),
/// deduped by file preferring the target-bundle copy.
fn collectCssAssetsFor(root: usize, bundle: ?usize) BuildError![]const usize {
    var result: std.ArrayList(usize) = .empty;
    var seen = std.AutoHashMap(usize, void).init(alloc());
    const effective_root = followReference(root);
    if (modulePtr(effective_root)) |root_module| {
        if (root_module.server_entry) {
            // Direct importers of the server entry.
            var importers: std.ArrayList(usize) = .empty;
            for ([_]usize{ root, effective_root }) |entry_node| {
                for (nodes.items[entry_node].dependents_static.items) |importer| {
                    try addUniqueUsize(&importers, importer);
                }
                for (nodes.items[entry_node].dependents_dynamic.items) |importer| {
                    try addUniqueUsize(&importers, importer);
                }
            }
            for (importers.items) |importer| {
                const importer_module = modulePtr(importer) orelse continue;
                if (importer_module.dropped) continue;
                // Erased/routed CSS associations: side-effect
                // imports and the asset side of CSS-module
                // bindings imports, in import order.
                if (css_imports.get(importer)) |imports| {
                    for (imports.items) |import| {
                        try visitCssAssets(import.target, &seen, &result, bundle);
                    }
                }
                // Direct CSS refs with no recorded association
                // (no client bundle configured, or the importer
                // is in the client bundle): the ref target is
                // the asset copy itself. Non-client copies of a
                // bindings import append nothing in
                // visitCssAssets, so this never double-lists.
                for (importer_module.imports) |ref| {
                    const target_module = modulePtr(ref.target) orelse continue;
                    if (target_module.css == null) continue;
                    try visitCssAssets(ref.target, &seen, &result, bundle);
                }
            }
        }
    }
    try visitCssAssets(root, &seen, &result, bundle);
    return result.items;
}

fn visitCssAssets(
    index: usize,
    seen: *std.AutoHashMap(usize, void),
    result: *std.ArrayList(usize),
    bundle: ?usize,
) BuildError!void {
    if (seen.contains(index)) return;
    try seen.put(index, {});
    const node = nodes.items[index];
    switch (node.kind) {
        .client_entry, .server_entry => |target| {
            try visitCssAssets(target, seen, result, bundle);
            return;
        },
        .external => return,
        .module => {},
    }
    const module = modulePtr(index).?;
    if (module.dropped) return;
    if (module.css != null) {
        const client_bundle = bundleIndex(config.client_bundle);
        const wanted = if (bundle) |target_bundle|
            node.bundle == target_bundle or node.bundle == client_bundle
        else
            client_bundle == null or node.bundle == client_bundle;
        if (wanted) {
            // Same stylesheet in two bundles (client
            // association + target-bundle copy): list it
            // once, preferring the target bundle's asset.
            var replaced = false;
            if (bundle != null) {
                for (result.items) |*existing| {
                    if (!std.mem.eql(u8, nodes.items[existing.*].file, node.file)) continue;
                    if (node.bundle == bundle) existing.* = index;
                    replaced = true;
                }
            }
            if (!replaced) try result.append(alloc(), index);
        }
        return;
    }
    // A type: "assets" synthetic module is data about
    // another entry, not code this entry runs: its
    // target's styles belong to that entry's assets,
    // not to this entry's CSS closure (a server entry
    // importing both its own assets and the client's
    // must not claim the client's styles as its own).
    if (module.assets_target != null) return;
    if (module.reference_target) |target| {
        try visitCssAssets(target, seen, result, bundle);
    }
    // Merge CSS associations and static JS imports by import
    // position so asset order is DFS import order.
    const css_list: []const CssImport = if (css_imports.get(index)) |list| list.items else &.{};
    var css_at: usize = 0;
    for (module.imports) |ref| {
        if (ref.kind != .static) continue;
        while (css_at < css_list.len and css_list[css_at].order <= ref.order) : (css_at += 1) {
            try visitCssAssets(css_list[css_at].target, seen, result, bundle);
        }
        try visitCssAssets(ref.target, seen, result, bundle);
    }
    while (css_at < css_list.len) : (css_at += 1) {
        try visitCssAssets(css_list[css_at].target, seen, result, bundle);
    }
    if (client_entry_imports.get(index)) |imports| {
        for (imports.items) |target| try visitCssAssets(target, seen, result, bundle);
    }
}

/// Client-entry chunks a server entry depends on, in discovery
/// order: client-entry references imported by the server entry or
/// anything it transitively imports (following cross-context
/// references), plus client entries directly imported by a module
/// that imports the server entry.
fn clientEntryChunks(root: usize) BuildError![]const usize {
    var result: std.ArrayList(usize) = .empty;
    var seen = std.AutoHashMap(usize, void).init(alloc());
    var stack: std.ArrayList(usize) = .empty;
    try stack.append(alloc(), root);
    // Direct importers of the server entry.
    var importers: std.ArrayList(usize) = .empty;
    for (nodes.items[root].dependents_static.items) |importer| {
        try addUniqueUsize(&importers, importer);
    }
    for (nodes.items[root].dependents_dynamic.items) |importer| {
        try addUniqueUsize(&importers, importer);
    }
    for (importers.items) |importer| {
        if (modulePtr(importer)) |module| {
            if (module.dropped) continue;
        } else continue;
        var deps: std.ArrayList(usize) = .empty;
        if (client_entry_imports.get(importer)) |imports| {
            for (imports.items) |dep| try addUniqueUsize(&deps, dep);
        }
        for (try dependenciesOf(importer)) |dep| try addUniqueUsize(&deps, dep);
        for (deps.items) |dep| {
            if (nodes.items[dep].kind == .client_entry) {
                try stack.append(alloc(), dep);
            }
        }
    }
    while (stack.pop()) |current| {
        if (seen.contains(current)) continue;
        try seen.put(current, {});
        const node = nodes.items[current];
        switch (node.kind) {
            .client_entry => |target| {
                if (module_chunk.get(followReference(target))) |chunk_index| {
                    try addUniqueUsize(&result, chunk_index);
                }
                continue;
            },
            .module => |module| {
                if (module.dropped) continue;
                if (module.reference_target) |target| {
                    try stack.append(alloc(), target);
                }
                var deps: std.ArrayList(usize) = .empty;
                if (client_entry_imports.get(current)) |imports| {
                    for (imports.items) |dep| try addUniqueUsize(&deps, dep);
                }
                // Static then dynamic, deduped (importsOf order).
                for ([_]ImportKind{ .static, .dynamic }) |kind| {
                    for (module.imports) |ref| {
                        if (ref.kind == kind) try addUniqueUsize(&deps, ref.target);
                    }
                }
                var i = deps.items.len;
                while (i > 0) {
                    i -= 1;
                    try stack.append(alloc(), deps.items[i]);
                }
            },
            else => continue,
        }
    }
    return result.items;
}

/// Client-bundle chunks for JS url imports (`new URL(...)`
/// / `type: "url"`) reachable from `root` — e.g. Remix
/// clientEntry chunks. Their static deps belong in the
/// server-entry preload set, or they load a round late:
/// the chunk is preloaded, its deps are not.
fn urlJsChunks(root: usize) BuildError![]const usize {
    var result: std.ArrayList(usize) = .empty;
    var seen = std.AutoHashMap(usize, void).init(alloc());
    var stack: std.ArrayList(usize) = .empty;
    try stack.append(alloc(), root);
    while (stack.pop()) |current| {
        if (seen.contains(current)) continue;
        try seen.put(current, {});
        const node = nodes.items[current];
        if (node.kind != .module) continue;
        const module = node.kind.module;
        if (module.dropped) continue;
        if (module.synthetic_type == .url) {
            if (clientChunkForFile(node.file)) |chunk_index| {
                try addUniqueUsize(&result, chunk_index);
            }
            continue;
        }
        if (module.assets_target) |target| {
            if (module_chunk.get(followReference(target))) |chunk_index| {
                try addUniqueUsize(&result, chunk_index);
            }
            continue;
        }
        if (module.reference_target) |target| {
            try stack.append(alloc(), target);
        }
        for (module.imports) |ref| {
            try stack.append(alloc(), ref.target);
        }
    }
    return result.items;
}

/// Public ids of the transitive static-dep closure of `roots`.
fn staticClosureIds(roots: []const usize, include_roots: bool) BuildError![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    var seen = std.AutoHashMap(usize, void).init(alloc());
    for (roots) |root| {
        try visitClosure(root, true, include_roots, &seen, &ids);
    }
    return ids.items;
}

fn visitClosure(
    chunk_index: usize,
    is_root: bool,
    include_roots: bool,
    seen: *std.AutoHashMap(usize, void),
    ids: *std.ArrayList([]const u8),
) BuildError!void {
    if (seen.contains(chunk_index)) return;
    try seen.put(chunk_index, {});
    if (!is_root or include_roots) {
        try ids.append(alloc(), try std.fmt.allocPrint(
            alloc(),
            "/{s}",
            .{chunks.items[chunk_index].name},
        ));
    }
    for (chunks.items[chunk_index].static_deps) |dep| {
        try visitClosure(dep, false, include_roots, seen, ids);
    }
}

/// Expand out-of-band placeholders to public ids now that chunk
/// assignment is known. A placeholder with no emitted chunk is a
/// detailed build error, never a blanked string.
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
                    .client_reference => |ref| blk: {
                        const file = nodes.items[ref.target].file;
                        const client_chunk = clientChunkForFile(file) orelse {
                            // Optional module-url: no client
                            // copy, no URL (see Placeholder).
                            if (ref.optional) break :blk "";
                            return failAt(
                                nodes.items[index].file,
                                module.source,
                                tree.span(node_index),
                                "Client reference to {s} has no chunk in client bundle \"{s}\"",
                                .{ file, config.client_bundle },
                            );
                        };
                        const id = try std.fmt.allocPrint(
                            alloc(),
                            "/{s}",
                            .{chunks.items[client_chunk].name},
                        );
                        break :blk if (ref.export_name) |name|
                            try std.fmt.allocPrint(alloc(), "{s}#{s}", .{ id, name })
                        else
                            id;
                    },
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
                                .client_entries => |server_entry| blk: {
                                    var list: std.ArrayList([]const u8) = .empty;
                                    for (try clientEntryChunks(server_entry)) |chunk_index| {
                                        try list.append(alloc(), try std.fmt.allocPrint(
                                            alloc(),
                                            "/{s}",
                                            .{chunks.items[chunk_index].name},
                                        ));
                                    }
                                    break :blk list.items;
                                },
                                .client_entry_deps => |server_entry| blk: {
                                    var roots: std.ArrayList(usize) = .empty;
                                    for (try clientEntryChunks(server_entry)) |chunk_index| {
                                        try addUniqueUsize(&roots, chunk_index);
                                    }
                                    for (try urlJsChunks(server_entry)) |chunk_index| {
                                        try addUniqueUsize(&roots, chunk_index);
                                    }
                                    break :blk try staticClosureIds(roots.items, false);
                                },
                                .css_assets => |root| blk: {
                                    var list: std.ArrayList([]const u8) = .empty;
                                    for (try collectCssAssets(root)) |css_node| {
                                        const css = modulePtr(css_node).?.css.?;
                                        const asset_file = css.asset_file orelse continue;
                                        try list.append(alloc(), try std.fmt.allocPrint(
                                            alloc(),
                                            "/{s}",
                                            .{asset_file},
                                        ));
                                    }
                                    break :blk list.items;
                                },
                                .assets_scripts => |target| blk: {
                                    const root = followReference(target);
                                    if (modulePtr(root) != null and
                                        modulePtr(root).?.css != null)
                                    {
                                        break :blk &.{};
                                    }
                                    const chunk_index = module_chunk.get(root) orelse
                                        return failAt(
                                            nodes.items[index].file,
                                            module.source,
                                            tree.span(element),
                                            "Assets entry {s} has no chunk in bundle \"{s}\"",
                                            .{
                                                nodes.items[target].file,
                                                if (nodes.items[target].bundle) |b|
                                                    config.bundles[b].name
                                                else
                                                    config.client_bundle,
                                            },
                                        );
                                    break :blk &.{try std.fmt.allocPrint(
                                        alloc(),
                                        "/{s}",
                                        .{chunks.items[chunk_index].name},
                                    )};
                                },
                                .assets_preloads => |target| blk: {
                                    const root = followReference(target);
                                    const chunk_index = module_chunk.get(root) orelse
                                        break :blk &.{};
                                    break :blk try staticClosureIds(&.{chunk_index}, false);
                                },
                                .assets_styles => |target| blk: {
                                    var list: std.ArrayList([]const u8) = .empty;
                                    for (try collectCssAssetsFor(
                                        target,
                                        nodes.items[target].bundle,
                                    )) |css_node| {
                                        const css = modulePtr(css_node).?.css.?;
                                        const asset_file = css.asset_file orelse continue;
                                        try list.append(alloc(), try std.fmt.allocPrint(
                                            alloc(),
                                            "/{s}",
                                            .{asset_file},
                                        ));
                                    }
                                    break :blk list.items;
                                },
                                .client_module_preload => |target| blk: {
                                    const file = nodes.items[target].file;
                                    const client_chunk = clientChunkForFile(file) orelse {
                                        // A nested "use client"
                                        // dependency (not a split
                                        // point referenced from the
                                        // server) may resolve to a
                                        // different file in the
                                        // client bundle (package
                                        // `module` vs `main`); its
                                        // chunk rides the parent
                                        // component's preload
                                        // closure, so there is
                                        // nothing extra to preload.
                                        const target_module = modulePtr(target);
                                        if (target_module == null or
                                            !target_module.?.split_point)
                                        {
                                            break :blk &.{};
                                        }
                                        return failAt(
                                            nodes.items[index].file,
                                            module.source,
                                            tree.span(element),
                                            "Client module {s} has no chunk in client bundle \"{s}\" for preloading",
                                            .{ file, config.client_bundle },
                                        );
                                    };
                                    break :blk try staticClosureIds(&.{client_chunk}, true);
                                },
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

/// Dev placeholder expansion: reference ids are canonical
/// module ids / server module ids (no chunks in dev);
/// client-entry and CSS-asset sets become closure tokens the
/// host expands by crawling discovered metadata; preloads
/// expand to nothing (no preloads in dev). Production
/// expandPlaceholders above is untouched.
fn expandDevPlaceholders(index: usize, tree: *ast.Tree) BuildError!void {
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
                    .client_reference => |ref| blk: {
                        // The reference id is what the browser
                        // loads, mirroring production's client
                        // chunk URL: a token for the dev module
                        // URL of the client-bundle copy, which
                        // the host finalizes with version and
                        // generation. The SSR manifest keys its
                        // loaders by the same URL.
                        const file = nodes.items[ref.target].file;
                        var client_id: ?[]const u8 = null;
                        if (bundleIndex(config.client_bundle)) |cb| {
                            for (nodes.items) |candidate| {
                                if (candidate.bundle != cb) continue;
                                if (!std.mem.eql(u8, candidate.file, file)) continue;
                                if (candidate.kind != .module) continue;
                                client_id = candidate.key;
                                if (candidate.env == null) break;
                            }
                        }
                        const id = client_id orelse try std.fmt.allocPrint(
                            alloc(),
                            "{s}::{s}",
                            .{ config.client_bundle, file },
                        );
                        break :blk if (ref.export_name) |name|
                            try std.fmt.allocPrint(
                                alloc(),
                                "__JUNDLE_DEV_REFERENCE__:{s}#{s}",
                                .{ id, name },
                            )
                        else
                            try std.fmt.allocPrint(
                                alloc(),
                                "__JUNDLE_DEV_REFERENCE__:{s}",
                                .{id},
                            );
                    },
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
                            const token: ?[]const u8 = switch (placeholder) {
                                .client_entries => |root| try std.fmt.allocPrint(
                                    alloc(),
                                    "__JUNDLE_DEV_CLIENT_ENTRIES__:{s}",
                                    .{nodes.items[root].key},
                                ),
                                .css_assets => |root| try std.fmt.allocPrint(
                                    alloc(),
                                    "__JUNDLE_DEV_CSS_ASSETS__:{s}",
                                    .{nodes.items[root].key},
                                ),
                                .assets_scripts => |target| try std.fmt.allocPrint(
                                    alloc(),
                                    "__JUNDLE_DEV_ASSETS_SCRIPTS__:{s}",
                                    .{nodes.items[target].key},
                                ),
                                .assets_styles => |target| try std.fmt.allocPrint(
                                    alloc(),
                                    "__JUNDLE_DEV_ASSETS_STYLES__:{s}",
                                    .{nodes.items[target].key},
                                ),
                                // No preloads in dev.
                                .client_entry_deps, .client_module_preload, .assets_preloads => null,
                                else => null,
                            };
                            if (token) |text| {
                                try elements.append(alloc(), try tree.addNode(.{
                                    .string_literal = .{ .value = try tree.addString(text) },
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

// --- Declaration rewriting --------------------------------------------

fn isIdentifierName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, i| {
        const alpha = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            c == '_' or c == '$' or c >= 0x80;
        const digit = c >= '0' and c <= '9';
        if (!alpha and !(digit and i > 0)) return false;
    }
    return true;
}

fn identNameNode(tree: *ast.Tree, name: []const u8, span: ast.Span) BuildError!NodeIndex {
    if (isIdentifierName(name)) {
        return tree.addNode(.{ .identifier_name = .{
            .name = try tree.addString(name),
        } }, span);
    }
    return tree.addNode(.{ .string_literal = .{
        .value = try tree.addString(name),
    } }, span);
}

fn synthesizedImport(
    tree: *ast.Tree,
    specifier: []const u8,
    specifiers: []const SynthSpec,
    span: ast.Span,
) BuildError!NodeIndex {
    var specs: std.ArrayList(NodeIndex) = .empty;
    for (specifiers) |spec| {
        if (std.mem.eql(u8, spec.imported, "default")) {
            try specs.append(alloc(), try tree.addNode(.{ .import_default_specifier = .{
                .local = try tree.addNode(.{ .binding_identifier = .{
                    .name = try tree.addString(spec.local),
                } }, span),
            } }, span));
        } else {
            try specs.append(alloc(), try tree.addNode(.{ .import_specifier = .{
                .imported = try identNameNode(tree, spec.imported, span),
                .local = try tree.addNode(.{ .binding_identifier = .{
                    .name = try tree.addString(spec.local),
                } }, span),
            } }, span));
        }
    }
    return tree.addNode(.{ .import_declaration = .{
        .specifiers = try tree.addExtra(specs.items),
        .source = try tree.addNode(.{ .string_literal = .{
            .value = try tree.addString(specifier),
        } }, span),
        .attributes = .empty,
        .phase = null,
    } }, span);
}

const NamespaceProperty = struct { name: []const u8, binding: []const u8 };

fn namespaceObject(
    tree: *ast.Tree,
    local: []const u8,
    properties: []const NamespaceProperty,
    span: ast.Span,
) BuildError!NodeIndex {
    var props: std.ArrayList(NodeIndex) = .empty;
    for (properties) |property| {
        try props.append(alloc(), try tree.addNode(.{ .object_property = .{
            .key = try identNameNode(tree, property.name, span),
            .value = try tree.addNode(.{ .identifier_reference = .{
                .name = try tree.addString(property.binding),
            } }, span),
            .kind = .init,
            .method = false,
            .shorthand = false,
            .computed = false,
        } }, span));
    }
    const object = try tree.addNode(.{ .object_expression = .{
        .properties = try tree.addExtra(props.items),
    } }, span);
    const declarator = try tree.addNode(.{ .variable_declarator = .{
        .id = try tree.addNode(.{ .binding_identifier = .{
            .name = try tree.addString(local),
        } }, span),
        .init = object,
    } }, span);
    return tree.addNode(.{ .variable_declaration = .{
        .kind = .@"const",
        .declarators = try tree.addExtra(&.{declarator}),
    } }, span);
}

const SynthSpec = struct { imported: []const u8, local: []const u8 };
const SynthGroup = struct {
    specifier: []const u8,
    specifiers: std.ArrayList(SynthSpec),
};

/// Rewrite one module's import/export declarations for its chunk:
/// erase same-chunk imports (synthesizing imports for bindings
/// defined elsewhere and namespace objects), rewrite cross-chunk
/// specifiers and imported names to wide names, de-export locals,
/// keep re-exports only where the facade needs them.
fn rewriteDeclarations(chunk_index: usize, index: usize) BuildError!void {
    const module = modulePtr(index) orelse return;
    const tree = module.tree.?;
    const names = chunk_names[chunk_index];

    // Dynamic import / require specifiers recorded at link time.
    var spec_it = module.specifier_nodes.iterator();
    while (spec_it.next()) |entry| {
        const target = followReference(entry.value_ptr.*);
        const target_chunk = module_chunk.get(target) orelse continue;
        const specifier = relativeChunkPath(chunk_index, target_chunk);
        try setStringLiteral(tree, entry.key_ptr.*, specifier);
    }

    // Match import declarations to current static refs (source in
    // either form, binding count, wide local names).
    var decl_ref = std.AutoHashMap(NodeIndex, usize).init(alloc());
    var used_refs = std.AutoHashMap(usize, void).init(alloc());
    for (bodyOf(tree)) |stmt| {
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
            try locals.append(alloc(), nodeName(tree, local_node));
        }
        var matched: ?usize = null;
        for (module.imports, 0..) |ref, ref_index| {
            if (ref.kind != .static or used_refs.contains(ref_index)) continue;
            if (!std.mem.eql(u8, ref.specifier, source) and
                !std.mem.eql(u8, nodes.items[ref.target].key, source)) continue;
            if (ref.bindings.len != locals.items.len) continue;
            var all_local = true;
            for (ref.bindings) |binding| {
                const wide_local = names.wideName(index, binding.local) orelse binding.local;
                var found = false;
                for (locals.items) |local| {
                    if (std.mem.eql(u8, local, wide_local)) found = true;
                }
                if (!found) all_local = false;
            }
            if (!all_local) continue;
            matched = ref_index;
            break;
        }
        if (matched == null) {
            for (module.imports, 0..) |ref, ref_index| {
                if (ref.kind != .static or used_refs.contains(ref_index)) continue;
                if (!std.mem.eql(u8, ref.specifier, source) and
                    !std.mem.eql(u8, nodes.items[ref.target].key, source)) continue;
                if (ref.bindings.len != locals.items.len) continue;
                matched = ref_index;
                break;
            }
        }
        if (matched) |ref_index| {
            try used_refs.put(ref_index, {});
            try decl_ref.put(stmt, ref_index);
        }
    }

    var new_body: std.ArrayList(NodeIndex) = .empty;
    for (bodyOf(tree)) |stmt| {
        switch (tree.data(stmt)) {
            .import_declaration => |decl| {
                const ref_index = decl_ref.get(stmt) orelse {
                    // Unmatched: keep, but never emit a graph key.
                    const source = nodeName(tree, decl.source);
                    if (parseKey(source)) |parsed| {
                        const key = try keyOfVariant(parsed.bundle, parsed.env, parsed.file, parsed.variant);
                        if (node_by_key.get(key)) |target_node| {
                            const target = followReference(target_node);
                            if (module_chunk.get(target)) |target_chunk| {
                                if (target_chunk == chunk_index) continue;
                                try setStringLiteral(
                                    tree,
                                    decl.source,
                                    relativeChunkPath(chunk_index, target_chunk),
                                );
                                var updated = decl;
                                updated.attributes = .empty;
                                tree.setData(stmt, .{ .import_declaration = updated });
                            } else if (nodes.items[target].kind != .external) {
                                return failAt(
                                    nodes.items[index].file,
                                    module.source,
                                    tree.span(decl.source),
                                    "Import of {s} was not assigned to a chunk",
                                    .{key},
                                );
                            }
                        }
                    }
                    try new_body.append(alloc(), stmt);
                    continue;
                };
                const ref = module.imports[ref_index];
                if (decl.import_kind == .type) continue;
                if (ref.bindings.len > 0) {
                    var all_type_only = true;
                    for (ref.bindings) |binding| {
                        if (!binding.type_only) all_type_only = false;
                    }
                    if (all_type_only) continue;
                }
                const target = followReference(ref.target);
                const target_chunk = module_chunk.get(target);
                if (target_chunk != null and target_chunk.? == chunk_index) {
                    // Same chunk: erase, synthesizing imports for
                    // bindings defined in another chunk/external
                    // (barrel re-exports) and a namespace object.
                    var synth_groups: std.ArrayList(SynthGroup) = .empty;
                    const synthesize = struct {
                        fn add(
                            groups: *std.ArrayList(SynthGroup),
                            owner_chunk: usize,
                            resolved: ResolvedExport,
                            imported_in: []const u8,
                            local: []const u8,
                        ) BuildError!bool {
                            const def_chunk = module_chunk.get(resolved.node);
                            if (def_chunk != null and def_chunk.? == owner_chunk) return false;
                            var imported = imported_in;
                            const specifier: []const u8 = if (def_chunk) |dc| blk: {
                                if (try chunk_names[dc].wideForModuleExport(
                                    resolved.node,
                                    imported,
                                )) |wide| imported = wide;
                                break :blk relativeChunkPath(owner_chunk, dc);
                            } else blk: {
                                if (nodes.items[resolved.node].kind != .external) return false;
                                imported = resolved.ref.from_name orelse imported;
                                break :blk nodes.items[resolved.node].file;
                            };
                            for (groups.items) |*group| {
                                if (std.mem.eql(u8, group.specifier, specifier)) {
                                    try group.specifiers.append(alloc(), .{
                                        .imported = imported,
                                        .local = local,
                                    });
                                    return true;
                                }
                            }
                            var group: SynthGroup = .{
                                .specifier = specifier,
                                .specifiers = .empty,
                            };
                            try group.specifiers.append(alloc(), .{
                                .imported = imported,
                                .local = local,
                            });
                            try groups.append(alloc(), group);
                            return true;
                        }
                    }.add;
                    var namespace_binding: ?Binding = null;
                    for (ref.bindings) |binding| {
                        if (std.mem.eql(u8, binding.imported, "*")) {
                            namespace_binding = binding;
                            continue;
                        }
                        if (binding.type_only) continue;
                        const resolved = (try resolveExport(target, binding.imported)) orelse continue;
                        _ = try synthesize(
                            &synth_groups,
                            chunk_index,
                            resolved,
                            resolved.ref.name orelse binding.imported,
                            names.wideName(index, binding.local) orelse binding.local,
                        );
                    }
                    var namespace_decl: ?NodeIndex = null;
                    if (namespace_binding) |ns| {
                        var properties: std.ArrayList(NamespaceProperty) = .empty;
                        for (try exportNamesOf(target)) |name| {
                            const resolved = (try resolveExport(target, name)) orelse continue;
                            const def_chunk = module_chunk.get(resolved.node);
                            if (def_chunk != null and def_chunk.? == chunk_index) {
                                const wide = if (resolved.ref.local) |local|
                                    names.wideName(resolved.node, local)
                                else
                                    names.defaultExportName(resolved.node);
                                if (wide) |w| {
                                    try properties.append(alloc(), .{ .name = name, .binding = w });
                                }
                            } else {
                                // Pre-claimed sequentially in
                                // assign (phase 4) so parallel
                                // emit cannot race suffixes;
                                // the claim fallback only covers
                                // a condition assign missed.
                                const local = names.namespace_names.get(.{
                                    .module = index,
                                    .local = ns.local,
                                    .export_name = name,
                                }) orelse try names.claim(
                                    try std.fmt.allocPrint(
                                        alloc(),
                                        "{s}${s}",
                                        .{ ns.local, try sanitizedBase(name) },
                                    ),
                                    &.{index},
                                );
                                if (try synthesize(
                                    &synth_groups,
                                    chunk_index,
                                    resolved,
                                    resolved.ref.name orelse name,
                                    local,
                                )) {
                                    try properties.append(alloc(), .{ .name = name, .binding = local });
                                }
                            }
                        }
                        namespace_decl = try namespaceObject(
                            tree,
                            names.wideName(index, ns.local) orelse ns.local,
                            properties.items,
                            tree.span(stmt),
                        );
                    }
                    for (synth_groups.items) |group| {
                        try new_body.append(alloc(), try synthesizedImport(
                            tree,
                            group.specifier,
                            group.specifiers.items,
                            tree.span(stmt),
                        ));
                    }
                    if (namespace_decl) |decl_node| try new_body.append(alloc(), decl_node);
                    continue;
                }
                if (target_chunk) |tc| {
                    try setStringLiteral(
                        tree,
                        decl.source,
                        relativeChunkPath(chunk_index, tc),
                    );
                    var updated = decl;
                    updated.attributes = .empty;
                    // Import defining bindings by wide name.
                    var specifiers: std.ArrayList(NodeIndex) = .empty;
                    for (tree.extra(decl.specifiers)) |spec_node| {
                        switch (tree.data(spec_node)) {
                            .import_namespace_specifier => try specifiers.append(alloc(), spec_node),
                            .import_default_specifier => |spec| {
                                const wide = try chunk_names[tc].wideForModuleExport(target, "default");
                                if (wide) |w| {
                                    try specifiers.append(alloc(), try tree.addNode(.{
                                        .import_specifier = .{
                                            .imported = try identNameNode(tree, w, tree.span(spec_node)),
                                            .local = spec.local,
                                        },
                                    }, tree.span(spec_node)));
                                } else {
                                    try specifiers.append(alloc(), spec_node);
                                }
                            },
                            .import_specifier => |spec| {
                                const imported_name = nodeName(tree, spec.imported);
                                const wide = try chunk_names[tc].wideForModuleExport(
                                    target,
                                    imported_name,
                                );
                                if (wide) |w| {
                                    var updated_spec = spec;
                                    updated_spec.imported = try identNameNode(tree, w, tree.span(spec_node));
                                    tree.setData(spec_node, .{ .import_specifier = updated_spec });
                                }
                                try specifiers.append(alloc(), spec_node);
                            },
                            else => try specifiers.append(alloc(), spec_node),
                        }
                    }
                    // A namespace specifier cannot share a
                    // declaration with named specifiers, and the
                    // default specifier above becomes a named
                    // one (wide name): split `import def, * as
                    // ns` into two declarations.
                    var namespace_spec: ?NodeIndex = null;
                    for (specifiers.items) |spec_node| {
                        if (tree.data(spec_node) == .import_namespace_specifier) {
                            namespace_spec = spec_node;
                        }
                    }
                    if (namespace_spec != null and specifiers.items.len > 1) {
                        var named: std.ArrayList(NodeIndex) = .empty;
                        for (specifiers.items) |spec_node| {
                            if (spec_node != namespace_spec.?) {
                                try named.append(alloc(), spec_node);
                            }
                        }
                        var namespace_decl = updated;
                        namespace_decl.specifiers =
                            try tree.addExtra(&.{namespace_spec.?});
                        try new_body.append(alloc(), try tree.addNode(
                            .{ .import_declaration = namespace_decl },
                            tree.span(stmt),
                        ));
                        specifiers = named;
                    }
                    updated.specifiers = try tree.addExtra(specifiers.items);
                    tree.setData(stmt, .{ .import_declaration = updated });
                } else if (nodes.items[target].kind == .external) {
                    // External under its resolved (possibly
                    // aliased) specifier.
                    try setStringLiteral(tree, decl.source, nodes.items[target].file);
                } else {
                    return failAt(
                        nodes.items[index].file,
                        module.source,
                        tree.span(decl.source),
                        "Import of {s} was not assigned to a chunk",
                        .{nodes.items[target].key},
                    );
                }
                try new_body.append(alloc(), stmt);
            },
            .export_named_declaration, .export_all_declaration => {
                const is_all = tree.data(stmt) == .export_all_declaration;
                const source_node: NodeIndex = switch (tree.data(stmt)) {
                    .export_named_declaration => |decl| decl.source,
                    .export_all_declaration => |decl| decl.source,
                    else => unreachable,
                };
                if (source_node == .null) {
                    const decl = tree.data(stmt).export_named_declaration;
                    if (decl.declaration != .null) {
                        try new_body.append(alloc(), decl.declaration);
                    }
                    continue;
                }
                const source = nodeName(tree, source_node);
                var matched: ?ExportRef = null;
                for (module.exports) |ref| {
                    if (ref.from == null) continue;
                    if ((ref.specifier != null and std.mem.eql(u8, ref.specifier.?, source)) or
                        std.mem.eql(u8, nodes.items[ref.from.?].key, source))
                    {
                        matched = ref;
                        break;
                    }
                }
                const ref = matched orelse continue;
                const target = followReference(ref.from.?);
                if (nodes.items[target].kind == .external) {
                    try setStringLiteral(tree, source_node, nodes.items[target].file);
                    try new_body.append(alloc(), stmt);
                    continue;
                }
                const target_chunk = module_chunk.get(target) orelse continue;
                if (target_chunk == chunk_index) continue;
                // Kept only when the facade needs a provided name.
                var provided: std.ArrayList([]const u8) = .empty;
                if (is_all) {
                    for (try exportNamesOf(target)) |name| {
                        if (!std.mem.eql(u8, name, "default")) {
                            try provided.append(alloc(), name);
                        }
                    }
                } else {
                    const decl = tree.data(stmt).export_named_declaration;
                    for (tree.extra(decl.specifiers)) |spec_node| {
                        const spec = switch (tree.data(spec_node)) {
                            .export_specifier => |s| s,
                            else => continue,
                        };
                        try provided.append(alloc(), nodeName(tree, spec.exported));
                    }
                }
                var needed = false;
                for (provided.items) |name| {
                    if (facadeNeedsProvided(chunk_index, name)) needed = true;
                }
                if (!needed) continue;
                if (is_all) {
                    // Expand to named re-exports of exactly the
                    // facade names, taking defining bindings by
                    // wide name; `export *` would also re-export
                    // the target chunk's wide-name facade entries.
                    var specifiers: std.ArrayList(NodeIndex) = .empty;
                    for (provided.items) |name| {
                        if (!facadeNeedsProvided(chunk_index, name)) continue;
                        const wide = try chunk_names[target_chunk].wideForModuleExport(
                            target,
                            name,
                        );
                        try specifiers.append(alloc(), try tree.addNode(.{ .export_specifier = .{
                            .local = try identNameNode(tree, wide orelse name, tree.span(stmt)),
                            .exported = try identNameNode(tree, name, tree.span(stmt)),
                        } }, tree.span(stmt)));
                    }
                    if (specifiers.items.len == 0) continue;
                    try setStringLiteral(
                        tree,
                        source_node,
                        relativeChunkPath(chunk_index, target_chunk),
                    );
                    try new_body.append(alloc(), try tree.addNode(.{ .export_named_declaration = .{
                        .declaration = .null,
                        .specifiers = try tree.addExtra(specifiers.items),
                        .source = source_node,
                        .attributes = .empty,
                    } }, tree.span(stmt)));
                    continue;
                }
                var decl = tree.data(stmt).export_named_declaration;
                try setStringLiteral(
                    tree,
                    source_node,
                    relativeChunkPath(chunk_index, target_chunk),
                );
                decl.attributes = .empty;
                var kept_specifiers: std.ArrayList(NodeIndex) = .empty;
                for (tree.extra(decl.specifiers)) |spec_node| {
                    var spec = switch (tree.data(spec_node)) {
                        .export_specifier => |s| s,
                        else => continue,
                    };
                    if (!facadeNeedsProvided(
                        chunk_index,
                        nodeName(tree, spec.exported),
                    )) continue;
                    try kept_specifiers.append(alloc(), spec_node);
                    const imported_name = nodeName(tree, spec.local);
                    if (try chunk_names[target_chunk].wideForModuleExport(
                        target,
                        imported_name,
                    )) |wide| {
                        spec.local = try identNameNode(tree, wide, tree.span(spec_node));
                        tree.setData(spec_node, .{ .export_specifier = spec });
                    }
                }
                if (kept_specifiers.items.len == 0) continue;
                decl.specifiers = try tree.addExtra(kept_specifiers.items);
                tree.setData(stmt, .{ .export_named_declaration = decl });
                try new_body.append(alloc(), stmt);
            },
            .export_default_declaration => |decl| {
                switch (tree.data(decl.declaration)) {
                    inline .function, .class => |inner| {
                        if (inner.id != .null) {
                            try new_body.append(alloc(), decl.declaration);
                        } else if (names.defaultExportName(index)) |wide| {
                            // Anonymous default: bind to the claimed
                            // const so the facade can export it.
                            var data = tree.data(decl.declaration);
                            switch (data) {
                                .function => |*func| func.type = .function_expression,
                                .class => |*class| class.type = .class_expression,
                                else => unreachable,
                            }
                            tree.setData(decl.declaration, data);
                            try new_body.append(alloc(), try constDeclaration(
                                tree,
                                wide,
                                decl.declaration,
                                tree.span(stmt),
                            ));
                        }
                        // No claimed name: dead default, drop.
                    },
                    .identifier_reference => {
                        // `export default <binding>`: the binding is
                        // declared elsewhere; facade exports it.
                    },
                    else => {
                        if (names.defaultExportName(index)) |wide| {
                            try new_body.append(alloc(), try constDeclaration(
                                tree,
                                wide,
                                decl.declaration,
                                tree.span(stmt),
                            ));
                        }
                    },
                }
            },
            else => try new_body.append(alloc(), stmt),
        }
    }
    try setBody(tree, new_body.items);
}

fn constDeclaration(
    tree: *ast.Tree,
    name: []const u8,
    init: NodeIndex,
    span: ast.Span,
) BuildError!NodeIndex {
    const declarator = try tree.addNode(.{ .variable_declarator = .{
        .id = try tree.addNode(.{ .binding_identifier = .{
            .name = try tree.addString(name),
        } }, span),
        .init = init,
    } }, span);
    return tree.addNode(.{ .variable_declaration = .{
        .kind = .@"const",
        .declarators = try tree.addExtra(&.{declarator}),
    } }, span);
}

// --- Source maps ------------------------------------------------------

const MergedMap = struct {
    sources: []const []const u8,
    sources_content: []const ?[]const u8,
    names: []const []const u8,
    mappings: []const u8,
};

const base64_chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn encodeVlq(out: *std.ArrayList(u8), value: i64) BuildError!void {
    var v: u64 = if (value < 0)
        @intCast((-value << 1) + 1)
    else
        @intCast(value << 1);
    while (true) {
        var digit: u8 = @intCast(v & 31);
        v >>= 5;
        if (v > 0) digit |= 32;
        try out.append(alloc(), base64_chars[digit]);
        if (v == 0) break;
    }
}

fn decodeVlq(text: []const u8, i: *usize) i64 {
    var shift: u6 = 0;
    var value: u64 = 0;
    while (i.* < text.len) {
        const c = text[i.*];
        i.* += 1;
        const digit = std.mem.indexOfScalar(u8, base64_chars, c) orelse 0;
        value += @as(u64, digit & 31) << shift;
        shift += 5;
        if (digit & 32 == 0) break;
    }
    const signed: i64 = @intCast(value >> 1);
    return if (value & 1 != 0) -signed else signed;
}

/// Merge per-module maps into one chunk map by splicing mapping
/// strings: sources/names are appended without dedupe, so segment
/// deltas inside a module stay valid; only the first mapped (and
/// first named) segment is re-based onto the previous module's
/// final state. Port of source-map.ts.
const MapEntry = struct { map: MergedMap, line_offset: usize };

fn mergeSourceMaps(maps: []const MapEntry) BuildError!MergedMap {
    var sources: std.ArrayList([]const u8) = .empty;
    var sources_content: std.ArrayList(?[]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var mappings: std.ArrayList(u8) = .empty;
    {
        var source_total: usize = 0;
        var name_total: usize = 0;
        var mapping_total: usize = 0;
        for (maps) |entry| {
            source_total += entry.map.sources.len;
            name_total += entry.map.names.len;
            mapping_total += entry.map.mappings.len + 1;
        }
        try sources.ensureTotalCapacity(alloc(), source_total);
        try sources_content.ensureTotalCapacity(alloc(), source_total);
        try names.ensureTotalCapacity(alloc(), name_total);
        try mappings.ensureTotalCapacity(alloc(), mapping_total);
    }

    // Per-map segment scan (first mapped/named segment, final
    // VLQ state, semicolon count) is independent per map; only
    // the assembly below depends on running prev-state. Scan in
    // parallel into slots, assemble sequentially.
    const Segment = struct {
        start: usize,
        end: usize,
        gen_delta: i64,
        source_delta: i64,
        line_delta: i64,
        column_delta: i64,
        source: i64,
        line: i64,
        column: i64,
        name: ?i64,
    };
    const Scan = struct {
        first_mapped: ?Segment = null,
        first_named: ?Segment = null,
        source: i64 = 0,
        line: i64 = 0,
        column: i64 = 0,
        name_state: i64 = 0,
        semicolons: i64 = 0,
    };
    const scans = try alloc().alloc(Scan, maps.len);
    {
        const Ctx = struct {
            maps: []const MapEntry,
            scans: []Scan,
            fn run(ctx: @This(), slot: usize) BuildError!void {
                const text = ctx.maps[slot].map.mappings;
                var scan: Scan = .{};
                var i: usize = 0;
                while (i < text.len) {
                    const c = text[i];
                    if (c == ';') {
                        scan.semicolons += 1;
                        i += 1;
                        continue;
                    }
                    if (c == ',') {
                        i += 1;
                        continue;
                    }
                    const seg_start = i;
                    var fields: [5]i64 = .{ 0, 0, 0, 0, 0 };
                    var field_count: usize = 0;
                    while (i < text.len and text[i] != ',' and text[i] != ';') {
                        const value = decodeVlq(text, &i);
                        if (field_count < 5) fields[field_count] = value;
                        field_count += 1;
                    }
                    if (field_count < 4) continue;
                    scan.source += fields[1];
                    scan.line += fields[2];
                    scan.column += fields[3];
                    const has_name = field_count >= 5;
                    if (has_name) scan.name_state += fields[4];
                    if (scan.first_mapped == null or (has_name and scan.first_named == null)) {
                        const segment: Segment = .{
                            .start = seg_start,
                            .end = i,
                            .gen_delta = fields[0],
                            .source_delta = fields[1],
                            .line_delta = fields[2],
                            .column_delta = fields[3],
                            .source = scan.source,
                            .line = scan.line,
                            .column = scan.column,
                            .name = if (has_name) scan.name_state else null,
                        };
                        if (scan.first_mapped == null) scan.first_mapped = segment;
                        if (has_name and scan.first_named == null) scan.first_named = segment;
                    }
                }
                ctx.scans[slot] = scan;
            }
        };
        const ctx = Ctx{ .maps = maps, .scans = scans };
        if (chunks.items.len == 1 and maps.len > 64) {
            try parallelFor(maps.len, ctx, Ctx.run);
        } else {
            for (0..maps.len) |slot| try Ctx.run(ctx, slot);
        }
    }

    var current_line: i64 = 0;
    var prev_source: i64 = 0;
    var prev_line: i64 = 0;
    var prev_column: i64 = 0;
    var prev_name: i64 = 0;

    for (maps, scans) |entry, scan| {
        const map = entry.map;
        const line_offset: i64 = @intCast(entry.line_offset);
        if (line_offset < current_line) {
            const excess: usize = @intCast(current_line - line_offset);
            var trailing: usize = 0;
            while (trailing < mappings.items.len and
                mappings.items[mappings.items.len - 1 - trailing] == ';')
            {
                trailing += 1;
            }
            if (trailing >= excess) {
                mappings.shrinkRetainingCapacity(mappings.items.len - excess);
                current_line = line_offset;
            }
        }
        const source_offset: i64 = @intCast(sources.items.len);
        for (map.sources) |source| sources.appendAssumeCapacity(source);
        for (map.sources, 0..) |_, i| {
            const content: ?[]const u8 = if (i < map.sources_content.len)
                map.sources_content[i]
            else
                null;
            sources_content.appendAssumeCapacity(content);
        }
        const name_offset: i64 = @intCast(names.items.len);
        for (map.names) |name| names.appendAssumeCapacity(name);
        if (map.mappings.len == 0) continue;
        const text = map.mappings;
        const first_mapped = scan.first_mapped;
        const first_named = scan.first_named;

        // Replacement segments for first mapped/named, applied
        // by appending text slices directly into mappings below
        // (no per-module adjusted copy of the whole mapping).
        var replacements: std.ArrayList(struct { start: usize, end: usize, text: []const u8 }) = .empty;
        if (first_mapped) |first| {
            var first_text: std.ArrayList(u8) = .empty;
            try encodeVlq(&first_text, first.gen_delta);
            try encodeVlq(&first_text, first.source + source_offset - prev_source);
            try encodeVlq(&first_text, first.line - prev_line);
            try encodeVlq(&first_text, first.column - prev_column);
            if (first.name) |name| {
                try encodeVlq(&first_text, name + name_offset - prev_name);
            }
            try replacements.append(alloc(), .{
                .start = first.start,
                .end = first.end,
                .text = first_text.items,
            });
            if (first_named) |named| {
                if (named.start != first.start) {
                    var named_text: std.ArrayList(u8) = .empty;
                    try encodeVlq(&named_text, named.gen_delta);
                    try encodeVlq(&named_text, named.source_delta);
                    try encodeVlq(&named_text, named.line_delta);
                    try encodeVlq(&named_text, named.column_delta);
                    try encodeVlq(&named_text, named.name.? + name_offset - prev_name);
                    try replacements.append(alloc(), .{
                        .start = named.start,
                        .end = named.end,
                        .text = named_text.items,
                    });
                }
            }
            prev_source = scan.source + source_offset;
            prev_line = scan.line;
            prev_column = scan.column;
            if (first_named != null) prev_name = scan.name_state + name_offset;
        }

        if (line_offset > current_line) {
            var pad: usize = @intCast(line_offset - current_line);
            while (pad > 0) : (pad -= 1) try mappings.append(alloc(), ';');
            current_line = line_offset;
        } else if (mappings.items.len > 0 and
            mappings.items[mappings.items.len - 1] != ';' and
            (text.len == 0 or text[0] != ';'))
        {
            try mappings.append(alloc(), ';');
            current_line += 1;
        }
        // Replacements are in start order (first mapped precedes
        // first named unless identical, which is deduped above).
        var cursor: usize = 0;
        for (replacements.items) |replacement| {
            try mappings.appendSlice(alloc(), text[cursor..replacement.start]);
            try mappings.appendSlice(alloc(), replacement.text);
            cursor = replacement.end;
        }
        try mappings.appendSlice(alloc(), text[cursor..]);
        current_line += scan.semicolons;
    }

    return .{
        .sources = sources.items,
        .sources_content = sources_content.items,
        .names = names.items,
        .mappings = mappings.items,
    };
}

fn mergedFromCodegen(map: parser.codegen.SourceMap) BuildError!MergedMap {
    const contents = try alloc().alloc(?[]const u8, map.sources.len);
    for (contents, 0..) |*slot, i| {
        slot.* = if (map.sources_content) |sc|
            if (i < sc.len) sc[i] else null
        else
            null;
    }
    return .{
        .sources = map.sources,
        .sources_content = contents,
        .names = map.names,
        .mappings = map.mappings,
    };
}

/// Parse a plugin-declared source map (JSON text). Malformed
/// maps fail loudly: silently dropping them would mislead
/// every stack trace through the module.
fn parsePluginMap(text: []const u8) BuildError!MergedMap {
    const parsed = std.json.parseFromSlice(Json, alloc(), text, .{}) catch
        return fail("plugin transform returned a malformed source map", .{});
    const root = parsed.value;
    if (root != .object) return fail("plugin transform returned a malformed source map", .{});
    var sources: std.ArrayList([]const u8) = .empty;
    for (jsonArray(jsonGet(root, "sources"))) |item| {
        try sources.append(alloc(), jsonString(item) orelse "");
    }
    const raw_contents = jsonArray(jsonGet(root, "sourcesContent"));
    const contents = try alloc().alloc(?[]const u8, sources.items.len);
    for (contents, 0..) |*slot, i| {
        slot.* = if (i < raw_contents.len) jsonString(raw_contents[i]) else null;
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (jsonArray(jsonGet(root, "names"))) |item| {
        try names.append(alloc(), jsonString(item) orelse "");
    }
    const mappings = jsonString(jsonGet(root, "mappings")) orelse
        return fail("plugin transform returned a source map without mappings", .{});
    return .{
        .sources = sources.items,
        .sources_content = contents,
        .names = names.items,
        .mappings = mappings,
    };
}

const MapSegment = struct {
    gen_col: i64,
    source: ?i64 = null,
    line: i64 = 0,
    column: i64 = 0,
    name: ?i64 = null,
};

fn decodeMapLines(mappings: []const u8) BuildError![]const []const MapSegment {
    var lines: std.ArrayList([]const MapSegment) = .empty;
    var segments: std.ArrayList(MapSegment) = .empty;
    var gen_col: i64 = 0;
    var source: i64 = 0;
    var line: i64 = 0;
    var column: i64 = 0;
    var name: i64 = 0;
    var i: usize = 0;
    while (i < mappings.len) {
        const c = mappings[i];
        if (c == ';') {
            try lines.append(alloc(), segments.items);
            segments = .empty;
            gen_col = 0;
            i += 1;
            continue;
        }
        if (c == ',') {
            i += 1;
            continue;
        }
        var fields: [5]i64 = .{ 0, 0, 0, 0, 0 };
        var field_count: usize = 0;
        while (i < mappings.len and mappings[i] != ',' and mappings[i] != ';') {
            const value = decodeVlq(mappings, &i);
            if (field_count < 5) fields[field_count] = value;
            field_count += 1;
        }
        gen_col += fields[0];
        if (field_count >= 4) {
            source += fields[1];
            line += fields[2];
            column += fields[3];
            var segment = MapSegment{
                .gen_col = gen_col,
                .source = source,
                .line = line,
                .column = column,
            };
            if (field_count >= 5) {
                name += fields[4];
                segment.name = name;
            }
            try segments.append(alloc(), segment);
        } else {
            try segments.append(alloc(), .{ .gen_col = gen_col });
        }
    }
    try lines.append(alloc(), segments.items);
    return lines.items;
}

/// Compose generated->intermediate with intermediate->original:
/// each outer segment resolves through the inner segment at
/// or before its intermediate position. Segments with no
/// inner mapping become unmapped.
fn composeSourceMap(outer: MergedMap, inner: MergedMap) BuildError!MergedMap {
    const outer_lines = try decodeMapLines(outer.mappings);
    const inner_lines = try decodeMapLines(inner.mappings);
    var mappings: std.ArrayList(u8) = .empty;
    var prev_gen_col: i64 = 0;
    var prev_source: i64 = 0;
    var prev_line: i64 = 0;
    var prev_column: i64 = 0;
    var prev_name: i64 = 0;
    for (outer_lines, 0..) |segments, line_index| {
        if (line_index > 0) try mappings.append(alloc(), ';');
        prev_gen_col = 0;
        var first = true;
        for (segments) |segment| {
            if (!first) try mappings.append(alloc(), ',');
            first = false;
            try encodeVlq(&mappings, segment.gen_col - prev_gen_col);
            prev_gen_col = segment.gen_col;
            const outer_source = segment.source orelse continue;
            _ = outer_source;
            if (segment.line < 0 or segment.line >= @as(i64, @intCast(inner_lines.len))) continue;
            const inner_segments = inner_lines[@intCast(segment.line)];
            var found: ?MapSegment = null;
            for (inner_segments) |candidate| {
                if (candidate.gen_col > segment.column) break;
                found = candidate;
            }
            const inner_segment = found orelse continue;
            const inner_source = inner_segment.source orelse continue;
            const column = inner_segment.column + (segment.column - inner_segment.gen_col);
            try encodeVlq(&mappings, inner_source - prev_source);
            prev_source = inner_source;
            try encodeVlq(&mappings, inner_segment.line - prev_line);
            prev_line = inner_segment.line;
            try encodeVlq(&mappings, column - prev_column);
            prev_column = column;
            const name_index: ?i64 = if (segment.name) |outer_name|
                outer_name
            else if (inner_segment.name) |inner_name|
                inner_name + @as(i64, @intCast(outer.names.len))
            else
                null;
            if (name_index) |name| {
                try encodeVlq(&mappings, name - prev_name);
                prev_name = name;
            }
        }
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (outer.names) |name| try names.append(alloc(), name);
    for (inner.names) |name| try names.append(alloc(), name);
    return .{
        .sources = inner.sources,
        .sources_content = inner.sources_content,
        .names = names.items,
        .mappings = mappings.items,
    };
}

/// Compose a generated map through plugin maps in reverse
/// application order (last plugin's output is the generated
/// map's intermediate).
fn composePluginMaps(
    generated: MergedMap,
    plugin_maps: []const []const u8,
) BuildError!MergedMap {
    var current = generated;
    var i = plugin_maps.len;
    while (i > 0) {
        i -= 1;
        current = try composeSourceMap(current, try parsePluginMap(plugin_maps[i]));
    }
    return current;
}

/// JSON array body (no brackets) for nullable strings,
/// escaped in parallel batches when this is the only chunk
/// (19k sourcesContent entries escape serially otherwise).
fn jsonArrayBody(entries: []const ?[]const u8) BuildError![]const u8 {
    const batch_count = if (chunks.items.len == 1 and entries.len > 1024)
        @min(workerCount() * 4, entries.len)
    else
        1;
    const slots = try alloc().alloc([]const u8, batch_count);
    const Ctx = struct {
        entries: []const ?[]const u8,
        slots: [][]const u8,
        batch_count: usize,
        fn run(ctx: @This(), batch: usize) BuildError!void {
            const begin = ctx.entries.len * batch / ctx.batch_count;
            const finish = ctx.entries.len * (batch + 1) / ctx.batch_count;
            var out: std.ArrayList(u8) = .empty;
            var estimate: usize = 0;
            for (ctx.entries[begin..finish]) |entry| {
                estimate += if (entry) |text| text.len + 8 else 5;
            }
            try out.ensureTotalCapacity(alloc(), estimate);
            const writer = bufWriter(&out);
            for (ctx.entries[begin..finish], 0..) |entry, i| {
                if (i > 0) try writer.writeByte(',');
                if (entry) |text| try jsonEscape(writer, text) else try writer.writeAll("null");
            }
            ctx.slots[batch] = out.items;
        }
    };
    const ctx = Ctx{ .entries = entries, .slots = slots, .batch_count = batch_count };
    if (batch_count > 1) {
        try parallelFor(batch_count, ctx, Ctx.run);
    } else {
        try Ctx.run(ctx, 0);
    }
    var total: usize = 0;
    for (slots) |slot| total += slot.len + 1;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(alloc(), total);
    for (slots) |slot| {
        if (slot.len == 0) continue;
        if (out.items.len > 0) out.appendAssumeCapacity(',');
        out.appendSliceAssumeCapacity(slot);
    }
    return out.items;
}

fn nullableStrings(entries: []const []const u8) BuildError![]const ?[]const u8 {
    const out = try alloc().alloc(?[]const u8, entries.len);
    for (entries, out) |entry, *slot| slot.* = entry;
    return out;
}

fn sourceMapJson(chunk_name: []const u8, map: MergedMap) BuildError![]const u8 {
    const sources = try jsonArrayBody(try nullableStrings(map.sources));
    const contents = try jsonArrayBody(map.sources_content);
    const names = try jsonArrayBody(try nullableStrings(map.names));
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(
        alloc(),
        map.mappings.len + sources.len + contents.len + names.len + 128,
    );
    const writer = bufWriter(&out);
    try writer.writeAll("{\"version\":3,\"file\":");
    try jsonEscape(writer, chunk_name);
    try writer.writeAll(",\"sourceRoot\":null,\"sources\":[");
    try writer.writeAll(sources);
    try writer.writeAll("],\"sourcesContent\":[");
    try writer.writeAll(contents);
    try writer.writeAll("],\"names\":[");
    try writer.writeAll(names);
    try writer.writeAll("],\"mappings\":");
    try jsonEscape(writer, map.mappings);
    try writer.writeByte('}');
    return out.items;
}

// --- Chunk emission ---------------------------------------------------

const EmitFile = struct { path: []const u8, contents: []const u8 };
const EmitResult = struct {
    map_file: ?[]const u8 = null,
    files: []EmitFile = &.{},
    /// Emitted byte size per module, aligned with chunk.modules.
    module_sizes: []const usize = &.{},
};

fn emitChunk(chunk_index: usize) BuildError!EmitResult {
    const chunk = chunks.items[chunk_index];
    const bundle = &config.bundles[chunk.bundle];
    try applyRenames(chunk_index);

    const Part = struct { code: []const u8, map: ?MergedMap, lines: usize };
    // Modules emit in reverse chunk order (dependencies first).
    // Per-module rewrite/strip/codegen is disjoint (own tree;
    // name tables read-only except claim(), which locks), so a
    // single-chunk build parallelizes across modules into
    // ordered slots; multi-chunk builds already parallelize
    // across chunks in build().
    const slots = try alloc().alloc(?Part, chunk.modules.len);
    @memset(slots, null);
    const EmitCtx = struct {
        chunk_index: usize,
        chunk_name: []const u8,
        out_dir: []const u8,
        source_maps: @TypeOf(bundle.source_maps),
        minify: bool,
        modules: []const usize,
        slots: []?Part,
        fn run(ctx: @This(), slot: usize) BuildError!void {
            const index = ctx.modules[ctx.modules.len - 1 - slot];
            const module = modulePtr(index) orelse return;
            const tree = module.tree orelse return;
            try rewriteDeclarations(ctx.chunk_index, index);
            {
                const start = profile.begin();
                defer profile.end(.strip_types, start);
                transforms.stripTypes(tree) catch |err| switch (err) {
                    error.OutOfMemory => return oom(err),
                    error.TransformFailed => {
                        // Strip-types is the erasable-syntax gate:
                        // surface its diagnostic (enum, namespace
                        // with runtime code, parameter property).
                        const diags = tree.diagnostics.items;
                        if (diags.len > 0) {
                            last_error = transforms.formatDiagnostic(
                                alloc(),
                                nodes.items[index].file,
                                module.source,
                                diags[diags.len - 1],
                            ) catch "out of memory";
                            return error.BuildFailed;
                        }
                        return oom(err);
                    },
                };
            }
            try expandPlaceholders(index, tree);
            if (ctx.minify) {
                const start = profile.begin();
                defer profile.end(.minify_compress, start);
                minify_mod.compress(bump.scratchReset(), tree) catch |err|
                    return oom(err);
            }
            const result = generateCode(tree, .{
                .minify = true,
                .format = if (config.mode == .development) .pretty else .compact,
                .quotes = .shortest,
                .source_map = if (ctx.source_maps == .off) null else .{
                    .file = ctx.chunk_name,
                    // Sources are root-relative; maps resolve
                    // them against the map's own directory, so
                    // emit the path from the bundle out dir
                    // back to the source file.
                    .source_file_name = sourceMapSource(
                        ctx.out_dir,
                        nodes.items[index].file,
                    ),
                    .sources_content = module.source,
                },
            }) catch |err| return oom(err);
            for (result.diagnostics) |diag| {
                if (diag.help) |help| {
                    return failAt(
                        nodes.items[index].file,
                        module.source,
                        diag.span,
                        "Code generation failed: {s} ({s})",
                        .{ diag.message, help },
                    );
                }
                return failAt(
                    nodes.items[index].file,
                    module.source,
                    diag.span,
                    "Code generation failed: {s}",
                    .{diag.message},
                );
            }
            const part_map: ?MergedMap = if (result.map) |map|
                try composePluginMaps(try mergedFromCodegen(map), module.source_maps)
            else
                null;
            ctx.slots[slot] = .{ .code = result.code, .map = part_map, .lines = std.mem.count(u8, result.code, "\n") };
        }
    };
    const emit_ctx = EmitCtx{
        .chunk_index = chunk_index,
        .chunk_name = chunk.name,
        .out_dir = bundle.out_dir,
        .source_maps = bundle.source_maps,
        .minify = bundle.minify,
        .modules = chunk.modules,
        .slots = slots,
    };
    if (chunks.items.len == 1 and chunk.modules.len > 64) {
        try parallelFor(chunk.modules.len, emit_ctx, EmitCtx.run);
    } else {
        for (0..chunk.modules.len) |slot| try EmitCtx.run(emit_ctx, slot);
    }
    var parts: std.ArrayList(Part) = .empty;
    try parts.ensureTotalCapacity(alloc(), slots.len);
    var total_code_len: usize = slots.len;
    for (slots) |slot| {
        if (slot) |part| {
            parts.appendAssumeCapacity(part);
            total_code_len += part.code.len;
        }
    }

    // Join parts into one presized buffer: offsets and map line
    // offsets are a cheap sequential prefix sum, the memcpy of
    // each part is parallel into disjoint ranges. Slack past
    // total_code_len covers facade/source-map suffix appends.
    const code_buf = try alloc().alloc(u8, total_code_len + 4096);
    var code: std.ArrayList(u8) = .empty;
    code.items = code_buf[0..0];
    code.capacity = code_buf.len;
    const writer = bufWriter(&code);
    var maps: std.ArrayList(MapEntry) = .empty;
    try maps.ensureTotalCapacity(alloc(), parts.items.len);
    const part_offsets = try alloc().alloc(usize, parts.items.len);
    {
        var offset: usize = 0;
        var line: usize = 0;
        for (parts.items, 0..) |part, part_index| {
            if (part_index > 0) offset += 1;
            part_offsets[part_index] = offset;
            if (part.map) |map| {
                maps.appendAssumeCapacity(.{ .map = map, .line_offset = line });
            }
            offset += part.code.len;
            line += 1 + part.lines;
        }
        code.items = code_buf[0..offset];
    }
    {
        const JoinCtx = struct {
            parts: []const Part,
            offsets: []const usize,
            buf: []u8,
            fn run(ctx: @This(), part_index: usize) BuildError!void {
                const part = ctx.parts[part_index];
                const offset = ctx.offsets[part_index];
                if (part_index > 0) ctx.buf[offset - 1] = '\n';
                @memcpy(ctx.buf[offset .. offset + part.code.len], part.code);
            }
        };
        const join_ctx = JoinCtx{ .parts = parts.items, .offsets = part_offsets, .buf = code_buf };
        if (chunks.items.len == 1 and parts.items.len > 64) {
            try parallelFor(parts.items.len, join_ctx, JoinCtx.run);
        } else {
            for (0..parts.items.len) |part_index| try JoinCtx.run(join_ctx, part_index);
        }
    }

    var facade_specifiers: std.ArrayList([]const u8) = .empty;
    for (facades.items[chunk_index].items) |entry| {
        const binding = entry.binding orelse continue;
        if (std.mem.eql(u8, binding, entry.name)) {
            try facade_specifiers.append(alloc(), binding);
        } else if (isIdentifierName(entry.name)) {
            try facade_specifiers.append(alloc(), try std.fmt.allocPrint(
                alloc(),
                "{s} as {s}",
                .{ binding, entry.name },
            ));
        } else {
            try facade_specifiers.append(alloc(), try std.fmt.allocPrint(
                alloc(),
                "{s} as {s}",
                .{ binding, try jsonStringLiteral(entry.name) },
            ));
        }
    }
    if (facade_specifiers.items.len > 0) {
        try writer.print(
            "\nexport {{ {s} }};\n",
            .{try std.mem.join(alloc(), ", ", facade_specifiers.items)},
        );
    }

    var files: std.ArrayList(EmitFile) = .empty;
    var map_file: ?[]const u8 = null;
    if (bundle.source_maps != .off and maps.items.len > 0) {
        const merged = blk: {
            const start = profile.begin();
            defer profile.end(.source_maps, start);
            break :blk try mergeSourceMaps(maps.items);
        };
        const map_json = blk: {
            const start = profile.begin();
            defer profile.end(.source_maps, start);
            break :blk try sourceMapJson(chunk.name, merged);
        };
        if (bundle.source_maps == .inline_) {
            const encoded = try alloc().alloc(
                u8,
                std.base64.standard.Encoder.calcSize(map_json.len),
            );
            _ = std.base64.standard.Encoder.encode(encoded, map_json);
            try writer.print(
                "//# sourceMappingURL=data:application/json;base64,{s}\n",
                .{encoded},
            );
        } else {
            map_file = try std.fmt.allocPrint(alloc(), "{s}.map", .{chunk.name});
            try writer.print("//# sourceMappingURL={s}\n", .{map_file.?});
            const map_path = try std.fmt.allocPrint(
                alloc(),
                "{s}/{s}",
                .{ bundle.out_dir, map_file.? },
            );
            try files.append(alloc(), .{ .path = map_path, .contents = map_json });
        }
    }

    const out_path = try std.fmt.allocPrint(
        alloc(),
        "{s}/{s}",
        .{ bundle.out_dir, chunk.name },
    );
    try files.append(alloc(), .{ .path = out_path, .contents = code.items });
    const module_sizes = if (config.sonda) blk: {
        const sizes = try alloc().alloc(usize, chunk.modules.len);
        for (0..chunk.modules.len) |i| {
            // Slots are in reverse module order.
            const slot = slots[chunk.modules.len - 1 - i];
            sizes[i] = if (slot) |part| part.code.len else 0;
        }
        break :blk sizes;
    } else &.{};
    return .{
        .map_file = map_file,
        .files = files.items,
        .module_sizes = module_sizes,
    };
}

/// Replace hashed chunks' placeholder names with content-hash
/// names. A chunk's hash covers its emitted contents (JS and
/// source map, placeholders intact) plus the final names of the
/// hashed chunks it references, so a change anywhere in its
/// reference closure renames it — a cached copy can never be
/// paired with newer dependencies. Reference cycles (dynamic
/// imports, RSC references) hash as one SCC: every member's
/// name covers every member's contents.
fn finalizeChunkNames(results: []EmitResult) BuildError!void {
    const count = chunks.items.len;
    var token_index = std.StringHashMap(usize).init(alloc());
    for (chunks.items, 0..) |chunk, i| {
        if (chunk.hashed) try token_index.put(chunk.name, i);
    }
    // Url CSS placeholders substitute regardless of hashed
    // chunks (an unhashed entry may carry one).
    for (results) |*result| {
        for (result.files) |*file| {
            file.contents = try substitutePlain(file.contents, &token_index, &.{});
        }
    }
    if (token_index.count() == 0) return;

    // Reference edges from placeholder tokens in emitted
    // contents (specifiers, preloads, RSC reference ids,
    // manifest dynamic imports — whatever emission produced).
    const forward = try alloc().alloc(std.ArrayList(usize), count);
    const reverse = try alloc().alloc(std.ArrayList(usize), count);
    for (0..count) |i| {
        forward[i] = .empty;
        reverse[i] = .empty;
    }
    for (results, 0..) |result, i| {
        for (result.files) |file| {
            var rest = file.contents;
            while (std.mem.indexOf(u8, rest, "__jundle_chunk_")) |at| {
                rest = rest[at..];
                const end = std.mem.indexOf(u8, rest, "__.js") orelse break;
                const token = rest[0 .. end + "__.js".len];
                if (token_index.get(token)) |target| {
                    if (target != i) {
                        try addUniqueUsize(&forward[i], target);
                        try addUniqueUsize(&reverse[target], i);
                    }
                }
                rest = rest[end + "__.js".len ..];
            }
        }
    }

    // SCCs importers-first; hash dependencies first.
    const sccs = try kosaraju(count, forward, reverse);
    const final_names = try alloc().alloc(?[]const u8, count);
    @memset(final_names, null);
    var used_names = std.StringHashMap(void).init(alloc());
    for (chunks.items) |chunk| {
        if (!chunk.hashed) try used_names.put(chunk.name, {});
    }
    var scc_index = sccs.len;
    while (scc_index > 0) {
        scc_index -= 1;
        const scc = sccs[scc_index];
        // External references: final names already computed.
        var external: std.ArrayList([]const u8) = .empty;
        for (scc) |member| {
            for (forward[member].items) |target| {
                if (final_names[target]) |name| {
                    var exists = false;
                    for (external.items) |existing| {
                        if (std.mem.eql(u8, existing, name)) exists = true;
                    }
                    if (!exists) try external.append(alloc(), name);
                }
            }
        }
        std.mem.sort([]const u8, external.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        // SCC hash: every member's contents plus external names.
        // Singleton hashed SCC: hash contents once, clone the
        // hasher for the SCC digest, reuse for member digest.
        var scc_hash = std.crypto.hash.sha2.Sha256.init(.{});
        const members = try alloc().dupe(usize, scc);
        std.mem.sort(usize, members, {}, std.sort.asc(usize));
        const singleton = members.len == 1 and chunks.items[members[0]].hashed;
        for (members) |member| {
            if (!chunks.items[member].hashed) continue;
            for (results[member].files) |file| {
                scc_hash.update(file.contents);
                scc_hash.update(&.{0});
            }
        }
        const member_hash = scc_hash;
        for (external.items) |name| {
            scc_hash.update(name);
            scc_hash.update(&.{0});
        }
        var scc_digest: [32]u8 = undefined;
        scc_hash.final(&scc_digest);

        for (members) |member| {
            const chunk = &chunks.items[member];
            if (!chunk.hashed) continue;
            var hash = if (singleton) member_hash else std.crypto.hash.sha2.Sha256.init(.{});
            if (!singleton) {
                for (results[member].files) |file| {
                    hash.update(file.contents);
                    hash.update(&.{0});
                }
            }
            hash.update(&scc_digest);
            var digest: [32]u8 = undefined;
            hash.final(&digest);
            const hex = try std.fmt.allocPrint(alloc(), "{x}", .{digest});
            var name = try std.fmt.allocPrint(
                alloc(),
                "{s}-{s}.js",
                .{ chunk.base_name, hex[0..8] },
            );
            var n: usize = 2;
            while (used_names.contains(name)) {
                name = try std.fmt.allocPrint(
                    alloc(),
                    "{s}-{s}-{d}.js",
                    .{ chunk.base_name, hex[0..8], n },
                );
                n += 1;
            }
            try used_names.put(name, {});
            final_names[member] = name;
        }
    }

    // Substitute placeholders everywhere they were emitted:
    // file contents (including inside inline source maps),
    // file paths, map filenames, and chunk names for the
    // manifest.
    for (results) |*result| {
        for (result.files) |*file| {
            file.contents = try substituteChunkNames(file.contents, &token_index, final_names);
            file.path = try substituteChunkNames(file.path, &token_index, final_names);
        }
        if (result.map_file) |map_file| {
            result.map_file = try substituteChunkNames(map_file, &token_index, final_names);
        }
    }
    for (chunks.items, 0..) |*chunk, i| {
        if (final_names[i]) |name| chunk.name = name;
    }
}

fn substituteChunkNames(
    text: []const u8,
    token_index: *std.StringHashMap(usize),
    final_names: []const ?[]const u8,
) BuildError![]const u8 {
    // Inline source maps carry the placeholder base64-encoded;
    // decode, substitute, re-encode.
    const marker = "sourceMappingURL=data:application/json;base64,";
    if (std.mem.indexOf(u8, text, marker)) |at| {
        const start = at + marker.len;
        var end = start;
        while (end < text.len and text[end] != '\n') end += 1;
        const encoded = text[start..end];
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch
            return substitutePlain(text, token_index, final_names);
        const decoded = try alloc().alloc(u8, decoded_len);
        std.base64.standard.Decoder.decode(decoded, encoded) catch
            return substitutePlain(text, token_index, final_names);
        const substituted = try substitutePlain(decoded, token_index, final_names);
        const re_encoded = try alloc().alloc(
            u8,
            std.base64.standard.Encoder.calcSize(substituted.len),
        );
        _ = std.base64.standard.Encoder.encode(re_encoded, substituted);
        const spliced = try std.fmt.allocPrint(
            alloc(),
            "{s}{s}{s}",
            .{ text[0..start], re_encoded, text[end..] },
        );
        return substitutePlain(spliced, token_index, final_names);
    }
    return substitutePlain(text, token_index, final_names);
}

fn substitutePlain(
    text: []const u8,
    token_index: *std.StringHashMap(usize),
    final_names: []const ?[]const u8,
) BuildError![]const u8 {
    var result = text;
    if (std.mem.indexOf(u8, result, "__jundle_url_js_") != null) {
        var out: std.ArrayList(u8) = .empty;
        var rest = result;
        while (std.mem.indexOf(u8, rest, "__jundle_url_js_")) |at| {
            const tail = rest[at + "__jundle_url_js_".len ..];
            const end = std.mem.indexOf(u8, tail, "__") orelse break;
            const js_index = std.fmt.parseInt(usize, tail[0..end], 10) catch break;
            const chunk_index = module_chunk.get(js_index) orelse break;
            try out.appendSlice(alloc(), rest[0..at]);
            try out.append(alloc(), '/');
            try out.appendSlice(alloc(), chunks.items[chunk_index].name);
            rest = tail[end + 2 ..];
        }
        try out.appendSlice(alloc(), rest);
        result = out.items;
    }
    if (std.mem.indexOf(u8, result, "__jundle_url_css_") != null) {
        var out: std.ArrayList(u8) = .empty;
        var rest = result;
        while (std.mem.indexOf(u8, rest, "__jundle_url_css_")) |at| {
            const tail = rest[at + "__jundle_url_css_".len ..];
            const end = std.mem.indexOf(u8, tail, "__") orelse break;
            const css_index = std.fmt.parseInt(usize, tail[0..end], 10) catch break;
            const css = modulePtr(css_index).?.css orelse break;
            const asset_file = css.asset_file orelse break;
            try out.appendSlice(alloc(), rest[0..at]);
            try out.append(alloc(), '/');
            try out.appendSlice(alloc(), asset_file);
            rest = tail[end + 2 ..];
        }
        try out.appendSlice(alloc(), rest);
        result = out.items;
    }
    if (final_names.len == 0) return result;
    if (std.mem.indexOf(u8, result, "__jundle_chunk_") == null) return result;
    var out: std.ArrayList(u8) = .empty;
    var rest = result;
    while (std.mem.indexOf(u8, rest, "__jundle_chunk_")) |at| {
        const tail = rest[at..];
        const end = std.mem.indexOf(u8, tail, "__.js") orelse break;
        const token = tail[0 .. end + "__.js".len];
        const target = token_index.get(token) orelse break;
        const name = final_names[target] orelse break;
        try out.appendSlice(alloc(), rest[0..at]);
        try out.appendSlice(alloc(), name);
        rest = tail[end + "__.js".len ..];
    }
    try out.appendSlice(alloc(), rest);
    return out.items;
}

// ---------------------------------------------------------------------
// CSS asset generation
//
// Each client-bundle CSS module becomes one fingerprinted
// .css asset. @import deps are inlined ahead of the importer
// (DFS order; a module under different @import conditions
// is inlined under each, exact duplicates deduped keeping
// the last occurrence for cascade order, conditions wrapped
// in @layer/@supports/@media); external @imports are hoisted
// verbatim. url() local/module specifiers are emitted as
// fingerprinted asset files and rewritten relative to the
// CSS asset; external URLs are left untouched. Class
// scoping runs here, on final CSS after plugin transforms.
// ---------------------------------------------------------------------

/// Register a fingerprinted asset file in `bundle`'s output
/// directory, deduped by source path. Returns the emitted
/// file name. Main-thread only (url_assets is not locked).
fn registerUrlAsset(
    bundle: usize,
    source_path: []const u8,
    contents: []const u8,
) BuildError![]const u8 {
    for (url_assets.items) |asset| {
        if (asset.bundle == bundle and
            std.mem.eql(u8, asset.source_path, source_path))
        {
            return asset.file;
        }
    }
    const base = std.fs.path.basename(source_path);
    const ext = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot|
        base[dot..]
    else
        "";
    const file = try std.fmt.allocPrint(
        alloc(),
        "{s}-{s}{s}",
        .{ try replaceExt(source_path, ""), shortHash(contents), ext },
    );
    try url_assets.append(alloc(), .{
        .source_path = source_path,
        .bundle = bundle,
        .file = file,
        .contents = contents,
    });
    return file;
}

const UrlResolveCtx = struct {
    bundle: usize,
    importer: []const u8,

    fn resolve(ctx: *UrlResolveCtx, spec: []const u8) BuildError!?[]const u8 {
        if (css_mod.isExternalUrl(spec)) return null;
        var path = spec;
        var suffix: []const u8 = "";
        if (std.mem.indexOfAny(u8, spec, "?#")) |at| {
            path = spec[0..at];
            suffix = spec[at..];
        }
        if (path.len == 0) return null;
        if (std.mem.startsWith(u8, path, "~")) path = path[1..];
        const resolved = try resolveSpecifier(ctx.bundle, null, path, ctx.importer, .{});
        if (resolved.external) return null;
        const contents = host.loadFileBytes(alloc(), config.root, resolved.id) orelse {
            if (host.takeError()) |message| return fail("{s}", .{message});
            return fail(
                "Failed to load url() asset \"{s}\" referenced from {s}.",
                .{ spec, ctx.importer },
            );
        };
        const file = try registerUrlAsset(ctx.bundle, resolved.id, contents);
        return try std.fmt.allocPrint(alloc(), "./{s}{s}", .{ file, suffix });
    }
};

/// Wrap an inlined @import body in its condition: cascade
/// layer outermost (so layer order is established at the
/// import position), then @supports, then @media.
fn wrapCssCondition(condition: []const u8, body: []const u8) BuildError![]const u8 {
    const parsed = css_mod.parseImportCondition(alloc(), condition) catch |err|
        return oom(err);
    var result = body;
    if (parsed.media.len > 0) {
        result = try std.fmt.allocPrint(
            alloc(),
            "@media {s} {{\n{s}\n}}\n",
            .{ parsed.media, result },
        );
    }
    if (parsed.supports) |supports| {
        result = try std.fmt.allocPrint(
            alloc(),
            "@supports ({s}) {{\n{s}\n}}\n",
            .{ supports, result },
        );
    }
    if (parsed.layer_present) {
        result = if (parsed.layer_name) |name|
            try std.fmt.allocPrint(
                alloc(),
                "@layer {s} {{\n{s}\n}}\n",
                .{ name, result },
            )
        else
            try std.fmt.allocPrint(alloc(), "@layer {{\n{s}\n}}\n", .{result});
    }
    return result;
}

fn wrapCssConditions(
    conditions: []const []const u8,
    body: []const u8,
) BuildError![]const u8 {
    var result = body;
    var i = conditions.len;
    while (i > 0) {
        i -= 1;
        result = try wrapCssCondition(conditions[i], result);
    }
    return result;
}

/// One CSS module's own rules in an asset, wrapped in the
/// @import conditions accumulated from the asset root.
/// `key` identifies (module, condition context) for
/// duplicate detection.
const CssSegment = struct {
    key: []const u8,
    text: []const u8,
};

/// Collect @import segments depth-first (deps before the
/// importer's own rules). A module reached again under a
/// different condition context is collected again under that
/// context; exact duplicates are deduped by renderCss,
/// keeping the last occurrence so cascade order matches the
/// source. Import cycles are cut at the ancestor stack.
fn collectCssSegments(
    index: usize,
    conditions: []const []const u8,
    stack: *std.ArrayList(usize),
    segments: *std.ArrayList(CssSegment),
    external_imports: *std.ArrayList([]const u8),
    asset_modules: *std.ArrayList([]const u8),
) BuildError!void {
    for (stack.items) |ancestor| {
        if (ancestor == index) return;
    }
    try stack.append(alloc(), index);
    defer _ = stack.pop();
    const node = nodes.items[index];
    const module = modulePtr(index).?;
    const css = module.css.?;
    var known_module = false;
    for (asset_modules.items) |existing| {
        if (std.mem.eql(u8, existing, node.key)) known_module = true;
    }
    if (!known_module) try asset_modules.append(alloc(), node.key);
    const imports = css_mod.scanImports(alloc(), css.source) catch |err| return oom(err);
    for (imports) |import| {
        if (!css_mod.isExternalUrl(import.spec)) continue;
        const statement = css.source[import.start..import.end];
        var exists = false;
        for (external_imports.items) |existing| {
            if (std.mem.eql(u8, existing, statement)) exists = true;
        }
        if (!exists) try external_imports.append(alloc(), statement);
    }
    for (css.deps) |dep| {
        const child_conditions = try alloc().alloc(
            []const u8,
            conditions.len + 1,
        );
        @memcpy(child_conditions[0..conditions.len], conditions);
        child_conditions[conditions.len] = dep.condition;
        try collectCssSegments(
            dep.target,
            child_conditions,
            stack,
            segments,
            external_imports,
            asset_modules,
        );
    }
    const stripped = css_mod.stripImports(alloc(), css.source, imports) catch |err|
        return oom(err);
    const body = css_mod.stripBom(stripped);
    var url_ctx = UrlResolveCtx{ .bundle = node.bundle.?, .importer = node.file };
    var processed = css_mod.rewriteUrls(alloc(), body, &url_ctx, UrlResolveCtx.resolve) catch |err| switch (err) {
        error.OutOfMemory => return oom(error.OutOfMemory),
        error.BuildFailed => return error.BuildFailed,
        else => return fail("Failed to rewrite url() references in {s}.", .{node.file}),
    };
    processed = if (css.is_module)
        css_mod.scopeClasses(alloc(), processed, node.file) catch |err| return oom(err)
    else
        css_mod.stripGlobalLocal(alloc(), processed) catch |err| return oom(err);
    var key: std.ArrayList(u8) = .empty;
    const key_writer = bufWriter(&key);
    try key_writer.print("{d}", .{index});
    for (conditions) |condition| {
        try key_writer.writeByte(0);
        const canonical = css_mod.canonicalImportCondition(
            alloc(),
            condition,
        ) catch |err| return oom(err);
        try key_writer.writeAll(canonical);
    }
    try segments.append(alloc(), .{
        .key = key.items,
        .text = try wrapCssConditions(conditions, processed),
    });
}

fn renderCss(
    index: usize,
    external_imports: *std.ArrayList([]const u8),
    asset_modules: *std.ArrayList([]const u8),
) BuildError![]const u8 {
    var segments: std.ArrayList(CssSegment) = .empty;
    var stack: std.ArrayList(usize) = .empty;
    try collectCssSegments(
        index,
        &.{},
        &stack,
        &segments,
        external_imports,
        asset_modules,
    );
    // Dedupe exact (module, condition) duplicates keeping
    // the last occurrence: in `a; b; a` the second `a` wins
    // over `b` in the cascade, so keeping the first would
    // change which rules apply.
    var seen = std.StringHashMap(void).init(alloc());
    var kept: std.ArrayList(CssSegment) = .empty;
    var i = segments.items.len;
    while (i > 0) {
        i -= 1;
        const segment = segments.items[i];
        if (seen.contains(segment.key)) continue;
        try seen.put(segment.key, {});
        try kept.append(alloc(), segment);
    }
    var out: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&out);
    var j = kept.items.len;
    while (j > 0) {
        j -= 1;
        try writer.writeAll(kept.items[j].text);
        if (!std.mem.endsWith(u8, out.items, "\n")) try writer.writeByte('\n');
    }
    return out.items;
}

fn generateCssAssets() BuildError!void {
    const client_bundle = bundleIndex(config.client_bundle);
    for (nodes.items, 0..) |node, index| {
        const module = modulePtr(index) orelse continue;
        const css = module.css orelse continue;
        if (module.dropped) continue;
        if (client_bundle != null and node.bundle != client_bundle) {
            var url_target = false;
            for (url_css_targets.items) |target| {
                if (target == index) url_target = true;
            }
            if (!url_target) continue;
        }
        var external_imports: std.ArrayList([]const u8) = .empty;
        var asset_modules: std.ArrayList([]const u8) = .empty;
        const rendered = try renderCss(index, &external_imports, &asset_modules);
        var contents: std.ArrayList(u8) = .empty;
        const writer = bufWriter(&contents);
        for (external_imports.items) |statement| {
            try writer.writeAll(statement);
            try writer.writeByte('\n');
        }
        try writer.writeAll(rendered);
        if (config.bundles[node.bundle.?].minify) {
            const start = profile.begin();
            defer profile.end(.minify_css, start);
            const minified = css_mod.minifyCss(alloc(), contents.items) catch |err|
                return oom(err);
            contents = .empty;
            try contents.appendSlice(alloc(), minified);
        }
        css.asset_file = try std.fmt.allocPrint(
            alloc(),
            "{s}-{s}.css",
            .{ try replaceExt(node.file, ""), shortHash(contents.items) },
        );
        css.asset_modules = asset_modules.items;
        // Stash contents on the module source side table via
        // a parallel list keyed by node in css_asset_contents.
        try css_asset_contents.append(alloc(), .{
            .node = index,
            .bundle = node.bundle.?,
            .file = css.asset_file.?,
            .contents = contents.items,
        });
    }
}

const CssAssetFile = struct {
    node: usize,
    bundle: usize,
    file: []const u8,
    contents: []const u8,
};
var css_asset_contents: std.ArrayList(CssAssetFile) = .empty;

/// Server entry -> client chunk ids that page needs, deps first.
/// Only client-bundle chunks are client assets; the server's own
/// split-point chunk is a server-side dep, excluded.
fn clientChunksByServerEntry(bundle_index: usize) BuildError!std.AutoHashMap(usize, []const []const u8) {
    var result = std.AutoHashMap(usize, []const []const u8).init(alloc());
    const client_bundle = bundleIndex(config.client_bundle);
    for (config.bundles[bundle_index].server_entries.items) |entry| {
        var ordered: std.ArrayList([]const u8) = .empty;
        var seen = std.AutoHashMap(usize, void).init(alloc());
        if (client_bundle) |cb| {
            for (chunks.items, 0..) |chunk, chunk_index| {
                if (chunk.bundle != cb) continue;
                var serves = false;
                for (chunk.client_entry_points) |cep| {
                    if (cep == entry) serves = true;
                }
                if (!serves) continue;
                try visitClientChunk(chunk_index, cb, &seen, &ordered);
            }
        }
        try result.put(entry, ordered.items);
    }
    return result;
}

fn visitClientChunk(
    chunk_index: usize,
    client_bundle: usize,
    seen: *std.AutoHashMap(usize, void),
    ordered: *std.ArrayList([]const u8),
) BuildError!void {
    if (seen.contains(chunk_index)) return;
    try seen.put(chunk_index, {});
    const chunk = chunks.items[chunk_index];
    for (chunk.static_deps) |dep| {
        try visitClientChunk(dep, client_bundle, seen, ordered);
    }
    for (chunk.dynamic_deps) |dep| {
        try visitClientChunk(dep, client_bundle, seen, ordered);
    }
    if (chunk.bundle == client_bundle) {
        try ordered.append(alloc(), chunk.id);
    }
}

var cpu_count_cached: std.atomic.Value(usize) = .init(0);

fn workerCount() usize {
    if (config.threads > 0) return config.threads;
    // getCpuCount is a sched_getaffinity syscall; workerCount
    // is consulted per parallel stage.
    const cached = cpu_count_cached.load(.monotonic);
    if (cached != 0) return cached;
    const count = @min(std.Thread.getCpuCount() catch 1, 16);
    cpu_count_cached.store(count, .monotonic);
    return count;
}

// ---------------------------------------------------------------------
// Build entry
// ---------------------------------------------------------------------

/// Entries, sequentially in bundle/insertion order (deterministic;
/// PORT.md §10.1). Background discovery prepares modules ahead
/// of this DFS; node creation and linking stay on this thread.
fn loadEntryModules() BuildError!void {
    for (config.bundles, 0..) |*bundle, bundle_idx| {
        for (bundle.entries) |entry| {
            const resolved = try resolveSpecifier(bundle_idx, entry.environment, entry.request, "", .{});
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
                null,
            );
            try addToBundleList(&config.bundles[bundle_idx].entry_nodes, followReference(index));
        }
    }
}

/// Reset all graph state for a new build/dev epoch. No
/// discovery worker may outlive it (error paths stop them
/// too); join before resetting any arena they read.
fn resetGraphState() BuildError!void {
    stopDiscovery();
    dev_shallow = false;
    dev_loaded = false;
    host.resetDirCache();
    resolver_mod.Resolver.resetTlsEpoch();
    bump.reset();
    last_error = "";
    diag_context = null;
    nodes = .empty;
    // Presize the main thread's graph tables: growth copies
    // of the node array / key map are serial DFS work.
    nodes.ensureTotalCapacity(alloc(), 16384) catch {};
    node_by_key = std.StringHashMap(usize).init(alloc());
    node_by_key.ensureTotalCapacity(32768) catch {};
    client_entry_imports = std.AutoHashMap(usize, std.ArrayList(usize)).init(alloc());
    css_imports = std.AutoHashMap(usize, std.ArrayList(CssImport)).init(alloc());
    url_assets = .empty;
    url_css_targets = .empty;
    css_asset_contents = .empty;
    load_cache.reset();
    resolve_cache.reset();
    prepared_cache.reset();
    // Sized for large graphs: an undersized seen set fills
    // and every insert/contains scans the full table before
    // reaching the overflow chain.
    discovery_seen = try ConcurrentStringSet.init(32768);
    discovery_queue = &.{};
    discovery_threads = .empty;
    discovery_queue_head = 0;
    discovery_queue_count = 0;
    discovery_stopped = false;
    discovery_enabled = false;
    split_siblings_ready = false;
    discovery_idle_workers = 0;
    discovery_await_key = null;
    discovery_await_hash.store(0, .release);
    discovery_queue_len.store(0, .release);
    discovery_stopped_atomic.store(false, .release);
    pkg_side_effects_cache = std.StringHashMap(?PkgSideEffects).init(alloc());
    chunks = .empty;
    glob_dirs = .empty;
    module_chunk = std.AutoHashMap(usize, usize).init(alloc());
    chunk_names = &.{};
    export_indexes = &.{};
    facades = .empty;
    facade_index = .empty;
    emit_semantics = &.{};
    emit_root_scopes = &.{};
    emit_root_symbols = &.{};
    dev_emitted = std.StringHashMap([]const u8).init(alloc());
    dev_stat_emitted_bytes = 0;
    dev_stat_graph_bytes = 0;
    dev_stat_graph_calls = 0;
    dev_dirty = std.AutoHashMap(usize, void).init(alloc());
    dev_sent_url_assets = 0;
    dev_sent_glob_dirs = 0;
    dev_sent_references = std.AutoHashMap(u64, u64).init(alloc());
}

pub fn build(config_json: []const u8) BuildError![]const u8 {
    try resetGraphState();
    const core_start = profile.now();
    const parsed = std.json.parseFromSlice(Json, alloc(), config_json, .{}) catch
        return fail("invalid config JSON", .{});
    profile.reset(jsonBool(jsonGet(parsed.value, "profile"), false));
    config.threads = 0;
    defer {
        profile.record(.core_total, profile.now() - core_start);
        const bump_stats = bump.stats();
        profile.setBumpStats(.{
            .requested_bytes = bump_stats.requested_bytes,
            .alloc_calls = bump_stats.alloc_calls,
            .reserved_bytes = bump_stats.reserved_bytes,
            .chunks = bump_stats.chunks,
            .bucket_bytes = bump_stats.bucket_bytes,
            .bucket_calls = bump_stats.bucket_calls,
            .slack_bytes = bump_stats.slack_bytes,
            .resize_bytes = bump_stats.resize_bytes,
        });
        profile.print(nodes.items.len, chunks.items.len, workerCount());
    }
    {
        const start = profile.begin();
        defer profile.end(.config, start);
        config = try parseConfig(parsed.value);
        host.setOpenConcurrency(config.open_concurrency);
        module_resolver = resolver_mod.Resolver.init(
            alloc(),
            config.root,
            config.node_path,
            config.tsconfig_paths,
            config.cache_dir_listings,
        );
    }

    const graph_start = profile.begin();
    startDiscovery();
    const graph_result = loadEntryModules();
    stopDiscovery();
    profile.end(.graph_load, graph_start);
    memSnapshot("graph_load");
    try graph_result;
    // Export indexes before validation/shake: resolveExport
    // otherwise scans barrel exports per import.
    try buildExportIndexes();
    {
        const start = profile.begin();
        defer profile.end(.validate, start);
        try validateDefaultInterop();
        try validateSyntheticExports();
        try validateNamedExports();
    }
    if (config.treeshake) {
        const start = profile.begin();
        defer profile.end(.shake, start);
        try shake();
        // Elimination rebuilt export lists; ref indices in the
        // early indexes are stale. Rebuilt after manifest gen.
        export_indexes = &.{};
    }
    memSnapshot("shake");
    {
        const start = profile.begin();
        defer profile.end(.chunk, start);
        try chunkAll();
    }
    try generateCssAssets();
    emit_semantics = try alloc().alloc(?Semantic, nodes.items.len);
    @memset(emit_semantics, null);
    emit_root_scopes = try alloc().alloc(?ScopeId, nodes.items.len);
    @memset(emit_root_scopes, null);
    emit_root_symbols = try alloc().alloc(?[]const SymbolId, nodes.items.len);
    @memset(emit_root_symbols, null);
    {
        const start = profile.begin();
        defer profile.end(.manifest_modules, start);
        try generateManifestModules();
    }
    try buildExportIndexes();
    memSnapshot("chunk");
    chunk_names = try alloc().alloc(*ChunkNames, chunks.items.len);
    {
        const start = profile.begin();
        defer profile.end(.assign_names, start);
        const Ctx = struct {
            fn run(_: @This(), chunk_index: usize) BuildError!void {
                try assignChunkNames(chunk_index);
            }
        };
        try parallelFor(chunks.items.len, Ctx{}, Ctx.run);
        // Mangling remaps each chunk's wide names in place;
        // chunks are disjoint, facades read the remapped tables.
        const MangleCtx = struct {
            fn run(_: @This(), chunk_index: usize) BuildError!void {
                try mangleChunkNames(chunk_index);
            }
        };
        try parallelFor(chunks.items.len, MangleCtx{}, MangleCtx.run);
    }
    {
        const start = profile.begin();
        defer profile.end(.facades, start);
        try computeFacades();
    }

    memSnapshot("assign_names");
    const emit_results = try alloc().alloc(EmitResult, chunks.items.len);
    {
        const start = profile.begin();
        defer profile.end(.emit, start);
        const Ctx = struct {
            results: []EmitResult,
            fn run(ctx: @This(), chunk_index: usize) BuildError!void {
                ctx.results[chunk_index] = try emitChunk(chunk_index);
            }
        };
        try parallelFor(chunks.items.len, Ctx{ .results = emit_results }, Ctx.run);
        try finalizeChunkNames(emit_results);
        // Native writes in parallel (disjoint paths).
        var flat: std.ArrayList(EmitFile) = .empty;
        for (emit_results) |result| {
            for (result.files) |file| try flat.append(alloc(), file);
        }
        for (css_asset_contents.items) |asset| {
            try flat.append(alloc(), .{
                .path = try std.fmt.allocPrint(
                    alloc(),
                    "{s}/{s}",
                    .{ config.bundles[asset.bundle].out_dir, asset.file },
                ),
                .contents = asset.contents,
            });
        }
        for (url_assets.items) |asset| {
            try flat.append(alloc(), .{
                .path = try std.fmt.allocPrint(
                    alloc(),
                    "{s}/{s}",
                    .{ config.bundles[asset.bundle].out_dir, asset.file },
                ),
                .contents = asset.contents,
            });
        }
        const WriteCtx = struct {
            files: []const EmitFile,
            fn run(ctx: @This(), i: usize) BuildError!void {
                const file = ctx.files[i];
                if (host.writeFile(alloc(), config.root, file.path, file.contents)) |message| {
                    return fail("{s}", .{message});
                }
            }
        };
        try parallelFor(flat.items.len, WriteCtx{ .files = flat.items }, WriteCtx.run);
    }
    memSnapshot("emit");
    const manifest_start = profile.begin();
    defer profile.end(.manifest_json, manifest_start);

    // Manifest JSON.
    var manifest: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&manifest);
    try writer.writeAll("{\"bundles\":{");
    for (config.bundles, 0..) |*bundle, bundle_idx| {
        if (bundle_idx > 0) try writer.writeByte(',');
        try jsonEscape(writer, bundle.name);
        try writer.writeAll(":{\"outDir\":");
        try jsonEscape(writer, bundle.out_dir);
        try writer.writeAll(",\"chunks\":[");
        var first_chunk = true;
        for (chunks.items, 0..) |chunk, chunk_index| {
            if (chunk.bundle != bundle_idx) continue;
            if (!first_chunk) try writer.writeByte(',');
            first_chunk = false;
            try writer.writeAll("{\"id\":");
            try jsonEscape(writer, chunk.id);
            try writer.writeAll(",\"name\":");
            try jsonEscape(writer, chunk.name);
            try writer.writeAll(",\"file\":");
            try jsonEscape(writer, chunk.name);
            try writer.writeAll(",\"mapFile\":");
            if (emit_results[chunk_index].map_file) |map_file| {
                try jsonEscape(writer, map_file);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"modules\":[");
            for (chunk.modules, 0..) |module_index, i| {
                if (i > 0) try writer.writeByte(',');
                try jsonEscape(writer, nodes.items[module_index].key);
            }
            try writer.writeAll("],\"moduleSizes\":[");
            for (if (config.sonda) emit_results[chunk_index].module_sizes else &.{}, 0..) |size, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.print("{d}", .{size});
            }
            try writer.writeAll("],\"staticDeps\":[");
            for (chunk.static_deps, 0..) |dep, i| {
                if (i > 0) try writer.writeByte(',');
                try jsonEscape(writer, chunks.items[dep].id);
            }
            try writer.writeAll("],\"dynamicDeps\":[");
            for (chunk.dynamic_deps, 0..) |dep, i| {
                if (i > 0) try writer.writeByte(',');
                try jsonEscape(writer, chunks.items[dep].id);
            }
            try writer.print(
                "],\"isEntry\":{},\"isSplitPoint\":{},\"clientEntryPoints\":[",
                .{ chunk.is_entry, chunk.is_split_point },
            );
            for (chunk.client_entry_points, 0..) |cep, i| {
                if (i > 0) try writer.writeByte(',');
                try jsonEscape(writer, nodes.items[cep].key);
            }
            try writer.writeAll("]}");
        }
        try writer.writeAll("],\"modules\":[");
        var first_module = true;
        for (if (config.sonda) nodes.items else &.{}) |node| {
            if (node.bundle == null or node.bundle.? != bundle_idx) continue;
            const module = switch (node.kind) {
                .module => |m| m,
                else => continue,
            };
            if (module.dropped) continue;
            if (!first_module) try writer.writeByte(',');
            first_module = false;
            try writer.writeAll("{\"key\":");
            try jsonEscape(writer, node.key);
            try writer.print(",\"sourceSize\":{d}", .{module.source.len});
            try writer.writeAll(",\"imports\":[");
            for (module.imports, 0..) |ref, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.writeAll("{\"target\":");
                try jsonEscape(writer, nodes.items[ref.target].key);
                try writer.writeAll(",\"kind\":");
                try jsonEscape(writer, @tagName(ref.kind));
                try writer.writeAll(",\"specifier\":");
                try jsonEscape(writer, ref.specifier);
                try writer.writeByte('}');
            }
            try writer.writeAll("]}");
        }
        try writer.writeAll("],\"clientChunksByServerEntry\":{");
        var by_server_entry = try clientChunksByServerEntry(bundle_idx);
        for (bundle.server_entries.items, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try jsonEscape(writer, nodes.items[entry].key);
            try writer.writeAll(":[");
            for (by_server_entry.get(entry) orelse &.{}, 0..) |chunk_id, j| {
                if (j > 0) try writer.writeByte(',');
                try jsonEscape(writer, chunk_id);
            }
            try writer.writeByte(']');
        }
        // CSS assets: every asset emitted into this bundle,
        // plus per-entry asset ids in DFS import order.
        try writer.writeAll("},\"cssAssets\":[");
        var first_asset = true;
        for (css_asset_contents.items) |asset| {
            if (asset.bundle != bundle_idx) continue;
            if (!first_asset) try writer.writeByte(',');
            first_asset = false;
            try writer.writeAll("{\"id\":");
            try jsonEscape(writer, nodes.items[asset.node].key);
            try writer.writeAll(",\"file\":");
            try jsonEscape(writer, asset.file);
            try writer.print(",\"size\":{d}", .{asset.contents.len});
            try writer.writeAll(",\"modules\":[");
            const asset_css = modulePtr(asset.node).?.css.?;
            for (asset_css.asset_modules, 0..) |module_key, i| {
                if (i > 0) try writer.writeByte(',');
                try jsonEscape(writer, module_key);
            }
            try writer.writeAll("]}");
        }
        try writer.writeAll("],\"cssAssetsByEntry\":{");
        var entry_roots: std.ArrayList(usize) = .empty;
        for (bundle.entry_nodes.items) |entry| try addUniqueUsize(&entry_roots, entry);
        for (bundle.server_entries.items) |entry| try addUniqueUsize(&entry_roots, entry);
        for (entry_roots.items, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try jsonEscape(writer, nodes.items[entry].key);
            try writer.writeAll(":[");
            var first_id = true;
            for (try collectCssAssets(entry)) |css_node| {
                const css = modulePtr(css_node).?.css.?;
                if (css.asset_file == null) continue;
                if (!first_id) try writer.writeByte(',');
                first_id = false;
                try jsonEscape(writer, nodes.items[css_node].key);
            }
            try writer.writeByte(']');
        }
        try writer.writeAll("},\"cssAssetsByServerEntry\":{");
        for (bundle.server_entries.items, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try jsonEscape(writer, nodes.items[entry].key);
            try writer.writeAll(":[");
            var first_id = true;
            for (try collectCssAssets(entry)) |css_node| {
                const css = modulePtr(css_node).?.css.?;
                if (css.asset_file == null) continue;
                if (!first_id) try writer.writeByte(',');
                first_id = false;
                try jsonEscape(writer, nodes.items[css_node].key);
            }
            try writer.writeByte(']');
        }
        try writer.writeAll("},\"assets\":[");
        var first_url_asset = true;
        for (url_assets.items) |asset| {
            if (asset.bundle != bundle_idx) continue;
            if (!first_url_asset) try writer.writeByte(',');
            first_url_asset = false;
            try writer.writeAll("{\"file\":");
            try jsonEscape(writer, asset.file);
            try writer.writeAll(",\"source\":");
            try jsonEscape(writer, asset.source_path);
            try writer.print(",\"size\":{d}}}", .{asset.contents.len});
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("}");
    if (config.watch) {
        // Every real file the graph read, root-relative, deduped:
        // the host watches exactly these plus glob directories.
        var seen = std.StringHashMap(void).init(alloc());
        try writer.writeAll(",\"watchFiles\":[");
        var first_file = true;
        for (nodes.items) |node| {
            if (node.kind == .external) continue;
            const file = node.file;
            if (file.len == 0 or file[0] == 0) continue;
            if (std.mem.indexOfScalar(u8, file, ':') != null and
                !std.mem.startsWith(u8, file, "../")) continue;
            if (seen.contains(file)) continue;
            try seen.put(file, {});
            if (!first_file) try writer.writeByte(',');
            first_file = false;
            try jsonEscape(writer, file);
        }
        for (url_assets.items) |asset| {
            if (seen.contains(asset.source_path)) continue;
            try seen.put(asset.source_path, {});
            if (!first_file) try writer.writeByte(',');
            first_file = false;
            try jsonEscape(writer, asset.source_path);
        }
        try writer.writeAll("],\"watchDirs\":[");
        var first_dir = true;
        for (glob_dirs.items) |dir| {
            if (seen.contains(dir)) continue;
            try seen.put(dir, {});
            if (!first_dir) try writer.writeByte(',');
            first_dir = false;
            try jsonEscape(writer, dir);
        }
        try writer.writeAll("]");
    }
    try writer.writeAll("}");
    return manifest.items;
}

// ---------------------------------------------------------------------
// Dev mode: true shallow transform-on-request (no pre-bundling)
//
// devLoad resolves bundle entries to placeholders only.
// Requesting a module transforms that one module; its imports
// link to placeholders with stable identity per resolved
// file/graph/context. The host owns generations, versions,
// HMR propagation, and serving; the core owns resolution,
// transforms, and graph metadata.
// ---------------------------------------------------------------------

fn writeJsonStringOrNull(writer: anytype, value: ?[]const u8) BuildError!void {
    if (value) |text| try jsonEscape(writer, text) else try writer.writeAll("null");
}

/// Serialize graph metadata for the host. `full` (devLoad)
/// sends every module; otherwise only the delta since the
/// last send: dirty modules, new references/assets/glob
/// dirs, and the watch files of dirty modules. The host
/// merges deltas additively into its generation graph, so
/// the shape is identical either way. Dirty state clears
/// only after a successful serialization.
fn devGraphJson(full: bool) BuildError![]const u8 {
    var indices: std.ArrayList(usize) = .empty;
    if (full) {
        try indices.ensureTotalCapacity(alloc(), nodes.items.len);
        for (0..nodes.items.len) |index| indices.appendAssumeCapacity(index);
    } else {
        try indices.ensureTotalCapacity(alloc(), dev_dirty.count());
        var it = dev_dirty.keyIterator();
        while (it.next()) |key| indices.appendAssumeCapacity(key.*);
        std.mem.sort(usize, indices.items, {}, std.sort.asc(usize));
    }
    var out: std.ArrayList(u8) = .empty;
    // Presize: growth doubling in the bump arena retains
    // every intermediate buffer for the generation.
    out.ensureTotalCapacity(alloc(), @min(indices.items.len *| 1200 +| 4096, 64 * 1024 * 1024)) catch {};
    const writer = bufWriter(&out);
    try writer.writeAll("{\"bundles\":{");
    for (config.bundles, 0..) |*bundle, bundle_idx| {
        if (bundle_idx > 0) try writer.writeByte(',');
        try jsonEscape(writer, bundle.name);
        try writer.writeAll(":{\"platform\":");
        try jsonEscape(writer, @tagName(bundle.platform));
        try writer.writeAll(",\"entries\":[");
        for (bundle.entry_nodes.items, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try jsonEscape(writer, nodes.items[entry].key);
        }
        try writer.writeAll("],\"serverEntries\":[");
        for (bundle.server_entries.items, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try jsonEscape(writer, nodes.items[entry].key);
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("},\"modules\":[");
    for (indices.items, 0..) |index, position| {
        const node = nodes.items[index];
        if (position > 0) try writer.writeByte(',');
        const module = modulePtr(index);
        try writer.writeAll("{\"id\":");
        try jsonEscape(writer, node.key);
        try writer.writeAll(",\"bundle\":");
        try writeJsonStringOrNull(writer, if (node.bundle) |b| config.bundles[b].name else null);
        try writer.writeAll(",\"environment\":");
        try writeJsonStringOrNull(writer, node.env);
        try writer.writeAll(",\"file\":");
        try jsonEscape(writer, node.file);
        try writer.writeAll(",\"variant\":");
        try writeJsonStringOrNull(writer, node.variant);
        try writer.writeAll(",\"kind\":");
        try jsonEscape(writer, @tagName(node.kind));
        const loaded = switch (node.kind) {
            .module => |m| m.state == .done,
            else => true,
        };
        try writer.print(",\"loaded\":{}", .{loaded});
        try writer.print(",\"client\":{}", .{if (module) |m| m.client else false});
        try writer.print(",\"server\":{}", .{if (module) |m| m.server else false});
        try writer.print(",\"serverEntry\":{}", .{if (module) |m| m.server_entry else false});
        try writer.print(",\"splitPoint\":{}", .{if (module) |m| m.split_point else false});
        try writer.print(",\"css\":{}", .{if (module) |m| m.css != null else false});
        try writer.print(",\"hotBoundary\":{}", .{if (module) |m| m.hot_boundary else false});
        try writer.writeAll(",\"referenceTarget\":");
        const reference_target: ?usize = switch (node.kind) {
            .module => |m| m.reference_target,
            .client_entry, .server_entry => |target| target,
            .external => null,
        };
        try writeJsonStringOrNull(
            writer,
            if (reference_target) |target| nodes.items[target].key else null,
        );
        try writer.writeAll(",\"assetsTarget\":");
        try writeJsonStringOrNull(
            writer,
            if (module != null and module.?.assets_target != null)
                nodes.items[module.?.assets_target.?].key
            else
                null,
        );
        try writer.writeAll(",\"imports\":[");
        if (module) |m| {
            for (m.imports, 0..) |ref, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.writeAll("{\"specifier\":");
                try jsonEscape(writer, ref.specifier);
                try writer.writeAll(",\"target\":");
                try jsonEscape(writer, nodes.items[ref.target].key);
                try writer.print(
                    ",\"external\":{}",
                    .{nodes.items[ref.target].kind == .external},
                );
                try writer.writeAll(",\"kind\":");
                try jsonEscape(writer, @tagName(ref.kind));
                try writer.writeAll(",\"bindings\":[");
                for (ref.bindings, 0..) |binding, j| {
                    if (j > 0) try writer.writeByte(',');
                    try writer.writeAll("{\"imported\":");
                    try jsonEscape(writer, binding.imported);
                    try writer.writeAll(",\"local\":");
                    try jsonEscape(writer, binding.local);
                    try writer.print(",\"typeOnly\":{}}}", .{binding.type_only});
                }
                try writer.writeAll("]}");
            }
        }
        try writer.writeAll("],\"cssImports\":[");
        if (css_imports.get(index)) |imports| {
            for (imports.items, 0..) |import, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.writeAll("{\"target\":");
                try jsonEscape(writer, nodes.items[import.target].key);
                try writer.print(",\"order\":{d}}}", .{import.order});
            }
        }
        try writer.writeAll("],\"clientEntryImports\":[");
        if (client_entry_imports.get(index)) |imports| {
            for (imports.items, 0..) |target, i| {
                if (i > 0) try writer.writeByte(',');
                try jsonEscape(writer, nodes.items[target].key);
            }
        }
        try writer.writeAll("],\"exports\":[");
        if (module) |m| {
            var first = true;
            for (m.exports) |ref| {
                if (ref.type_only) continue;
                const name = ref.name orelse continue;
                if (!first) try writer.writeByte(',');
                first = false;
                try jsonEscape(writer, name);
            }
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("],\"references\":[");
    var sent_references: std.ArrayList(struct { key: u64, hash: u64 }) = .empty;
    if (full or dev_dirty.count() > 0) {
        var first_reference = true;
        for (try referenceTargets()) |reference| {
            const key = (@as(u64, @intCast(reference.target)) << 1) |
                @as(u64, @intFromBool(reference.is_client));
            // A reference's export names grow as its export
            // closure loads, which need not dirty the target
            // itself; resend when the names change.
            const names = try enumeratedNames(reference.target);
            var hasher = std.hash.Wyhash.init(0);
            for (names) |name| {
                hasher.update(name);
                hasher.update("\x00");
            }
            const hash = hasher.final();
            if (!full and dev_sent_references.get(key) == hash and
                !dev_dirty.contains(reference.target)) continue;
            try sent_references.append(alloc(), .{ .key = key, .hash = hash });
            if (!first_reference) try writer.writeByte(',');
            first_reference = false;
            const target_node = nodes.items[reference.target];
            try writer.writeAll("{\"target\":");
            try jsonEscape(writer, target_node.key);
            try writer.writeAll(",\"file\":");
            try jsonEscape(writer, target_node.file);
            try writer.print(",\"isClient\":{}", .{reference.is_client});
            try writer.writeAll(",\"exports\":[");
            for (names, 0..) |name, j| {
                if (j > 0) try writer.writeByte(',');
                try jsonEscape(writer, name);
            }
            try writer.writeAll("]}");
        }
    }
    try writer.writeAll("],\"assets\":[");
    for (url_assets.items[dev_sent_url_assets..], 0..) |asset, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"file\":");
        try jsonEscape(writer, asset.file);
        try writer.writeAll(",\"source\":");
        try jsonEscape(writer, asset.source_path);
        try writer.writeAll(",\"bundle\":");
        try jsonEscape(writer, config.bundles[asset.bundle].name);
        try writer.writeByte('}');
    }
    try writer.writeAll("],\"cssAssets\":[");
    var first_css_asset = true;
    for (indices.items) |index| {
        const node = nodes.items[index];
        const module = modulePtr(index) orelse continue;
        const css = module.css orelse continue;
        if (!first_css_asset) try writer.writeByte(',');
        first_css_asset = false;
        try writer.writeAll("{\"id\":");
        try jsonEscape(writer, node.key);
        try writer.writeAll(",\"file\":");
        try jsonEscape(writer, css.asset_file orelse "");
        try writer.writeByte('}');
    }
    // Watch metadata: every real file discovered so far
    // (placeholders included, so edits invalidate), plus
    // glob directories. Same filtering as the build manifest.
    try writer.writeAll("],\"watchFiles\":[");
    var seen = std.StringHashMap(void).init(alloc());
    var first_file = true;
    for (indices.items) |index| {
        const node = nodes.items[index];
        if (node.kind == .external) continue;
        const file = node.file;
        if (file.len == 0 or file[0] == 0) continue;
        if (std.mem.indexOfScalar(u8, file, ':') != null and
            !std.mem.startsWith(u8, file, "../")) continue;
        if (seen.contains(file)) continue;
        try seen.put(file, {});
        if (!first_file) try writer.writeByte(',');
        first_file = false;
        try jsonEscape(writer, file);
    }
    for (url_assets.items[dev_sent_url_assets..]) |asset| {
        if (seen.contains(asset.source_path)) continue;
        try seen.put(asset.source_path, {});
        if (!first_file) try writer.writeByte(',');
        first_file = false;
        try jsonEscape(writer, asset.source_path);
    }
    try writer.writeAll("],\"watchDirs\":[");
    var first_dir = true;
    for (glob_dirs.items[dev_sent_glob_dirs..]) |dir| {
        if (seen.contains(dir)) continue;
        try seen.put(dir, {});
        if (!first_dir) try writer.writeByte(',');
        first_dir = false;
        try jsonEscape(writer, dir);
    }
    try writer.writeAll("]}");
    dev_stat_graph_calls += 1;
    dev_stat_graph_bytes += out.items.len;
    dev_dirty.clearRetainingCapacity();
    dev_sent_url_assets = url_assets.items.len;
    dev_sent_glob_dirs = glob_dirs.items.len;
    for (sent_references.items) |sent| {
        dev_sent_references.put(sent.key, sent.hash) catch {};
    }
    return out.items;
}

pub fn devLoad(config_json: []const u8) BuildError![]const u8 {
    try resetGraphState();
    dev_shallow = true;
    const parsed = std.json.parseFromSlice(Json, alloc(), config_json, .{}) catch
        return fail("invalid config JSON", .{});
    profile.reset(jsonBool(jsonGet(parsed.value, "profile"), false));
    config.threads = 0;
    config = try parseConfig(parsed.value);
    host.setOpenConcurrency(config.open_concurrency);
    module_resolver = resolver_mod.Resolver.init(
        alloc(),
        config.root,
        config.node_path,
        config.tsconfig_paths,
        config.cache_dir_listings,
    );
    // Entries only: resolve to placeholders, transform nothing.
    for (config.bundles, 0..) |*bundle, bundle_idx| {
        for (bundle.entries) |entry| {
            const resolved = try resolveSpecifier(bundle_idx, entry.environment, entry.request, "", .{});
            if (resolved.external) {
                return fail(
                    "Entry \"{s}\" in bundle \"{s}\" must not resolve to an external module.",
                    .{ entry.request, bundle.name },
                );
            }
            const index = try placeholderTarget(bundle_idx, entry.environment, resolved, .{});
            try addToBundleList(&config.bundles[bundle_idx].entry_nodes, index);
        }
    }
    dev_loaded = true;
    return devGraphJson(true);
}

fn devBundleIndex(name: []const u8) BuildError!usize {
    return bundleIndex(name) orelse
        return fail("unknown bundle \"{s}\"", .{name});
}

pub fn devResolve(request_json: []const u8) BuildError![]const u8 {
    if (!dev_loaded) return fail("dev graph not loaded", .{});
    const parsed = std.json.parseFromSlice(Json, alloc(), request_json, .{}) catch
        return fail("invalid dev resolve request", .{});
    const bundle_name = jsonString(jsonGet(parsed.value, "bundle")) orelse
        return fail("dev resolve request missing bundle", .{});
    const bundle = try devBundleIndex(bundle_name);
    const environment = jsonString(jsonGet(parsed.value, "environment"));
    const specifier = jsonString(jsonGet(parsed.value, "specifier")) orelse
        return fail("dev resolve request missing specifier", .{});
    const importer = jsonString(jsonGet(parsed.value, "importer")) orelse "";
    const index = resolveAndPlaceholder(bundle, environment, specifier, importer, .{}) catch |err| blk: {
        // Rediscovery passes a root-relative file path as the
        // specifier; resolve it as a path when specifier
        // resolution fails and the file exists under root.
        if (parseKey(specifier) == null and
            !std.mem.startsWith(u8, specifier, "./") and
            !std.mem.startsWith(u8, specifier, "../") and
            !std.mem.startsWith(u8, specifier, "/") and
            !isVirtualId(specifier) and
            (try hostLoad(specifier)) != null)
        {
            last_error = "";
            const module_type: ModuleType = if (std.mem.endsWith(u8, specifier, ".css"))
                .css
            else if (std.mem.endsWith(u8, specifier, ".json"))
                .json
            else if (isJsExtension(specifier))
                .module
            else
                .unknown;
            break :blk try placeholderTarget(bundle, environment, .{
                .external = false,
                .id = specifier,
                .module_type = module_type,
            }, .{});
        }
        return err;
    };
    var out: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&out);
    try writer.writeAll("{\"id\":");
    try jsonEscape(writer, nodes.items[index].key);
    try writer.print(",\"external\":{}", .{nodes.items[index].kind == .external});
    try writer.writeAll(",\"file\":");
    try jsonEscape(writer, nodes.items[index].file);
    try writer.writeAll(",\"moduleType\":");
    try jsonEscape(writer, if (nodes.items[index].kind == .external)
        "external"
    else
        @tagName(nodes.items[index].module_type));
    try writer.writeAll(",\"graph\":");
    try writer.writeAll(try devGraphJson(false));
    try writer.writeByte('}');
    return out.items;
}

pub fn devLoadRoot(request_json: []const u8) BuildError![]const u8 {
    if (!dev_loaded) return fail("dev graph not loaded", .{});
    const parsed = std.json.parseFromSlice(Json, alloc(), request_json, .{}) catch
        return fail("invalid dev load-root request", .{});
    const bundle_name = jsonString(jsonGet(parsed.value, "bundle")) orelse
        return fail("dev load-root request missing bundle", .{});
    const bundle = try devBundleIndex(bundle_name);
    const environment = jsonString(jsonGet(parsed.value, "environment"));
    const request = jsonString(jsonGet(parsed.value, "request")) orelse
        return fail("dev load-root request missing request", .{});
    const index = if (node_by_key.get(request)) |existing|
        existing
    else
        try resolveAndPlaceholder(bundle, environment, request, "", .{});
    switch (nodes.items[index].kind) {
        .module => _ = try devEnsureLoaded(index),
        .client_entry, .server_entry => |target| try ensureExportClosure(target),
        .external => {},
    }
    var out: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&out);
    try writer.writeAll("{\"id\":");
    try jsonEscape(writer, nodes.items[index].key);
    try writer.writeAll(",\"graph\":");
    try writer.writeAll(try devGraphJson(false));
    try writer.writeByte('}');
    return out.items;
}

/// Validate a dev module on emit: load direct targets and
/// their export-resolution closure shallowly (side-effect
/// targets included, so client-entry/CSS associations are
/// known to the host), then fail loudly on missing exports.
fn validateDevModule(index: usize) BuildError!void {
    const module = modulePtr(index) orelse return;
    for (module.imports) |ref| {
        if (ref.kind != .static) continue;
        if (nodes.items[followReference(ref.target)].kind == .external) continue;
        try ensureExportClosure(ref.target);
    }
    for (modulePtr(index).?.exports) |ref| {
        if (ref.type_only) continue;
        if (ref.from) |from| {
            if (nodes.items[followReference(from)].kind == .external) continue;
            try ensureExportClosure(from);
        }
    }
    try validateSyntheticExportsFor(index);
    try validateNamedExportsFor(index);
}

const DevImport = struct {
    token: []const u8,
    target: usize,
    kind: ImportKind,
    bindings: []const Binding,
};

fn devImportFor(
    imports: *std.ArrayList(DevImport),
    target: usize,
    kind: ImportKind,
) BuildError![]const u8 {
    for (imports.items) |entry| {
        if (entry.target == target and entry.kind == kind) return entry.token;
    }
    return fail("dev import target not linked: {s}", .{nodes.items[target].key});
}

fn replaceUrlPlaceholders(code: []const u8) BuildError![]const u8 {
    var out = code;
    for ([_]struct { prefix: []const u8, token: []const u8 }{
        .{ .prefix = "__jundle_url_js_", .token = "__JUNDLE_DEV_MODULE__:" },
        .{ .prefix = "__jundle_url_css_", .token = "__JUNDLE_DEV_CSS__:" },
    }) |kind| {
        var result: std.ArrayList(u8) = .empty;
        var rest = out;
        while (std.mem.indexOf(u8, rest, kind.prefix)) |at| {
            const digits_start = at + kind.prefix.len;
            var digits_end = digits_start;
            while (digits_end < rest.len and std.ascii.isDigit(rest[digits_end])) {
                digits_end += 1;
            }
            if (digits_end == digits_start or
                !std.mem.startsWith(u8, rest[digits_end..], "__"))
            {
                break;
            }
            const target = std.fmt.parseInt(usize, rest[digits_start..digits_end], 10) catch break;
            if (target >= nodes.items.len) break;
            try result.appendSlice(alloc(), rest[0..at]);
            try result.appendSlice(alloc(), kind.token);
            try result.appendSlice(alloc(), nodes.items[target].key);
            rest = rest[digits_end + 2 ..];
        }
        try result.appendSlice(alloc(), rest);
        out = result.items;
    }
    for (url_assets.items) |asset| {
        const needle = try std.fmt.allocPrint(alloc(), "\"/{s}\"", .{asset.file});
        if (std.mem.indexOf(u8, out, needle) == null) continue;
        const replacement = try std.fmt.allocPrint(
            alloc(),
            "\"__JUNDLE_DEV_ASSET__:{s}\"",
            .{asset.source_path},
        );
        out = try std.mem.replaceOwned(u8, alloc(), out, needle, replacement);
    }
    return out;
}

fn emitDevModule(index: usize, id: []const u8) BuildError![]const u8 {
    switch (nodes.items[index].kind) {
        .external => return fail("dev module \"{s}\" is external", .{id}),
        .client_entry, .server_entry => |target| {
            try ensureExportClosure(target);
            var has_default = false;
            for (try enumeratedNames(target)) |name| {
                if (std.mem.eql(u8, name, "default")) has_default = true;
            }
            const code = if (has_default)
                "import __jundle_default from \"__JUNDLE_DEV_IMPORT_0__\";\n" ++
                    "export * from \"__JUNDLE_DEV_IMPORT_0__\";\n" ++
                    "export default __jundle_default;\n"
            else
                "export * from \"__JUNDLE_DEV_IMPORT_0__\";\n";
            var out: std.ArrayList(u8) = .empty;
            const writer = bufWriter(&out);
            try writer.writeAll("{\"id\":");
            try jsonEscape(writer, id);
            try writer.writeAll(",\"code\":");
            try jsonEscape(writer, code);
            try writer.writeAll(",\"imports\":[{\"specifier\":");
            try jsonEscape(writer, nodes.items[target].file);
            try writer.writeAll(",\"token\":\"__JUNDLE_DEV_IMPORT_0__\",\"target\":");
            try jsonEscape(writer, nodes.items[target].key);
            try writer.writeAll(",\"external\":false,\"kind\":\"static\",\"bindings\":[]}]");
            return out.items;
        },
        .module => {},
    }
    _ = try devEnsureLoaded(index);
    // Loading may have installed a bare reference node
    // (client-entry directive in a non-client bundle).
    if (nodes.items[index].kind != .module) return emitDevModule(index, id);
    try validateDevModule(index);
    const module = modulePtr(index).?;
    const tree = module.tree orelse
        return fail("dev module \"{s}\" has no tree", .{id});
    try expandDevPlaceholders(index, tree);

    // Tokenize internal import specifiers for host
    // finalization; externals keep their exact specifier.
    var imports: std.ArrayList(DevImport) = .empty;
    for (modulePtr(index).?.imports) |ref| {
        if (nodes.items[ref.target].kind == .external) continue;
        var exists = false;
        for (imports.items) |*entry| {
            if (entry.target == ref.target and entry.kind == ref.kind) {
                exists = true;
                if (entry.bindings.len == 0 and ref.bindings.len > 0) {
                    entry.bindings = ref.bindings;
                }
            }
        }
        if (exists) continue;
        try imports.append(alloc(), .{
            .token = try std.fmt.allocPrint(alloc(), "__JUNDLE_DEV_IMPORT_{d}__", .{imports.items.len}),
            .target = ref.target,
            .kind = ref.kind,
            .bindings = ref.bindings,
        });
    }
    for (bodyOf(tree)) |stmt| {
        const source_node: NodeIndex = switch (tree.data(stmt)) {
            .import_declaration => |decl| decl.source,
            .export_named_declaration => |decl| decl.source,
            .export_all_declaration => |decl| decl.source,
            else => continue,
        };
        if (source_node == .null) continue;
        if (tree.data(source_node) != .string_literal) continue;
        const value = nodeName(tree, source_node);
        if (std.mem.startsWith(u8, value, "__JUNDLE_DEV_IMPORT_")) continue;
        const target = node_by_key.get(value) orelse continue;
        if (nodes.items[target].kind == .external) continue;
        const token = try devImportFor(&imports, target, .static);
        try setStringLiteral(tree, source_node, token);
        // Internal dev imports are plain served modules:
        // build-time attributes (type: "url"/"assets"/"json"/"text",
        // env, bundle) must not reach the browser/runner,
        // which reject unknown module types.
        switch (tree.data(stmt)) {
            .import_declaration => |decl| {
                var updated = decl;
                updated.attributes = .empty;
                tree.setData(stmt, .{ .import_declaration = updated });
            },
            .export_named_declaration => |decl| {
                var updated = decl;
                updated.attributes = .empty;
                tree.setData(stmt, .{ .export_named_declaration = updated });
            },
            .export_all_declaration => |decl| {
                var updated = decl;
                updated.attributes = .empty;
                tree.setData(stmt, .{ .export_all_declaration = updated });
            },
            else => {},
        }
    }
    var specifier_it = modulePtr(index).?.specifier_nodes.iterator();
    while (specifier_it.next()) |entry| {
        const target = entry.value_ptr.*;
        if (nodes.items[target].kind == .external) continue;
        if (tree.data(entry.key_ptr.*) != .string_literal) continue;
        const value = nodeName(tree, entry.key_ptr.*);
        if (std.mem.startsWith(u8, value, "__JUNDLE_DEV_IMPORT_")) continue;
        const token = devImportFor(&imports, target, .dynamic) catch
            try devImportFor(&imports, target, .static);
        try setStringLiteral(tree, entry.key_ptr.*, token);
    }

    transforms.stripTypes(tree) catch |err| switch (err) {
        error.OutOfMemory => return oom(err),
        error.TransformFailed => {
            const diags = tree.diagnostics.items;
            if (diags.len > 0) {
                last_error = transforms.formatDiagnostic(
                    alloc(),
                    nodes.items[index].file,
                    modulePtr(index).?.source,
                    diags[diags.len - 1],
                ) catch "out of memory";
                return error.BuildFailed;
            }
            return oom(err);
        },
    };
    const result = generateCode(tree, .{
        .format = .pretty,
        .source_map = .{
            .file = id,
            .source_file_name = nodes.items[index].file,
            .sources_content = modulePtr(index).?.source,
        },
    }) catch |err| return oom(err);
    for (result.diagnostics) |diag| {
        if (diag.help) |help| {
            return failAt(
                nodes.items[index].file,
                modulePtr(index).?.source,
                diag.span,
                "Code generation failed: {s} ({s})",
                .{ diag.message, help },
            );
        }
        return failAt(
            nodes.items[index].file,
            modulePtr(index).?.source,
            diag.span,
            "Code generation failed: {s}",
            .{diag.message},
        );
    }
    var code = result.code;
    if (modulePtr(index).?.synthetic_type == .url) {
        code = try replaceUrlPlaceholders(code);
    }
    const map_json: ?[]const u8 = if (result.map) |map| blk: {
        const composed = try composePluginMaps(
            try mergedFromCodegen(map),
            modulePtr(index).?.source_maps,
        );
        break :blk try sourceMapJson(id, composed);
    } else null;

    var out: std.ArrayList(u8) = .empty;
    // Presize for code + map + imports: growth doubling in
    // the bump arena retains every intermediate buffer.
    out.ensureTotalCapacity(
        alloc(),
        code.len + (if (map_json) |map| map.len else 0) + imports.items.len * 256 + 1024,
    ) catch {};
    const writer = bufWriter(&out);
    try writer.writeAll("{\"id\":");
    try jsonEscape(writer, id);
    try writer.writeAll(",\"code\":");
    try jsonEscape(writer, code);
    if (map_json) |map| {
        try writer.writeAll(",\"map\":");
        try jsonEscape(writer, map);
    }
    try writer.writeAll(",\"imports\":[");
    for (imports.items, 0..) |entry, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"specifier\":");
        try jsonEscape(writer, nodes.items[entry.target].key);
        try writer.writeAll(",\"token\":");
        try jsonEscape(writer, entry.token);
        try writer.writeAll(",\"target\":");
        try jsonEscape(writer, nodes.items[entry.target].key);
        try writer.writeAll(",\"external\":false,\"kind\":");
        try jsonEscape(writer, @tagName(entry.kind));
        try writer.writeAll(",\"bindings\":[");
        for (entry.bindings, 0..) |binding, j| {
            if (j > 0) try writer.writeByte(',');
            try writer.writeAll("{\"imported\":");
            try jsonEscape(writer, binding.imported);
            try writer.writeAll(",\"local\":");
            try jsonEscape(writer, binding.local);
            try writer.print(",\"typeOnly\":{}}}", .{binding.type_only});
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("]");
    return out.items;
}

pub fn devModule(request: []const u8) BuildError![]const u8 {
    if (!dev_loaded) return fail("dev graph not loaded", .{});
    const id = if (std.mem.startsWith(u8, std.mem.trim(u8, request, " \t\r\n"), "{")) blk: {
        const parsed = std.json.parseFromSlice(Json, alloc(), request, .{}) catch
            return fail("invalid dev module request", .{});
        break :blk jsonString(jsonGet(parsed.value, "id")) orelse
            return fail("dev module request missing id", .{});
    } else request;
    const index = node_by_key.get(id) orelse
        return fail("unknown dev module \"{s}\"", .{id});
    // dev_emitted caches the emitted prefix (id/code/map/
    // imports); the graph delta is composed per request so
    // no module retains a graph copy.
    const prefix = if (dev_emitted.get(id)) |cached| cached else blk: {
        const emitted = try emitDevModule(index, id);
        try dev_emitted.put(try alloc().dupe(u8, id), emitted);
        dev_stat_emitted_bytes += emitted.len;
        break :blk emitted;
    };
    if (profile.enabled() and dev_emitted.count() % 100 == 0) {
        const s = bump.stats();
        std.debug.print(
            "jundle-devmem emitted_count={d} emitted_bytes={d} graph_calls={d} graph_bytes={d} nodes={d} bump_requested={d} bump_reserved={d}\n",
            .{
                dev_emitted.count(),
                dev_stat_emitted_bytes,
                dev_stat_graph_calls,
                dev_stat_graph_bytes,
                nodes.items.len,
                s.requested_bytes,
                s.reserved_bytes,
            },
        );
    }
    var out: std.ArrayList(u8) = .empty;
    out.ensureTotalCapacity(alloc(), prefix.len + 4096) catch {};
    const writer = bufWriter(&out);
    try writer.writeAll(prefix);
    try writer.writeAll(",\"graph\":");
    try writer.writeAll(try devGraphJson(false));
    try writer.writeByte('}');
    return out.items;
}

fn ensureCssClosure(index: usize, seen: *std.AutoHashMap(usize, void)) BuildError!void {
    if (seen.contains(index)) return;
    try seen.put(index, {});
    const target = followReference(index);
    _ = try devEnsureLoaded(target);
    const module = modulePtr(target) orelse
        return fail("\"{s}\" is not a CSS module", .{nodes.items[index].key});
    const css = module.css orelse
        return fail("\"{s}\" is not a CSS module", .{nodes.items[index].key});
    for (css.deps) |dep| {
        try ensureCssClosure(dep.target, seen);
    }
}

pub fn devCss(id: []const u8) BuildError![]const u8 {
    if (!dev_loaded) return fail("dev graph not loaded", .{});
    const index = node_by_key.get(id) orelse
        return fail("unknown dev module \"{s}\"", .{id});
    var seen = std.AutoHashMap(usize, void).init(alloc());
    try ensureCssClosure(index, &seen);
    const target = followReference(index);
    const module = modulePtr(target).?;
    const css = module.css.?;
    var external_imports: std.ArrayList([]const u8) = .empty;
    var asset_modules: std.ArrayList([]const u8) = .empty;
    const rendered = try renderCss(target, &external_imports, &asset_modules);
    var contents: std.ArrayList(u8) = .empty;
    const writer = bufWriter(&contents);
    for (external_imports.items) |statement| {
        try writer.writeAll(statement);
        try writer.writeByte('\n');
    }
    try writer.writeAll(rendered);
    var text: []const u8 = contents.items;
    const bundle = nodes.items[target].bundle orelse
        return fail("\"{s}\" is not a CSS module", .{id});
    if (config.bundles[bundle].minify) {
        text = css_mod.minifyCss(alloc(), text) catch |err| return oom(err);
    }
    // url() assets serve from the dev asset route.
    for (url_assets.items) |asset| {
        const needle = try std.fmt.allocPrint(alloc(), "./{s}", .{asset.file});
        if (std.mem.indexOf(u8, text, needle) == null) continue;
        const replacement = try std.fmt.allocPrint(
            alloc(),
            "/__jundle/asset/{s}",
            .{asset.source_path},
        );
        text = try std.mem.replaceOwned(u8, alloc(), text, needle, replacement);
    }
    css.asset_file = try std.fmt.allocPrint(
        alloc(),
        "{s}-{s}.css",
        .{ try replaceExt(nodes.items[target].file, ""), shortHash(text) },
    );
    css.asset_modules = asset_modules.items;
    markDevDirty(target);
    return text;
}

pub fn devAsset(file: []const u8) BuildError![]const u8 {
    if (!dev_loaded) return fail("dev graph not loaded", .{});
    for (url_assets.items) |asset| {
        if (std.mem.eql(u8, asset.source_path, file)) return asset.contents;
    }
    for (url_assets.items) |asset| {
        if (std.mem.eql(u8, asset.file, file)) return asset.contents;
    }
    for (css_asset_contents.items) |asset| {
        if (std.mem.eql(u8, asset.file, file)) return asset.contents;
    }
    return fail("unknown dev asset \"{s}\"", .{file});
}
