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
//! `resolve` is safe to call concurrently from multiple
//! threads: each cache has its own spinlock (see spin.zig;
//! contended `std.Io.Mutex` acquisitions were a futex
//! wait/wake pair per cache operation), held only for map
//! get/put (never across filesystem work or recursive
//! resolution), so duplicate concurrent computation is
//! possible and the first insert wins where identity matters
//! (package.json and directory-listing pointers, walk
//! candidate lists). All allocations (cache-map buckets,
//! keys, values) come from the resolver's allocator, the
//! thread-safe build bump arena. The failure diagnostic is
//! threadlocal.
//! Caches (stat, package.json, package scope, module type,
//! realpath, directory listings, node_modules walk candidates,
//! proven-absent directories, interned importer directories,
//! and whole results keyed by importer directory) assume the
//! filesystem is static for the duration of a build, as module
//! identity already did. Directory listings prove a file's
//! kind and canonical path without per-file stat/realpath
//! syscalls; a listing miss proves nothing and falls back to
//! stat, preserving case-insensitive-filesystem semantics.
//! package.json files are extracted by a validating scanner
//! that indexes `exports`/`imports` entries as raw text
//! (parsed on use), falling back to a full std.json parse on
//! anything it does not handle exactly.

const std = @import("std");
const spin = @import("spin.zig");
const host_mod = @import("host.zig");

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

const file_scope = @This();

/// Detail for the most recent ResolveFailed on this thread.
pub threadlocal var diagnostic_tls: []const u8 = "";

pub fn diagnosticText() []const u8 {
    return diagnostic_tls;
}

/// One `exports`/`imports` pattern key (`*` or trailing `/`),
/// pre-filtered from the full object so a subpath lookup that
/// misses the exact key does not scan every key. Some packages
/// declare thousands of exact export keys (one per icon).
/// Two-part lookup key for a subpath index, hashed as the
/// concatenation so `getAdapted` finds entries without
/// allocating the joined key string per resolution.
const AdaptedKey = struct {
    prefix: []const u8,
    rest: []const u8,
};

const AdaptedKeyContext = struct {
    pub fn hash(_: AdaptedKeyContext, key: AdaptedKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(key.prefix);
        hasher.update(key.rest);
        return hasher.final();
    }

    pub fn eql(_: AdaptedKeyContext, key: AdaptedKey, stored: []const u8) bool {
        return stored.len == key.prefix.len + key.rest.len and
            std.mem.startsWith(u8, stored, key.prefix) and
            std.mem.eql(u8, stored[key.prefix.len..], key.rest);
    }
};

const SubpathPattern = struct {
    key: []const u8,
    entry: usize,
};

/// One `exports`/`imports` object entry. The value is kept as
/// raw JSON text (from the package.json scanner) and parsed
/// on first use, so a package with tens of thousands of export
/// entries pays to parse only the entries actually resolved.
const SubpathEntry = struct {
    key: []const u8,
    raw: ?[]const u8 = null,
    parsed: ?Json = null,
};

const SubpathIndex = struct {
    entries: []SubpathEntry,
    by_key: std.StringHashMap(usize),
    patterns: ?[]const SubpathPattern = null,
    /// The whole object as a Json value, reconstructed on
    /// demand for condition-object `exports`.
    as_object: ?Json = null,
    /// Guards the lazy `patterns`/`as_object` and each
    /// entry's lazy `parsed`; `entries`/`by_key` are
    /// immutable once the index is published via a cache.
    mutex: spin.RwMutex = .init,
};

const ExportsField = union(enum) {
    /// Non-object `exports` value (string/array/other), parsed.
    value: Json,
    /// Non-object `exports` raw text, parsed on first use.
    raw: []const u8,
    object: *SubpathIndex,
};

const ImportsField = union(enum) {
    non_object,
    object: *SubpathIndex,
};

const StringField = struct {
    key: []const u8,
    value: []const u8,
};

/// The parts of a package.json resolution consults, extracted
/// by a validating scanner (see `scanPackageJson`) instead of
/// building a full Json value tree: a 2.9MB icon package.json
/// with ~25k export entries cost ~30ms to parse into Values,
/// almost all of it entries never resolved.
const PackageJson = struct {
    dir: []const u8,
    name: ?[]const u8,
    /// Top-level string-valued fields; non-string values are
    /// absent, matching the previous
    /// `jsonString(jsonGet(value, field))` call sites
    /// (mainFields, `type`, `name`).
    string_fields: []const StringField,
    exports: ?ExportsField,
    imports: ?ImportsField,
    /// Classification of the `exports` object keys, computed
    /// while indexing: scanning every key per resolution is
    /// quadratic for packages with thousands of entries.
    exports_kind: enum { unknown, subpaths, conditions, mixed } = .unknown,
    /// Guards `exports_value`, the lazy parse of a raw
    /// non-object `exports`; every other field is immutable
    /// once the package.json is published through a cache.
    exports_mutex: spin.RwMutex = .init,
    exports_value: ?Json = null,

    fn stringField(self: *PackageJson, field: []const u8) ?[]const u8 {
        for (self.string_fields) |entry| {
            if (std.mem.eql(u8, entry.key, field)) return entry.value;
        }
        return null;
    }
};

const StatKind = enum { file, directory, other, missing };

/// Cached directory listing (entry name -> kind), used to
/// canonicalize files without a realpath per file.
const DirListing = struct {
    entries: std.StringHashMap(std.Io.File.Kind),
};

/// Result-cache key: the importer directory (interned, see
/// `importerDir`), the specifier, and an options fingerprint id
/// (see `optionsId`). A struct key hashes the two strings in
/// place; the previous concatenated-string key allocated and
/// copied ~200 bytes on every resolve, hit or miss.
const ResultKey = struct {
    options_id: u32,
    dir: []const u8,
    spec: []const u8,
};

const ResultKeyContext = struct {
    pub fn hash(_: ResultKeyContext, key: ResultKey) u64 {
        var hasher = std.hash.Wyhash.init(key.options_id);
        hasher.update(key.dir);
        hasher.update(&.{0});
        hasher.update(key.spec);
        return hasher.final();
    }

    pub fn eql(_: ResultKeyContext, a: ResultKey, b: ResultKey) bool {
        return a.options_id == b.options_id and
            std.mem.eql(u8, a.dir, b.dir) and
            std.mem.eql(u8, a.spec, b.spec);
    }
};

/// Owned copy of one distinct `Options` value, for fingerprint
/// comparison. Distinct option sets per build are few (one per
/// bundle/environment resolution), so a linear scan is fine.
const OptionsKey = struct {
    conditions: []const []const u8,
    extensions: []const []const u8,
    main_fields: []const []const u8,
    alias: []const Alias,
};

/// One node_modules/NODE_PATH candidate for a package name,
/// with its stat kind and (once read) package.json cached.
/// The candidate list for an (importer directory, package
/// name) pair is built once; bare specifiers from a directory
/// usually repeat the same few package names (every component
/// importing `react`, thousands importing one icon package),
/// so the walk's joins and stat lookups are paid once per
/// directory instead of once per specifier.
const PackageCandidate = struct {
    path: []const u8,
    kind: StatKind,
    pkg: ?*PackageJson = null,
    pkg_known: bool = false,
    /// Guards `pkg`/`pkg_known`; candidates are shared by
    /// every thread resolving through the walk cache.
    mutex: spin.RwMutex = .init,
};

const WalkKey = struct {
    dir: []const u8,
    name: []const u8,
};

const WalkKeyContext = struct {
    pub fn hash(_: WalkKeyContext, key: WalkKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(key.dir);
        hasher.update(&.{0});
        hasher.update(key.name);
        return hasher.final();
    }

    pub fn eql(_: WalkKeyContext, a: WalkKey, b: WalkKey) bool {
        return std.mem.eql(u8, a.dir, b.dir) and
            std.mem.eql(u8, a.name, b.name);
    }
};

