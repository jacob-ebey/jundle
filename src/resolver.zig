//! Native module resolver, replacing oxc-resolver via the host.
//!
//! Semantics match the previous host configuration
//! (`ResolverFactory({ conditionNames, moduleType: true,
//! tsconfig: "auto" })` with oxc defaults) unless noted:
//! - extensions default `[".js", ".json", ".node"]`, probed in
//!   order for extensionless (and extensioned) file requests;
//! - mainFields default `["main"]` (`module`/`browser` are only
//!   consulted when configured; a non-string field value such as a
//!   browser object map is skipped);
//! - directory requests resolve package.json mainFields, then
//!   `index` + extensions; a directory's `exports` field is not
//!   consulted for relative directory requests;
//! - package `exports`/`imports` follow the Node algorithm
//!   (condition objects in key order, `default` always matches,
//!   subpath patterns, arrays skipping null/invalid entries),
//!   except the resolved target then goes through file/directory
//!   probing (extensions, index), as enhanced-resolve did;
//! - symlinks are canonicalized (realpath) and the result is
//!   returned root-relative with `/` separators, `../` segments
//!   when the real path escapes the root;
//! - `NODE_PATH` directories are searched after the node_modules
//!   walk;
//! - tsconfig `paths`/`baseUrl` (host-read, extends chain) apply
//!   to bare specifiers before alias and node_modules, with
//!   TypeScript matching: exact pattern first, else the wildcard
//!   pattern with the longest prefix; substitutions are tried in
//!   order against baseUrl (or the tsconfig directory). A matched
//!   pattern whose files are all missing, and a baseUrl miss,
//!   fall through to alias/node_modules.
//!
//! Resolution is sequential (graph DFS), so caches need no locks.
//! Caches (stat, package.json, package scope, module type,
//! realpath, directory listings, and whole results keyed by
//! importer directory) assume the filesystem is static for the
//! duration of a build, as module identity already did.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;

pub const ModuleType = enum { module, commonjs, json, wasm, addon, text, external };

pub const Alias = struct {
    from: []const u8,
    /// null externalizes the request (kept as an external import).
    to: ?[]const u8,
};

/// One tsconfig `paths` entry: a pattern with at most one `*`,
/// and substitution templates (each at most one `*`) tried in
/// order, relative to `TsConfigPaths.base` unless absolute.
pub const PathMapping = struct {
    pattern: []const u8,
    substitutions: []const []const u8,
};

/// Effective tsconfig `paths`/`baseUrl` (host-read). `base` is
/// the absolute directory substitutions resolve against: baseUrl
/// when set, else the directory of the declaring tsconfig.
/// `base_url` additionally enables resolving bare specifiers
/// relative to `base` (TypeScript baseUrl lookup).
pub const TsConfigPaths = struct {
    base: []const u8,
    base_url: bool = false,
    patterns: []const PathMapping = &.{},
};

pub const Options = struct {
    conditions: []const []const u8,
    extensions: []const []const u8 = &.{ ".js", ".json", ".node" },
    main_fields: []const []const u8 = &.{"main"},
    alias: []const Alias = &.{},
};

pub const Result = struct {
    external: bool = false,
    /// Root-relative, `/`-separated module id (external: the request).
    id: []const u8,
    module_type: ModuleType,
};

pub const Error = error{ ResolveFailed, OutOfMemory };

/// One `exports`/`imports` pattern key (`*` or trailing `/`),
/// pre-filtered from the full object so a subpath lookup that
/// misses the exact key does not scan every key. Some packages
/// declare thousands of exact export keys (one per icon).
const SubpathPattern = struct {
    key: []const u8,
    value: Json,
};

const PackageJson = struct {
    dir: []const u8,
    value: Json,
    name: ?[]const u8,
    /// Classification of the `exports` object keys, computed on
    /// first use: scanning every key per resolution is quadratic
    /// for packages with thousands of export entries.
    exports_kind: enum { unknown, subpaths, conditions, mixed } = .unknown,
    exports_patterns: ?[]const SubpathPattern = null,
    imports_patterns: ?[]const SubpathPattern = null,
};

const StatKind = enum { file, directory, other, missing };

/// Cached directory listing (entry name -> kind), used to
/// canonicalize files without a realpath per file.
const DirListing = struct {
    entries: std.StringHashMap(std.Io.File.Kind),
};

