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
//! a syscall. file_* covers every native file read (modules and
//! package.json files), not just module loads. Process user/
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
    dir_close,
    stat,
    realpath,
    dir_listing,
    resolve_cache_hit,
    resolve_cache_miss,
    resolve_cache_bypass,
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

pub fn reset(on: bool) void {
    enabled_state = on;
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
};
var bump_stats: BumpStats = .{};

pub fn setBumpStats(stats: BumpStats) void {
    bump_stats = stats;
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
    const index = @backingInt(metric);
    _ = ns_totals[index].fetchAdd(@intCast(elapsed_ns), .monotonic);
    _ = counts[index].fetchAdd(1, .monotonic);
}

pub fn addBytes(metric: Metric, bytes: usize) void {
    if (!enabled_state) return;
    _ = byte_totals[@backingInt(metric)].fetchAdd(bytes, .monotonic);
}

/// Count one attempted operation. One predictable branch when
/// profiling is off; one atomic add when on.
pub fn count(counter: Counter) void {
    if (!enabled_state) return;
    _ = counter_totals[@backingInt(counter)].fetchAdd(1, .monotonic);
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
    var buffer: [16384]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    writer.print(
        "jundle-profile core modules={d} chunks={d} threads={d} cpus={d}",
        .{ modules, chunks, threads, std.Thread.getCpuCount() catch 0 },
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
            " bump_requested_bytes={d} bump_alloc_calls={d} bump_reserved_bytes={d} bump_chunks={d}",
            .{
                bump_stats.requested_bytes,
                bump_stats.alloc_calls,
                bump_stats.reserved_bytes,
                bump_stats.chunks,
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
