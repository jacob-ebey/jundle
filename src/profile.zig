//! Env-gated build profiling (host sets `profile` in config JSON
//! when JUNDLE_PROFILE is set). One machine-readable stderr line:
//! `jundle-profile core key_ms=... key_count=...`.
//!
//! Timing metrics fall into two classes, distinguished by the
//! consumers of this line (the bench profile scripts):
//! - wall phases (config/graph_load/shake/chunk/assign_names/
//!   emit/...): elapsed time on the main thread, so they are
//!   comparable to total wall time even when the phase fans out
//!   to workers internally;
//! - cumulative work (parse/semantic/codegen/transforms/
//!   file_*/resolve/rpc_*): every call summed across threads, so
//!   a stage's *_ms can exceed its wall time. Dividing by the
//!   thread count gives the average busy time per configured
//!   thread; dividing by *_count gives the average call cost.
//!
//! Counters (file_open/read/close, dir_open/close, stat,
//! realpath, dir_listing, resolve_cache_*) count attempted
//! operations, including ones that fail: a failed open is still
//! a syscall. dir_open is also split by call site
//! (root/shared/load/listing), with dir-cache hit/miss and
//! duplicate/uncached-open outcomes, so the total can be
//! attributed without guessing. file_* counters cover every
//! native file read (modules and package.json files), while
//! file_load and its dir_cache/open/read/close/alloc/utf8
//! submetrics cover module loads only: dir_cache is the
//! pre-open directory resolution (path cleaning, TLS probe,
//! shared-cache lock waits, dir open on miss), open_wait is
//! the concurrent-openat semaphore wait, open brackets
//! only the openat syscall itself. Process user/
//! system CPU and peak RSS come from getrusage where the
//! platform has it (POSIX); they cover the whole core process,
//! so user+system divided by core_total is the average number
//! of busy cores.

const std = @import("std");
const builtin = @import("builtin");

pub const Metric = enum {
    core_total,
    config,
    graph_load,
    validate,
    shake,
    chunk,
    manifest_modules,
    assign_names,
    facades,
    emit,
    /// Minify subphases: minify_root is per-chunk wall time
    /// (inside assign_names), the rest are cumulative work
    /// summed across threads (inside emit, except minify_css).
    minify_root,
    minify_root_prep,
    minify_root_entries,
    minify_root_sort,
    minify_root_alloc,
    minify_nested,
    minify_compress,
    minify_css,
    manifest_json,
    parse,
    semantic,
    define,
    cjs,
    jsx,
    strip_types,
    codegen,
    source_maps,
    rpc_total,
    file_load,
    file_load_dir_cache,
    file_load_open_wait,
    file_load_open,
    file_load_read,
    file_load_close,
    file_load_alloc,
    file_load_utf8,
    rpc_plugin,
    resolve,
    file_write,
};

/// Attempted-operation counters, printed as `<name>_count`.
/// Kept separate from Metric so a counter never implies a
/// timing of the same name.
pub const Counter = enum {
    file_open,
    file_read,
    file_close,
    file_write_open,
    file_write_call,
    file_write_close,
    dir_open,
    dir_open_root,
    dir_open_shared,
    dir_open_load,
    dir_open_listing,
    dir_cache_load_tls_hit,
    dir_cache_load_shared_hit,
    dir_cache_load_shared_miss,
    dir_cache_load_bypass,
    dir_cache_shared_hit,
    dir_cache_shared_miss,
    dir_cache_shared_bypass,
    dir_open_shared_duplicate,
    dir_open_load_duplicate,
    dir_open_shared_uncached,
    dir_open_load_uncached,
    dir_listing_cache_hit,
    dir_listing_cache_miss,
    dir_listing_cache_wait,
    dir_listing_uncached,
    dir_close,
    stat,
    realpath,
    dir_listing,
    resolve_cache_hit,
    resolve_cache_miss,
    resolve_cache_bypass,
    /// Candidate names examined by the manglers; a scaling
    /// guard asserts this stays near-linear in bindings.
    minify_candidate_probes,
};

const metric_count = @typeInfo(Metric).@"enum".field_names.len;
const counter_count = @typeInfo(Counter).@"enum".field_names.len;

var enabled_state: bool = false;
var ns_totals: [metric_count]std.atomic.Value(u64) =
    @splat(std.atomic.Value(u64).init(0));
var counts: [metric_count]std.atomic.Value(u64) =
    @splat(std.atomic.Value(u64).init(0));
