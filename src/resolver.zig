//! Native module resolver, replacing oxc-resolver via the host.
//!
//! Semantics match the previous host configuration
//! (`ResolverFactory({ conditionNames, moduleType: true,
//! tsconfig: "auto" })` with oxc defaults) unless noted:
//! - extensions default `[".js", ".json", ".node", ".css"]`, probed in
//!   order for extensionless (and extensioned) file requests;
//! - mainFields default `["main"]`, except browser-platform
//!   bundles default to `["browser", "module", "main"]` (the
//!   graph sets this per platform), so a string `browser` field
//!   is consulted by default there; a non-string field value
//!   such as a browser object map is skipped as a main field;
//! - the package.json `browser` object map applies only when
//!   `Options.browser_map` is set (browser platform only; the
//!   node platform ignores it): a bare specifier exactly
//!   matching a key in the importer's package-scope map is
//!   remapped before the node_modules walk (after tsconfig
//!   paths and alias), and a resolved file matching a relative
//!   (`./`/`../`) key in its owning package's map is remapped
//!   after resolution, the key probed with extensions/index
//!   like a request. `false` yields an empty module
//!   (`module_type = .empty`: default `{}`, named imports
//!   `undefined`); a string value resolves relative to the
//!   package directory, or as a bare specifier from there.
//!   Remap chains are depth-capped;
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
//! threads: each cache is 32-way sharded behind RW
//! spinlocks (see spin.zig; contended `std.Io.Mutex`
//! acquisitions were a futex wait/wake pair per cache
//! operation), held only for map get/put (never across
//! filesystem work or recursive resolution), so duplicate
//! concurrent computation is possible and the first insert
//! wins where identity matters
//! (package.json and directory-listing pointers, walk
//! candidate lists). All allocations (cache-map buckets,
//! keys, values) come from the resolver's allocator, the
//! thread-safe build bump arena. The failure diagnostic is
//! threadlocal.
//! Caches (stat, package.json, package scope, module type,
//! realpath, directory listings, node_modules walk candidates,
//! proven-absent directories, and interned importer
//! directories) assume the filesystem is static for the
//! duration of a build, as module identity already did. Directory listings are cached for
//! one build run only (the resolver is recreated and the bump
//! arena reset per build), single-flight across workers;
//! `cache_dir_listings=false` (internal/env only, for future dev
//! modes) re-reads every listing and leaves the cache empty,
//! so opportunistic cached-listing probes simply miss.
//! Directory listings prove a file's
//! kind and canonical path without per-file stat/realpath
//! syscalls; a listing miss proves nothing and falls back to
//! stat, preserving case-insensitive-filesystem semantics.
//! Absence caches distinguish ENOENT/ENOTDIR (and EISDIR for
//! package.json/load) from other I/O failures: a non-absence
//! failure on an authoritative probe is a detailed IoFailed
//! and is not cached as missing, and an opportunistic
//! directory listing that fails that way is retryable, so a
//! transient error (EMFILE, EACCES) cannot poison the build
//! as a missing file/package. Node_modules walk candidates
//! defer stat/package.json I/O errors until the walk reaches
//! them, so a nearer success does not surface a farther
//! candidate's error.
//! package.json files are extracted by a validating scanner
//! that indexes `exports`/`imports` entries as raw text
//! (parsed on use), falling back to a full std.json parse on
//! anything it does not handle exactly.

const std = @import("std");
const spin = @import("spin.zig");
const host_mod = @import("host.zig");
const profile = @import("profile.zig");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;

pub const ModuleType = enum { module, commonjs, json, wasm, addon, text, css, external, empty, unknown };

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
    extensions: []const []const u8 = &.{ ".js", ".json", ".node", ".css" },
    main_fields: []const []const u8 = &.{"main"},
    alias: []const Alias = &.{},
    /// Apply package.json `browser` object maps. Set by the
    /// graph from `platform == .browser` only.
    browser_map: bool = false,
};

pub const Result = struct {
    external: bool = false,
    /// Root-relative, `/`-separated module id (external: the request).
    id: []const u8,
    module_type: ModuleType,
};

/// ResolveFailed is a resolution outcome (not found, not
/// exported, invalid package.json); IoFailed is a
/// non-absence filesystem failure on an authoritative probe
/// (EACCES, ELOOP, EMFILE, an oversize package.json, ...),
/// with an errno+path diagnostic. The distinction matters
/// where invalid JSON is skipped/deferred but I/O is not
/// (jsModuleType, walk candidates); the graph reports both
/// the same way.
pub const Error = error{ ResolveFailed, IoFailed, OutOfMemory };

const file_scope = @This();

/// Detail for the most recent ResolveFailed/IoFailed on
/// this thread.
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
    /// Lazily parsed value, published by CAS (first wins);
    /// no lock on the read path.
    parsed: std.atomic.Value(?*Json) = .init(null),
};

