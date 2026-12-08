//! jundle-zig native core entry. Graph logic lives in graph.zig;
//! transforms in transforms.zig, CJS conversion in cjs.zig.
//!
//! Protocol (see host.zig): a session loop. Each 'C' frame carries
//! config JSON for one build; the core services host-binding
//! requests during the build, then sends one 'M' manifest frame or
//! 'E' detailed-error frame, and waits for the next 'C'. EOF on
//! stdin ends the session. One-shot builds are a session of one.

const std = @import("std");
const graph = @import("graph.zig");
const host = @import("host.zig");

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    while (true) {
        // Per-build arena: config JSON and frame fields die with
        // the build; graph state lives in the bump arena, reset
        // by graph.build itself.
        _ = arena.reset(.retain_capacity);
        const frame = host.readFrame(allocator) catch return;
        if (frame.fields.len == 0) {
            try host.writeFrame('E', &.{"jundle core: expected config frame"});
            continue;
        }
        const result = switch (frame.tag) {
            'C' => graph.build(frame.fields[0]),
            'D' => graph.devLoad(frame.fields[0]),
            'T' => graph.devModule(frame.fields[0]),
            'R' => graph.devResolve(frame.fields[0]),
            'L' => graph.devLoadRoot(frame.fields[0]),
            'A' => graph.devAsset(frame.fields[0]),
            'Y' => graph.devCss(frame.fields[0]),
            else => {
                try host.writeFrame('E', &.{"jundle core: unknown frame"});
                continue;
            },
        } catch {
            const message = graph.errorMessage();
            try host.writeFrame('E', &.{if (message.len > 0) message else "jundle build failed"});
            continue;
        };
        try host.writeFrame('M', &.{result});
    }
}
