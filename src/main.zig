//! jundle-zig native core entry. Graph logic lives in graph.zig;
//! transforms in transforms.zig, CJS conversion in cjs.zig.
//!
//! Protocol (see host.zig): read one 'C' frame with config JSON,
//! service host-binding requests during the build, then send one
//! final 'M' manifest frame or 'E' detailed-error frame.

const std = @import("std");
const graph = @import("graph.zig");
const host = @import("host.zig");

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const frame = host.readFrame(allocator) catch {
        try host.writeFrame('E', &.{"jundle core: failed to read config frame"});
        return;
    };
    if (frame.tag != 'C' or frame.fields.len == 0) {
        try host.writeFrame('E', &.{"jundle core: expected config frame"});
        return;
    }
    const manifest = graph.build(frame.fields[0]) catch {
        const message = graph.errorMessage();
        try host.writeFrame('E', &.{if (message.len > 0) message else "jundle build failed"});
        return;
    };
    try host.writeFrame('M', &.{manifest});
}