const SubpathIndex = struct {
    entries: []SubpathEntry,
    by_key: std.StringHashMap(usize),
    /// Lazy values published by CAS (first wins); `entries`/
    /// `by_key` are immutable once the index is published
    /// via a cache, so reads need no lock.
    patterns: std.atomic.Value(?*const []const SubpathPattern) = .init(null),
    /// The whole object as a Json value, reconstructed on
    /// demand for condition-object `exports`.
    as_object: std.atomic.Value(?*Json) = .init(null),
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

/// One `browser` object-map entry: a bare specifier or a
/// relative (`./`/`../`) file key mapped to a replacement
/// specifier/path, or null for `false` (empty module).
/// Non-string, non-false values are not extracted.
const BrowserEntry = struct {
    key: []const u8,
    value: ?[]const u8,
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
    /// `browser` object-map entries (empty when `browser` is a
    /// string main field or absent). Duplicate keys keep the
    /// last value, in both extraction paths.
    browser_map: []const BrowserEntry = &.{},
    exports: ?ExportsField,
    imports: ?ImportsField,
    /// Classification of the `exports` object keys, computed
    /// while indexing: scanning every key per resolution is
    /// quadratic for packages with thousands of entries.
    exports_kind: enum { unknown, subpaths, conditions, mixed } = .unknown,
    /// Lazy parse of a raw non-object `exports`, published by
    /// CAS; every other field is immutable once the
    /// package.json is published through a cache.
    exports_value: std.atomic.Value(?*Json) = .init(null),

    fn stringField(self: *PackageJson, field: []const u8) ?[]const u8 {
        for (self.string_fields) |entry| {
            if (std.mem.eql(u8, entry.key, field)) return entry.value;
        }
        return null;
    }

    fn browserEntry(self: *PackageJson, key: []const u8) ?BrowserEntry {
        for (self.browser_map) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry;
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

/// Build-scoped single-flight slot for one directory listing:
/// the first worker to claim a canonical directory reads it,
/// concurrent workers futex-wait on `state` instead of
/// duplicating the open/iterate, and later workers reuse the
/// published listing (including an absence-proven null) for
/// the rest of the build run. A non-absence failure (an
/// execute-only directory, EMFILE) is retryable instead of
/// cached: this wave falls back to stat/open, a later call
/// reclaims the slot and retries the listing.
const DirListingSlot = struct {
    /// 0 = loading, 1 = ready, 2 = retryable failure;
    /// `listing` is written before the release store that
    /// flips this to 1.
    state: std.atomic.Value(u32) = .init(0),
    listing: ?*DirListing = null,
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
    /// Deferred stat I/O error diagnostic: the candidate
    /// list is built for the whole walk before any candidate
    /// resolves, so a farther candidate's stat failure must
    /// not surface when a nearer candidate succeeds. It
    /// surfaces as IoFailed only when the walk reaches this
    /// candidate (`kind` is then a placeholder).
    stat_error: ?[]const u8 = null,
    /// Lazily read package.json: `pkg` is stored before the
    /// release store flipping `pkg_known`; readers acquire
    /// `pkg_known` first. Duplicate publishers store the same
    /// cache-owned pointer.
    pkg: std.atomic.Value(?*PackageJson) = .init(null),
    pkg_known: std.atomic.Value(bool) = .init(false),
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

/// 32-way sharded cache map: each shard has its own map and
/// RW spinlock, so concurrent gets/puts contend only on
/// same-shard keys (previously one mutex per cache serialized
/// every resolver worker on e.g. stat/realpath lookups).
fn ShardedCache(
    comptime K: type,
    comptime V: type,
    comptime hashFn: fn (K) u64,
    comptime eqlFn: fn (K, K) bool,
) type {
    return struct {
        const Self = @This();
        const Context = struct {
            pub fn hash(_: Context, key: K) u64 {
                return hashFn(key);
            }
            pub fn eql(_: Context, a: K, b: K) bool {
                return eqlFn(a, b);
            }
        };
        const Map = std.HashMap(K, V, Context, std.hash_map.default_max_load_percentage);
        const Shard = struct {
            mutex: spin.RwMutex = .init,
            map: Map = undefined,
        };
        shards: [32]Shard = @splat(.{}),

        const Adapted = struct { hash: u64, key: K };
        const AdaptedContext = struct {
            pub fn hash(_: AdaptedContext, adapted: Adapted) u64 {
                return adapted.hash;
            }
            pub fn eql(_: AdaptedContext, adapted: Adapted, key: K) bool {
                return eqlFn(adapted.key, key);
            }
        };

        fn init(allocator: Allocator) Self {
            var self: Self = .{};
            // Presize: rehashing under the exclusive shard
            // lock makes other workers spin/yield on it.
            for (&self.shards) |*shard| {
                shard.map = Map.init(allocator);
                shard.map.ensureTotalCapacity(64) catch {};
            }
            return self;
        }
        fn get(self: *Self, key: K) ?V {
            const hash = hashFn(key);
            const shard = &self.shards[@intCast(hash & 31)];
            shard.mutex.lockRead();
            defer shard.mutex.unlockRead();
            return shard.map.getAdapted(Adapted{ .hash = hash, .key = key }, AdaptedContext{});
        }
        fn contains(self: *Self, key: K) bool {
            const hash = hashFn(key);
            const shard = &self.shards[@intCast(hash & 31)];
            shard.mutex.lockRead();
            defer shard.mutex.unlockRead();
            return shard.map.containsAdapted(Adapted{ .hash = hash, .key = key }, AdaptedContext{});
        }
        /// First insert wins; returns the stored value.
        fn putFirst(self: *Self, key: K, value: V) V {
            const hash = hashFn(key);
            const shard = &self.shards[@intCast(hash & 31)];
            shard.mutex.lock();
            defer shard.mutex.unlock();
            const entry = shard.map.getOrPutAdapted(Adapted{ .hash = hash, .key = key }, AdaptedContext{}) catch return value;
            if (!entry.found_existing) entry.key_ptr.* = key;
            if (!entry.found_existing) entry.value_ptr.* = value;
            return entry.value_ptr.*;
        }
    };
}

fn stringKeyHash(key: []const u8) u64 {
    return std.hash.Wyhash.hash(0, key);
}
fn stringKeyEql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn walkKeyHash(key: WalkKey) u64 {
    return WalkKeyContext.hash(.{}, key);
}
fn walkKeyEql(a: WalkKey, b: WalkKey) bool {
    return WalkKeyContext.eql(.{}, a, b);
}
fn StringCache(comptime V: type) type {
    return ShardedCache([]const u8, V, stringKeyHash, stringKeyEql);
}

/// Cached deterministic package.json error: invalid JSON
/// (ResolveFailed) or oversize (IoFailed). Other I/O errors
/// are not cached. The kind tag keeps a cache hit returning
/// the same error the first read produced.
const PkgError = struct {
    message: []const u8,
    io: bool,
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
    /// Cache directory listings for this build run; false is
    /// the uncached mode reserved for future dev/watch modes.
    cache_dir_listings: bool = true,
    pkg_cache: StringCache(?*PackageJson),
    pkg_error_cache: StringCache(PkgError),
    stat_cache: StringCache(StatKind),
    realpath_cache: StringCache([]const u8),
    /// Directories proven (by a parent listing) not to be a
    /// directory under that exact name, or proven absent by
    /// realpath: `canonicalDirFast` returns null for them
    /// without another syscall, and callers fall back to
    /// stat/realpath of the full path, so exactness is
    /// preserved. A non-absence realpath failure is not
    /// inserted here.
    missing_dir_cache: StringCache(void),
    /// Node_modules walk candidates by (importer directory,
    /// package name).
    walk_cache: ShardedCache(WalkKey, []PackageCandidate, walkKeyHash, walkKeyEql),
    /// Importer directory interning: relative (or absolute)
    /// directory string -> absolute directory string. Importers
    /// cluster in few directories; interning avoids a join
    /// allocation per resolve.
    dir_intern: StringCache([]const u8),
    /// Nearest package.json at or above a directory.
    scope_cache: StringCache(?*PackageJson),
    /// Module type of a `.js`/`.jsx` file in a directory (nearest
    /// package.json `type`), by directory.
    type_cache: StringCache(ModuleType),
    /// Directory-listing slots by canonical directory path,
    /// for this build run only.
    listing_cache: StringCache(*DirListingSlot),
    pub fn init(
        allocator: Allocator,
        root: []const u8,
        node_path: []const []const u8,
        tsconfig_paths: ?TsConfigPaths,
        cache_dir_listings: bool,
    ) Resolver {
        return .{
            .allocator = allocator,
            .root = root,
            .node_path = node_path,
            .tsconfig_paths = tsconfig_paths,
            .cache_dir_listings = cache_dir_listings,
            .pkg_cache = StringCache(?*PackageJson).init(allocator),
            .pkg_error_cache = StringCache(PkgError).init(allocator),
            .stat_cache = StringCache(StatKind).init(allocator),
            .realpath_cache = StringCache([]const u8).init(allocator),
            .missing_dir_cache = StringCache(void).init(allocator),
            .walk_cache = ShardedCache(WalkKey, []PackageCandidate, walkKeyHash, walkKeyEql).init(allocator),
            .dir_intern = StringCache([]const u8).init(allocator),
            .scope_cache = StringCache(?*PackageJson).init(allocator),
            .type_cache = StringCache(ModuleType).init(allocator),
            .listing_cache = StringCache(*DirListingSlot).init(allocator),
        };
    }

    fn alloc(self: *Resolver) Allocator {
        return self.allocator;
    }

    fn io() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }

    fn setDiagnostic(message: []const u8) void {
        Resolver.diagnostic_tls = message;
        file_scope.diagnostic_tls = message;
    }

    fn fail(self: *Resolver, comptime fmt: []const u8, args: anytype) Error {
        setDiagnostic(std.fmt.allocPrint(self.alloc(), fmt, args) catch "out of memory");
        return error.ResolveFailed;
    }

    /// Absence: the only failures an authoritative probe may
    /// cache/treat as missing. IsDir counts as absence only
    /// where the caller says so (package.json, module load),
    /// never for stat/realpath/listing.
    fn isAbsence(err: anyerror) bool {
        return err == error.FileNotFound or err == error.NotDir;
    }

    /// Detailed IoFailed for a non-absence filesystem
    /// failure: `EACCES: permission denied, stat '<path>'`
    /// with the root-relative path, via the host's errno
    /// text. Nothing is cached by the caller on this path.
    fn ioFail(self: *Resolver, err: anyerror, op: []const u8, path: []const u8) Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const errno = host_mod.errnoText(err);
        const display = self.relative(path) catch path;
        setDiagnostic(std.fmt.allocPrint(
            self.alloc(),
            "{s}: {s}, {s} '{s}'",
            .{ errno.code, errno.message, op, display },
        ) catch "out of memory");
        return error.IoFailed;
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
        return self.statKindMode(path, false);
    }

    /// `statKind` for a file-shaped candidate (loadAsFileOrDir
    /// exact/extension/index probes): building the parent
    /// listing here is not extra work when the file exists,
    /// because `canonical` builds that same listing right
    /// after the stat -- building it first proves the kind
    /// and the canonical path together and skips the stat.
    /// A listing miss still falls back to stat (the name may
    /// exist under different case/normalization).
    fn statKindFile(self: *Resolver, path: []const u8) Error!StatKind {
        return self.statKindMode(path, true);
    }

    fn statKindMode(self: *Resolver, path: []const u8, build_listing: bool) Error!StatKind {
        if (self.stat_cache.get(path)) |cached| return cached;
        if (try self.listingKind(path, build_listing)) |proven| {
            return self.stat_cache.putFirst(path, proven);
        }
        // A path under a proven non-directory is missing
        // without a stat: the node_modules walk probes several
        // package names (and extension variants) under each
        // importer's usually-absent `node_modules`, and one
        // stat of that directory answers all of them.
        if (std.fs.path.dirname(path)) |parent| {
            if (try self.statKind(parent) != .directory) {
                return self.stat_cache.putFirst(path, @as(StatKind, .missing));
            }
        }
        profile.count(.stat);
        // Authoritative stat: missing is cached only on
        // absence (above: listing proof / proven parent).
        // Any other failure (EACCES under a no-permission
        // directory, ELOOP, EMFILE, NameTooLong) is a
        // detailed IoFailed and caches nothing, so it is
        // never mistaken for a missing candidate. A failed
        // shared-dir open falls back to the full path, which
        // is what makes an execute-only parent stat-able.
        const stat_kind = blk: {
            if (std.fs.path.dirname(path)) |parent| {
                if (host_mod.sharedDirHandle(self.alloc(), parent)) |dir| {
                    break :blk host_mod.statKindAt(dir, std.fs.path.basename(path));
                }
            }
            break :blk host_mod.statKindAt(std.Io.Dir.cwd(), path);
        } catch |err| {
            if (isAbsence(err)) {
                return self.stat_cache.putFirst(path, @as(StatKind, .missing));
            }
            return self.ioFail(err, "stat", path);
        };
        const kind: StatKind = switch (stat_kind) {
            .file => .file,
            .directory => .directory,
            else => .other,
        };
        return self.stat_cache.putFirst(path, kind);
    }

    /// Kind proven by the parent directory's listing, or null
    /// when the listing cannot prove it. A proven file also
    /// records its canonical path, so `canonical` is then a
    /// single cache hit.
    fn listingKind(self: *Resolver, path: []const u8, build_listing: bool) Error!?StatKind {
        const dir = std.fs.path.dirname(path) orelse return null;
        const base = std.fs.path.basename(path);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or
            std.mem.eql(u8, base, ".."))
        {
            return null;
        }
        const real_dir = (try self.canonicalDirFast(dir, build_listing)) orelse return null;
        // Cached listings only unless the caller knows the
        // listing is needed anyway (statKindFile): building a
        // listing to probe a possibly-missing candidate costs
        // more than the stat it would save when the directory
        // is not otherwise listed (bare-specifier-only
        // importers).
        const listing = if (build_listing)
            (try self.dirListing(real_dir)) orelse return null
        else
            self.cachedDirListing(real_dir) orelse return null;
        var actual = base;
        var kind = listing.entries.get(base);
        if (kind == null and build_listing and listing.entries.count() <= 16384) {
            // On-disk case may differ (case-insensitive
            // filesystems); canonicalViaDir does the same
            // scan. Bounded: a miss in a huge directory
            // (icon packages) must not scan every entry --
            // it falls back to stat instead.
            var it = listing.entries.iterator();
            while (it.next()) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, base)) {
                    actual = entry.key_ptr.*;
                    kind = entry.value_ptr.*;
                    break;
                }
            }
        }
        if (kind == null) {
            // A built listing with no exact or case-variant
            // entry proves absence: no stat fallback. (When
            // the listing was only cached, build_listing is
            // false and the case scan above did not run, so
            // absence is not proven.) Only for a pure-ASCII
            // base: the ASCII case scan is exhaustive then,
            // while a non-ASCII name may exist under
            // different Unicode normalization/case folding
            // (NFC vs NFD on macOS) and must fall back.
            const ascii_base = for (base) |c| {
                if (c >= 0x80) break false;
            } else true;
            return if (build_listing and ascii_base and
                listing.entries.count() <= 16384) .missing else null;
        }
        switch (kind.?) {
            .file => {
                const composed = try self.joinDirBase(real_dir, actual);
                _ = self.realpath_cache.putFirst(path, composed);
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
        if (self.realpath_cache.get(path)) |cached| return cached;
        if (try self.canonicalViaDir(path)) |real| {
            return self.realpath_cache.putFirst(path, real);
        }
        profile.count(.realpath);
        // Authoritative realpath for a stat-confirmed file:
        // absence returns the path uncached (no identity is
        // recorded for it), any other failure is a detailed
        // IoFailed with no identity insert -- silently using
        // the uncanonicalized path could split one module
        // into two identities.
        const real = host_mod.realPathAlloc(self.alloc(), path) catch |err| {
            if (isAbsence(err)) return path;
            return self.ioFail(err, "realpath", path);
        };
        return self.realpath_cache.putFirst(path, @as([]const u8, real));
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
        const listing = (try self.dirListing(real_dir)) orelse return null;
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
        if (self.realpath_cache.get(dir)) |cached| return cached;
        if (self.missing_dir_cache.contains(dir)) return null;
        const parent = std.fs.path.dirname(dir) orelse
            return if (allow_realpath) self.canonicalDir(dir) else null;
        const base = std.fs.path.basename(dir);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or
            std.mem.eql(u8, base, ".."))
        {
            return if (allow_realpath) self.canonicalDir(dir) else null;
        }
        const parent_canonical = if (self.realpath_cache.get(parent)) |cached|
            cached
        else if (self.isUnderRoot(dir))
            (try self.canonicalDirFast(parent, allow_realpath)) orelse {
                // Negative-cache only on proof (the parent is
                // proven absent), not on a speculative null.
                if (self.missing_dir_cache.contains(parent)) {
                    self.missing_dir_cache.putFirst(dir, {});
                }
                return null;
            }
        else
            return if (allow_realpath) self.canonicalDir(dir) else null;
        const listing = if (allow_realpath)
            (try self.dirListing(parent_canonical)) orelse
                return self.canonicalDir(dir)
        else
            self.cachedDirListing(parent_canonical) orelse return null;
        const kind = listing.entries.get(base) orelse {
            self.missing_dir_cache.putFirst(dir, {});
            return null;
        };
        switch (kind) {
            .directory => {
                const composed = try self.joinDirBase(parent_canonical, base);
                return self.realpath_cache.putFirst(dir, composed);
            },
            .sym_link, .unknown => return if (allow_realpath)
                self.canonicalDir(dir)
            else
                null,
            else => {
                self.missing_dir_cache.putFirst(dir, {});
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

    /// Canonical directory by realpath, or null when it
    /// cannot be composed/proven. Only absence is
    /// negative-cached in missing_dir_cache; a non-absence
    /// failure (ELOOP, EACCES, EMFILE) returns null with no
    /// insert, so callers fall back to the authoritative
    /// stat/realpath of the full path, which surfaces it.
    fn canonicalDir(self: *Resolver, dir: []const u8) Error!?[]const u8 {
        if (self.realpath_cache.get(dir)) |cached| return cached;
        if (self.missing_dir_cache.contains(dir)) return null;
        profile.count(.realpath);
        const real = host_mod.realPathAlloc(self.alloc(), dir) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (isAbsence(err)) {
                self.missing_dir_cache.putFirst(dir, {});
            }
            return null;
        };
        return self.realpath_cache.putFirst(dir, @as([]const u8, real));
    }

    /// Ready cached listing only: never waits for an
    /// in-flight read and never builds one. Opportunistic
    /// probes use this so a speculative check cannot turn
    /// into a listing read (or, in uncached mode, a stale
    /// hit -- the cache stays empty there).
    fn cachedDirListing(self: *Resolver, real_dir: []const u8) ?*DirListing {
        if (!self.cache_dir_listings) return null;
        const slot = self.listing_cache.get(real_dir) orelse
            return null;
        if (slot.state.load(.acquire) != 1) return null;
        return slot.listing;
    }

    /// Outcome of one listing read. Listings are
    /// opportunistic (stat/open fallbacks stay exact), so a
    /// failure is null to the caller either way; the
    /// distinction is only whether that null may be cached:
    /// absence may, anything else is retryable.
    const ListingResult = union(enum) {
        listing: *DirListing,
        absent,
        retryable,
    };

    /// Directory listing for `real_dir`, cached for this
    /// build run unless uncached mode is configured. The
    /// cache is single-flight: concurrent misses on one
    /// directory wait for the claiming worker instead of
    /// duplicating the open/iterate. Fully built before
    /// publication; entries are never mutated afterwards,
    /// so reads need no lock once ready. An absence-proven
    /// null is cached; a non-absence failure publishes the
    /// slot retryable (this wave falls back to stat/open --
    /// an execute-only directory still builds that way -- a
    /// later call reclaims and retries). OOM propagates.
    fn dirListing(self: *Resolver, real_dir: []const u8) Error!?*DirListing {
        if (!self.cache_dir_listings) {
            profile.count(.dir_listing_uncached);
            return switch (try self.readDirListing(real_dir)) {
                .listing => |listing| listing,
                .absent, .retryable => null,
            };
        }
        if (self.listing_cache.get(real_dir)) |slot| {
            return self.dirListingSlot(slot, real_dir);
        }
        const candidate = try self.alloc().create(DirListingSlot);
        candidate.* = .{};
        const slot = self.listing_cache.putFirst(real_dir, candidate);
        if (slot != candidate) {
            return self.dirListingSlot(slot, real_dir);
        }
        profile.count(.dir_listing_cache_miss);
        return self.loadDirListing(slot, real_dir);
    }

    /// Existing slot: ready returns the listing, retryable
    /// is reclaimed by one caller (CAS) and re-read, loading
    /// waits for publication (a retryable publication
    /// returns null for this wave; a later call retries).
    fn dirListingSlot(
        self: *Resolver,
        slot: *DirListingSlot,
        real_dir: []const u8,
    ) Error!?*DirListing {
        while (true) {
            switch (slot.state.load(.acquire)) {
                1 => {
                    profile.count(.dir_listing_cache_hit);
                    return slot.listing;
                },
                2 => {
                    if (slot.state.cmpxchgStrong(2, 0, .acq_rel, .acquire) == null) {
                        profile.count(.dir_listing_cache_miss);
                        return self.loadDirListing(slot, real_dir);
                    }
                },
                else => {
                    profile.count(.dir_listing_cache_wait);
                    while (slot.state.load(.acquire) == 0) {
                        io().futexWaitUncancelable(u32, &slot.state.raw, 0);
                    }
                    if (slot.state.load(.acquire) == 1) return slot.listing;
                    return null;
                },
            }
        }
    }

    /// Read and publish one claimed slot (state 0). Every
    /// exit publishes (ready or retryable) and wakes
    /// waiters, including OOM, so no waiter can hang.
    fn loadDirListing(
        self: *Resolver,
        slot: *DirListingSlot,
        real_dir: []const u8,
    ) Error!?*DirListing {
        const result = self.readDirListing(real_dir) catch |err| {
            slot.listing = null;
            slot.state.store(2, .release);
            io().futexWake(u32, &slot.state.raw, std.math.maxInt(u32));
            return err;
        };
        switch (result) {
            .listing => |listing| {
                slot.listing = listing;
                slot.state.store(1, .release);
                io().futexWake(u32, &slot.state.raw, std.math.maxInt(u32));
                return listing;
            },
            .absent => {
                slot.listing = null;
                slot.state.store(1, .release);
                io().futexWake(u32, &slot.state.raw, std.math.maxInt(u32));
                return null;
            },
            .retryable => {
                slot.listing = null;
                slot.state.store(2, .release);
                io().futexWake(u32, &slot.state.raw, std.math.maxInt(u32));
                return null;
            },
        }
    }

    fn readDirListing(self: *Resolver, real_dir: []const u8) Error!ListingResult {
        if (!std.fs.path.isAbsolute(real_dir)) return .absent;
        profile.count(.dir_listing);
        // Cached mode: adopt the shared dir handle module
        // loading openats through, so listing + loads open
        // the directory once per build between them (was
        // one open each: ~1.2k duplicate dir opens at 19k
        // modules, each also taking an open permit). The
        // listing slot's single-flight exclusion makes
        // rewinding/iterating the shared fd safe. Uncached
        // mode keeps a private open: concurrent listings of
        // one directory would interleave on a shared offset.
        var adopted: ?host_mod.DirHandle = null;
        const dir = blk: {
            if (self.cache_dir_listings) {
                const handle = host_mod.adoptDirHandle(self.alloc(), real_dir) catch |err|
                    return if (isAbsence(err)) .absent else .retryable;
                if (handle) |h| {
                    adopted = h;
                    host_mod.rewindDir(h.handle);
                    break :blk h.handle;
                }
            }
            profile.count(.dir_open);
            profile.count(.dir_open_listing);
            if (std.fs.path.dirname(real_dir)) |parent| {
                if (host_mod.sharedDirHandle(self.alloc(), parent)) |parent_dir| {
                    break :blk host_mod.openDirAt(
                        parent_dir,
                        std.fs.path.basename(real_dir),
                    ) catch |err| return if (isAbsence(err)) .absent else .retryable;
                }
            }
            break :blk host_mod.openDirAbsolute(real_dir) catch |err|
                return if (isAbsence(err)) .absent else .retryable;
        };
        defer {
            if (adopted == null or !adopted.?.shared) {
                profile.count(.dir_close);
                host_mod.closeDir(dir);
            }
        }
        const listing = try self.alloc().create(DirListing);
        listing.* = .{ .entries = std.StringHashMap(std.Io.File.Kind).init(self.alloc()) };
        host_mod.readDirEntries(self.alloc(), dir, &listing.entries) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return if (isAbsence(err)) .absent else .retryable;
        };
        return .{ .listing = listing };
    }

    // -----------------------------------------------------------------
    // package.json
    // -----------------------------------------------------------------

    /// True only when a cached listing of `dir` proves there
    /// is no package.json (exact or ASCII-case variant). Any
    /// doubt -- no cached listing, huge listing, symlink --
    /// returns false and the caller probes by opening.
    fn listingProvesNoPackageJson(self: *Resolver, dir: []const u8) Error!bool {
        const real_dir = (try self.canonicalDirFast(dir, false)) orelse return false;
        const listing = self.cachedDirListing(real_dir) orelse return false;
        if (listing.entries.get("package.json")) |kind| {
            return kind != .file and kind != .sym_link and kind != .unknown;
        }
        if (listing.entries.count() > 1024) return false;
        var it = listing.entries.iterator();
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "package.json")) {
                return entry.value_ptr.* != .file and
                    entry.value_ptr.* != .sym_link and
                    entry.value_ptr.* != .unknown;
            }
        }
        return true;
    }

    /// Parsed package.json for `dir`, null when absent
    /// (ENOENT/ENOTDIR, or a directory in its place).
    /// Invalid JSON is a detailed ResolveFailed (matching
    /// oxc-resolver); an oversize file is a detailed
    /// IoFailed naming the 16 MiB limit; both deterministic
    /// errors are cached with their kind. Any other I/O
    /// failure (unreadable package.json, ELOOP, EMFILE) is
    /// a detailed IoFailed and is not cached, so it never
    /// falls through to index/a farther package as absent.
    fn packageJson(self: *Resolver, dir: []const u8) Error!?*PackageJson {
        if (self.pkg_cache.get(dir)) |cached| return cached;
        if (self.pkg_error_cache.get(dir)) |cached| {
            setDiagnostic(cached.message);
            return if (cached.io) error.IoFailed else error.ResolveFailed;
        }
        // A cached listing of this directory (built to
        // canonicalize a module file in it) proves package.json
        // absent without an open probe: at 19k modules the
        // scope/type walk probed ~1k absent package.json files.
        if (try self.listingProvesNoPackageJson(dir)) {
            return self.pkg_cache.putFirst(dir, @as(?*PackageJson, null));
        }
        const path = try self.join(&.{ dir, "package.json" });
        // A failed shared-dir open falls back to the full
        // path (execute-only directory), which then surfaces
        // the authoritative result.
        const text = (if (host_mod.sharedDirHandle(self.alloc(), dir)) |dir_handle|
            host_mod.readFileAlloc(self.alloc(), dir_handle, "package.json", 16 * 1024 * 1024, false)
        else
            host_mod.readFileAlloc(self.alloc(), std.Io.Dir.cwd(), path, 16 * 1024 * 1024, false)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir, error.IsDir => return self.pkg_cache.putFirst(dir, @as(?*PackageJson, null)),
            error.StreamTooLong => {
                const message = try std.fmt.allocPrint(
                    self.alloc(),
                    "package.json at {s} exceeds the 16 MiB size limit",
                    .{try self.relative(path)},
                );
                const cached = self.pkg_error_cache.putFirst(dir, PkgError{
                    .message = message,
                    .io = true,
                });
                setDiagnostic(cached.message);
                return error.IoFailed;
            },
            else => return self.ioFail(err, "open", path),
        };
        // Fast path: validating scanner extracting only the
        // consulted fields. Anything it does not handle exactly
        // (invalid JSON, duplicate keys outside the browser
        // map, deep nesting) bails to the full std.json parse
        // below. Duplicate keys keep the last value there
        // (JSON.parse semantics), matching the scanner's
        // browser-map extraction.
        if (self.scanPackageJson(dir, text)) |pkg| {
            return self.pkg_cache.putFirst(dir, @as(?*PackageJson, pkg));
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Bail => {},
        }
        const parsed = std.json.parseFromSlice(Json, self.alloc(), text, .{
            .duplicate_field_behavior = .use_last,
        }) catch {
            const location = jsonErrorLocation(self.alloc(), text);
            const message = try std.fmt.allocPrint(
                self.alloc(),
                "invalid package.json at {s}{s}",
                .{ try self.relative(path), location },
            );
            const cached = self.pkg_error_cache.putFirst(dir, PkgError{
                .message = message,
                .io = false,
            });
            setDiagnostic(cached.message);
            return error.ResolveFailed;
        };
        const pkg = try self.packageJsonFromValue(dir, parsed.value);
        return self.pkg_cache.putFirst(dir, @as(?*PackageJson, pkg));
    }

    /// Extract the consulted fields from a fully parsed
    /// package.json (scanner fallback path).
    fn packageJsonFromValue(
        self: *Resolver,
        dir: []const u8,
        value: Json,
    ) Error!*PackageJson {
        var fields: std.ArrayList(StringField) = .empty;
        var browser_map: std.ArrayList(BrowserEntry) = .empty;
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
                } else if (std.mem.eql(u8, key, "browser") and
                    field_value == .object)
                {
                    var map_it = field_value.object.iterator();
                    while (map_it.next()) |map_entry| {
                        const map_value = map_entry.value_ptr.*;
                        if (map_value == .string) {
                            try browser_map.append(self.alloc(), .{
                                .key = map_entry.key_ptr.*,
                                .value = map_value.string,
                            });
                        } else if (map_value == .bool and !map_value.bool) {
                            try browser_map.append(self.alloc(), .{
                                .key = map_entry.key_ptr.*,
                                .value = null,
                            });
                        }
                    }
                }
            }
        }
        const pkg = try self.alloc().create(PackageJson);
        pkg.* = .{
            .dir = dir,
            .name = null,
            .string_fields = fields.items,
            .browser_map = browser_map.items,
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
            const parsed_ptr = try self.alloc().create(Json);
            parsed_ptr.* = entry.value_ptr.*;
            entries[i] = .{ .key = entry.key_ptr.*, .parsed = .init(parsed_ptr) };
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
        const entry = &index.entries[entry_index];
        if (entry.parsed.load(.acquire)) |parsed| return parsed.*;
        const raw = entry.raw orelse return .null;
        const parsed = std.json.parseFromSlice(Json, self.alloc(), raw, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.fail("invalid package.json entry", .{}),
            };
        const ptr = try self.alloc().create(Json);
        ptr.* = parsed.value;
        if (entry.parsed.cmpxchgStrong(null, ptr, .acq_rel, .acquire)) |winner| {
            return winner.?.*;
        }
        return parsed.value;
    }

    /// Whole subpath object as a Json value (condition-object
    /// `exports`), reconstructed once from the index.
    fn indexAsObject(self: *Resolver, index: *SubpathIndex) Error!Json {
        if (index.as_object.load(.acquire)) |object| return object.*;
        // Duplicate concurrent builds are fine; the first
        // CAS-published object wins.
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
        const ptr = try self.alloc().create(Json);
        ptr.* = .{ .object = object };
        if (index.as_object.cmpxchgStrong(null, ptr, .acq_rel, .acquire)) |winner| {
            return winner.?.*;
        }
        return ptr.*;
    }

    /// The index's pattern keys, CAS-memoized.
    fn indexPatterns(
        self: *Resolver,
        index: *SubpathIndex,
    ) Error![]const SubpathPattern {
        if (index.patterns.load(.acquire)) |cached| return cached.*;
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
        const ptr = try self.alloc().create([]const SubpathPattern);
        ptr.* = list.items;
        if (index.patterns.cmpxchgStrong(null, ptr, .acq_rel, .acquire)) |winner| {
            return winner.?.*;
        }
        return list.items;
    }

    /// Parsed non-object `exports` value, CAS-memoized on
    /// the package so `pkg.exports` itself stays immutable
    /// after publication.
    fn exportsValue(
        self: *Resolver,
        pkg: *PackageJson,
        raw: []const u8,
    ) Error!Json {
        if (pkg.exports_value.load(.acquire)) |value| return value.*;
        const parsed = std.json.parseFromSlice(Json, self.alloc(), raw, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.fail("invalid package.json entry", .{}),
            };
        const ptr = try self.alloc().create(Json);
        ptr.* = parsed.value;
        if (pkg.exports_value.cmpxchgStrong(null, ptr, .acq_rel, .acquire)) |winner| {
            return winner.?.*;
        }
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
    // (the fallback keeps the last value), and nesting deeper
    // than the cap. Duplicate keys inside the `browser` object
    // are extracted directly, last value winning, agreeing
    // with the fallback.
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
        var browser_map: []const BrowserEntry = &.{};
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
            } else if (std.mem.eql(u8, key, "browser") and
                scanner.peek() == '{')
            {
                browser_map = try self.scanBrowserMap(&scanner);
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
            .browser_map = browser_map,
            .exports = exports,
            .imports = imports,
            .exports_kind = exports_kind,
        };
        pkg.name = pkg.stringField("name");
        return pkg;
    }

    /// Extract a `browser` object map. Duplicate keys keep
    /// the last value (at the first position), matching the
    /// std.json fallback's `use_last`; string and `false`
    /// values are kept, anything else is validated and
    /// skipped, as the fallback extraction does.
    fn scanBrowserMap(
        self: *Resolver,
        scanner: *JsonScanner,
    ) ScanError![]const BrowserEntry {
        // Caller checked the opening brace.
        scanner.pos += 1;
        var entries: std.ArrayList(BrowserEntry) = .empty;
        scanner.skipWs();
        if (scanner.peek() == '}') {
            scanner.pos += 1;
        } else while (true) {
            scanner.skipWs();
            if (scanner.peek() != '"') return error.Bail;
            const key = try self.decodeString(try scanner.scanString());
            try scanner.expect(':');
            scanner.skipWs();
            var value: ?[]const u8 = null;
            var keep = false;
            if (scanner.peek() == '"') {
                value = try self.decodeString(try scanner.scanString());
                keep = true;
            } else if (scanner.peek() == 'f') {
                try scanner.scanLiteral("false");
                keep = true;
            } else {
                try scanner.skipValue(0);
            }
            if (keep) {
                var replaced = false;
                for (entries.items) |*entry| {
                    if (std.mem.eql(u8, entry.key, key)) {
                        entry.value = value;
                        replaced = true;
                        break;
                    }
                }
                if (!replaced) {
                    try entries.append(self.alloc(), .{
                        .key = key,
                        .value = value,
                    });
                }
            } else {
                // A later non-string/non-false duplicate also
                // wins in the fallback (the entry disappears).
                for (entries.items, 0..) |entry, i| {
                    if (std.mem.eql(u8, entry.key, key)) {
                        _ = entries.orderedRemove(i);
                        break;
                    }
                }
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
        return entries.items;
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
        if (self.scope_cache.get(dir)) |cached| return cached;
        const scope = if (try self.packageJson(dir)) |pkg|
            pkg
        else if (std.fs.path.dirname(dir)) |parent|
            try self.packageScope(parent)
        else
            null;
        return self.scope_cache.putFirst(dir, scope);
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
        const kind = try self.statKindFile(path);
        if (kind == .file) return try self.canonical(path);
        for (options.extensions) |extension| {
            if (extension.len == 0) continue;
            const candidate = try self.appendSuffix(path, extension);
            if (try self.statKindFile(candidate) == .file) return try self.canonical(candidate);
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
            // CSS-only packages declare "style" instead of a JS
            // entry; consulted only after the configured
            // mainFields miss, so a package with both keeps its
            // JS entry for bare imports.
            if (pkg.stringField("style")) |value| {
                if (value.len > 0) {
                    const candidate = try self.join(&.{ dir, value });
                    if (try self.loadAsFileOrDir(options, candidate, depth + 1)) |found| {
                        return found;
                    }
                }
            }
        }
        const index = try self.join(&.{ dir, "index" });
        if (try self.statKindFile(index) == .file) return try self.canonical(index);
        for (options.extensions) |extension| {
            if (extension.len == 0) continue;
            const candidate = try self.appendSuffix(index, extension);
            if (try self.statKindFile(candidate) == .file) return try self.canonical(candidate);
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
        const already_parsed = entry.parsed.load(.acquire) != null;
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
    /// the node_modules walk can continue. A deferred stat
    /// I/O error surfaces here, when the walk reaches the
    /// candidate, not during candidate-list construction.
    fn resolvePackageCandidate(
        self: *Resolver,
        options: Options,
        candidate: *PackageCandidate,
        subpath: []const u8, // "" or "/sub/..."
    ) Error!?[]const u8 {
        if (candidate.stat_error) |message| {
            setDiagnostic(message);
            return error.IoFailed;
        }
        if (candidate.kind != .directory) {
            // A file package (node_modules/filepkg.js) or absent.
            if (subpath.len == 0) {
                return self.loadAsFileOrDir(options, candidate.path, 0);
            }
            return null;
        }
        const pkg = blk: {
            if (candidate.pkg_known.load(.acquire)) {
                break :blk candidate.pkg.load(.acquire);
            }
            const read = try self.packageJson(candidate.path);
            candidate.pkg.store(read, .release);
            candidate.pkg_known.store(true, .release);
            break :blk read;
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
    /// the package caches; an invalid/unreadable one, like a
    /// candidate stat I/O error, still errors only when the
    /// walk actually reaches the candidate, so a nearer
    /// success never surfaces a farther candidate's error.
    fn packageCandidates(
        self: *Resolver,
        importer_dir: []const u8,
        name: []const u8,
    ) Error![]PackageCandidate {
        const key: WalkKey = .{ .dir = importer_dir, .name = name };
        if (self.walk_cache.get(key)) |cached| return cached;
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
        // pkg state published via atomics.
        return self.walk_cache.putFirst(owned_key, list.items);
    }

    /// Append one candidate; returns true when the walk cannot
    /// pass it (a directory declaring `exports`). Stat and
    /// package.json I/O errors are deferred on the candidate
    /// (pkg_known stays false), like invalid package.json:
    /// the whole list is built before any candidate resolves,
    /// so surfacing them here would fail a nearer success
    /// for a farther candidate's error.
    fn appendCandidate(
        self: *Resolver,
        list: *std.ArrayList(PackageCandidate),
        path: []const u8,
    ) Error!bool {
        var candidate: PackageCandidate = .{
            .path = path,
            .kind = self.statKind(path) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.IoFailed => {
                    const deferred: PackageCandidate = .{
                        .path = path,
                        .kind = .missing,
                        .stat_error = Resolver.diagnosticText(),
                    };
                    try list.append(self.alloc(), deferred);
                    return false;
                },
                error.ResolveFailed => return err,
            },
        };
        var stop = false;
        if (candidate.kind == .directory) {
            if (self.packageJson(path)) |pkg| {
                candidate.pkg.store(pkg, .release);
                candidate.pkg_known.store(true, .release);
                if (pkg) |package| {
                    stop = package.exports != null;
                }
            } else |err| switch (err) {
                error.OutOfMemory => return err,
                // Invalid/unreadable package.json: leave pkg
                // unknown so the error surfaces when the
                // walk reaches here.
                error.ResolveFailed, error.IoFailed => {},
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
        if (std.mem.eql(u8, ext, "mjs") or std.mem.eql(u8, ext, "mts") or
            std.mem.eql(u8, ext, "ts") or std.mem.eql(u8, ext, "tsx"))
        {
            return .module;
        }
        if (std.mem.eql(u8, ext, "json")) return .json;
        if (std.mem.eql(u8, ext, "css")) return .css;
        if (std.mem.eql(u8, ext, "wasm")) return .wasm;
        if (std.mem.eql(u8, ext, "node")) return .addon;
        // Any other extension is unknown: a plugin transform
        // must claim it pre-parse (e.g. Vue SFCs), or the
        // build errors. No extension returned .module above.
        return .unknown;
    }

    /// Nearest package.json "type" for a `.js`/`.jsx` file in
    /// `dir`; only an unparseable package.json is skipped
    /// (host detectModuleType did the same) -- an unreadable
    /// or oversize one is IoFailed, not a silent fallthrough
    /// to an ancestor's type. Absent means commonjs. Cached
    /// per directory (an IoFailed caches nothing).
    fn jsModuleType(self: *Resolver, dir: []const u8) Error!ModuleType {
        if (self.type_cache.get(dir)) |cached| return cached;
        const pkg = self.packageJson(dir) catch |err| switch (err) {
            error.OutOfMemory, error.IoFailed => return err,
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
        return self.type_cache.putFirst(dir, result);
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
    threadlocal var tls_importer_epoch: u64 = 0;
    var tls_epoch: std.atomic.Value(u64) = .init(1);

    /// Bump at build start: TLS key/dir slices point into the
    /// previous build's arena, unmapped by the reset, and the
    /// resolver pointer itself may be recycled at the same
    /// address — the epoch is the only reliable guard.
    pub fn resetTlsEpoch() void {
        _ = tls_epoch.fetchAdd(1, .release);
    }

    fn importerDir(self: *Resolver, importer: []const u8) Error![]const u8 {
        // Cache key is the importer's directory portion, so
        // sibling files share the entry.
        const key = std.fs.path.dirname(importer) orelse
            return self.importerDirUncached(importer);
        if (tls_importer_epoch == tls_epoch.load(.acquire) and
            tls_importer_resolver == self and
            std.mem.eql(u8, tls_importer_key, key))
        {
            return tls_importer_dir;
        }
        const dir = try self.importerDirUncached(importer);
        tls_importer_epoch = tls_epoch.load(.acquire);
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
            if (self.dir_intern.get(dir)) |cached| return cached;
            const owned = try self.alloc().dupe(u8, dir);
            return self.dir_intern.putFirst(owned, @as([]const u8, owned));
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
        if (self.dir_intern.get(dir)) |cached| return cached;
        const joined = try self.join(&.{ self.root, dir });
        const key = try self.alloc().dupe(u8, dir);
        return self.dir_intern.putFirst(key, joined);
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
        // No result cache here: graph.resolveSpecifier already
        // caches by (bundle, env, spec, importer directory,
        // attrs), so a second cache at this layer was a hash +
        // lock + insert on nearly every resolve, and unique
        // relative specifiers (the react-10000 shape) missed
        // both. optionsId is likewise only needed for that
        // key, so it is not computed on this path at all.
        return self.resolveUncached(options, spec, importer_dir, 0);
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
                return self.finishResolved(options, found, suffix, depth);
            }
        }

        // Alias: an exact (`$`-suffixed key) match wins over a
        // prefix match regardless of key order; within each
        // kind, the first match in key order wins. A prefix
        // matches the whole request or at a `/` boundary. A
        // relative target resolves against the root; a bare
        // target re-resolves as a bare specifier.
        for ([_]bool{ true, false }) |exact_pass| {
            for (options.alias) |alias| {
                const exact = std.mem.endsWith(u8, alias.from, "$");
                if (exact != exact_pass) continue;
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
                        return self.finishResolved(options, found, suffix, depth);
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
        }

        // Browser object map, bare keys: exact match against
        // the importer's package scope, after tsconfig paths
        // and alias, before the node_modules walk.
        if (options.browser_map and isBareSpecifier(request)) {
            if (try self.packageScope(importer_dir)) |scope| {
                if (scope.browserEntry(request)) |entry| {
                    return self.applyBrowserEntry(
                        options,
                        scope,
                        entry,
                        request,
                        suffix,
                        depth,
                    );
                }
            }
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
        return self.finishResolved(options, absolute, suffix, depth);
    }

    /// `finish`, after applying the owning package's browser
    /// object map relative keys to the resolved file.
    fn finishResolved(
        self: *Resolver,
        options: Options,
        absolute: []const u8,
        suffix: []const u8,
        depth: usize,
    ) Error!Result {
        if (options.browser_map) {
            if (try self.browserFileEntry(options, absolute)) |match| {
                return self.applyBrowserEntry(
                    options,
                    match.pkg,
                    match.entry,
                    try self.relative(absolute),
                    suffix,
                    depth,
                );
            }
        }
        return self.finish(absolute, suffix);
    }

    /// The relative-key browser entry of the package owning
    /// `absolute` (nearest package.json above it) that names
    /// this file, if any. The key is probed like a request
    /// (extensions, directory main/index) and compared by
    /// canonical path, so `./lib/server`, `./lib/server.js`,
    /// and `./lib` (for `lib/index.js`) all name the file
    /// their probing resolves to; a key that does not itself
    /// resolve additionally matches extension/index variants
    /// (e.g. `./foo` for a `foo.mjs` outside the probing
    /// extensions).
    fn browserFileEntry(
        self: *Resolver,
        options: Options,
        absolute: []const u8,
    ) Error!?struct { pkg: *PackageJson, entry: BrowserEntry } {
        const dir = std.fs.path.dirname(absolute) orelse return null;
        const pkg = (try self.packageScope(dir)) orelse return null;
        var has_relative = false;
        for (pkg.browser_map) |entry| {
            if (isRelativeBrowserKey(entry.key)) has_relative = true;
        }
        if (!has_relative) return null;
        const pkg_dir = (try self.canonicalDir(pkg.dir)) orelse pkg.dir;
        for (pkg.browser_map) |entry| {
            if (!isRelativeBrowserKey(entry.key)) continue;
            const key_abs = try self.join(&.{ pkg_dir, entry.key });
            if (try self.browserKeyMatchesFile(options, key_abs, absolute)) {
                return .{ .pkg = pkg, .entry = entry };
            }
        }
        return null;
    }

    fn isRelativeBrowserKey(key: []const u8) bool {
        return std.mem.startsWith(u8, key, "./") or
            std.mem.startsWith(u8, key, "../");
    }

    fn browserKeyMatchesFile(
        self: *Resolver,
        options: Options,
        key_abs: []const u8,
        absolute: []const u8,
    ) Error!bool {
        if (std.mem.eql(u8, key_abs, absolute)) return true;
        const probed = self.loadAsFileOrDir(options, key_abs, 0) catch |err|
            switch (err) {
                error.OutOfMemory, error.IoFailed => return err,
                // An invalid nested package.json while
                // probing the key must not fail resolution of
                // an unrelated file; fall through to the
                // lexical variants. An I/O failure probing
                // the key is not absence and propagates,
                // rather than silently skipping a remap.
                error.ResolveFailed => null,
            };
        if (probed) |found| return std.mem.eql(u8, found, absolute);
        const extra_extensions = [_][]const u8{
            ".mjs",  ".cjs", ".mts",  ".cts", ".ts",
            ".tsx",  ".jsx", ".json", ".css", ".wasm",
            ".node",
        };
        for (options.extensions) |extension| {
            if (pathHasSuffix(absolute, key_abs, extension)) return true;
            if (pathHasIndexSuffix(absolute, key_abs, extension)) return true;
        }
        for (extra_extensions) |extension| {
            if (pathHasSuffix(absolute, key_abs, extension)) return true;
            if (pathHasIndexSuffix(absolute, key_abs, extension)) return true;
        }
        return pathHasSuffix(absolute, key_abs, "/index");
    }

    fn pathHasSuffix(
        path: []const u8,
        prefix: []const u8,
        suffix: []const u8,
    ) bool {
        return path.len == prefix.len + suffix.len and
            std.mem.startsWith(u8, path, prefix) and
            std.mem.eql(u8, path[prefix.len..], suffix);
    }

    fn pathHasIndexSuffix(
        path: []const u8,
        prefix: []const u8,
        extension: []const u8,
    ) bool {
        if (!std.mem.startsWith(u8, path, prefix)) return false;
        const rest = path[prefix.len..];
        return pathHasSuffix(rest, "/index", extension);
    }

    /// Apply one browser-map entry from package `pkg`:
    /// `false` is an empty module named `empty_id`; a relative
    /// string resolves against the package directory (with
    /// probing, then its own owning-package map); a bare
    /// string re-resolves from the package directory, first
    /// re-checking this package's map so chains (and loops,
    /// depth-capped) work. Alias/tsconfig do not re-apply to
    /// remap values.
    fn applyBrowserEntry(
        self: *Resolver,
        options: Options,
        pkg: *PackageJson,
        entry: BrowserEntry,
        empty_id: []const u8,
        suffix: []const u8,
        depth: usize,
    ) Error!Result {
        if (depth > 16) {
            return self.fail(
                "too many browser field redirects for \"{s}\" (see \"browser\" in {s})",
                .{
                    entry.key,
                    try self.relative(try self.join(&.{ pkg.dir, "package.json" })),
                },
            );
        }
        const value = entry.value orelse return .{
            .id = if (suffix.len == 0)
                empty_id
            else
                try self.concat(&.{ empty_id, suffix }),
            .module_type = .empty,
        };
        if (value.len == 0) {
            return self.fail(
                "\"browser\" field maps \"{s}\" to an empty string in {s}",
                .{
                    entry.key,
                    try self.relative(try self.join(&.{ pkg.dir, "package.json" })),
                },
            );
        }
        if (isRelativeBrowserKey(value) or
            std.fs.path.isAbsolute(value) or isWindowsPath(value))
        {
            const candidate = try self.join(&.{ pkg.dir, value });
            if (try self.loadAsFileOrDir(options, candidate, 0)) |found| {
                return self.finishResolved(options, found, suffix, depth + 1);
            }
            return self.fail(
                "\"browser\" field maps \"{s}\" to \"{s}\" in {s}, but that file does not exist",
                .{
                    entry.key,
                    value,
                    try self.relative(try self.join(&.{ pkg.dir, "package.json" })),
                },
            );
        }
        if (pkg.browserEntry(value)) |next| {
            return self.applyBrowserEntry(
                options,
                pkg,
                next,
                value,
                suffix,
                depth + 1,
            );
        }
        const found = try self.resolveBare(options, value, pkg.dir, depth + 1);
        return self.finishResolved(options, found, suffix, depth + 1);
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