var byte_totals: [metric_count]std.atomic.Value(u64) =
    @splat(std.atomic.Value(u64).init(0));
var counter_totals: [counter_count]std.atomic.Value(u64) =
    @splat(std.atomic.Value(u64).init(0));
var tls_generation: std.atomic.Value(u64) = .init(1);
threadlocal var tls_gen: u64 = 0;
threadlocal var tls_ns: [metric_count]u64 = @splat(0);
threadlocal var tls_counts: [metric_count]u64 = @splat(0);
threadlocal var tls_bytes: [metric_count]u64 = @splat(0);
threadlocal var tls_counters: [counter_count]u64 = @splat(0);
fn tlsCheck() void {
    const gen = tls_generation.load(.acquire);
    if (tls_gen != gen) {
        tls_gen = gen;
        tls_ns = @splat(0);
        tls_counts = @splat(0);
        tls_bytes = @splat(0);
        tls_counters = @splat(0);
    }
}
pub fn flushTls() void {
    if (!enabled_state) return;
    tlsCheck();
    for (0..metric_count) |i| {
        if (tls_ns[i] != 0) _ = ns_totals[i].fetchAdd(tls_ns[i], .monotonic);
        if (tls_counts[i] != 0) _ = counts[i].fetchAdd(tls_counts[i], .monotonic);
        if (tls_bytes[i] != 0) _ = byte_totals[i].fetchAdd(tls_bytes[i], .monotonic);
        tls_ns[i] = 0;
        tls_counts[i] = 0;
        tls_bytes[i] = 0;
    }
    for (0..counter_count) |i| {
        if (tls_counters[i] != 0) _ = counter_totals[i].fetchAdd(tls_counters[i], .monotonic);
        tls_counters[i] = 0;
    }
}

pub fn reset(on: bool) void {
    _ = tls_generation.fetchAdd(1, .release);
    enabled_state = on;
    open_concurrency = null;
    for (&ns_totals) |*value| value.store(0, .monotonic);
    for (&counts) |*value| value.store(0, .monotonic);
    for (&byte_totals) |*value| value.store(0, .monotonic);
    for (&counter_totals) |*value| value.store(0, .monotonic);
}

pub fn enabled() bool {
    return enabled_state;
}

/// Bump-arena accounting supplied by graph.build just before
/// printing (profile cannot import bump: bump imports profile
/// for the enabled check).
pub const BumpStats = struct {
    requested_bytes: u64 = 0,
    alloc_calls: u64 = 0,
    reserved_bytes: u64 = 0,
    chunks: u64 = 0,
    bucket_bytes: [7]u64 = @splat(0),
    bucket_calls: [7]u64 = @splat(0),
    slack_bytes: u64 = 0,
    resize_bytes: u64 = 0,
};
var bump_stats: BumpStats = .{};

pub fn setBumpStats(stats: BumpStats) void {
    bump_stats = stats;
}

/// Phase-boundary memory snapshot (profile only): cumulative
/// bump requested + resize growth vs reserved, so allocation
/// can be attributed to phases instead of only end-of-build.
pub fn snapshot(label: []const u8, stats: BumpStats) void {
    if (!enabled_state) return;
    std.debug.print(
        "jundle-profile snapshot phase={s} requested={d} resize={d} slack={d} reserved={d} calls={d}\n",
        .{ label, stats.requested_bytes, stats.resize_bytes, stats.slack_bytes, stats.reserved_bytes, stats.alloc_calls },
    );
}

/// Concurrent-openat cap in effect (0 = unlimited), supplied
/// by host.setOpenConcurrency so every profile names it.
/// Null until set for this build (printed as -1): the
/// default is CPU-derived in the core, so a fixed default
/// here would misreport builds that never set it.
var open_concurrency: ?usize = null;

pub fn setOpenConcurrency(limit: usize) void {
    open_concurrency = limit;
}

pub fn now() i96 {
    return std.Io.Timestamp.now(
        std.Io.Threaded.global_single_threaded.io(),
        .awake,
    ).nanoseconds;
}

/// Start timing a metric; returns 0 when profiling is off so the
/// disabled path is one predictable branch per call site.
pub fn begin() i96 {
    return if (enabled_state) now() else 0;
}

pub fn end(metric: Metric, start: i96) void {
    if (start == 0) return;
    record(metric, now() - start);
}

