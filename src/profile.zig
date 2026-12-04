//! Env-gated build profiling (host sets `profile` in config JSON
//! when JUNDLE_PROFILE is set). One machine-readable stderr line:
//! `jundle-profile core key_ms=... key_count=...`.
//!
//! Metrics are cumulative across threads: with parallelism, a
//! stage's *_ms can exceed wall time for that stage. Phase metrics
//! (config/graph_load/shake/chunk/assign_names/emit/...) are wall
//! time on the main thread; work metrics (parse/semantic/codegen/
//! transforms/file_*) sum every call. rpc_* is time the core spent
//! blocked waiting for the JS host; file_* is native file I/O
//! (open/read/close + UTF-8 validation), cumulative across threads.

const std = @import("std");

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

const metric_count = @typeInfo(Metric).@"enum".field_names.len;

var enabled_state: bool = false;
var ns_totals: [metric_count]std.atomic.Value(u64) =
    @splat(std.atomic.Value(u64).init(0));
var counts: [metric_count]std.atomic.Value(u64) =
    @splat(std.atomic.Value(u64).init(0));
var byte_totals: [metric_count]std.atomic.Value(u64) =
    @splat(std.atomic.Value(u64).init(0));

pub fn reset(on: bool) void {
    enabled_state = on;
    for (&ns_totals) |*value| value.store(0, .monotonic);
    for (&counts) |*value| value.store(0, .monotonic);
    for (&byte_totals) |*value| value.store(0, .monotonic);
}

pub fn enabled() bool {
    return enabled_state;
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

pub fn print(modules: usize, chunks: usize, threads: usize) void {
    if (!enabled_state) return;
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    writer.print(
        "jundle-profile core modules={d} chunks={d} threads={d} cpus={d}",
        .{ modules, chunks, threads, std.Thread.getCpuCount() catch 0 },
    ) catch return;
    inline for (@typeInfo(Metric).@"enum".field_names, 0..) |name, index| {
        const ms = @as(f64, @floatFromInt(ns_totals[index].load(.monotonic))) / 1e6;
        writer.print(" {s}_ms={d:.3}", .{ name, ms }) catch return;
        const count = counts[index].load(.monotonic);
        if (count > 1) {
            writer.print(" {s}_count={d}", .{ name, count }) catch return;
        }
        const bytes = byte_totals[index].load(.monotonic);
        if (bytes > 0) {
            writer.print(" {s}_bytes={d}", .{ name, bytes }) catch return;
        }
    }
    writer.writeByte('\n') catch return;
    std.debug.print("{s}", .{writer.buffered()});
}