pub const Resolver = struct {
    allocator: Allocator,
    root: []const u8,
    node_path: []const []const u8,
    tsconfig_paths: ?TsConfigPaths,
    /// Detail for the most recent ResolveFailed.
    diagnostic: []const u8 = "",
    pkg_cache: std.StringHashMap(?*PackageJson),
    pkg_error_cache: std.StringHashMap([]const u8),
    stat_cache: std.StringHashMap(StatKind),
    realpath_cache: std.StringHashMap([]const u8),
    result_cache: std.StringHashMap(Result),
    /// Nearest package.json at or above a directory.
    scope_cache: std.StringHashMap(?*PackageJson),
    /// Module type of a `.js`/`.jsx` file in a directory (nearest
    /// package.json `type`), by directory.
    type_cache: std.StringHashMap(ModuleType),
    /// Directory listings by canonical directory path.
    listing_cache: std.StringHashMap(?*DirListing),

    pub fn init(
        allocator: Allocator,
        root: []const u8,
        node_path: []const []const u8,
        tsconfig_paths: ?TsConfigPaths,
    ) Resolver {
        return .{
            .allocator = allocator,
            .root = root,
            .node_path = node_path,
            .tsconfig_paths = tsconfig_paths,
            .pkg_cache = std.StringHashMap(?*PackageJson).init(allocator),
            .pkg_error_cache = std.StringHashMap([]const u8).init(allocator),
            .stat_cache = std.StringHashMap(StatKind).init(allocator),
            .realpath_cache = std.StringHashMap([]const u8).init(allocator),
            .result_cache = std.StringHashMap(Result).init(allocator),
            .scope_cache = std.StringHashMap(?*PackageJson).init(allocator),
            .type_cache = std.StringHashMap(ModuleType).init(allocator),
            .listing_cache = std.StringHashMap(?*DirListing).init(allocator),
        };
    }

    fn alloc(self: *Resolver) Allocator {
        return self.allocator;
    }

    fn io() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }

    fn fail(self: *Resolver, comptime fmt: []const u8, args: anytype) Error {
        self.diagnostic = std.fmt.allocPrint(self.alloc(), fmt, args) catch "out of memory";
        return error.ResolveFailed;
    }

    // -----------------------------------------------------------------
    // Path helpers (internal paths are absolute, native separators)
    // -----------------------------------------------------------------

    fn isPathSep(c: u8) bool {
        return c == std.fs.path.sep or
            (std.fs.path.sep == '\\' and c == '/');
    }

    fn segmentEnd(path: []const u8, start: usize) usize {
        var i = start;
        while (i < path.len and !isPathSep(path[i])) i += 1;
        return i;
    }

    /// Lexical path join, equivalent to `std.fs.path.resolve` for
    /// the shapes resolution produces (a normalized base plus
    /// relative parts without `..`): one exact-size allocation
    /// instead of resolve's segment processing. Anything else
    /// (absolute or `..` parts, dot segments in the base, UNC or
    /// drive-relative forms) falls back to `path.resolve`.
    fn join(self: *Resolver, parts: []const []const u8) Error![]const u8 {
        if (try self.joinSimple(parts)) |joined| return joined;
        return std.fs.path.resolve(self.alloc(), parts) catch return error.OutOfMemory;
    }

    fn joinSimple(self: *Resolver, parts: []const []const u8) Error!?[]const u8 {
        if (parts.len == 0) return null;
        const base = parts[0];
        if (base.len == 0) return null;
        // The base must already be normalized: no `.`/`..`
        // segments and no empty segments except a leading root
        // separator and a trailing separator.
        {
            var pos: usize = 0;
            var first = true;
            while (true) {
                const end = segmentEnd(base, pos);
                const segment = base[pos..end];
                if (segment.len == 0) {
                    if (!first and end != base.len) return null;
                } else if (std.mem.eql(u8, segment, ".") or
                    std.mem.eql(u8, segment, ".."))
                {
                    return null;
                }
                first = false;
                if (end == base.len) break;
                pos = end + 1;
            }
        }
        // path.resolve canonicalizes a Windows drive to uppercase.
        if (std.fs.path.sep == '\\' and base.len >= 2 and base[1] == ':' and
            std.ascii.isLower(base[0]))
        {
            return null;
        }
        var base_len = base.len;
        while (base_len > 1 and isPathSep(base[base_len - 1])) base_len -= 1;

        var total = base_len;
        var kept: usize = 0;
        for (parts[1..]) |part| {
            if (part.len == 0 or isPathSep(part[0])) return null;
            var pos: usize = 0;
            while (true) {
                const end = segmentEnd(part, pos);
                const segment = part[pos..end];
                if (segment.len == 0 or std.mem.eql(u8, segment, ".")) {
                    // Dropped, as resolve drops them.
                } else if (std.mem.eql(u8, segment, "..")) {
                    return null;
                } else if (std.fs.path.sep == '\\' and segment.len >= 2 and
                    segment[1] == ':' and std.ascii.isAlphabetic(segment[0]))
                {
                    return null;
                } else {
                    total += 1 + segment.len;
                    kept += 1;
                }
                if (end == part.len) break;
                pos = end + 1;
            }
        }
        // With nothing appended, resolve also strips a trailing
        // separator (except drive/UNC roots); let it handle that.
        if (kept == 0 and base_len != base.len) return null;

        const out = try self.alloc().alloc(u8, total);
        @memcpy(out[0..base_len], base[0..base_len]);
        if (std.fs.path.sep == '\\') {
            std.mem.replaceScalar(u8, out[0..base_len], '/', '\\');
        }
        var at = base_len;
        for (parts[1..]) |part| {
            var pos: usize = 0;
            while (true) {
                const end = segmentEnd(part, pos);
                const segment = part[pos..end];
                if (segment.len > 0 and !std.mem.eql(u8, segment, ".")) {
                    if (at == 0 or out[at - 1] != std.fs.path.sep) {
                        out[at] = std.fs.path.sep;
                        at += 1;
                    }
                    @memcpy(out[at .. at + segment.len], segment);
                    at += segment.len;
                }
                if (end == part.len) break;
                pos = end + 1;
            }
        }
        return out[0..at];
    }

    /// Root-relative display path with `/` separators, for module
    /// ids and diagnostics. Segment-walk without allocating part
    /// lists; shapes it does not model (empty segments, mixed
    /// relative/absolute) use `relativeSlow`, the original
    /// algorithm.
    fn relative(self: *Resolver, absolute: []const u8) Error![]const u8 {
        // Different Windows drives cannot be relativized.
        if (self.root.len >= 2 and absolute.len >= 2 and
            self.root[1] == ':' and absolute[1] == ':' and
            std.ascii.toLower(self.root[0]) != std.ascii.toLower(absolute[0]))
        {
            return slashify(self.alloc(), absolute);
        }
        if (self.root.len == 0 or absolute.len == 0 or
            isPathSep(self.root[0]) != isPathSep(absolute[0]))
        {
            return self.relativeSlow(absolute);
        }
        var root = self.root;
        while (root.len > 1 and isPathSep(root[root.len - 1])) root = root[0 .. root.len - 1];
        var abs = absolute;
        while (abs.len > 1 and isPathSep(abs[abs.len - 1])) abs = abs[0 .. abs.len - 1];
        if (std.mem.eql(u8, root, abs)) return ".";
        if (hasDoubleSep(root) or hasDoubleSep(abs)) {
            return self.relativeSlow(absolute);
        }
        const r = if (isPathSep(root[0])) root[1..] else root;
        const a = if (isPathSep(abs[0])) abs[1..] else abs;
        var r_pos: usize = 0;
        var a_pos: usize = 0;
        var remaining_root: usize = 0;
        var rest: []const u8 = "";
        while (true) {
            if (r_pos >= r.len) {
                rest = a[a_pos..];
                break;
            }
            if (a_pos >= a.len) {
                remaining_root = countSegments(r[r_pos..]);
                break;
            }
            const r_end = segmentEnd(r, r_pos);
            const a_end = segmentEnd(a, a_pos);
            if (!std.mem.eql(u8, r[r_pos..r_end], a[a_pos..a_end])) {
                remaining_root = countSegments(r[r_pos..]);
                rest = a[a_pos..];
                break;
            }
            r_pos = if (r_end < r.len) r_end + 1 else r.len;
            a_pos = if (a_end < a.len) a_end + 1 else a.len;
        }
        if (remaining_root == 0) {
            if (rest.len == 0) return ".";
            if (std.fs.path.sep == '/' or
                std.mem.indexOfScalar(u8, rest, '\\') == null)
            {
                return rest;
            }
            return slashify(self.alloc(), rest);
        }
        const total = remaining_root * 3 + rest.len - @intFromBool(rest.len == 0);
        const out = try self.alloc().alloc(u8, total);
        var at: usize = 0;
        for (0..remaining_root) |_| {
            @memcpy(out[at .. at + 3], "../");
            at += 3;
        }
        @memcpy(out[at .. at + rest.len], rest);
        if (std.fs.path.sep == '\\') {
            std.mem.replaceScalar(u8, out[at .. at + rest.len], '\\', '/');
        }
        return out;
    }

    fn hasDoubleSep(path: []const u8) bool {
        if (path.len < 2) return false;
        for (path[0 .. path.len - 1], path[1..]) |c, next| {
            if (isPathSep(c) and isPathSep(next)) return true;
        }
        return false;
    }

    fn countSegments(path: []const u8) usize {
        var count: usize = 1;
        for (path) |c| {
            if (isPathSep(c)) count += 1;
        }
        return count;
    }

    fn relativeSlow(self: *Resolver, absolute: []const u8) Error![]const u8 {
        const sep = std.fs.path.sep;
        var root_parts: std.ArrayList([]const u8) = .empty;
        var abs_parts: std.ArrayList([]const u8) = .empty;
        var root_it = std.mem.splitScalar(u8, self.root, sep);
        while (root_it.next()) |part| {
            if (part.len > 0) try root_parts.append(self.alloc(), part);
        }
        var abs_it = std.mem.splitScalar(u8, absolute, sep);
        while (abs_it.next()) |part| {
            if (part.len > 0) try abs_parts.append(self.alloc(), part);
        }
        // Different Windows drives cannot be relativized.
        if (self.root.len >= 2 and absolute.len >= 2 and
            self.root[1] == ':' and absolute[1] == ':' and
            std.ascii.toLower(self.root[0]) != std.ascii.toLower(absolute[0]))
        {
            return slashify(self.alloc(), absolute);
        }
        var common: usize = 0;
        while (common < root_parts.items.len and common < abs_parts.items.len and
            std.mem.eql(u8, root_parts.items[common], abs_parts.items[common]))
        {
            common += 1;
        }
        var out: std.ArrayList(u8) = .empty;
        var i = common;
        while (i < root_parts.items.len) : (i += 1) {
            if (out.items.len > 0) try out.append(self.alloc(), '/');
            try out.appendSlice(self.alloc(), "..");
        }
        for (abs_parts.items[common..]) |part| {
            if (out.items.len > 0) try out.append(self.alloc(), '/');
            try out.appendSlice(self.alloc(), part);
        }
        if (out.items.len == 0) return ".";
        return out.items;
    }

    fn statKind(self: *Resolver, path: []const u8) StatKind {
        if (self.stat_cache.get(path)) |cached| return cached;
        const kind: StatKind = blk: {
            const stat = std.Io.Dir.cwd().statFile(io(), path, .{}) catch break :blk .missing;
            break :blk switch (stat.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            };
        };
        self.stat_cache.put(path, kind) catch {};
        return kind;
    }

    /// Canonical (symlink-resolved) form of an existing file
    /// path. A realpath per file is one of the resolver's hottest
    /// syscalls at 10k+ modules, so the common case composes the
    /// cached canonical directory with the file's on-disk name
    /// from a cached directory listing: identical to realpath
    /// when the final component is not a symlink, including its
    /// on-disk case on case-insensitive filesystems. Symlinks,
    /// unknown entry kinds, and names the listing cannot match
    /// (e.g. Unicode case folding) fall back to a full realpath.
    fn canonical(self: *Resolver, path: []const u8) Error![]const u8 {
        if (self.realpath_cache.get(path)) |cached| return cached;
        if (try self.canonicalViaDir(path)) |real| {
            self.realpath_cache.put(path, real) catch {};
            return real;
        }
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(io(), path, self.alloc()) catch
            return path;
        self.realpath_cache.put(path, real) catch {};
        return real;
    }

    fn canonicalViaDir(self: *Resolver, path: []const u8) Error!?[]const u8 {
        const dir = std.fs.path.dirname(path) orelse return null;
        const base = std.fs.path.basename(path);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or
            std.mem.eql(u8, base, ".."))
        {
            return null;
        }
        const real_dir = (try self.canonicalDir(dir)) orelse return null;
        const listing = self.dirListing(real_dir) orelse return null;
        var actual = base;
        var kind = listing.entries.get(base);
        if (kind == null) {
            var it = listing.entries.iterator();
            while (it.next()) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, base)) {
                    actual = entry.key_ptr.*;
                    kind = entry.value_ptr.*;
                    break;
                }
            }
            if (kind == null) return null;
        }
        if (kind.? == .sym_link or kind.? == .unknown) return null;
        if (real_dir.len > 0 and isPathSep(real_dir[real_dir.len - 1])) {
            return try std.fmt.allocPrint(self.alloc(), "{s}{s}", .{ real_dir, actual });
        }
        return try std.fmt.allocPrint(
            self.alloc(),
            "{s}{c}{s}",
            .{ real_dir, std.fs.path.sep, actual },
        );
    }

    fn canonicalDir(self: *Resolver, dir: []const u8) Error!?[]const u8 {
        if (self.realpath_cache.get(dir)) |cached| return cached;
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(io(), dir, self.alloc()) catch
            return null;
        self.realpath_cache.put(dir, real) catch {};
        return real;
    }

    fn dirListing(self: *Resolver, real_dir: []const u8) ?*DirListing {
        if (self.listing_cache.get(real_dir)) |cached| return cached;
        const listing = self.readDirListing(real_dir);
        self.listing_cache.put(real_dir, listing) catch {};
        return listing;
    }

    fn readDirListing(self: *Resolver, real_dir: []const u8) ?*DirListing {
        if (!std.fs.path.isAbsolute(real_dir)) return null;
        var dir = std.Io.Dir.openDirAbsolute(io(), real_dir, .{ .iterate = true }) catch
            return null;
        defer dir.close(io());
        const listing = self.alloc().create(DirListing) catch return null;
        listing.* = .{ .entries = std.StringHashMap(std.Io.File.Kind).init(self.alloc()) };
        var it = dir.iterate();
        while (true) {
            const entry = (it.next(io()) catch return null) orelse break;
            const name = self.alloc().dupe(u8, entry.name) catch return null;
            listing.entries.put(name, entry.kind) catch return null;
        }
        return listing;
    }

    // -----------------------------------------------------------------
    // package.json
    // -----------------------------------------------------------------

    /// Parsed package.json for `dir`, null when absent. Invalid JSON
    /// is a detailed ResolveFailed (matching oxc-resolver).
    fn packageJson(self: *Resolver, dir: []const u8) Error!?*PackageJson {
        if (self.pkg_cache.get(dir)) |cached| return cached;
        if (self.pkg_error_cache.get(dir)) |message| {
            self.diagnostic = message;
            return error.ResolveFailed;
        }
        const path = try self.join(&.{ dir, "package.json" });
        const text = std.Io.Dir.cwd().readFileAlloc(
            io(),
            path,
            self.alloc(),
            .limited(16 * 1024 * 1024),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.pkg_cache.put(dir, null) catch {};
                return null;
            },
        };
        const parsed = std.json.parseFromSlice(Json, self.alloc(), text, .{}) catch {
            const location = jsonErrorLocation(self.alloc(), text);
            const message = try std.fmt.allocPrint(
                self.alloc(),
                "invalid package.json at {s}{s}",
                .{ try self.relative(path), location },
            );
            self.pkg_error_cache.put(dir, message) catch {};
            self.diagnostic = message;
            return error.ResolveFailed;
        };
        const pkg = try self.alloc().create(PackageJson);
        pkg.* = .{
            .dir = dir,
            .value = parsed.value,
            .name = jsonString(jsonGet(parsed.value, "name")),
        };
        self.pkg_cache.put(dir, pkg) catch {};
        return pkg;
    }

    /// Nearest package.json at or above `dir` (the package scope),
    /// or null at the filesystem root. Cached per directory:
    /// every bare resolution asks for its importer's scope, and
    /// importers cluster in a few directories.
    fn packageScope(self: *Resolver, dir: []const u8) Error!?*PackageJson {
        if (self.scope_cache.get(dir)) |cached| return cached;
        const scope = if (try self.packageJson(dir)) |pkg|
            pkg
        else if (std.fs.path.dirname(dir)) |parent|
            try self.packageScope(parent)
        else
            null;
        self.scope_cache.put(dir, scope) catch {};
        return scope;
    }

    // -----------------------------------------------------------------
    // File / directory probing
    // -----------------------------------------------------------------

    /// Resolve `path` as a file (exact, then +extensions) or a
    /// directory (mainFields, then index). Returns the canonical
    /// absolute file path, or null.
    fn appendSuffix(self: *Resolver, path: []const u8, suffix: []const u8) Error![]const u8 {
        const out = try self.alloc().alloc(u8, path.len + suffix.len);
        @memcpy(out[0..path.len], path);
        @memcpy(out[path.len..], suffix);
        return out;
    }

    fn loadAsFileOrDir(
        self: *Resolver,
        options: Options,
        path: []const u8,
        depth: usize,
    ) Error!?[]const u8 {
        if (depth > 16) return null;
        const kind = self.statKind(path);
        if (kind == .file) return try self.canonical(path);
        for (options.extensions) |extension| {
            if (extension.len == 0) continue;
            const candidate = try self.appendSuffix(path, extension);
            if (self.statKind(candidate) == .file) return try self.canonical(candidate);
        }
        if (kind == .directory) {
            return self.loadAsDir(options, path, depth + 1);
        }
        return null;
    }

    fn loadAsDir(
        self: *Resolver,
        options: Options,
        dir: []const u8,
        depth: usize,
    ) Error!?[]const u8 {
        if (try self.packageJson(dir)) |pkg| {
            for (options.main_fields) |field| {
                const value = jsonString(jsonGet(pkg.value, field)) orelse continue;
                if (value.len == 0) continue;
                const candidate = try self.join(&.{ dir, value });
                if (try self.loadAsFileOrDir(options, candidate, depth + 1)) |found| {
                    return found;
                }
            }
        }
        const index = try self.join(&.{ dir, "index" });
        if (self.statKind(index) == .file) return try self.canonical(index);
        for (options.extensions) |extension| {
            if (extension.len == 0) continue;
            const candidate = try self.appendSuffix(index, extension);
            if (self.statKind(candidate) == .file) return try self.canonical(candidate);
        }
        return null;
    }

    // -----------------------------------------------------------------
    // exports / imports
    // -----------------------------------------------------------------

    const Target = union(enum) {
        /// Resolved target string (may still need file probing).
        path: []const u8,
        /// Explicitly blocked (null, or a matched condition whose
        /// target is blocked): do not try further conditions.
        blocked,
        /// No condition/key matched.
        no_match,
    };

    fn conditionMatches(options: Options, condition: []const u8) bool {
        if (std.mem.eql(u8, condition, "default")) return true;
        for (options.conditions) |candidate| {
            if (std.mem.eql(u8, candidate, condition)) return true;
        }
        return false;
    }

    /// Node PACKAGE_TARGET_RESOLVE for one exports/imports value.
    /// `capture` is the `*` substitution (or trailing-slash rest).
    fn resolveTarget(
        self: *Resolver,
        options: Options,
        value: Json,
        capture: ?[]const u8,
        allow_bare: bool,
    ) Error!Target {
        switch (value) {
            .string => |target| {
                var resolved = target;
                if (capture) |text| {
                    if (std.mem.indexOfScalar(u8, target, '*')) |star| {
                        resolved = try std.fmt.allocPrint(
                            self.alloc(),
                            "{s}{s}{s}",
                            .{ target[0..star], text, target[star + 1 ..] },
                        );
                    } else if (std.mem.endsWith(u8, target, "/")) {
                        resolved = try std.fmt.allocPrint(
                            self.alloc(),
                            "{s}{s}",
                            .{ target, text },
                        );
                    }
                }
                if (std.mem.startsWith(u8, resolved, "./") or
                    std.mem.startsWith(u8, resolved, "../") or
                    std.mem.startsWith(u8, resolved, "/"))
                {
                    // A capture must not escape the package.
                    if (capture) |text| {
                        var it = std.mem.splitScalar(u8, text, '/');
                        while (it.next()) |segment| {
                            if (std.mem.eql(u8, segment, "..")) return .blocked;
                        }
                    }
                    return .{ .path = resolved };
                }
                if (allow_bare and resolved.len > 0) return .{ .path = resolved };
                return .blocked;
            },
            .array => |items| {
                for (items.items) |item| {
                    const resolved = try self.resolveTarget(options, item, capture, allow_bare);
                    if (resolved == .path) return resolved;
                }
                return .blocked;
            },
            .object => |object| {
                var it = object.iterator();
                while (it.next()) |entry| {
                    if (!conditionMatches(options, entry.key_ptr.*)) continue;
                    const resolved = try self.resolveTarget(
                        options,
                        entry.value_ptr.*,
                        capture,
                        allow_bare,
                    );
                    if (resolved != .no_match) return resolved;
                }
                return .no_match;
            },
            .null => return .blocked,
            else => return .blocked,
        }
    }

    /// Match `subpath` ("." or "./...") against an exports/imports
    /// object: exact key, then best pattern (longest prefix, then
    /// longest key), including trailing-slash folder mappings.
    /// `patterns_cache` memoizes the object's pattern keys (in
    /// declaration order) so an exact-key miss does not scan
    /// every key of a package with thousands of exact exports.
    fn matchSubpath(
        self: *Resolver,
        options: Options,
        object: std.json.ObjectMap,
        subpath: []const u8,
        allow_bare: bool,
        patterns_cache: *?[]const SubpathPattern,
    ) Error!Target {
        if (object.get(subpath)) |value| {
            return self.resolveTarget(options, value, null, allow_bare);
        }
        const patterns = patterns_cache.* orelse blk: {
            var list: std.ArrayList(SubpathPattern) = .empty;
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (std.mem.indexOfScalar(u8, key, '*') != null or
                    std.mem.endsWith(u8, key, "/"))
                {
                    try list.append(self.alloc(), .{
                        .key = key,
                        .value = entry.value_ptr.*,
                    });
                }
            }
            patterns_cache.* = list.items;
            break :blk list.items;
        };
        var best: ?struct {
            value: Json,
            capture: []const u8,
            prefix_len: usize,
            key_len: usize,
        } = null;
        for (patterns) |pattern| {
            const key = pattern.key;
            var capture: ?[]const u8 = null;
            var prefix_len: usize = 0;
            if (std.mem.indexOfScalar(u8, key, '*')) |star| {
                const prefix = key[0..star];
                const suffix = key[star + 1 ..];
                if (subpath.len > prefix.len + suffix.len and
                    std.mem.startsWith(u8, subpath, prefix) and
                    std.mem.endsWith(u8, subpath, suffix))
                {
                    capture = subpath[prefix.len .. subpath.len - suffix.len];
                    prefix_len = prefix.len;
                }
            } else if (std.mem.endsWith(u8, key, "/") and
                subpath.len > key.len and
                std.mem.startsWith(u8, subpath, key))
            {
                capture = subpath[key.len..];
                prefix_len = key.len;
            }
            if (capture) |text| {
                if (best == null or prefix_len > best.?.prefix_len or
                    (prefix_len == best.?.prefix_len and key.len > best.?.key_len))
                {
                    best = .{
                        .value = pattern.value,
                        .capture = text,
                        .prefix_len = prefix_len,
                        .key_len = key.len,
                    };
                }
            }
        }
        if (best) |match| {
            return self.resolveTarget(options, match.value, match.capture, allow_bare);
        }
        return .no_match;
    }

    /// Resolve a package's `exports` for `subpath`. The target then
    /// goes through file/directory probing, as enhanced-resolve did.
    fn resolveExports(
        self: *Resolver,
        options: Options,
        pkg: *PackageJson,
        subpath: []const u8,
    ) Error![]const u8 {
        const exports = jsonGet(pkg.value, "exports").?;
        const target: Target = blk: {
            switch (exports) {
                .string, .array => {
                    if (!std.mem.eql(u8, subpath, ".")) break :blk .no_match;
                    break :blk try self.resolveTarget(options, exports, null, false);
                },
                .object => |object| {
                    if (pkg.exports_kind == .unknown) {
                        var has_dot_key = false;
                        var has_condition_key = false;
                        var it = object.iterator();
                        while (it.next()) |entry| {
                            if (std.mem.startsWith(u8, entry.key_ptr.*, ".")) {
                                has_dot_key = true;
                            } else {
                                has_condition_key = true;
                            }
                            if (has_dot_key and has_condition_key) break;
                        }
                        pkg.exports_kind = if (has_dot_key and has_condition_key)
                            .mixed
                        else if (has_condition_key)
                            .conditions
                        else
                            .subpaths;
                    }
                    if (pkg.exports_kind == .mixed) {
                        return self.fail(
                            "invalid \"exports\" in {s}: keys must be all subpaths or all conditions",
                            .{try self.relative(try self.join(&.{ pkg.dir, "package.json" }))},
                        );
                    }
                    if (pkg.exports_kind == .conditions) {
                        if (!std.mem.eql(u8, subpath, ".")) break :blk .no_match;
                        break :blk try self.resolveTarget(options, exports, null, false);
                    }
                    break :blk try self.matchSubpath(
                        options,
                        object,
                        subpath,
                        false,
                        &pkg.exports_patterns,
                    );
                },
                else => break :blk .no_match,
            }
        };
        switch (target) {
            .path => |path| {
                const candidate = try self.join(&.{ pkg.dir, path });
                if (try self.loadAsFileOrDir(options, candidate, 0)) |found| return found;
                return self.fail(
                    "\"{s}\" is exported as \"{s}\" from package \"{s}\", but that file does not exist",
                    .{ subpath, path, pkg.name orelse try self.relative(pkg.dir) },
                );
            },
            .blocked, .no_match => {
                var conditions: std.ArrayList(u8) = .empty;
                for (options.conditions, 0..) |condition, i| {
                    if (i > 0) try conditions.appendSlice(self.alloc(), ", ");
                    try conditions.appendSlice(self.alloc(), condition);
                }
                return self.fail(
                    "\"{s}\" is not exported from package \"{s}\" under conditions [{s}] (see \"exports\" in {s})",
                    .{
                        subpath,
                        pkg.name orelse try self.relative(pkg.dir),
                        conditions.items,
                        try self.relative(try self.join(&.{ pkg.dir, "package.json" })),
                    },
                );
            },
        }
    }

    /// Resolve a `#imports` specifier from the importer's package
    /// scope. Targets may be relative paths or bare specifiers.
    fn resolveImports(
        self: *Resolver,
        options: Options,
        spec: []const u8,
        importer_dir: []const u8,
        depth: usize,
    ) Error![]const u8 {
        const pkg = (try self.packageScope(importer_dir)) orelse
            return self.fail(
                "\"{s}\" is an \"imports\" specifier, but no package.json was found above the importer",
                .{spec},
            );
        const imports = jsonGet(pkg.value, "imports") orelse
            return self.fail(
                "\"{s}\" is not defined in \"imports\" of {s}",
                .{ spec, try self.relative(try self.join(&.{ pkg.dir, "package.json" })) },
            );
        if (imports != .object) {
            return self.fail(
                "\"imports\" in {s} must be an object",
                .{try self.relative(try self.join(&.{ pkg.dir, "package.json" }))},
            );
        }
        const target = try self.matchSubpath(
            options,
            imports.object,
            spec,
            true,
            &pkg.imports_patterns,
        );
        switch (target) {
            .path => |path| {
                if (std.mem.startsWith(u8, path, "./") or
                    std.mem.startsWith(u8, path, "../") or
                    std.mem.startsWith(u8, path, "/"))
                {
                    const candidate = try self.join(&.{ pkg.dir, path });
                    if (try self.loadAsFileOrDir(options, candidate, 0)) |found| return found;
                    return self.fail(
                        "\"{s}\" maps to \"{s}\" in \"imports\", but that file does not exist",
                        .{ spec, path },
                    );
                }
                // Bare target: resolve as a package from the scope.
                return self.resolveBare(options, path, pkg.dir, depth + 1);
            },
            .blocked, .no_match => return self.fail(
                "\"{s}\" is not defined in \"imports\" of {s} under the configured conditions",
                .{ spec, try self.relative(try self.join(&.{ pkg.dir, "package.json" })) },
            ),
        }
    }

    // -----------------------------------------------------------------
    // Bare specifiers
    // -----------------------------------------------------------------

    fn parsePackageName(spec: []const u8) struct { name: []const u8, subpath: []const u8 } {
        var rest = spec;
        var name_end: usize = spec.len;
        if (std.mem.startsWith(u8, spec, "@")) {
            if (std.mem.indexOfScalar(u8, spec, '/')) |first| {
                rest = spec[first + 1 ..];
                if (std.mem.indexOfScalar(u8, rest, '/')) |second| {
                    name_end = first + 1 + second;
                }
            }
        } else if (std.mem.indexOfScalar(u8, spec, '/')) |slash| {
            name_end = slash;
        }
        const name = spec[0..name_end];
        const subpath = if (name_end < spec.len)
            spec[name_end..] // "/sub/..."
        else
            "";
        return .{ .name = name, .subpath = subpath };
    }

    /// Resolve inside a candidate package directory (or file).
    /// Returns null when the candidate does not exist at all, so
    /// the node_modules walk can continue.
    fn resolvePackageCandidate(
        self: *Resolver,
        options: Options,
        candidate: []const u8,
        subpath: []const u8, // "" or "/sub/..."
    ) Error!?[]const u8 {
        if (self.statKind(candidate) != .directory) {
            // A file package (node_modules/filepkg.js) or absent.
            if (subpath.len == 0) {
                return self.loadAsFileOrDir(options, candidate, 0);
            }
            return null;
        }
        const pkg = try self.packageJson(candidate);
        if (pkg) |package| {
            if (jsonGet(package.value, "exports") != null) {
                const key = if (subpath.len == 0)
                    "."
                else
                    try std.fmt.allocPrint(self.alloc(), ".{s}", .{subpath});
                return try self.resolveExports(options, package, key);
            }
        }
        if (subpath.len == 0) {
            return self.loadAsDir(options, candidate, 0);
        }
        const target = try self.join(&.{ candidate, subpath[1..] });
        return self.loadAsFileOrDir(options, target, 0);
    }

    fn resolveBare(
        self: *Resolver,
        options: Options,
        spec: []const u8,
        importer_dir: []const u8,
        depth: usize,
    ) Error![]const u8 {
        if (depth > 16) {
            return self.fail("too many nested resolutions for \"{s}\"", .{spec});
        }
        const parsed = parsePackageName(spec);

        // Self-reference: the importer's own package by name,
        // when it declares exports.
        if (try self.packageScope(importer_dir)) |scope| {
            if (scope.name) |name| {
                if (std.mem.eql(u8, name, parsed.name) and
                    jsonGet(scope.value, "exports") != null)
                {
                    const key = if (parsed.subpath.len == 0)
                        "."
                    else
                        try std.fmt.allocPrint(self.alloc(), ".{s}", .{parsed.subpath});
                    return self.resolveExports(options, scope, key);
                }
            }
        }

        // node_modules walk.
        var dir = importer_dir;
        while (true) {
            if (!std.mem.eql(u8, std.fs.path.basename(dir), "node_modules")) {
                const candidate = try self.join(&.{ dir, "node_modules", parsed.name });
                if (try self.resolvePackageCandidate(options, candidate, parsed.subpath)) |found| {
                    return found;
                }
            }
            dir = std.fs.path.dirname(dir) orelse break;
        }

        // NODE_PATH directories.
        for (self.node_path) |entry| {
            if (entry.len == 0) continue;
            const base = if (std.fs.path.isAbsolute(entry))
                entry
            else
                try self.join(&.{ self.root, entry });
            const candidate = try self.join(&.{ base, parsed.name });
            if (try self.resolvePackageCandidate(options, candidate, parsed.subpath)) |found| {
                return found;
            }
        }

        return self.fail(
            "cannot find package \"{s}\" in node_modules above the importer",
            .{parsed.name},
        );
    }

    // -----------------------------------------------------------------
    // tsconfig paths / baseUrl
    // -----------------------------------------------------------------

    /// Try one mapping's substitutions in order; null when none
    /// of them is an existing file/directory.
    fn trySubstitutions(
        self: *Resolver,
        options: Options,
        paths: TsConfigPaths,
        mapping: PathMapping,
        capture: []const u8,
    ) Error!?[]const u8 {
        for (mapping.substitutions) |substitution| {
            var substituted = substitution;
            if (std.mem.indexOfScalar(u8, substitution, '*')) |star| {
                substituted = try std.fmt.allocPrint(
                    self.alloc(),
                    "{s}{s}{s}",
                    .{ substitution[0..star], capture, substitution[star + 1 ..] },
                );
            }
            const candidate = if (std.fs.path.isAbsolute(substituted) or
                isWindowsPath(substituted))
                try self.join(&.{substituted})
            else
                try self.join(&.{ paths.base, substituted });
            if (try self.loadAsFileOrDir(options, candidate, 0)) |found| {
                return found;
            }
        }
        return null;
    }

    /// TypeScript `paths` matching for a bare specifier: an exact
    /// pattern wins; otherwise the wildcard pattern with the
    /// longest prefix (first declared on a tie). Only the matched
    /// pattern's substitutions are tried. Then, when baseUrl is
    /// set, the specifier itself is tried relative to baseUrl.
    /// Null means fall through to alias/node_modules.
    fn resolveTsConfigPaths(
        self: *Resolver,
        options: Options,
        request: []const u8,
    ) Error!?[]const u8 {
        const paths = self.tsconfig_paths orelse return null;

        var matched: ?struct { mapping: PathMapping, capture: []const u8 } = null;
        var best_prefix_len: usize = 0;
        for (paths.patterns) |mapping| {
            if (std.mem.indexOfScalar(u8, mapping.pattern, '*')) |star| {
                const prefix = mapping.pattern[0..star];
                const suffix = mapping.pattern[star + 1 ..];
                if (request.len >= prefix.len + suffix.len and
                    std.mem.startsWith(u8, request, prefix) and
                    std.mem.endsWith(u8, request, suffix) and
                    (matched == null or prefix.len > best_prefix_len))
                {
                    matched = .{
                        .mapping = mapping,
                        .capture = request[prefix.len .. request.len - suffix.len],
                    };
                    best_prefix_len = prefix.len;
                }
            } else if (std.mem.eql(u8, mapping.pattern, request)) {
                // Exact match beats any wildcard, wherever declared.
                matched = .{ .mapping = mapping, .capture = "" };
                break;
            }
        }
        if (matched) |match| {
            if (try self.trySubstitutions(options, paths, match.mapping, match.capture)) |found| {
                return found;
            }
        }
        if (paths.base_url) {
            const candidate = try self.join(&.{ paths.base, request });
            if (try self.loadAsFileOrDir(options, candidate, 0)) |found| {
                return found;
            }
        }
        return null;
    }

    // -----------------------------------------------------------------
    // Module type
    // -----------------------------------------------------------------

    fn moduleType(self: *Resolver, absolute: []const u8) Error!ModuleType {
        if (std.mem.endsWith(u8, absolute, ".cjs") or
            std.mem.endsWith(u8, absolute, ".cts")) return .commonjs;
        if (std.mem.endsWith(u8, absolute, ".mjs") or
            std.mem.endsWith(u8, absolute, ".mts")) return .module;
        if (std.mem.endsWith(u8, absolute, ".json")) return .json;
        if (std.mem.endsWith(u8, absolute, ".wasm")) return .wasm;
        if (std.mem.endsWith(u8, absolute, ".node")) return .addon;
        if (std.mem.endsWith(u8, absolute, ".js") or
            std.mem.endsWith(u8, absolute, ".jsx"))
        {
            const dir = std.fs.path.dirname(absolute) orelse return .commonjs;
            return self.jsModuleType(dir);
        }
        return .module;
    }

    /// Nearest package.json "type" for a `.js`/`.jsx` file in
    /// `dir`; an unparseable package.json is skipped (host
    /// detectModuleType did the same), absent means commonjs.
    /// Cached per directory.
    fn jsModuleType(self: *Resolver, dir: []const u8) Error!ModuleType {
        if (self.type_cache.get(dir)) |cached| return cached;
        const pkg = self.packageJson(dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ResolveFailed => null,
        };
        const result: ModuleType = if (pkg) |package| blk: {
            const type_value = jsonString(jsonGet(package.value, "type"));
            break :blk if (type_value != null and
                std.mem.eql(u8, type_value.?, "module"))
                .module
            else
                .commonjs;
        } else if (std.fs.path.dirname(dir)) |parent|
            try self.jsModuleType(parent)
        else
            .commonjs;
        self.type_cache.put(dir, result) catch {};
        return result;
    }

    // -----------------------------------------------------------------
    // Entry point
    // -----------------------------------------------------------------

    fn importerDir(self: *Resolver, importer: []const u8) Error![]const u8 {
        if (importer.len == 0 or importer[0] == 0) return self.root;
        // Virtual/scheme importer ids have no directory.
        if (std.mem.indexOf(u8, importer, "://") != null) return self.root;
        if (std.fs.path.isAbsolute(importer)) {
            return std.fs.path.dirname(importer) orelse self.root;
        }
        // Root-relative importer: dirname(join(root, importer))
        // is join(root, dirname(importer)), except when the final
        // segment is `.`/`..` (not a file id) or a drive-relative
        // form, where the original computation is kept.
        const base = std.fs.path.basename(importer);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or
            std.mem.eql(u8, base, "..") or
            (importer.len >= 2 and importer[1] == ':'))
        {
            const absolute = try self.join(&.{ self.root, importer });
            return std.fs.path.dirname(absolute) orelse self.root;
        }
        const dir = std.fs.path.dirname(importer) orelse return self.root;
        return self.join(&.{ self.root, dir });
    }

    pub fn resolve(
        self: *Resolver,
        options: Options,
        spec: []const u8,
        importer: []const u8,
    ) Error!Result {
        // The result depends on the importer only through its
        // directory (relative requests, package scope, and the
        // node_modules walk all start there), so the cache is
        // keyed by directory: importers cluster in a few
        // directories even when every file imports `react`.
        // Failures are not cached, so diagnostics still name the
        // exact importer (the caller formats them).
        const importer_dir = try self.importerDir(importer);
        // Cache key covers everything that can change the result.
        var key: std.ArrayList(u8) = .empty;
        var key_len = spec.len + 1 + importer_dir.len + 3;
        for (options.conditions) |condition| key_len += 1 + condition.len;
        for (options.extensions) |extension| key_len += 1 + extension.len;
        for (options.main_fields) |field| key_len += 1 + field.len;
        for (options.alias) |alias| {
            key_len += 1 + alias.from.len + 1 +
                (if (alias.to) |to| to.len else "\x00external".len);
        }
        try key.ensureTotalCapacity(self.alloc(), key_len);
        try key.appendSlice(self.alloc(), spec);
        try key.append(self.alloc(), 0);
        try key.appendSlice(self.alloc(), importer_dir);
        for (options.conditions) |condition| {
            try key.append(self.alloc(), 0);
            try key.appendSlice(self.alloc(), condition);
        }
        try key.append(self.alloc(), 1);
        for (options.extensions) |extension| {
            try key.append(self.alloc(), 0);
            try key.appendSlice(self.alloc(), extension);
        }
        try key.append(self.alloc(), 1);
        for (options.main_fields) |field| {
            try key.append(self.alloc(), 0);
            try key.appendSlice(self.alloc(), field);
        }
        try key.append(self.alloc(), 1);
        for (options.alias) |alias| {
            try key.append(self.alloc(), 0);
            try key.appendSlice(self.alloc(), alias.from);
            try key.append(self.alloc(), '=');
            try key.appendSlice(self.alloc(), alias.to orelse "\x00external");
        }
        if (self.result_cache.get(key.items)) |cached| return cached;
        const result = try self.resolveUncached(options, spec, importer_dir, 0);
        self.result_cache.put(key.items, result) catch {};
        return result;
    }

    fn resolveUncached(
        self: *Resolver,
        options: Options,
        spec: []const u8,
        importer_dir: []const u8,
        depth: usize,
    ) Error!Result {
        if (depth > 16) {
            return self.fail("too many alias/imports redirects for \"{s}\"", .{spec});
        }
        // Query suffix is preserved in the module id, as
        // enhanced-resolve preserved it in the resolved path.
        var request = spec;
        var suffix: []const u8 = "";
        if (std.mem.indexOfScalar(u8, spec, '?')) |question| {
            request = spec[0..question];
            suffix = spec[question..];
        }

        // tsconfig paths/baseUrl: bare specifiers only, before
        // alias and node_modules (TypeScript semantics). A miss
        // falls through.
        if (isBareSpecifier(request)) {
            if (try self.resolveTsConfigPaths(options, request)) |found| {
                return self.finish(found, suffix);
            }
        }

        // Alias: exact (`$`-suffixed key) or prefix at a `/`
        // boundary. A relative target resolves against the root;
        // a bare target re-resolves as a bare specifier.
        for (options.alias) |alias| {
            const exact = std.mem.endsWith(u8, alias.from, "$");
            const from = if (exact) alias.from[0 .. alias.from.len - 1] else alias.from;
            const matched = if (exact)
                std.mem.eql(u8, request, from)
            else
                std.mem.eql(u8, request, from) or
                    (request.len > from.len and
                        std.mem.startsWith(u8, request, from) and
                        request[from.len] == '/');
            if (!matched) continue;
            const to = alias.to orelse
                return .{ .external = true, .id = spec, .module_type = .external };
            const rewritten = try std.fmt.allocPrint(
                self.alloc(),
                "{s}{s}",
                .{ to, request[from.len..] },
            );
            if (std.mem.startsWith(u8, rewritten, "./") or
                std.mem.startsWith(u8, rewritten, "../"))
            {
                const candidate = try self.join(&.{ self.root, rewritten });
                if (try self.loadAsFileOrDir(options, candidate, 0)) |found| {
                    return self.finish(found, suffix);
                }
                return self.fail(
                    "alias \"{s}\" maps to \"{s}\", but that file does not exist",
                    .{ alias.from, rewritten },
                );
            }
            return self.resolveUncached(
                options,
                try std.fmt.allocPrint(self.alloc(), "{s}{s}", .{ rewritten, suffix }),
                importer_dir,
                depth + 1,
            );
        }

        const absolute: []const u8 = blk: {
            if (std.mem.startsWith(u8, request, "#")) {
                break :blk try self.resolveImports(options, request, importer_dir, depth);
            }
            if (std.mem.startsWith(u8, request, "./") or
                std.mem.startsWith(u8, request, "../") or
                std.mem.eql(u8, request, ".") or
                std.mem.eql(u8, request, ".."))
            {
                const candidate = try self.join(&.{ importer_dir, request });
                if (try self.loadAsFileOrDir(options, candidate, 0)) |found| {
                    break :blk found;
                }
                return self.fail(
                    "no such file or directory: {s}",
                    .{try self.relative(candidate)},
                );
            }
            if (std.mem.startsWith(u8, request, "file://")) {
                const path = try fileUrlPath(self.alloc(), request);
                if (try self.loadAsFileOrDir(options, path, 0)) |found| {
                    break :blk found;
                }
                return self.fail("no such file or directory: {s}", .{try self.relative(path)});
            }
            if (std.fs.path.isAbsolute(request) or isWindowsPath(request)) {
                const candidate = try self.join(&.{request});
                if (try self.loadAsFileOrDir(options, candidate, 0)) |found| {
                    break :blk found;
                }
                return self.fail(
                    "no such file or directory: {s}",
                    .{try self.relative(candidate)},
                );
            }
            break :blk try self.resolveBare(options, request, importer_dir, depth);
        };
        return self.finish(absolute, suffix);
    }

    fn finish(self: *Resolver, absolute: []const u8, suffix: []const u8) Error!Result {
        const id = try self.relative(absolute);
        return .{
            .id = if (suffix.len == 0)
                id
            else
                try std.fmt.allocPrint(self.alloc(), "{s}{s}", .{ id, suffix }),
            .module_type = try self.moduleType(absolute),
        };
    }
};