pub const Resolver = struct {
    pub threadlocal var diagnostic_tls: []const u8 = "";

    pub fn diagnosticText() []const u8 {
        return Resolver.diagnostic_tls;
    }

    allocator: Allocator,
    root: []const u8,
    node_path: []const []const u8,
    tsconfig_paths: ?TsConfigPaths,
    pkg_cache: std.StringHashMap(?*PackageJson),
    pkg_error_cache: std.StringHashMap([]const u8),
    stat_cache: std.StringHashMap(StatKind),
    realpath_cache: std.StringHashMap([]const u8),
    /// Directories proven (by a parent listing) not to be a
    /// directory under that exact name, or whose realpath
    /// failed: `canonicalDirFast` returns null for them without
    /// another syscall, and callers fall back to stat/realpath
    /// of the full path, so exactness is preserved.
    missing_dir_cache: std.StringHashMap(void),
    result_cache: std.HashMap(
        ResultKey,
        Result,
        ResultKeyContext,
        std.hash_map.default_max_load_percentage,
    ),
    /// Distinct options values seen, by fingerprint id.
    options_keys: std.ArrayList(OptionsKey),
    /// Node_modules walk candidates by (importer directory,
    /// package name).
    walk_cache: std.HashMap(
        WalkKey,
        []PackageCandidate,
        WalkKeyContext,
        std.hash_map.default_max_load_percentage,
    ),
    /// Importer directory interning: relative (or absolute)
    /// directory string -> absolute directory string. Importers
    /// cluster in few directories; interning avoids a join
    /// allocation per resolve and gives result-cache keys a
    /// stable owned directory string.
    dir_intern: std.StringHashMap([]const u8),
    /// Nearest package.json at or above a directory.
    scope_cache: std.StringHashMap(?*PackageJson),
    /// Module type of a `.js`/`.jsx` file in a directory (nearest
    /// package.json `type`), by directory.
    type_cache: std.StringHashMap(ModuleType),
    /// Directory listings by canonical directory path.
    listing_cache: std.StringHashMap(?*DirListing),
    // Per-cache mutexes, held only for map get/put, never
    // across filesystem work or recursive resolution.
    /// Guards `pkg_cache` and `pkg_error_cache` together.
    pkg_mutex: spin.RwMutex = .init,
    stat_mutex: spin.RwMutex = .init,
    realpath_mutex: spin.RwMutex = .init,
    missing_dir_mutex: spin.RwMutex = .init,
    result_mutex: spin.RwMutex = .init,
    options_mutex: spin.RwMutex = .init,
    walk_mutex: spin.RwMutex = .init,
    dir_intern_mutex: spin.RwMutex = .init,
    scope_mutex: spin.RwMutex = .init,
    type_mutex: spin.RwMutex = .init,
    listing_mutex: spin.RwMutex = .init,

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
            .missing_dir_cache = std.StringHashMap(void).init(allocator),
            .result_cache = std.HashMap(
                ResultKey,
                Result,
                ResultKeyContext,
                std.hash_map.default_max_load_percentage,
            ).init(allocator),
            .options_keys = .empty,
            .walk_cache = std.HashMap(
                WalkKey,
                []PackageCandidate,
                WalkKeyContext,
                std.hash_map.default_max_load_percentage,
            ).init(allocator),
            .dir_intern = std.StringHashMap([]const u8).init(allocator),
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

    fn lock(mutex: *spin.RwMutex) void {
        mutex.lock();
    }

    fn unlock(mutex: *spin.RwMutex) void {
        mutex.unlock();
    }

    /// Map get under the cache's mutex. The lock is released
    /// before any computation the caller does on a miss.
    fn cacheGet(
        mutex: *spin.RwMutex,
        map: anytype,
        key: anytype,
    ) @TypeOf(map.get(key)) {
        mutex.lockRead();
        defer mutex.unlockRead();
        return map.get(key);
    }

    fn cacheContains(
        mutex: *spin.RwMutex,
        map: anytype,
        key: anytype,
    ) bool {
        mutex.lockRead();
        defer mutex.unlockRead();
        return map.contains(key);
    }

    /// Map insert under the cache's mutex, first insert
    /// wins: returns the stored value, which is an existing
    /// one when a concurrent computation won the race (so
    /// pointer identity stays stable), or `value` uncached
    /// when the insert runs out of memory.
    fn cachePutFirst(
        mutex: *spin.RwMutex,
        map: anytype,
        key: anytype,
        value: anytype,
    ) @TypeOf(value) {
        lock(mutex);
        defer unlock(mutex);
        const entry = map.getOrPut(key) catch return value;
        if (!entry.found_existing) entry.value_ptr.* = value;
        return entry.value_ptr.*;
    }

    fn setDiagnostic(message: []const u8) void {
        Resolver.diagnostic_tls = message;
        file_scope.diagnostic_tls = message;
    }

    fn fail(self: *Resolver, comptime fmt: []const u8, args: anytype) Error {
        setDiagnostic(std.fmt.allocPrint(self.alloc(), fmt, args) catch "out of memory");
        return error.ResolveFailed;
    }

    /// Exact-size concatenation, replacing `allocPrint` format
    /// parsing on hot paths.
    fn concat(self: *Resolver, parts: []const []const u8) error{OutOfMemory}![]const u8 {
        var total: usize = 0;
        for (parts) |part| total += part.len;
        const out = try self.alloc().alloc(u8, total);
        var at: usize = 0;
        for (parts) |part| {
            @memcpy(out[at .. at + part.len], part);
            at += part.len;
        }
        return out;
    }

    /// Fingerprint id for an options value, by content. The
    /// stored copy owns its strings, so caller mutation of the
    /// original slices is detected as a different options value.
    fn optionsId(self: *Resolver, options: Options) Error!u32 {
        {
            self.options_mutex.lockRead();
            defer self.options_mutex.unlockRead();
            for (self.options_keys.items, 0..) |stored, i| {
                if (optionsEql(stored, options)) return @intCast(i);
            }
        }
        const owned: OptionsKey = .{
            .conditions = try self.dupeStrings(options.conditions),
            .extensions = try self.dupeStrings(options.extensions),
            .main_fields = try self.dupeStrings(options.main_fields),
            .alias = blk: {
                const alias = try self.alloc().alloc(Alias, options.alias.len);
                for (options.alias, alias) |from, *to| {
                    to.* = .{
                        .from = try self.alloc().dupe(u8, from.from),
                        .to = if (from.to) |target|
                            try self.alloc().dupe(u8, target)
                        else
                            null,
                    };
                }
                break :blk alias;
            },
        };
        lock(&self.options_mutex);
        defer unlock(&self.options_mutex);
        for (self.options_keys.items, 0..) |stored, i| {
            if (optionsEql(stored, options)) return @intCast(i);
        }
        try self.options_keys.append(self.alloc(), owned);
        return @intCast(self.options_keys.items.len - 1);
    }

    fn dupeStrings(
        self: *Resolver,
        strings: []const []const u8,
    ) Error![]const []const u8 {
        const out = try self.alloc().alloc([]const u8, strings.len);
        for (strings, out) |from, *to| {
            to.* = try self.alloc().dupe(u8, from);
        }
        return out;
    }

    fn optionsEql(stored: OptionsKey, options: Options) bool {
        return stringsEql(stored.conditions, options.conditions) and
            stringsEql(stored.extensions, options.extensions) and
            stringsEql(stored.main_fields, options.main_fields) and
            stored.alias.len == options.alias.len and blk: {
            for (stored.alias, options.alias) |a, b| {
                if (!std.mem.eql(u8, a.from, b.from)) break :blk false;
                if ((a.to == null) != (b.to == null)) break :blk false;
                if (a.to != null and !std.mem.eql(u8, a.to.?, b.to.?)) {
                    break :blk false;
                }
            }
            break :blk true;
        };
    }

    fn stringsEql(a: []const []const u8, b: []const []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (!std.mem.eql(u8, x, y)) return false;
        }
        return true;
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

    /// Kind of `path` (following symlinks), cached. On a cache
    /// miss a cached directory listing proves the kind without
    /// a stat syscall when the final component is present under
    /// its exact name and is not a symlink: at 10k+ modules the
    /// per-file stat was the resolver's hottest syscall, and
    /// the listing is already needed to canonicalize the file.
    /// A listing miss proves nothing (the name may exist under
    /// different case), so it falls back to stat, as do symlink
    /// and unknown-kind entries.
    fn statKind(self: *Resolver, path: []const u8) Error!StatKind {
        if (cacheGet(&self.stat_mutex, &self.stat_cache, path)) |cached| return cached;
        if (try self.listingKind(path)) |proven| {
            return cachePutFirst(&self.stat_mutex, &self.stat_cache, path, proven);
        }
        // A path under a proven non-directory is missing
        // without a stat: the node_modules walk probes several
        // package names (and extension variants) under each
        // importer's usually-absent `node_modules`, and one
        // stat of that directory answers all of them.
        if (std.fs.path.dirname(path)) |parent| {
            if (try self.statKind(parent) != .directory) {
                return cachePutFirst(&self.stat_mutex, &self.stat_cache, path, @as(StatKind, .missing));
            }
        }
        const stat = std.Io.Dir.cwd().statFile(io(), path, .{}) catch {
            return cachePutFirst(&self.stat_mutex, &self.stat_cache, path, @as(StatKind, .missing));
        };
        const kind: StatKind = switch (stat.kind) {
            .file => .file,
            .directory => .directory,
            else => .other,
        };
        return cachePutFirst(&self.stat_mutex, &self.stat_cache, path, kind);
    }

    /// Kind proven by the parent directory's listing, or null
    /// when the listing cannot prove it. A proven file also
    /// records its canonical path, so `canonical` is then a
    /// single cache hit.
    fn listingKind(self: *Resolver, path: []const u8) Error!?StatKind {
        const dir = std.fs.path.dirname(path) orelse return null;
        const base = std.fs.path.basename(path);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or
            std.mem.eql(u8, base, ".."))
        {
            return null;
        }
        const real_dir = (try self.canonicalDirFast(dir, false)) orelse return null;
        // Cached listings only: building a listing to probe a
        // possibly-missing candidate costs more than the stat
        // it would save when the directory is not otherwise
        // listed (bare-specifier-only importers). Confirmed
        // files build the listing in `canonicalViaDir`.
        const cached_listing = cacheGet(&self.listing_mutex, &self.listing_cache, real_dir) orelse return null;
        const listing = cached_listing orelse return null;
        const kind = listing.entries.get(base) orelse return null;
        switch (kind) {
            .file => {
                const composed = try self.joinDirBase(real_dir, base);
                _ = cachePutFirst(&self.realpath_mutex, &self.realpath_cache, path, composed);
                return .file;
            },
            .directory => return .directory,
            .sym_link, .unknown => return null,
            else => return .other,
        }
    }

    /// `dir` + separator + `base`, without a doubled separator
    /// when `dir` is a filesystem root.
    fn joinDirBase(
        self: *Resolver,
        dir: []const u8,
        base: []const u8,
    ) Error![]const u8 {
        if (dir.len > 0 and isPathSep(dir[dir.len - 1])) {
            return self.concat(&.{ dir, base });
        }
        return self.concat(&.{
            dir,
            if (std.fs.path.sep == '/') "/" else "\\",
            base,
        });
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
        if (cacheGet(&self.realpath_mutex, &self.realpath_cache, path)) |cached| return cached;
        if (try self.canonicalViaDir(path)) |real| {
            return cachePutFirst(&self.realpath_mutex, &self.realpath_cache, path, real);
        }
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(io(), path, self.alloc()) catch
            return path;
        return cachePutFirst(&self.realpath_mutex, &self.realpath_cache, path, @as([]const u8, real));
    }

    fn canonicalViaDir(self: *Resolver, path: []const u8) Error!?[]const u8 {
        const dir = std.fs.path.dirname(path) orelse return null;
        const base = std.fs.path.basename(path);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or
            std.mem.eql(u8, base, ".."))
        {
            return null;
        }
        const real_dir = (try self.canonicalDirFast(dir, true)) orelse return null;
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
        return try self.joinDirBase(real_dir, actual);
    }

    /// Canonical form of a directory, composed from the parent
    /// directory's listing when possible: if the parent's
    /// canonical form is known (or reachable by composing up to
    /// the root, whose canonical form is one realpath) and the
    /// listing shows this component as a plain directory under
    /// its exact name, composition equals realpath. Symlink or
    /// unknown-kind components, and directories outside the
    /// root with no cached parent, use a realpath syscall
    /// (cached) when `allow_realpath` is set -- the caller
    /// knows the directory exists, as `canonicalViaDir` does
    /// for a stat-confirmed file. Speculative callers
    /// (`listingKind`, probing possibly-missing candidates)
    /// pass false: they must not pay a realpath, or build
    /// ancestor listings, for a directory that may not exist;
    /// they get null and fall back to stat. A component absent
    /// from the parent listing under its exact name also
    /// returns null without a syscall -- it may still exist
    /// under different case, so callers fall back to
    /// stat/realpath of the full path -- and is
    /// negative-cached so repeated probes (node_modules walk
    /// candidates) stay syscall-free.
    fn canonicalDirFast(
        self: *Resolver,
        dir: []const u8,
        allow_realpath: bool,
    ) Error!?[]const u8 {
        if (cacheGet(&self.realpath_mutex, &self.realpath_cache, dir)) |cached| return cached;
        if (cacheContains(&self.missing_dir_mutex, &self.missing_dir_cache, dir)) return null;
        const parent = std.fs.path.dirname(dir) orelse
            return if (allow_realpath) self.canonicalDir(dir) else null;
        const base = std.fs.path.basename(dir);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or
            std.mem.eql(u8, base, ".."))
        {
            return if (allow_realpath) self.canonicalDir(dir) else null;
        }
        const parent_canonical = if (cacheGet(&self.realpath_mutex, &self.realpath_cache, parent)) |cached|
            cached
        else if (self.isUnderRoot(dir))
            (try self.canonicalDirFast(parent, allow_realpath)) orelse {
                // Negative-cache only on proof (the parent is
                // proven absent), not on a speculative null.
                if (cacheContains(&self.missing_dir_mutex, &self.missing_dir_cache, parent)) {
                    cachePutFirst(&self.missing_dir_mutex, &self.missing_dir_cache, dir, {});
                }
                return null;
            }
        else
            return if (allow_realpath) self.canonicalDir(dir) else null;
        const listing = if (allow_realpath)
            self.dirListing(parent_canonical) orelse
                return self.canonicalDir(dir)
        else blk: {
            const cached = cacheGet(&self.listing_mutex, &self.listing_cache, parent_canonical) orelse
                return null;
            break :blk cached orelse return null;
        };
        const kind = listing.entries.get(base) orelse {
            cachePutFirst(&self.missing_dir_mutex, &self.missing_dir_cache, dir, {});
            return null;
        };
        switch (kind) {
            .directory => {
                const composed = try self.joinDirBase(parent_canonical, base);
                return cachePutFirst(&self.realpath_mutex, &self.realpath_cache, dir, composed);
            },
            .sym_link, .unknown => return if (allow_realpath)
                self.canonicalDir(dir)
            else
                null,
            else => {
                cachePutFirst(&self.missing_dir_mutex, &self.missing_dir_cache, dir, {});
                return null;
            },
        }
    }

    fn isUnderRoot(self: *Resolver, dir: []const u8) bool {
        var root = self.root;
        while (root.len > 1 and isPathSep(root[root.len - 1])) {
            root = root[0 .. root.len - 1];
        }
        if (root.len == 0) return false;
        if (root.len == 1 and isPathSep(root[0])) {
            return dir.len > 1 and isPathSep(dir[0]);
        }
        return dir.len > root.len and
            std.mem.startsWith(u8, dir, root) and
            isPathSep(dir[root.len]);
    }

    fn canonicalDir(self: *Resolver, dir: []const u8) Error!?[]const u8 {
        if (cacheGet(&self.realpath_mutex, &self.realpath_cache, dir)) |cached| return cached;
        if (cacheContains(&self.missing_dir_mutex, &self.missing_dir_cache, dir)) return null;
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(io(), dir, self.alloc()) catch {
            cachePutFirst(&self.missing_dir_mutex, &self.missing_dir_cache, dir, {});
            return null;
        };
        return cachePutFirst(&self.realpath_mutex, &self.realpath_cache, dir, @as([]const u8, real));
    }

    fn dirListing(self: *Resolver, real_dir: []const u8) ?*DirListing {
        if (cacheGet(&self.listing_mutex, &self.listing_cache, real_dir)) |cached| return cached;
        // Fully built before publication; entries are never
        // mutated afterwards, so reads need no lock. First
        // insert wins so listing identity is stable.
        const listing = self.readDirListing(real_dir);
        return cachePutFirst(&self.listing_mutex, &self.listing_cache, real_dir, listing);
    }

    fn readDirListing(self: *Resolver, real_dir: []const u8) ?*DirListing {
        if (!std.fs.path.isAbsolute(real_dir)) return null;
        var dir = std.Io.Dir.openDirAbsolute(io(), real_dir, .{ .iterate = true }) catch
            return null;
        defer dir.close(io());
        const listing = self.alloc().create(DirListing) catch return null;
        listing.* = .{ .entries = std.StringHashMap(std.Io.File.Kind).init(self.alloc()) };
        // `Dir.iterate` uses a 2KB buffer and rewinds first
        // (an lseek): a freshly opened directory needs no
        // rewind, and a 16KB buffer cuts getdents refills on
        // large directories (icon packages) ~8x.
        var buffer: [16 * 1024]u8 align(@alignOf(usize)) = undefined;
        var reader = std.Io.Dir.Reader.init(dir, &buffer);
        reader.state = .reading;
        while (true) {
            const entry = (reader.next(io()) catch return null) orelse break;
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
        {
            lock(&self.pkg_mutex);
            defer unlock(&self.pkg_mutex);
            if (self.pkg_cache.get(dir)) |cached| return cached;
            if (self.pkg_error_cache.get(dir)) |message| {
                setDiagnostic(message);
                return error.ResolveFailed;
            }
        }
        const path = try self.join(&.{ dir, "package.json" });
        const text = host_mod.readFileAlloc(
            self.alloc(),
            std.Io.Dir.cwd(),
            path,
            16 * 1024 * 1024,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cachePutFirst(&self.pkg_mutex, &self.pkg_cache, dir, @as(?*PackageJson, null)),
        };
        // Fast path: validating scanner extracting only the
        // consulted fields. Anything it does not handle exactly
        // (invalid JSON, duplicate keys, deep nesting) bails to
        // the full std.json parse below, which reproduces the
        // original result and error diagnostics.
        if (self.scanPackageJson(dir, text)) |pkg| {
            return cachePutFirst(&self.pkg_mutex, &self.pkg_cache, dir, @as(?*PackageJson, pkg));
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Bail => {},
        }
        const parsed = std.json.parseFromSlice(Json, self.alloc(), text, .{}) catch {
            const location = jsonErrorLocation(self.alloc(), text);
            const message = try std.fmt.allocPrint(
                self.alloc(),
                "invalid package.json at {s}{s}",
                .{ try self.relative(path), location },
            );
            setDiagnostic(cachePutFirst(&self.pkg_mutex, &self.pkg_error_cache, dir, @as([]const u8, message)));
            return error.ResolveFailed;
        };
        const pkg = try self.packageJsonFromValue(dir, parsed.value);
        return cachePutFirst(&self.pkg_mutex, &self.pkg_cache, dir, @as(?*PackageJson, pkg));
    }

    /// Extract the consulted fields from a fully parsed
    /// package.json (scanner fallback path).
    fn packageJsonFromValue(
        self: *Resolver,
        dir: []const u8,
        value: Json,
    ) Error!*PackageJson {
        var fields: std.ArrayList(StringField) = .empty;
        var exports: ?ExportsField = null;
        var imports: ?ImportsField = null;
        var exports_kind: @FieldType(PackageJson, "exports_kind") = .unknown;
        if (value == .object) {
            var it = value.object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                const field_value = entry.value_ptr.*;
                if (field_value == .string) {
                    try fields.append(self.alloc(), .{
                        .key = key,
                        .value = field_value.string,
                    });
                }
                if (std.mem.eql(u8, key, "exports")) {
                    if (field_value == .object) {
                        const index = try self.indexFromObject(field_value.object);
                        exports = .{ .object = index };
                        exports_kind = indexKind(index);
                    } else {
                        exports = .{ .value = field_value };
                    }
                } else if (std.mem.eql(u8, key, "imports")) {
                    imports = if (field_value == .object)
                        .{ .object = try self.indexFromObject(field_value.object) }
                    else
                        .non_object;
                }
            }
        }
        const pkg = try self.alloc().create(PackageJson);
        pkg.* = .{
            .dir = dir,
            .name = null,
            .string_fields = fields.items,
            .exports = exports,
            .imports = imports,
            .exports_kind = exports_kind,
        };
        pkg.name = pkg.stringField("name");
        return pkg;
    }

    fn indexFromObject(
        self: *Resolver,
        object: std.json.ObjectMap,
    ) Error!*SubpathIndex {
        const entries = try self.alloc().alloc(SubpathEntry, object.count());
        var by_key = std.StringHashMap(usize).init(self.alloc());
        try by_key.ensureTotalCapacity(@intCast(object.count()));
        var it = object.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) {
            entries[i] = .{ .key = entry.key_ptr.*, .parsed = entry.value_ptr.* };
            by_key.putAssumeCapacity(entry.key_ptr.*, i);
        }
        const index = try self.alloc().create(SubpathIndex);
        index.* = .{ .entries = entries, .by_key = by_key };
        return index;
    }

    fn indexKind(
        index: *SubpathIndex,
    ) @FieldType(PackageJson, "exports_kind") {
        var has_dot_key = false;
        var has_condition_key = false;
        for (index.entries) |entry| {
            if (std.mem.startsWith(u8, entry.key, ".")) {
                has_dot_key = true;
            } else {
                has_condition_key = true;
            }
            if (has_dot_key and has_condition_key) break;
        }
        return if (has_dot_key and has_condition_key)
            .mixed
        else if (has_condition_key)
            .conditions
        else
            .subpaths;
    }

    /// Parsed value of one subpath entry, parsing its raw text
    /// on first use. The scanner validated the text, so a parse
    /// failure here is not expected; it is reported as a
    /// resolution failure rather than crashing.
    fn entryValue(
        self: *Resolver,
        index: *SubpathIndex,
        entry_index: usize,
    ) Error!Json {
        {
            lock(&index.mutex);
            defer unlock(&index.mutex);
            if (index.entries[entry_index].parsed) |parsed| return parsed;
        }
        const raw = index.entries[entry_index].raw orelse return .null;
        const parsed = std.json.parseFromSlice(Json, self.alloc(), raw, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.fail("invalid package.json entry", .{}),
            };
        lock(&index.mutex);
        defer unlock(&index.mutex);
        const entry = &index.entries[entry_index];
        if (entry.parsed) |existing| return existing;
        entry.parsed = parsed.value;
        return parsed.value;
    }

    /// Whole subpath object as a Json value (condition-object
    /// `exports`), reconstructed once from the index.
    fn indexAsObject(self: *Resolver, index: *SubpathIndex) Error!Json {
        {
            lock(&index.mutex);
            defer unlock(&index.mutex);
            if (index.as_object) |object| return object;
        }
        // Built outside the index mutex: entryValue takes it
        // per entry. Duplicate concurrent builds are fine;
        // the first published object wins.
        var object = std.json.ObjectMap.empty;
        try object.ensureTotalCapacity(
            self.alloc(),
            @intCast(index.entries.len),
        );
        for (index.entries, 0..) |entry, i| {
            object.putAssumeCapacity(
                entry.key,
                try self.entryValue(index, i),
            );
        }
        const value: Json = .{ .object = object };
        lock(&index.mutex);
        defer unlock(&index.mutex);
        if (index.as_object) |existing| return existing;
        index.as_object = value;
        return value;
    }

    /// The index's pattern keys, memoized under its mutex.
    fn indexPatterns(
        self: *Resolver,
        index: *SubpathIndex,
    ) Error![]const SubpathPattern {
        {
            lock(&index.mutex);
            defer unlock(&index.mutex);
            if (index.patterns) |cached| return cached;
        }
        var list: std.ArrayList(SubpathPattern) = .empty;
        for (index.entries, 0..) |entry, i| {
            if (std.mem.indexOfScalar(u8, entry.key, '*') != null or
                std.mem.endsWith(u8, entry.key, "/"))
            {
                try list.append(self.alloc(), .{
                    .key = entry.key,
                    .entry = i,
                });
            }
        }
        lock(&index.mutex);
        defer unlock(&index.mutex);
        if (index.patterns) |existing| return existing;
        index.patterns = list.items;
        return list.items;
    }

    /// Parsed non-object `exports` value, memoized on the
    /// package under its mutex so `pkg.exports` itself stays
    /// immutable after publication.
    fn exportsValue(
        self: *Resolver,
        pkg: *PackageJson,
        raw: []const u8,
    ) Error!Json {
        {
            lock(&pkg.exports_mutex);
            defer unlock(&pkg.exports_mutex);
            if (pkg.exports_value) |value| return value;
        }
        const parsed = std.json.parseFromSlice(Json, self.alloc(), raw, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.fail("invalid package.json entry", .{}),
            };
        lock(&pkg.exports_mutex);
        defer unlock(&pkg.exports_mutex);
        if (pkg.exports_value) |existing| return existing;
        pkg.exports_value = parsed.value;
        return parsed.value;
    }

    // -----------------------------------------------------------------
    // package.json scanner
    //
    // A validating JSON scanner that extracts the consulted
    // fields and indexes `exports`/`imports` entries by key,
    // keeping values as raw text. It must never accept input
    // std.json would reject, or extract different fields than
    // the full parse would: on any doubt it returns error.Bail
    // and the caller falls back to std.json. Bail cases include
    // invalid syntax, duplicate top-level or subpath keys
    // (std.json keeps the last value at the first position),
    // and nesting deeper than the cap.
    // -----------------------------------------------------------------

    const ScanError = error{ Bail, OutOfMemory };

    fn scanPackageJson(
        self: *Resolver,
        dir: []const u8,
        text: []const u8,
    ) ScanError!*PackageJson {
        var scanner: JsonScanner = .{ .text = text, .allocator = self.alloc() };
        scanner.skipWs();
        if (scanner.peek() != '{') {
            // Non-object package.json: no consulted fields.
            try scanner.skipValue(0);
            scanner.skipWs();
            if (scanner.pos != text.len) return error.Bail;
            const pkg = try self.alloc().create(PackageJson);
            pkg.* = .{
                .dir = dir,
                .name = null,
                .string_fields = &.{},
                .exports = null,
                .imports = null,
            };
            return pkg;
        }
        scanner.pos += 1;
        var fields: std.ArrayList(StringField) = .empty;
        var seen = std.StringHashMap(void).init(self.alloc());
        var exports: ?ExportsField = null;
        var imports: ?ImportsField = null;
        var exports_kind: @FieldType(PackageJson, "exports_kind") = .unknown;
        scanner.skipWs();
        if (scanner.peek() == '}') {
            scanner.pos += 1;
        } else while (true) {
            scanner.skipWs();
            if (scanner.peek() != '"') return error.Bail;
            const key = try self.decodeString(try scanner.scanString());
            if (seen.contains(key)) return error.Bail;
            try seen.put(key, {});
            try scanner.expect(':');
            scanner.skipWs();
            const value_start = scanner.pos;
            if (std.mem.eql(u8, key, "exports")) {
                if (scanner.peek() == '{') {
                    const index = try self.scanSubpathIndex(&scanner);
                    exports = .{ .object = index };
                    exports_kind = indexKind(index);
                } else {
                    try scanner.skipValue(0);
                    exports = .{ .raw = text[value_start..scanner.pos] };
                }
            } else if (std.mem.eql(u8, key, "imports")) {
                if (scanner.peek() == '{') {
                    imports = .{
                        .object = try self.scanSubpathIndex(&scanner),
                    };
                } else {
                    try scanner.skipValue(0);
                    imports = .non_object;
                }
            } else if (scanner.peek() == '"') {
                const value = try self.decodeString(try scanner.scanString());
                try fields.append(self.alloc(), .{ .key = key, .value = value });
            } else {
                try scanner.skipValue(0);
            }
            scanner.skipWs();
            if (scanner.peek() == ',') {
                scanner.pos += 1;
                continue;
            }
            if (scanner.peek() == '}') {
                scanner.pos += 1;
                break;
            }
            return error.Bail;
        }
        scanner.skipWs();
        if (scanner.pos != text.len) return error.Bail;
        const pkg = try self.alloc().create(PackageJson);
        pkg.* = .{
            .dir = dir,
            .name = null,
            .string_fields = fields.items,
            .exports = exports,
            .imports = imports,
            .exports_kind = exports_kind,
        };
        pkg.name = pkg.stringField("name");
        return pkg;
    }

    fn scanSubpathIndex(
        self: *Resolver,
        scanner: *JsonScanner,
    ) ScanError!*SubpathIndex {
        // Caller checked the opening brace.
        scanner.pos += 1;
        var entries: std.ArrayList(SubpathEntry) = .empty;
        var by_key = std.StringHashMap(usize).init(self.alloc());
        scanner.skipWs();
        if (scanner.peek() == '}') {
            scanner.pos += 1;
        } else while (true) {
            scanner.skipWs();
            if (scanner.peek() != '"') return error.Bail;
            const key = try self.decodeString(try scanner.scanString());
            if (by_key.contains(key)) return error.Bail;
            try scanner.expect(':');
            scanner.skipWs();
            const value_start = scanner.pos;
            try scanner.skipValue(0);
            try by_key.put(key, entries.items.len);
            try entries.append(self.alloc(), .{
                .key = key,
                .raw = scanner.text[value_start..scanner.pos],
            });
            scanner.skipWs();
            if (scanner.peek() == ',') {
                scanner.pos += 1;
                continue;
            }
            if (scanner.peek() == '}') {
                scanner.pos += 1;
                break;
            }
            return error.Bail;
        }
        const index = try self.alloc().create(SubpathIndex);
        index.* = .{ .entries = entries.items, .by_key = by_key };
        return index;
    }

    /// Decoded string content: the raw slice when it contains
    /// no escapes, else std.json's decoding of the quoted text.
    fn decodeString(
        self: *Resolver,
        scanned: JsonScanner.ScannedString,
    ) ScanError![]const u8 {
        if (!scanned.escapes) return scanned.content;
        const parsed = std.json.parseFromSlice(
            []const u8,
            self.alloc(),
            scanned.quoted,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Bail,
        };
        return parsed.value;
    }

    /// Nearest package.json at or above `dir` (the package scope),
    /// or null at the filesystem root. Cached per directory:
    /// every bare resolution asks for its importer's scope, and
    /// importers cluster in a few directories.
    fn packageScope(self: *Resolver, dir: []const u8) Error!?*PackageJson {
        if (cacheGet(&self.scope_mutex, &self.scope_cache, dir)) |cached| return cached;
        const scope = if (try self.packageJson(dir)) |pkg|
            pkg
        else if (std.fs.path.dirname(dir)) |parent|
            try self.packageScope(parent)
        else
            null;
        return cachePutFirst(&self.scope_mutex, &self.scope_cache, dir, scope);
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
        const kind = try self.statKind(path);
        if (kind == .file) return try self.canonical(path);
        for (options.extensions) |extension| {
            if (extension.len == 0) continue;
            const candidate = try self.appendSuffix(path, extension);
            if (try self.statKind(candidate) == .file) return try self.canonical(candidate);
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
                const value = pkg.stringField(field) orelse continue;
                if (value.len == 0) continue;
                const candidate = try self.join(&.{ dir, value });
                if (try self.loadAsFileOrDir(options, candidate, depth + 1)) |found| {
                    return found;
                }
            }
        }
        const index = try self.join(&.{ dir, "index" });
        if (try self.statKind(index) == .file) return try self.canonical(index);
        for (options.extensions) |extension| {
            if (extension.len == 0) continue;
            const candidate = try self.appendSuffix(index, extension);
            if (try self.statKind(candidate) == .file) return try self.canonical(candidate);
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
            .string => |target| return self.resolveTargetString(
                target,
                capture,
                allow_bare,
            ),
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

    fn resolveTargetString(
        self: *Resolver,
        target: []const u8,
        capture: ?[]const u8,
        allow_bare: bool,
    ) error{OutOfMemory}!Target {
        var resolved = target;
        if (capture) |text| {
            if (std.mem.indexOfScalar(u8, target, '*')) |star| {
                resolved = try self.concat(
                    &.{ target[0..star], text, target[star + 1 ..] },
                );
            } else if (std.mem.endsWith(u8, target, "/")) {
                resolved = try self.concat(&.{ target, text });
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
    }

    /// `resolveTarget` over a subpath entry's raw JSON text,
    /// without parsing it into a Json tree: icon packages
    /// resolve thousands of distinct entries, each a small
    /// condition object. The text was validated by the
    /// package.json scanner; error.Bail falls back to parsing.
    fn resolveEntryTarget(
        self: *Resolver,
        options: Options,
        index: *SubpathIndex,
        entry_index: usize,
        capture: ?[]const u8,
        allow_bare: bool,
    ) Error!Target {
        const entry = &index.entries[entry_index];
        const already_parsed = blk: {
            lock(&index.mutex);
            defer unlock(&index.mutex);
            break :blk entry.parsed != null;
        };
        if (!already_parsed) {
            if (entry.raw) |raw| {
                return self.resolveTargetRaw(
                    options,
                    raw,
                    capture,
                    allow_bare,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Bail => try self.resolveTarget(
                        options,
                        try self.entryValue(index, entry_index),
                        capture,
                        allow_bare,
                    ),
                };
            }
        }
        return self.resolveTarget(
            options,
            try self.entryValue(index, entry_index),
            capture,
            allow_bare,
        );
    }

    fn resolveTargetRaw(
        self: *Resolver,
        options: Options,
        raw: []const u8,
        capture: ?[]const u8,
        allow_bare: bool,
    ) ScanError!Target {
        var scanner: JsonScanner = .{
            .text = raw,
            .allocator = self.alloc(),
        };
        scanner.skipWs();
        switch (scanner.peek() orelse return error.Bail) {
            '"' => {
                const target = try self.decodeString(
                    try scanner.scanString(),
                );
                return self.resolveTargetString(target, capture, allow_bare);
            },
            '{' => {
                scanner.pos += 1;
                scanner.skipWs();
                if (scanner.peek() == '}') return .no_match;
                while (true) {
                    scanner.skipWs();
                    if (scanner.peek() != '"') return error.Bail;
                    const key = try self.decodeString(
                        try scanner.scanString(),
                    );
                    try scanner.expect(':');
                    scanner.skipWs();
                    const value_start = scanner.pos;
                    try scanner.skipValue(0);
                    if (conditionMatches(options, key)) {
                        const resolved = try self.resolveTargetRaw(
                            options,
                            raw[value_start..scanner.pos],
                            capture,
                            allow_bare,
                        );
                        if (resolved != .no_match) return resolved;
                    }
                    scanner.skipWs();
                    if (scanner.peek() == ',') {
                        scanner.pos += 1;
                        continue;
                    }
                    if (scanner.peek() == '}') return .no_match;
                    return error.Bail;
                }
            },
            '[' => {
                scanner.pos += 1;
                scanner.skipWs();
                if (scanner.peek() == ']') return .blocked;
                while (true) {
                    scanner.skipWs();
                    const value_start = scanner.pos;
                    try scanner.skipValue(0);
                    const resolved = try self.resolveTargetRaw(
                        options,
                        raw[value_start..scanner.pos],
                        capture,
                        allow_bare,
                    );
                    if (resolved == .path) return resolved;
                    scanner.skipWs();
                    if (scanner.peek() == ',') {
                        scanner.pos += 1;
                        continue;
                    }
                    if (scanner.peek() == ']') return .blocked;
                    return error.Bail;
                }
            },
            // null, number, bool: validated raw text.
            else => return .blocked,
        }
    }

    /// Match `subpath` ("." or "./...") against an exports/imports
    /// object: exact key, then best pattern (longest prefix, then
    /// longest key), including trailing-slash folder mappings.
    /// The index memoizes the object's pattern keys (in
    /// declaration order) so an exact-key miss does not scan
    /// every key of a package with thousands of exact exports.
    fn matchSubpath(
        self: *Resolver,
        options: Options,
        index: *SubpathIndex,
        key_prefix: []const u8,
        key_rest: []const u8,
        allow_bare: bool,
    ) Error!Target {
        // Exact-key lookup without allocating the joined key:
        // exports keys are "." ++ subpath ("" or "/...").
        if (index.by_key.getAdapted(
            AdaptedKey{ .prefix = key_prefix, .rest = key_rest },
            AdaptedKeyContext{},
        )) |entry_index| {
            return self.resolveEntryTarget(
                options,
                index,
                entry_index,
                null,
                allow_bare,
            );
        }
        const subpath = if (key_prefix.len == 0)
            key_rest
        else
            try self.concat(&.{ key_prefix, key_rest });
        const patterns = try self.indexPatterns(index);
        var best: ?struct {
            entry: usize,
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
                        .entry = pattern.entry,
                        .capture = text,
                        .prefix_len = prefix_len,
                        .key_len = key.len,
                    };
                }
            }
        }
        if (best) |match| {
            return self.resolveEntryTarget(
                options,
                index,
                match.entry,
                match.capture,
                allow_bare,
            );
        }
        return .no_match;
    }

    /// Resolve a package's `exports` for `subpath` ("" for the
    /// package root, else "/sub/..."). The target then goes
    /// through file/directory probing, as enhanced-resolve did.
    fn resolveExports(
        self: *Resolver,
        options: Options,
        pkg: *PackageJson,
        subpath: []const u8,
    ) Error![]const u8 {
        const target: Target = blk: {
            switch (pkg.exports.?) {
                .object => |index| {
                    if (pkg.exports_kind == .mixed) {
                        return self.fail(
                            "invalid \"exports\" in {s}: keys must be all subpaths or all conditions",
                            .{try self.relative(try self.join(&.{ pkg.dir, "package.json" }))},
                        );
                    }
                    if (pkg.exports_kind == .conditions) {
                        if (subpath.len != 0) break :blk .no_match;
                        break :blk try self.resolveTarget(
                            options,
                            try self.indexAsObject(index),
                            null,
                            false,
                        );
                    }
                    break :blk try self.matchSubpath(
                        options,
                        index,
                        ".",
                        subpath,
                        false,
                    );
                },
                .value => |exports| switch (exports) {
                    .string, .array => {
                        if (subpath.len != 0) break :blk .no_match;
                        break :blk try self.resolveTarget(options, exports, null, false);
                    },
                    else => break :blk .no_match,
                },
                .raw => |raw| {
                    const parsed_value = try self.exportsValue(pkg, raw);
                    switch (parsed_value) {
                        .string, .array => {
                            if (subpath.len != 0) break :blk .no_match;
                            break :blk try self.resolveTarget(
                                options,
                                parsed_value,
                                null,
                                false,
                            );
                        },
                        else => break :blk .no_match,
                    }
                },
            }
        };
        switch (target) {
            .path => |path| {
                const candidate = try self.join(&.{ pkg.dir, path });
                if (try self.loadAsFileOrDir(options, candidate, 0)) |found| return found;
                return self.fail(
                    "\"{s}\" is exported as \"{s}\" from package \"{s}\", but that file does not exist",
                    .{
                        try self.concat(&.{ ".", subpath }),
                        path,
                        pkg.name orelse try self.relative(pkg.dir),
                    },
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
                        try self.concat(&.{ ".", subpath }),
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
        const imports = pkg.imports orelse
            return self.fail(
                "\"{s}\" is not defined in \"imports\" of {s}",
                .{ spec, try self.relative(try self.join(&.{ pkg.dir, "package.json" })) },
            );
        const index = switch (imports) {
            .object => |object_index| object_index,
            .non_object => return self.fail(
                "\"imports\" in {s} must be an object",
                .{try self.relative(try self.join(&.{ pkg.dir, "package.json" }))},
            ),
        };
        const target = try self.matchSubpath(
            options,
            index,
            "",
            spec,
            true,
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
        candidate: *PackageCandidate,
        subpath: []const u8, // "" or "/sub/..."
    ) Error!?[]const u8 {
        if (candidate.kind != .directory) {
            // A file package (node_modules/filepkg.js) or absent.
            if (subpath.len == 0) {
                return self.loadAsFileOrDir(options, candidate.path, 0);
            }
            return null;
        }
        const pkg = blk: {
            {
                lock(&candidate.mutex);
                defer unlock(&candidate.mutex);
                if (candidate.pkg_known) break :blk candidate.pkg;
            }
            const read = try self.packageJson(candidate.path);
            lock(&candidate.mutex);
            defer unlock(&candidate.mutex);
            if (!candidate.pkg_known) {
                candidate.pkg = read;
                candidate.pkg_known = true;
            }
            break :blk candidate.pkg;
        };
        if (pkg) |package| {
            if (package.exports != null) {
                return try self.resolveExports(options, package, subpath);
            }
        }
        if (subpath.len == 0) {
            return self.loadAsDir(options, candidate.path, 0);
        }
        const target = try self.join(&.{ candidate.path, subpath[1..] });
        return self.loadAsFileOrDir(options, target, 0);
    }

    /// Ordered node_modules/NODE_PATH candidates for `name`
    /// from `importer_dir`, cached. The list is truncated after
    /// the first directory candidate declaring `exports`: the
    /// walk can never pass it (exports resolution returns or
    /// errors), so farther candidates are unreachable. Reading
    /// that package.json during construction only populates
    /// the package caches; an invalid one still errors only
    /// when the walk actually reaches the candidate.
    fn packageCandidates(
        self: *Resolver,
        importer_dir: []const u8,
        name: []const u8,
    ) Error![]PackageCandidate {
        const key: WalkKey = .{ .dir = importer_dir, .name = name };
        if (cacheGet(&self.walk_mutex, &self.walk_cache, key)) |cached| return cached;
        var list: std.ArrayList(PackageCandidate) = .empty;
        var stopped = false;
        var dir = importer_dir;
        while (!stopped) {
            if (!std.mem.eql(u8, std.fs.path.basename(dir), "node_modules")) {
                const candidate = try self.join(&.{ dir, "node_modules", name });
                stopped = try self.appendCandidate(&list, candidate);
            }
            dir = std.fs.path.dirname(dir) orelse break;
        }
        if (!stopped) {
            for (self.node_path) |node_path_entry| {
                if (node_path_entry.len == 0) continue;
                const base = if (std.fs.path.isAbsolute(node_path_entry))
                    node_path_entry
                else
                    try self.join(&.{ self.root, node_path_entry });
                const candidate = try self.join(&.{ base, name });
                if (try self.appendCandidate(&list, candidate)) break;
            }
        }
        const owned_key: WalkKey = .{
            .dir = importer_dir,
            .name = try self.alloc().dupe(u8, name),
        };
        // First insert wins: every thread must share one
        // candidate list, since candidates carry mutable
        // pkg state guarded by their own mutexes.
        return cachePutFirst(&self.walk_mutex, &self.walk_cache, owned_key, list.items);
    }

    /// Append one candidate; returns true when the walk cannot
    /// pass it (a directory declaring `exports`).
    fn appendCandidate(
        self: *Resolver,
        list: *std.ArrayList(PackageCandidate),
        path: []const u8,
    ) Error!bool {
        const kind = try self.statKind(path);
        var candidate: PackageCandidate = .{ .path = path, .kind = kind };
        var stop = false;
        if (kind == .directory) {
            if (self.packageJson(path)) |pkg| {
                candidate.pkg = pkg;
                candidate.pkg_known = true;
                if (pkg) |package| {
                    stop = package.exports != null;
                }
            } else |err| switch (err) {
                error.OutOfMemory => return err,
                // Invalid package.json: leave pkg unknown so the
                // error surfaces when the walk reaches here.
                error.ResolveFailed => {},
            }
        }
        try list.append(self.alloc(), candidate);
        return stop;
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
                    scope.exports != null)
                {
                    return self.resolveExports(options, scope, parsed.subpath);
                }
            }
        }

        const candidates = try self.packageCandidates(importer_dir, parsed.name);
        for (candidates) |*candidate| {
            if (try self.resolvePackageCandidate(
                options,
                candidate,
                parsed.subpath,
            )) |found| {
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
                substituted = try self.concat(
                    &.{ substitution[0..star], capture, substitution[star + 1 ..] },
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
        // Dispatch on the basename extension; equivalent to the
        // previous endsWith chain (`.mjs` must not fall into the
        // `.js` case, a dot in a directory component is not an
        // extension, and a bare `.js` basename counts).
        const base = std.fs.path.basename(absolute);
        const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse
            return .module;
        const ext = base[dot + 1 ..];
        if (std.mem.eql(u8, ext, "js") or std.mem.eql(u8, ext, "jsx")) {
            const dir = std.fs.path.dirname(absolute) orelse return .commonjs;
            return self.jsModuleType(dir);
        }
        if (std.mem.eql(u8, ext, "cjs") or std.mem.eql(u8, ext, "cts")) {
            return .commonjs;
        }
        if (std.mem.eql(u8, ext, "json")) return .json;
        if (std.mem.eql(u8, ext, "wasm")) return .wasm;
        if (std.mem.eql(u8, ext, "node")) return .addon;
        // `.mjs`/`.mts` and everything else.
        return .module;
    }

    /// Nearest package.json "type" for a `.js`/`.jsx` file in
    /// `dir`; an unparseable package.json is skipped (host
    /// detectModuleType did the same), absent means commonjs.
    /// Cached per directory.
    fn jsModuleType(self: *Resolver, dir: []const u8) Error!ModuleType {
        if (cacheGet(&self.type_mutex, &self.type_cache, dir)) |cached| return cached;
        const pkg = self.packageJson(dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ResolveFailed => null,
        };
        const result: ModuleType = if (pkg) |package| blk: {
            const type_value = package.stringField("type");
            break :blk if (type_value != null and
                std.mem.eql(u8, type_value.?, "module"))
                .module
            else
                .commonjs;
        } else if (std.fs.path.dirname(dir)) |parent|
            try self.jsModuleType(parent)
        else
            .commonjs;
        return cachePutFirst(&self.type_mutex, &self.type_cache, dir, result);
    }

    // -----------------------------------------------------------------
    // Entry point
    // -----------------------------------------------------------------

    /// Absolute directory of the importer, interned by its
    /// directory string: importers cluster in few directories,
    /// so this is usually one hash lookup instead of a join
    /// allocation, and the returned string is owned by the
    /// resolver (stable cache-key material).
    // Thread-local last importer directory: discovery workers
    // resolve many imports from sibling files in one directory,
    // so the common case is a pointer/length/content compare
    // instead of a hash + lock. Key and result point into
    // build-lifetime allocations (module ids, interned dirs);
    // the resolver pointer guards against reuse across builds
    // in one process, and content is compared, not just
    // identity, so a recycled allocation cannot alias.
    threadlocal var tls_importer_resolver: ?*Resolver = null;
    threadlocal var tls_importer_key: []const u8 = "";
    threadlocal var tls_importer_dir: []const u8 = "";

    fn importerDir(self: *Resolver, importer: []const u8) Error![]const u8 {
        // Cache key is the importer's directory portion, so
        // sibling files share the entry.
        const key = std.fs.path.dirname(importer) orelse
            return self.importerDirUncached(importer);
        if (tls_importer_resolver == self and
            std.mem.eql(u8, tls_importer_key, key))
        {
            return tls_importer_dir;
        }
        const dir = try self.importerDirUncached(importer);
        tls_importer_resolver = self;
        tls_importer_key = key;
        tls_importer_dir = dir;
        return dir;
    }

    fn importerDirUncached(self: *Resolver, importer: []const u8) Error![]const u8 {
        if (importer.len == 0 or importer[0] == 0) return self.root;
        // Virtual/scheme importer ids have no directory.
        if (std.mem.indexOf(u8, importer, "://") != null) return self.root;
        if (std.fs.path.isAbsolute(importer)) {
            const dir = std.fs.path.dirname(importer) orelse return self.root;
            if (cacheGet(&self.dir_intern_mutex, &self.dir_intern, dir)) |cached| return cached;
            const owned = try self.alloc().dupe(u8, dir);
            return cachePutFirst(&self.dir_intern_mutex, &self.dir_intern, owned, @as([]const u8, owned));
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
        if (cacheGet(&self.dir_intern_mutex, &self.dir_intern, dir)) |cached| return cached;
        const joined = try self.join(&.{ self.root, dir });
        const key = try self.alloc().dupe(u8, dir);
        return cachePutFirst(&self.dir_intern_mutex, &self.dir_intern, key, joined);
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
        const options_id = try self.optionsId(options);
        const key: ResultKey = .{
            .options_id = options_id,
            .dir = importer_dir,
            .spec = spec,
        };
        if (cacheGet(&self.result_mutex, &self.result_cache, key)) |cached| return cached;
        // No lock held across resolution: a concurrent
        // duplicate computation is fine, first insert wins.
        const result = try self.resolveUncached(
            options,
            spec,
            importer_dir,
            0,
        );
        const owned_spec = self.alloc().dupe(u8, spec) catch return result;
        const owned_key: ResultKey = .{
            .options_id = options_id,
            .dir = importer_dir,
            .spec = owned_spec,
        };
        return cachePutFirst(&self.result_mutex, &self.result_cache, owned_key, result);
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
            const rewritten = try self.concat(&.{ to, request[from.len..] });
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
                try self.concat(&.{ rewritten, suffix }),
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
                try self.concat(&.{ id, suffix }),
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

/// Validating JSON scanner for package.json extraction. Every
/// method returns error.Bail on anything that is not certainly
/// valid JSON with the extraction semantics the caller
/// assumes; the caller then falls back to a full std.json
/// parse, so Bail is always safe and acceptance must be sound.
const JsonScanner = struct {
    text: []const u8,
    allocator: Allocator,
    pos: usize = 0,

    const Bail = error{ Bail, OutOfMemory };
    const max_depth = 256;

    const ScannedString = struct {
        /// Between the quotes, escapes undecoded.
        content: []const u8,
        /// Including the quotes.
        quoted: []const u8,
        escapes: bool,
    };

    fn peek(self: *JsonScanner) ?u8 {
        return if (self.pos < self.text.len) self.text[self.pos] else null;
    }

    fn skipWs(self: *JsonScanner) void {
        while (self.pos < self.text.len) {
            switch (self.text[self.pos]) {
                ' ', '\t', '\n', '\r' => self.pos += 1,
                else => return,
            }
        }
    }

    fn expect(self: *JsonScanner, char: u8) Bail!void {
        self.skipWs();
        if (self.peek() != char) return error.Bail;
        self.pos += 1;
    }

    /// Validate and skip one JSON value.
    fn skipValue(self: *JsonScanner, depth: usize) Bail!void {
        if (depth > max_depth) return error.Bail;
        self.skipWs();
        const char = self.peek() orelse return error.Bail;
        switch (char) {
            '{' => {
                self.pos += 1;
                self.skipWs();
                if (self.peek() == '}') {
                    self.pos += 1;
                    return;
                }
                // Duplicate keys are rejected by std.json in
                // any object, including skipped subtrees.
                var small_keys: [8][]const u8 = undefined;
                var key_count: usize = 0;
                var large_keys: ?std.StringHashMap(void) = null;
                while (true) {
                    self.skipWs();
                    if (self.peek() != '"') return error.Bail;
                    const scanned = try self.scanString();
                    const key = if (!scanned.escapes)
                        scanned.content
                    else blk: {
                        const parsed = std.json.parseFromSlice(
                            []const u8,
                            self.allocator,
                            scanned.quoted,
                            .{},
                        ) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => return error.Bail,
                        };
                        break :blk parsed.value;
                    };
                    if (large_keys) |*set| {
                        if (set.contains(key)) return error.Bail;
                        try set.put(key, {});
                    } else if (key_count < small_keys.len) {
                        for (small_keys[0..key_count]) |seen_key| {
                            if (std.mem.eql(u8, seen_key, key)) {
                                return error.Bail;
                            }
                        }
                        small_keys[key_count] = key;
                        key_count += 1;
                    } else {
                        var set = std.StringHashMap(void).init(self.allocator);
                        for (small_keys[0..key_count]) |seen_key| {
                            try set.put(seen_key, {});
                        }
                        if (set.contains(key)) return error.Bail;
                        try set.put(key, {});
                        large_keys = set;
                    }
                    try self.expect(':');
                    try self.skipValue(depth + 1);
                    self.skipWs();
                    if (self.peek() == ',') {
                        self.pos += 1;
                        continue;
                    }
                    if (self.peek() == '}') {
                        self.pos += 1;
                        return;
                    }
                    return error.Bail;
                }
            },
            '[' => {
                self.pos += 1;
                self.skipWs();
                if (self.peek() == ']') {
                    self.pos += 1;
                    return;
                }
                while (true) {
                    try self.skipValue(depth + 1);
                    self.skipWs();
                    if (self.peek() == ',') {
                        self.pos += 1;
                        continue;
                    }
                    if (self.peek() == ']') {
                        self.pos += 1;
                        return;
                    }
                    return error.Bail;
                }
            },
            '"' => _ = try self.scanString(),
            't' => try self.scanLiteral("true"),
            'f' => try self.scanLiteral("false"),
            'n' => try self.scanLiteral("null"),
            '-', '0'...'9' => try self.scanNumber(),
            else => return error.Bail,
        }
    }

    fn scanLiteral(self: *JsonScanner, literal: []const u8) Bail!void {
        if (!std.mem.startsWith(u8, self.text[self.pos..], literal)) {
            return error.Bail;
        }
        self.pos += literal.len;
    }

    fn scanNumber(self: *JsonScanner) Bail!void {
        if (self.peek() == '-') self.pos += 1;
        // Integer part: 0, or [1-9][0-9]*
        switch (self.peek() orelse return error.Bail) {
            '0' => self.pos += 1,
            '1'...'9' => {
                self.pos += 1;
                while (isDigit(self.peek())) self.pos += 1;
            },
            else => return error.Bail,
        }
        if (self.peek() == '.') {
            self.pos += 1;
            if (!isDigit(self.peek())) return error.Bail;
            while (isDigit(self.peek())) self.pos += 1;
        }
        if (self.peek() == 'e' or self.peek() == 'E') {
            self.pos += 1;
            if (self.peek() == '+' or self.peek() == '-') self.pos += 1;
            if (!isDigit(self.peek())) return error.Bail;
            while (isDigit(self.peek())) self.pos += 1;
        }
    }

    fn isDigit(char: ?u8) bool {
        return char != null and char.? >= '0' and char.? <= '9';
    }

    /// Validate a string starting at the opening quote.
    /// Escapes must be well-formed, \u escapes must form valid
    /// scalar values (surrogate pairs paired), raw control
    /// characters are rejected, and non-ASCII content must be
    /// valid UTF-8 -- matching std.json acceptance, with Bail
    /// (fallback) wherever this is stricter.
    fn scanString(self: *JsonScanner) Bail!ScannedString {
        const quoted_start = self.pos;
        self.pos += 1; // opening quote
        const content_start = self.pos;
        var escapes = false;
        var non_ascii = false;
        while (true) {
            if (self.pos >= self.text.len) return error.Bail;
            const char = self.text[self.pos];
            switch (char) {
                '"' => {
                    const content = self.text[content_start..self.pos];
                    self.pos += 1;
                    if (non_ascii and
                        !std.unicode.utf8ValidateSlice(content))
                    {
                        return error.Bail;
                    }
                    return .{
                        .content = content,
                        .quoted = self.text[quoted_start..self.pos],
                        .escapes = escapes,
                    };
                },
                '\\' => {
                    escapes = true;
                    self.pos += 1;
                    if (self.pos >= self.text.len) return error.Bail;
                    switch (self.text[self.pos]) {
                        '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {
                            self.pos += 1;
                        },
                        'u' => try self.scanUnicodeEscape(),
                        else => return error.Bail,
                    }
                },
                0...0x1f => return error.Bail,
                else => {
                    if (char >= 0x80) non_ascii = true;
                    self.pos += 1;
                },
            }
        }
    }

    /// Validate a \uXXXX escape at `pos` (pointing at `u`),
    /// including surrogate pairing.
    fn scanUnicodeEscape(self: *JsonScanner) Bail!void {
        const code = try self.hex4(self.pos + 1);
        self.pos += 5; // uXXXX
        if (code >= 0xd800 and code <= 0xdbff) {
            // High surrogate: a low-surrogate escape must follow.
            if (self.pos + 1 >= self.text.len or
                self.text[self.pos] != '\\' or
                self.text[self.pos + 1] != 'u')
            {
                return error.Bail;
            }
            const low = try self.hex4(self.pos + 2);
            if (low < 0xdc00 or low > 0xdfff) return error.Bail;
            self.pos += 6; // \uXXXX
        } else if (code >= 0xdc00 and code <= 0xdfff) {
            return error.Bail; // unpaired low surrogate
        }
    }

    fn hex4(self: *JsonScanner, start: usize) Bail!u16 {
        if (start + 4 > self.text.len) return error.Bail;
        var value: u16 = 0;
        for (self.text[start .. start + 4]) |char| {
            const digit: u16 = switch (char) {
                '0'...'9' => char - '0',
                'a'...'f' => char - 'a' + 10,
                'A'...'F' => char - 'A' + 10,
                else => return error.Bail,
            };
            value = value * 16 + digit;
        }
        return value;
    }
};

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
