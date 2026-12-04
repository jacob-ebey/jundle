//! jundle-zig core entry. Graph logic lives in graph.zig;
//! transforms in transforms.zig, CJS conversion in cjs.zig.
//!
//! Host boundary: build(configJson, outLen) -> manifestJson | null.
//! On null, lastError(outLen) -> detailed diagnostic message
//! (path:line:column where a source span is known).

const std = @import("std");
const graph = @import("graph.zig");

const gpa = std.heap.wasm_allocator;

export fn alloc(len: usize) ?[*]u8 {
    return (gpa.alloc(u8, @max(len, 1)) catch return null).ptr;
}

export fn build(config_ptr: [*]const u8, config_len: usize, out_len: *usize) ?[*]u8 {
    const manifest = graph.build(config_ptr[0..config_len]) catch return null;
    out_len.* = manifest.len;
    return @constCast(manifest.ptr);
}

export fn lastError(out_len: *usize) [*]const u8 {
    const message = graph.errorMessage();
    out_len.* = message.len;
    return message.ptr;
}