fn slashify(allocator: Allocator, path: []const u8) Error![]const u8 {
    const copy = try allocator.dupe(u8, path);
    std.mem.replaceScalar(u8, copy, '\\', '/');
    return copy;
}

/// A specifier tsconfig paths/baseUrl apply to: not relative,
/// absolute, `#imports`, or a URL.
fn isBareSpecifier(request: []const u8) bool {
    if (request.len == 0) return false;
    if (std.mem.startsWith(u8, request, "./") or
        std.mem.startsWith(u8, request, "../") or
        std.mem.eql(u8, request, ".") or
        std.mem.eql(u8, request, "..") or
        std.mem.startsWith(u8, request, "#") or
        std.mem.startsWith(u8, request, "/") or
        std.mem.indexOf(u8, request, "://") != null or
        isWindowsPath(request))
    {
        return false;
    }
    return true;
}

fn isWindowsPath(path: []const u8) bool {
    return path.len >= 3 and std.ascii.isAlphabetic(path[0]) and
        path[1] == ':' and (path[2] == '/' or path[2] == '\\');
}

fn fileUrlPath(allocator: Allocator, url: []const u8) Error![]const u8 {
    var rest = url["file://".len..];
    // file://host/path: only localhost/empty host is a local path.
    if (!std.mem.startsWith(u8, rest, "/")) {
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            const host = rest[0..slash];
            if (host.len > 0 and !std.mem.eql(u8, host, "localhost")) {
                return std.fmt.allocPrint(allocator, "//{s}", .{rest});
            }
            rest = rest[slash..];
        }
    }
    // Percent-decode.
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            if (std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16)) |byte| {
                try out.append(allocator, byte);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(allocator, rest[i]);
    }
    // file:///C:/... -> C:/...
    if (out.items.len >= 3 and out.items[0] == '/' and isWindowsPath(out.items[1..])) {
        return out.items[1..];
    }
    return out.items;
}

fn jsonGet(value: Json, key: []const u8) ?Json {
    if (value != .object) return null;
    return value.object.get(key);
}

fn jsonString(value: ?Json) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

/// ":line:column" suffix for a JSON syntax error, by rescanning.
fn jsonErrorLocation(allocator: Allocator, text: []const u8) []const u8 {
    var scanner = std.json.Scanner.initCompleteInput(allocator, text);
    defer scanner.deinit();
    var diagnostics = std.json.Diagnostics{};
    scanner.enableDiagnostics(&diagnostics);
    while (true) {
        const token = scanner.next() catch {
            return std.fmt.allocPrint(
                allocator,
                ":{d}:{d}: invalid JSON",
                .{ diagnostics.getLine(), diagnostics.getColumn() },
            ) catch ": invalid JSON";
        };
        if (token == .end_of_document) break;
    }
    return ": invalid JSON";
}
