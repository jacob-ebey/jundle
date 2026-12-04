//! Host boundary between the native core and the JS host.
//!
//! File I/O is native: the core reads and writes root-relative
//! paths itself (resolved against config.root, like the host's
//! former path.resolve(root, path)), so loading 20k modules is
//! 20k open/read/close sequences, not 20k stdio roundtrips.
//! Only plugin hooks cross to the JS host, over stdio.
//!
//! Wire format: length-prefixed frames (u32 little-endian payload
//! length, then payload). Payload is a tag byte followed by fields,
//! each field u32 length + raw bytes — strings cross raw, no JSON
//! escaping except where the payload itself is JSON (config,
//! plugin resolve/load args).
//!
//! Host -> core: 'C' [configJson]
//! Core -> host requests:
//!   'P' [hook, payload]            runPluginHooks
//! Host -> core responses: 'r' [result], 'n' [] for null, or
//!   'e' [message] when a host operation (e.g. an async plugin
//!   hook) threw/rejected. The core blocks reading the response,
//!   so host-side asynchrony needs no protocol change beyond 'e'.
//! Core -> host final: 'M' [manifestJson] or 'E' [errorMessage].

const std = @import("std");
const profile = @import("profile.zig");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

var stdin_file: ?std.Io.File = null;
var stdout_file: ?std.Io.File = null;
var read_buf: [8192]u8 = undefined;
var reader_state: ?std.Io.File.Reader = null;
var write_buf: [8192]u8 = undefined;
var writer_state: ?std.Io.File.Writer = null;

fn reader() *std.Io.Reader {
    if (reader_state == null) {
        stdin_file = std.Io.File.stdin();
        reader_state = stdin_file.?.reader(io(), &read_buf);
    }
    return &reader_state.?.interface;
}

