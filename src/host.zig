//! Host RPC over stdio between the native core and the JS host.
//!
//! Wire format: length-prefixed frames (u32 little-endian payload
//! length, then payload). Payload is a tag byte followed by fields,
//! each field u32 length + raw bytes — strings cross raw, no JSON
//! escaping except where the payload itself is JSON (config,
//! resolver options, plugin resolve/load args).
//!
//! Host -> core: 'C' [configJson]
//! Core -> host requests:
//!   'L' [path]                     loadFile
//!   'W' [path, contents]           writeFile (no response)
//!   'P' [hook, payload]            runPluginHooks
//!   'R' [optionsJson]              createResolver
//!   'S' [resolverId u32le, specifier, importer]  resolve
//! Host -> core responses: 'r' [result], 'n' [] for null, or
//!   'e' [message] when a host operation (e.g. an async plugin
//!   hook) threw/rejected. The core blocks reading the response,
//!   so host-side asynchrony needs no protocol change beyond 'e'.
//!   createResolver result is a 4-byte little-endian id.
//! Core -> host final: 'M' [manifestJson] or 'E' [errorMessage].

const std = @import("std");
const profile = @import("profile.zig");

var stdin_file: ?std.Io.File = null;
var stdout_file: ?std.Io.File = null;
var read_buf: [8192]u8 = undefined;
var reader_state: ?std.Io.File.Reader = null;
var write_buf: [8192]u8 = undefined;
var writer_state: ?std.Io.File.Writer = null;

fn reader() *std.Io.Reader {
    if (reader_state == null) {
        stdin_file = std.Io.File.stdin();
        reader_state = stdin_file.?.reader(std.Io.Threaded.global_single_threaded.io(), &read_buf);
    }
    return &reader_state.?.interface;
}

fn writer() *std.Io.Writer {
    if (writer_state == null) {
        stdout_file = std.Io.File.stdout();
        writer_state = stdout_file.?.writer(std.Io.Threaded.global_single_threaded.io(), &write_buf);
    }
    return &writer_state.?.interface;
}

pub const Frame = struct {
    tag: u8,
    fields: []const []const u8,
};

/// Read one frame; field bytes are allocated from `allocator`.
pub fn readFrame(allocator: std.mem.Allocator) !Frame {
    const r = reader();
    var len_buf: [4]u8 = undefined;
    try r.readSliceAll(&len_buf);
    const payload_len = std.mem.readInt(u32, &len_buf, .little);
    const payload = try allocator.alloc(u8, payload_len);
    try r.readSliceAll(payload);
    if (payload_len == 0) return error.InvalidFrame;
    var fields: std.ArrayList([]const u8) = .empty;
    var at: usize = 1;
    while (at < payload.len) {
        if (at + 4 > payload.len) return error.InvalidFrame;
        const field_len = std.mem.readInt(u32, payload[at..][0..4], .little);
        at += 4;
        if (at + field_len > payload.len) return error.InvalidFrame;
        try fields.append(allocator, payload[at .. at + field_len]);
        at += field_len;
    }
    return .{ .tag = payload[0], .fields = fields.items };
}

pub fn writeFrame(tag: u8, fields: []const []const u8) !void {
    const w = writer();
    var payload_len: usize = 1;
    for (fields) |field| payload_len += 4 + field.len;
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(payload_len), .little);
    try w.writeAll(&len_buf);
    try w.writeByte(tag);
    for (fields) |field| {
        std.mem.writeInt(u32, &len_buf, @intCast(field.len), .little);
        try w.writeAll(&len_buf);
        try w.writeAll(field);
    }
    try w.flush();
}

var pending_error: ?[]const u8 = null;

/// Message from the most recent 'e' response, cleared on read.
/// Callers must check after any request that returns null to
/// distinguish "no result" from "host threw".
pub fn takeError() ?[]const u8 {
    const message = pending_error;
    pending_error = null;
    return message;
}

/// Send a request and wait for the host response; null on 'n'.
/// The host may take arbitrarily long (async plugin hooks); the
/// read simply blocks.
fn request(allocator: std.mem.Allocator, tag: u8, fields: []const []const u8) ?[]const u8 {
    const start = profile.begin();
    defer {
        profile.end(.rpc_total, start);
        profile.end(switch (tag) {
            'L' => .rpc_load,
            'P' => .rpc_plugin,
            'S' => .rpc_resolve,
            'R' => .rpc_create_resolver,
            else => .rpc_total,
        }, start);
    }
    writeFrame(tag, fields) catch return null;
    const frame = readFrame(allocator) catch return null;
    if (frame.tag == 'n') return null;
    if (frame.tag == 'e') {
        pending_error = if (frame.fields.len > 0) frame.fields[0] else "host operation failed";
        return null;
    }
    if (frame.tag != 'r' or frame.fields.len == 0) return null;
    return frame.fields[0];
}

pub fn loadFile(allocator: std.mem.Allocator, path: []const u8) ?[]const u8 {
    return request(allocator, 'L', &.{path});
}

pub fn writeFile(path: []const u8, contents: []const u8) void {
    const start = profile.begin();
    defer profile.end(.rpc_write, start);
    profile.addBytes(.rpc_write, contents.len);
    writeFrame('W', &.{ path, contents }) catch {};
}

pub fn runPluginHooks(allocator: std.mem.Allocator, hook: []const u8, payload: []const u8) ?[]const u8 {
    return request(allocator, 'P', &.{ hook, payload });
}

pub fn createResolver(allocator: std.mem.Allocator, options_json: []const u8) u32 {
    const result = request(allocator, 'R', &.{options_json}) orelse return 0;
    if (result.len < 4) return 0;
    return std.mem.readInt(u32, result[0..4], .little);
}

pub fn resolve(
    allocator: std.mem.Allocator,
    resolver_id: u32,
    specifier: []const u8,
    importer: []const u8,
) ?[]const u8 {
    var id_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &id_buf, resolver_id, .little);
    return request(allocator, 'S', &.{ &id_buf, specifier, importer });
}