pub fn record(metric: Metric, elapsed_ns: i96) void {
    if (!enabled_state or elapsed_ns <= 0) return;
    tlsCheck();
    const index = @backingInt(metric);
    tls_ns[index] += @intCast(elapsed_ns);
    tls_counts[index] += 1;
}

pub fn addBytes(metric: Metric, bytes: usize) void {
    if (!enabled_state) return;
    tlsCheck();
    tls_bytes[@backingInt(metric)] += bytes;
}

/// Count one attempted operation. One predictable branch when
/// profiling is off; one atomic add when on.
pub fn count(counter: Counter) void {
    if (!enabled_state) return;
    tlsCheck();
    tls_counters[@backingInt(counter)] += 1;
}

const ResourceUsage = struct {
    user_ms: f64,
    system_ms: f64,
    max_rss_bytes: u64,
};

fn resourceUsage() ?ResourceUsage {
    switch (builtin.os.tag) {
        .linux,
        .macos,
        .ios,
        .tvos,
        .watchos,
        .visionos,
        .driverkit,
        .maccatalyst,
        .freebsd,
        .netbsd,
        .openbsd,
        .dragonfly,
        .illumos,
        => {},
        else => return null,
    }
    const usage = std.posix.getrusage(0); // RUSAGE_SELF
    const timevalMs = struct {
        fn ms(value: anytype) f64 {
            return @as(f64, @floatFromInt(value.sec)) * 1000.0 +
                @as(f64, @floatFromInt(value.usec)) / 1000.0;
        }
    }.ms;
    // Darwin reports maxrss in bytes; Linux and the BSDs in
    // kilobytes.
    const rss_scale: u64 = switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos, .driverkit, .maccatalyst => 1,
        else => 1024,
    };
    return .{
        .user_ms = timevalMs(usage.utime),
        .system_ms = timevalMs(usage.stime),
        .max_rss_bytes = @as(u64, @intCast(@max(usage.maxrss, 0))) * rss_scale,
    };
}

pub fn print(modules: usize, chunks: usize, threads: usize) void {
    if (!enabled_state) return;
    flushTls();
    var buffer: [16384]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    writer.print(
        "jundle-profile core modules={d} chunks={d} threads={d} cpus={d} open_concurrency={d}",
        .{
            modules,
            chunks,
            threads,
            std.Thread.getCpuCount() catch 0,
            if (open_concurrency) |limit| @as(i64, @intCast(limit)) else -1,
        },
    ) catch return;
    inline for (@typeInfo(Metric).@"enum".field_names, 0..) |name, index| {
        const ms = @as(f64, @floatFromInt(ns_totals[index].load(.monotonic))) / 1e6;
        writer.print(" {s}_ms={d:.3}", .{ name, ms }) catch return;
        const metric_calls = counts[index].load(.monotonic);
        if (metric_calls > 1) {
            writer.print(" {s}_count={d}", .{ name, metric_calls }) catch return;
        }
        const bytes = byte_totals[index].load(.monotonic);
        if (bytes > 0) {
            writer.print(" {s}_bytes={d}", .{ name, bytes }) catch return;
        }
    }
    inline for (@typeInfo(Counter).@"enum".field_names, 0..) |name, index| {
        const total = counter_totals[index].load(.monotonic);
        if (total > 0) {
            writer.print(" {s}_count={d}", .{ name, total }) catch return;
        }
    }
    if (bump_stats.alloc_calls > 0) {
        writer.print(
            " bump_requested_bytes={d} bump_alloc_calls={d} bump_reserved_bytes={d} bump_chunks={d} bump_slack_bytes={d} bump_resize_bytes={d}",
            .{
                bump_stats.requested_bytes,
                bump_stats.alloc_calls,
                bump_stats.reserved_bytes,
                bump_stats.chunks,
                bump_stats.slack_bytes,
                bump_stats.resize_bytes,
            },
        ) catch return;
        for (bump_stats.bucket_bytes, bump_stats.bucket_calls, 0..) |bytes, calls, i| {
            writer.print(" bump_bucket{d}_bytes={d} bump_bucket{d}_calls={d}", .{ i, bytes, i, calls }) catch return;
        }
    }
    if (resourceUsage()) |usage| {
        writer.print(
            " user_ms={d:.3} system_ms={d:.3} max_rss_bytes={d}",
            .{ usage.user_ms, usage.system_ms, usage.max_rss_bytes },
        ) catch return;
    }
    writer.writeByte('\n') catch return;
    std.debug.print("{s}", .{writer.buffered()});
}