fn writer() *std.Io.Writer {
    if (writer_state == null) {
        stdout_file = std.Io.File.stdout();
        writer_state = stdout_file.?.writer(io(), &write_buf);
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

threadlocal var pending_error: ?[]const u8 = null;

/// Message from the most recent failed request/load, cleared on
/// read. Callers must check after any request that returns null to
/// distinguish "no result" from "host threw" / "load failed".
pub fn takeError() ?[]const u8 {
    const message = pending_error;
    pending_error = null;
    return message;
}

/// Send a plugin-hook request and wait for the host response; null
/// on 'n'. The host may take arbitrarily long (async plugin hooks);
/// the read simply blocks.
fn request(allocator: std.mem.Allocator, tag: u8, fields: []const []const u8) ?[]const u8 {
    const start = profile.begin();
    defer {
        profile.end(.rpc_total, start);
        profile.end(.rpc_plugin, start);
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

pub fn runPluginHooks(allocator: std.mem.Allocator, hook: []const u8, payload: []const u8) ?[]const u8 {
    return request(allocator, 'P', &.{ hook, payload });
}

// ---------------------------------------------------------------------
// Native file I/O (root-relative paths; see graph.zig hostLoad)
// ---------------------------------------------------------------------

/// Node-style errno text, so load/write failures keep the message
/// shape the JS host produced (`EACCES: permission denied, open
/// '<abs path>'`).
fn errnoText(err: anyerror) struct { code: []const u8, message: []const u8 } {
    return switch (err) {
        error.AccessDenied => .{ .code = "EACCES", .message = "permission denied" },
        error.PermissionDenied => .{ .code = "EPERM", .message = "operation not permitted" },
        error.FileNotFound, error.NetworkNotFound => .{ .code = "ENOENT", .message = "no such file or directory" },
        error.NotDir => .{ .code = "ENOTDIR", .message = "not a directory" },
        error.IsDir => .{ .code = "EISDIR", .message = "illegal operation on a directory" },
        error.SymLinkLoop => .{ .code = "ELOOP", .message = "too many levels of symbolic links" },
        error.NameTooLong => .{ .code = "ENAMETOOLONG", .message = "file name too long" },
        error.BadPathName => .{ .code = "EINVAL", .message = "invalid argument" },
        error.ProcessFdQuotaExceeded => .{ .code = "EMFILE", .message = "too many open files" },
        error.SystemFdQuotaExceeded => .{ .code = "ENFILE", .message = "too many open files in system" },
        error.SystemResources => .{ .code = "ENOMEM", .message = "not enough memory" },
        error.FileTooBig => .{ .code = "EFBIG", .message = "file too large" },
        error.NoSpaceLeft => .{ .code = "ENOSPC", .message = "no space left on device" },
        error.ReadOnlyFileSystem => .{ .code = "EROFS", .message = "read-only file system" },
        error.DeviceBusy => .{ .code = "EBUSY", .message = "resource busy or locked" },
        error.FileBusy => .{ .code = "ETXTBSY", .message = "text file is busy" },
        error.WouldBlock => .{ .code = "EAGAIN", .message = "resource temporarily unavailable" },
        error.PathAlreadyExists => .{ .code = "EEXIST", .message = "file already exists" },
        error.NoDevice => .{ .code = "ENODEV", .message = "no such device" },
        error.LinkQuotaExceeded => .{ .code = "EMLINK", .message = "too many links" },
        else => .{ .code = @errorName(err), .message = "operation failed" },
    };
}

/// `failed to load "<path>": EACCES: permission denied, open '<abs>'`
/// — the exact shape the JS host's loadFile error produced.
fn ioErrorMessage(
    allocator: std.mem.Allocator,
    verb: []const u8,
    path: []const u8,
    err: anyerror,
    op: []const u8,
    op_path: []const u8,
) []const u8 {
    if (err == error.OutOfMemory) return "out of memory";
    const errno = errnoText(err);
    return std.fmt.allocPrint(
        allocator,
        "failed to {s} \"{s}\": {s}: {s}, {s} '{s}'",
        .{ verb, path, errno.code, errno.message, op, op_path },
    ) catch "out of memory";
}

/// The host decoded sources as UTF-8 (readFileSync(path, "utf8")),
/// replacing invalid sequences with U+FFFD per maximal subpart
/// (WHATWG decoder). Keep that: valid UTF-8 (the fast path, no
/// copy) is untouched; only invalid input is rewritten.
fn lossyUtf8(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    // ASCII fast path: most sources are pure ASCII; a word-at-a
    // -time high-bit scan avoids the UTF-8 state machine, and
    // valid input is returned with no copy either way.
    var at: usize = 0;
    while (at + 8 <= data.len) : (at += 8) {
        const word = std.mem.readInt(u64, data[at..][0..8], .little);
        if (word & 0x8080_8080_8080_8080 != 0) break;
    } else {
        while (at < data.len) : (at += 1) {
            if (data[at] >= 0x80) break;
        } else return data;
    }
    if (std.unicode.utf8ValidateSlice(data)) return data;
    var out: std.ArrayList(u8) = .empty;
    var needed: usize = 0;
    var codepoint: u32 = 0;
    var lower: u8 = 0x80;
    var upper: u8 = 0xBF;
    at = 0;
    while (at < data.len) {
        const byte = data[at];
        if (needed == 0) {
            switch (byte) {
                0x00...0x7F => {
                    try out.append(allocator, byte);
                    at += 1;
                },
                0xC2...0xDF => {
                    needed = 1;
                    codepoint = byte & 0x1F;
                    at += 1;
                },
                0xE0...0xEF => {
                    if (byte == 0xE0) lower = 0xA0;
                    if (byte == 0xED) upper = 0x9F;
                    needed = 2;
                    codepoint = byte & 0x0F;
                    at += 1;
                },
                0xF0...0xF4 => {
                    if (byte == 0xF0) lower = 0x90;
                    if (byte == 0xF4) upper = 0x8F;
                    needed = 3;
                    codepoint = byte & 0x07;
                    at += 1;
                },
                else => {
                    try out.appendSlice(allocator, "\u{FFFD}");
                    at += 1;
                },
            }
        } else if (byte < lower or byte > upper) {
            // Invalid continuation: one replacement for the maximal
            // subpart consumed so far, then reprocess this byte.
            needed = 0;
            codepoint = 0;
            lower = 0x80;
            upper = 0xBF;
            try out.appendSlice(allocator, "\u{FFFD}");
        } else {
            lower = 0x80;
            upper = 0xBF;
            codepoint = (codepoint << 6) | (byte & 0x3F);
            needed -= 1;
            at += 1;
            if (needed == 0) {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(@intCast(codepoint), &buf) catch unreachable;
                try out.appendSlice(allocator, buf[0..len]);
                codepoint = 0;
            }
        }
    }
    if (needed != 0) try out.appendSlice(allocator, "\u{FFFD}");
    return out.items;
}

/// Read a whole file without `std.Io.Dir.readFileAlloc`'s
/// fstat: that stats the opened file to size its buffer, one
/// extra syscall per module (statx was ~1/module in strace,
/// level with openat). Open + read loop instead: the first
/// read lands in a stack buffer, so the common small module
/// is open/read/close with an exact-size copy out, and only
/// larger files grow a heap buffer. A short read is EOF, as
/// it is for regular files (the only kind module/package
/// loading reads; a directory still errors IsDir from the
/// read, matching readFileAlloc on POSIX, and from the open
/// on Windows where allow_directory=false is free).
/// `limit` (package.json) returns error.StreamTooLong past
/// the cap, as the limited readFileAlloc did.
pub fn readFileAlloc(
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    sub_path: []const u8,
    limit: ?usize,
) ![]u8 {
    const builtin = @import("builtin");
    profile.count(.file_open);
    var file = try dir.openFile(io(), sub_path, .{
        .allow_directory = builtin.os.tag != .windows,
    });
    defer {
        profile.count(.file_close);
        file.close(io());
    }
    var stack_buf: [8192]u8 = undefined;
    profile.count(.file_read);
    const first = file.readStreaming(io(), &.{&stack_buf}) catch |err| switch (err) {
        error.EndOfStream => return allocator.dupe(u8, ""),
        else => |e| return e,
    };
    if (limit) |cap| {
        if (first > cap) return error.StreamTooLong;
    }
    if (first < stack_buf.len) {
        return allocator.dupe(u8, stack_buf[0..first]);
    }
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(allocator, &stack_buf);
    while (true) {
        try list.ensureUnusedCapacity(allocator, 8192);
        const spare = list.unusedCapacitySlice();
        profile.count(.file_read);
        const n = file.readStreaming(io(), &.{spare}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        list.items.len += n;
        if (limit) |cap| {
            if (list.items.len > cap) return error.StreamTooLong;
        }
        if (n < spare.len) break;
    }
    return list.items;
}

/// Per-thread cached handle for the build root, so loading a
/// module is an openat relative to the root instead of a full
/// absolute-path traversal (and a path.resolve allocation)
/// per file, with no lock on the hot path: the previous
/// shared handle took a mutex per loadFile, contended by
/// every discovery worker. Each thread opens its own handle
/// once (the root is fixed within a build); a different root
/// closes and reopens. Handles are left open at thread exit;
/// the core is one build per process.
threadlocal var root_dir_cached: ?std.Io.Dir = null;
// Inline copy of the root string: page_allocator here was an
// mmap/munmap pair (its alloc/free are raw syscalls).
threadlocal var root_dir_root_buf: [1024]u8 = undefined;
threadlocal var root_dir_root_len: usize = 0;

fn rootDir(root: []const u8) ?std.Io.Dir {
    if (root_dir_cached) |dir| {
        if (std.mem.eql(u8, root_dir_root_buf[0..root_dir_root_len], root)) return dir;
        profile.count(.dir_close);
        dir.close(io());
        root_dir_cached = null;
        root_dir_root_len = 0;
    }
    if (root.len > root_dir_root_buf.len) return null;
    profile.count(.dir_open);
    const dir = std.Io.Dir.openDirAbsolute(io(), root, .{}) catch return null;
    @memcpy(root_dir_root_buf[0..root.len], root);
    root_dir_root_len = root.len;
    root_dir_cached = dir;
    return dir;
}

/// Read `path` (root-relative, or absolute) natively. Null when
/// the file does not exist / is not a file (ENOENT/ENOTDIR/EISDIR,
/// as the host's loadFile returned null) or the id cannot be a
/// filesystem path at all (`\0`-prefixed virtual id — plugin load
/// hooks already ran, so the caller reports the virtual module).
/// Other failures return null with takeError() set. Scheme/bare
/// virtual ids still probe the filesystem, exactly as the host
/// did: a real file by that name loads, a miss is null.
/// Profiled under file_load: native open/read/close plus
/// UTF-8 validation, cumulative across discovery threads (so
/// it can exceed wall time; it is not host RPC).
pub fn loadFile(allocator: std.mem.Allocator, root: []const u8, path: []const u8) ?[]const u8 {
    const start = profile.begin();
    defer profile.end(.file_load, start);
    if (std.mem.indexOfScalar(u8, path, 0) != null) return null;
    const absolute = std.fs.path.isAbsolute(path);
    const root_handle = if (absolute) null else rootDir(root);
    const dir = root_handle orelse std.Io.Dir.cwd();
    const sub_path = if (absolute or root_handle != null)
        path
    else
        std.fs.path.resolve(allocator, &.{ root, path }) catch {
            pending_error = "out of memory";
            return null;
        };
    // Per-directory handle: openat(dir, basename) instead of
    // traversing every path component from the root per file.
    // Thread-local 8-entry cache; module files cluster in few
    // directories. Falls back to the root-relative path.
    const data = readViaDirCache(allocator, root, path, dir, sub_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => return null,
        error.OutOfMemory => {
            pending_error = "out of memory";
            return null;
        },
        else => {
            const abs = if (absolute)
                path
            else
                std.fs.path.resolve(allocator, &.{ root, path }) catch path;
            pending_error = ioErrorMessage(allocator, "load", path, err, "open", abs);
            return null;
        },
    };
    profile.addBytes(.file_load, data.len);
    return lossyUtf8(allocator, data) catch {
        pending_error = "out of memory";
        return null;
    };
}

/// Write `contents` to `path` (root-relative, or absolute — an
/// absolute outDir reaches here as an absolute path), creating
/// parent directories as needed. Returns an error message, or
/// null on success. The parent mkdir is only attempted after an
/// ENOENT open (the common case is an existing outDir), matching
/// the host's mkdir-recursive + writeFile outcome without the
/// per-file mkdir. Profiled under file_write.
pub fn writeFile(
    allocator: std.mem.Allocator,
    root: []const u8,
    path: []const u8,
    contents: []const u8,
) ?[]const u8 {
    const start = profile.begin();
    defer profile.end(.file_write, start);
    profile.addBytes(.file_write, contents.len);
    if (std.mem.indexOfScalar(u8, path, 0) != null) {
        return ioErrorMessage(allocator, "write", path, error.BadPathName, "open", path);
    }
    const abs = std.fs.path.resolve(allocator, &.{ root, path }) catch
        return "out of memory";
    var op: []const u8 = "open";
    writeOnce(abs, contents, &op) catch |err| {
        if (err == error.FileNotFound) {
            if (std.fs.path.dirname(abs)) |dir| {
                std.Io.Dir.cwd().createDirPath(io(), dir) catch |mkdir_err|
                    return ioErrorMessage(allocator, "write", path, mkdir_err, "mkdir", dir);
                op = "open";
                writeOnce(abs, contents, &op) catch |retry_err|
                    return ioErrorMessage(allocator, "write", path, retry_err, op, abs);
                return null;
            }
        }
        return ioErrorMessage(allocator, "write", path, err, op, abs);
    };
    return null;
}

fn writeOnce(abs: []const u8, contents: []const u8, op: *[]const u8) !void {
    profile.count(.file_write_open);
    var file = try std.Io.Dir.cwd().createFile(io(), abs, .{});
    defer {
        profile.count(.file_write_close);
        file.close(io());
    }
    op.* = "write";
    // writeStreamingAll may loop internally for partial writes;
    // this counts write operations at the call level, not each
    // underlying write syscall.
    profile.count(.file_write_call);
    try file.writeStreamingAll(io(), contents);
}

// Per-directory handles, thread-local and allocation-free.
// The previous 8-entry round-robin cache thrashed whenever
// modules spanned more than 8 directories (the common case):
// every load missed, paid an openDir, and duped root+dir_path
// through page_allocator -- two mmap + two munmap syscalls
// per file, on top of open/read/close. That was most of
// file_load. Now: 128 hash-indexed entries with inline path
// buffers, so a hit is one hash + one compare and a miss is
// one openDir with no allocation. Paths too long for the
// inline buffer fall back to the root-relative read.
const DirCacheEntry = struct {
    handle: ?std.Io.Dir = null,
    root_len: usize = 0,
    dir_len: usize = 0,
    root_buf: [512]u8 = undefined,
    dir_buf: [1024]u8 = undefined,
};
threadlocal var dir_cache: [128]DirCacheEntry = @splat(.{});

fn readViaDirCache(
    allocator: std.mem.Allocator,
    root: []const u8,
    path: []const u8,
    fallback_dir: std.Io.Dir,
    sub_path: []const u8,
) ![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        return readFileAlloc(allocator, fallback_dir, sub_path, null);
    }
    const dir_path = std.fs.path.dirname(path) orelse
        return readFileAlloc(allocator, fallback_dir, sub_path, null);
    if (root.len > 512 or dir_path.len > 1024) {
        return readFileAlloc(allocator, fallback_dir, sub_path, null);
    }
    const base = std.fs.path.basename(path);
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(root);
    hasher.update(&.{0});
    hasher.update(dir_path);
    const home = @as(usize, @intCast(hasher.final() & (dir_cache.len - 1)));
    var probe: usize = 0;
    while (probe < 8) : (probe += 1) {
        const entry = &dir_cache[(home + probe) & (dir_cache.len - 1)];
        if (entry.handle == null) break;
        if (std.mem.eql(u8, entry.root_buf[0..entry.root_len], root) and
            std.mem.eql(u8, entry.dir_buf[0..entry.dir_len], dir_path))
        {
            return readFileAlloc(allocator, entry.handle.?, base, null);
        }
    }
    // Open the directory relative to the root handle when the
    // fallback is that handle (sub_path == path then).
    profile.count(.dir_open);
    const handle = fallback_dir.openDir(io(), dir_path, .{}) catch
        return readFileAlloc(allocator, fallback_dir, sub_path, null);
    // Insert at the first empty probe slot, else evict home.
    var slot = &dir_cache[home];
    probe = 0;
    while (probe < 8) : (probe += 1) {
        const entry = &dir_cache[(home + probe) & (dir_cache.len - 1)];
        if (entry.handle == null) {
            slot = entry;
            break;
        }
    }
    if (slot.handle) |old| {
        profile.count(.dir_close);
        old.close(io());
    }
    @memcpy(slot.root_buf[0..root.len], root);
    @memcpy(slot.dir_buf[0..dir_path.len], dir_path);
    slot.root_len = root.len;
    slot.dir_len = dir_path.len;
    slot.handle = handle;
    return readFileAlloc(allocator, handle, base, null);
}
