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
const bump = @import("bump.zig");
const profile = @import("profile.zig");
const spin = @import("spin.zig");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Hot file/dir operations bypass std.Io on POSIX: every call
/// went through the global_single_threaded Io vtable (and its
/// cancellation bookkeeping) from 8 discovery workers. Direct
/// openat/read/close on the cached dir fd is the same syscall
/// sequence with no vtable layer. Windows/WASI keep std.Io.
/// Explicit allowlist: an unlisted target takes the std.Io
/// path instead of failing to compile/link on POSIX calls
/// it may not have.
pub const is_posix = switch (@import("builtin").os.tag) {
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
    => true,
    else => false,
};

/// Plain O_RDONLY, no CLOEXEC/NOCTTY/DIRECTORY: file opens
/// measured ~117us/call on macOS and every extra flag is a
/// suspect kernel-side check. The core spawns no child
/// processes, so CLOEXEC buys nothing; a non-directory opened
/// as a dir fails at the next openat/getdirentries (ENOTDIR)
/// instead of at open, same outcome for callers.
const posix_flags: std.posix.O = .{ .ACCMODE = .RDONLY };

/// Concurrent-openat limit (internal JUNDLE_OPEN_CONCURRENCY,
/// default max(1, cpus/2), 0 = unlimited). The openat syscall itself
/// measured ~114us/call on macOS with 8 discovery workers
/// opening in the same directories -- kernel-side contention
/// that no user-space lock explains (the timer brackets only
/// the syscall). Capping how many opens are in flight at
/// once trades a futex wait for that contention; the wait is
/// timed separately (file_load_open_wait) so the experiment
/// reads directly off the profile: if open us/call falls by
/// more than the wait adds, the cap wins. Every host open
/// (module file, dir handle, listing dir) takes a permit
/// around the syscall only -- never nested, never held
/// across read/close or a cache lock.
var open_limit: usize = 4;
var open_permits: std.atomic.Value(i32) align(std.atomic.cache_line) = .init(4);
var open_waiters: std.atomic.Value(u32) = .init(0);
var open_epoch: std.atomic.Value(u32) = .init(0);

/// Set per build from config, before discovery workers
/// start (no opener can be in flight). Also mirrored into
/// the profile line so a profile always names its cap.
pub fn setOpenConcurrency(limit: usize) void {
    open_limit = limit;
    open_permits.store(@intCast(@min(limit, 1024)), .release);
    open_waiters.store(0, .release);
    profile.setOpenConcurrency(limit);
}

fn tryAcquireOpen() bool {
    var permits = open_permits.load(.monotonic);
    while (permits > 0) {
        if (open_permits.cmpxchgWeak(permits, permits - 1, .acquire, .monotonic)) |actual| {
            permits = actual;
        } else return true;
    }
    return false;
}

/// Permit acquisition is not fair: a new arrival can barge
/// ahead of futex waiters. Builds are finite and opens are
/// short, so this is tail latency only, not starvation.
fn acquireOpen(profile_load: bool) void {
    if (open_limit == 0) return;
    const start = beginFileLoad(profile_load);
    defer endFileLoad(.file_load_open_wait, start, profile_load);
    if (tryAcquireOpen()) return;
    // Futex sleep on the epoch word, same protocol as
    // DiscoveryCond: register as a waiter, read the epoch,
    // recheck permits (a post before registration is seen
    // there), then sleep -- a post after that bumps the
    // epoch, so the futex wait returns immediately instead
    // of missing the wakeup.
    while (true) {
        _ = open_waiters.fetchAdd(1, .acq_rel);
        const epoch = open_epoch.load(.acquire);
        if (tryAcquireOpen()) {
            _ = open_waiters.fetchSub(1, .acq_rel);
            return;
        }
        io().futexWaitUncancelable(u32, &open_epoch.raw, epoch);
        _ = open_waiters.fetchSub(1, .acq_rel);
        if (tryAcquireOpen()) return;
    }
}

fn releaseOpen() void {
    if (open_limit == 0) return;
    _ = open_permits.fetchAdd(1, .release);
    if (open_waiters.load(.acquire) > 0) {
        _ = open_epoch.fetchAdd(1, .release);
        io().futexWake(u32, &open_epoch.raw, 1);
    }
}

pub fn closeDir(dir: std.Io.Dir) void {
    if (is_posix) {
        _ = std.posix.system.close(dir.handle);
    } else {
        dir.close(io());
    }
}

/// The one errno -> error mapper for the raw POSIX calls
/// below (stat, directory reads, realpath), so callers can
/// distinguish absence (FileNotFound/NotDir) from transient
/// or permission failures instead of treating every failure
/// as missing. `openat`/`read` already map errno in std.
fn errnoError(err: std.posix.E) anyerror {
    if (!is_posix) return error.Unexpected;
    return switch (err) {
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOENT, .SRCH => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        .INVAL, .ILSEQ => error.BadPathName,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM => error.SystemResources,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .NOSPC => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        .BUSY => error.DeviceBusy,
        .TXTBSY => error.FileBusy,
        .AGAIN => error.WouldBlock,
        .EXIST => error.PathAlreadyExists,
        .NODEV, .NXIO => error.NoDevice,
        .MLINK => error.LinkQuotaExceeded,
        .IO => error.InputOutput,
        else => error.Unexpected,
    };
}

/// Open a directory, preserving the failure: authoritative
/// callers (directory listings) classify absence vs other
/// errors, fallback callers catch-all and use path-based
/// operations instead (and cache no negative result).
pub fn openDirAbsolute(path: []const u8) !std.Io.Dir {
    acquireOpen(false);
    defer releaseOpen();
    if (is_posix) {
        const fd = try std.posix.openat(std.posix.AT.FDCWD, path, posix_flags, 0);
        return .{ .handle = fd };
    }
    return std.Io.Dir.openDirAbsolute(io(), path, .{ .iterate = true });
}

/// Kind of `sub_path` under `dir` (following symlinks),
/// preserving the failure. Direct fstatat on POSIX; an
/// over-long path is NameTooLong, not missing.
pub fn statKindAt(dir: std.Io.Dir, sub_path: []const u8) !std.Io.File.Kind {
    if (is_posix and @import("builtin").os.tag == .linux) {
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        if (sub_path.len >= path_buf.len) return error.NameTooLong;
        @memcpy(path_buf[0..sub_path.len], sub_path);
        path_buf[sub_path.len] = 0;
        var stat: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            dir.handle,
            path_buf[0..sub_path.len :0],
            0,
            .{ .TYPE = true },
            &stat,
        );
        const err = std.posix.errno(rc);
        if (err != .SUCCESS) return errnoError(err);
        return switch (stat.mode & std.posix.S.IFMT) {
            std.posix.S.IFREG => .file,
            std.posix.S.IFDIR => .directory,
            std.posix.S.IFLNK => .sym_link,
            else => .unknown,
        };
    }
    if (is_posix) {
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        if (sub_path.len >= path_buf.len) return error.NameTooLong;
        @memcpy(path_buf[0..sub_path.len], sub_path);
        path_buf[sub_path.len] = 0;
        var stat: std.posix.Stat = undefined;
        const rc = std.posix.system.fstatat(
            dir.handle,
            path_buf[0..sub_path.len :0],
            &stat,
            0,
        );
        const err = std.posix.errno(rc);
        if (err != .SUCCESS) return errnoError(err);
        return switch (stat.mode & std.posix.S.IFMT) {
            std.posix.S.IFREG => .file,
            std.posix.S.IFDIR => .directory,
            std.posix.S.IFLNK => .sym_link,
            else => .unknown,
        };
    }
    const stat = try dir.statFile(io(), sub_path, .{});
    return stat.kind;
}

/// Canonical path via libc realpath on POSIX.
pub fn realPathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (is_posix and @import("builtin").os.tag != .linux) {
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        if (path.len >= path_buf.len) return error.NameTooLong;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        var out_buf: [std.posix.PATH_MAX]u8 = undefined;
        const resolved = std.posix.system.realpath(
            path_buf[0..path.len :0],
            &out_buf,
        ) orelse {
            // Capture errno before any other libc call:
            // ELOOP/EACCES/EMFILE are not FileNotFound.
            return errnoError(std.posix.errno(-1));
        };
        return allocator.dupe(u8, std.mem.sliceTo(resolved, 0));
    }
    return std.Io.Dir.realPathFileAbsoluteAlloc(io(), path, allocator);
}

/// Fill `entries` (name -> kind) by reading `dir` directly:
/// getdents64 on Linux, getdirentries64 on Darwin, std.Io
/// Reader elsewhere. Names are duped from `allocator`.
/// Errno is preserved (EACCES for an execute-only directory,
/// ENOTDIR for a file); Unexpected is only for a malformed
/// directory record.
pub fn readDirEntries(
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    entries: *std.StringHashMap(std.Io.File.Kind),
) !void {
    const os = @import("builtin").os.tag;
    if (os == .linux) {
        var buffer: [16 * 1024]u8 align(@alignOf(usize)) = undefined;
        while (true) {
            const rc = std.os.linux.getdents64(dir.handle, &buffer, buffer.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => |err| return errnoError(err),
            }
            if (rc == 0) break;
            var index: usize = 0;
            while (index < rc) {
                const entry: *align(1) std.os.linux.dirent64 = @ptrCast(&buffer[index]);
                // Kernel-trusted, but a zero/short reclen
                // would loop forever or read past the record.
                if (entry.reclen < @offsetOf(std.os.linux.dirent64, "name") or
                    index + entry.reclen > rc) return error.Unexpected;
                index += entry.reclen;
                const name_ptr: [*]u8 = @ptrCast(&entry.name);
                const padded = name_ptr[0 .. entry.reclen - @offsetOf(std.os.linux.dirent64, "name")];
                const name = std.mem.sliceTo(padded, 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const kind: std.Io.File.Kind = switch (entry.type) {
                    std.posix.DT.REG => .file,
                    std.posix.DT.DIR => .directory,
                    std.posix.DT.LNK => .sym_link,
                    else => .unknown,
                };
                try entries.put(try allocator.dupe(u8, name), kind);
            }
        }
        return;
    }
    if (os == .macos or os == .ios or os == .tvos or os == .watchos or os == .visionos) {
        var buffer: [16 * 1024]u8 align(@alignOf(usize)) = undefined;
        var seek: i64 = 0;
        while (true) {
            const rc = std.posix.system.getdirentries(dir.handle, &buffer, buffer.len, &seek);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => |err| return errnoError(err),
            }
            if (rc == 0) break;
            var index: usize = 0;
            const end: usize = @intCast(rc);
            while (index < end) {
                const entry = @as(*align(1) std.posix.system.dirent, @ptrCast(&buffer[index]));
                if (entry.reclen < @offsetOf(std.posix.system.dirent, "name") or
                    index + entry.reclen > end or
                    entry.namlen > entry.reclen - @offsetOf(std.posix.system.dirent, "name"))
                    return error.Unexpected;
                index += entry.reclen;
                if (entry.ino == 0) continue;
                const name = @as([*]u8, @ptrCast(&entry.name))[0..entry.namlen];
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const kind: std.Io.File.Kind = switch (entry.type) {
                    std.posix.DT.REG => .file,
                    std.posix.DT.DIR => .directory,
                    std.posix.DT.LNK => .sym_link,
                    else => .unknown,
                };
                try entries.put(try allocator.dupe(u8, name), kind);
            }
        }
        return;
    }
    var buffer: [16 * 1024]u8 align(@alignOf(usize)) = undefined;
    var dir_reader = std.Io.Dir.Reader.init(dir, &buffer);
    dir_reader.state = .reading;
    while (true) {
        const entry = (try dir_reader.next(io())) orelse break;
        try entries.put(try allocator.dupe(u8, entry.name), entry.kind);
    }
}

/// `openDirAbsolute` relative to an open directory handle,
/// preserving the failure (see there).
pub fn openDirAt(dir: std.Io.Dir, sub_path: []const u8) !std.Io.Dir {
    acquireOpen(false);
    defer releaseOpen();
    if (is_posix) {
        const fd = try std.posix.openat(dir.handle, sub_path, posix_flags, 0);
        return .{ .handle = fd };
    }
    return dir.openDir(io(), sub_path, .{ .iterate = true });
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
/// '<abs path>'`). The resolver's IoFailed diagnostics use the
/// same text.
pub fn errnoText(err: anyerror) struct { code: []const u8, message: []const u8 } {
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
        error.InputOutput => .{ .code = "EIO", .message = "input/output error" },
        error.DirNotEmpty => .{ .code = "ENOTEMPTY", .message = "directory not empty" },
        error.CrossDevice => .{ .code = "EXDEV", .message = "cross-device link not permitted" },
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
/// `profile_load` splits module-load time into disjoint
/// open/read/close/alloc submetrics; package.json reads pass
/// false so they do not contaminate file_load attribution.
fn beginFileLoad(profile_load: bool) i96 {
    return if (profile_load) profile.begin() else 0;
}

fn endFileLoad(metric: profile.Metric, start: i96, profile_load: bool) void {
    if (profile_load) profile.end(metric, start);
}

fn dupeFileLoad(
    allocator: std.mem.Allocator,
    data: []const u8,
    profile_load: bool,
) ![]u8 {
    const start = beginFileLoad(profile_load);
    defer endFileLoad(.file_load_alloc, start, profile_load);
    return allocator.dupe(u8, data);
}

const OpenFile = if (is_posix) std.posix.fd_t else std.Io.File;

/// The file_load_open timer brackets only the openat syscall:
/// the NUL-terminated path copy happens before the timer
/// starts, and no cache lock or lookup is inside it (dir
/// resolution is timed separately as file_load_dir_cache).
fn openFileAt(dir: std.Io.Dir, sub_path: []const u8, profile_load: bool) !OpenFile {
    if (is_posix) {
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        if (sub_path.len >= path_buf.len) return error.NameTooLong;
        @memcpy(path_buf[0..sub_path.len], sub_path);
        path_buf[sub_path.len] = 0;
        acquireOpen(profile_load);
        defer releaseOpen();
        const start = beginFileLoad(profile_load);
        const file = std.posix.openatZ(
            dir.handle,
            path_buf[0..sub_path.len :0],
            posix_flags,
            0,
        ) catch |err| {
            endFileLoad(.file_load_open, start, profile_load);
            return err;
        };
        endFileLoad(.file_load_open, start, profile_load);
        return file;
    }
    acquireOpen(profile_load);
    defer releaseOpen();
    const start = beginFileLoad(profile_load);
    const file = dir.openFile(io(), sub_path, .{ .allow_directory = false }) catch |err| {
        endFileLoad(.file_load_open, start, profile_load);
        return err;
    };
    endFileLoad(.file_load_open, start, profile_load);
    return file;
}

fn readFile(file: OpenFile, buf: []u8) !usize {
    if (is_posix) {
        const n = try std.posix.read(file, buf);
        if (n == 0) return error.EndOfStream;
        return n;
    }
    return file.readStreaming(io(), &.{buf});
}

fn closeFile(file: OpenFile) void {
    if (is_posix) {
        _ = std.posix.system.close(file);
    } else {
        file.close(io());
    }
}

pub fn readFileAlloc(
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    sub_path: []const u8,
    limit: ?usize,
    profile_load: bool,
) ![]u8 {
    profile.count(.file_open);
    const file = try openFileAt(dir, sub_path, profile_load);
    defer {
        profile.count(.file_close);
        const close_start = beginFileLoad(profile_load);
        closeFile(file);
        endFileLoad(.file_load_close, close_start, profile_load);
    }
    var stack_buf: [8192]u8 = undefined;
    profile.count(.file_read);
    const first_read_start = beginFileLoad(profile_load);
    const first = readFile(file, &stack_buf) catch |err| switch (err) {
        error.EndOfStream => {
            endFileLoad(.file_load_read, first_read_start, profile_load);
            return dupeFileLoad(allocator, "", profile_load);
        },
        else => |e| {
            endFileLoad(.file_load_read, first_read_start, profile_load);
            return e;
        },
    };
    endFileLoad(.file_load_read, first_read_start, profile_load);
    if (profile_load) profile.addBytes(.file_load_read, first);
    if (limit) |cap| {
        if (first > cap) return error.StreamTooLong;
    }
    if (first < stack_buf.len) {
        return dupeFileLoad(allocator, stack_buf[0..first], profile_load);
    }
    var list: std.ArrayList(u8) = .empty;
    {
        const alloc_start = beginFileLoad(profile_load);
        list.appendSlice(allocator, &stack_buf) catch |err| {
            endFileLoad(.file_load_alloc, alloc_start, profile_load);
            return err;
        };
        endFileLoad(.file_load_alloc, alloc_start, profile_load);
    }
    while (true) {
        {
            const alloc_start = beginFileLoad(profile_load);
            list.ensureUnusedCapacity(allocator, 8192) catch |err| {
                endFileLoad(.file_load_alloc, alloc_start, profile_load);
                return err;
            };
            endFileLoad(.file_load_alloc, alloc_start, profile_load);
        }
        const spare = list.unusedCapacitySlice();
        profile.count(.file_read);
        const read_start = beginFileLoad(profile_load);
        const n = readFile(file, spare) catch |err| switch (err) {
            error.EndOfStream => {
                endFileLoad(.file_load_read, read_start, profile_load);
                break;
            },
            else => |e| {
                endFileLoad(.file_load_read, read_start, profile_load);
                return e;
            },
        };
        endFileLoad(.file_load_read, read_start, profile_load);
        if (profile_load) profile.addBytes(.file_load_read, n);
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
        closeDir(dir);
        root_dir_cached = null;
        root_dir_root_len = 0;
    }
    if (root.len > root_dir_root_buf.len) return null;
    profile.count(.dir_open);
    profile.count(.dir_open_root);
    // Fallback caller: catch-all and load by path instead;
    // a failed open is not negative-cached.
    const dir = openDirAbsolute(root) catch return null;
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
/// Profiled under file_load, split into disjoint
/// dir_cache/open/read/close/alloc/utf8 submetrics plus
/// residual path work, cumulative across discovery threads
/// (so it can exceed wall time; it is not host RPC).
pub fn loadFile(allocator: std.mem.Allocator, root: []const u8, path: []const u8) ?[]const u8 {
    return loadFileImpl(allocator, root, path, true);
}

/// Binary variant for CSS url() assets: no lossy UTF-8 pass,
/// so fonts/images survive byte-for-byte.
pub fn loadFileBytes(allocator: std.mem.Allocator, root: []const u8, path: []const u8) ?[]const u8 {
    return loadFileImpl(allocator, root, path, false);
}

fn loadFileImpl(allocator: std.mem.Allocator, root: []const u8, path: []const u8, lossy: bool) ?[]const u8 {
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
    // Thread-local cache in front of the shared dir cache;
    // module files cluster in few directories. Falls back
    // to the root-relative path.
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
    if (!lossy) return data;
    profile.addBytes(.file_load_utf8, data.len);
    const utf8_start = profile.begin();
    defer profile.end(.file_load_utf8, utf8_start);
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

// Per-directory handles: a thread-local cache in front of a
// shared global cache. The TLS cache alone (4096 hash-indexed
// entries per thread) still thrashed at 19k modules: 8
// workers each re-opened the same ~1k directories, and
// collisions evicted handles that were about to be reused --
// ~8k dir opens for ~1k directories, most of the system CPU
// on macOS. Now a TLS miss consults the shared cache first
// (one read-locked hash lookup, no syscall on a hit) and
// only a shared miss opens the directory, once per build.
// Shared handles are never evicted or closed during a build
// (another thread may be openat-ing through one), so the
// cache is capped; past the cap, loads fall back to the
// TLS-owned handle behavior. `resetDirCache` closes shared
// handles between builds and bumps the generation so stale
// TLS entries (pointing at closed fds) never hit.
const DirCacheEntry = struct {
    handle: ?std.Io.Dir = null,
    shared: bool = false,
    generation: u64 = 0,
    hash: u64 = 0,
    key: []const u8 = "",
};
threadlocal var dir_cache: [4096]DirCacheEntry = @splat(.{});

const shared_dir_cap = 8192;
var shared_dir_generation: std.atomic.Value(u64) = .init(1);
/// 32-way sharded shared dir cache: one RW mutex for the
/// whole cache put every worker's dir lookup on one lock word.
const SharedDirShard = struct {
    mutex: spin.RwMutex = .init,
    map: ?std.HashMap(
        []const u8,
        ?std.Io.Dir,
        SharedDirContext,
        std.hash_map.default_max_load_percentage,
    ) = null,
};
var shared_dir_shards: [32]SharedDirShard = @splat(.{});

fn sharedDirShard(hash: u64) *SharedDirShard {
    return &shared_dir_shards[@intCast(hash & 31)];
}
const SharedDirAdapted = struct { hash: u64, key: []const u8 };
const SharedDirAdaptedContext = struct {
    pub fn hash(_: SharedDirAdaptedContext, adapted: SharedDirAdapted) u64 {
        return adapted.hash;
    }
    pub fn eql(_: SharedDirAdaptedContext, adapted: SharedDirAdapted, key: []const u8) bool {
        return std.mem.eql(u8, adapted.key, key);
    }
};

const SharedDirContext = struct {
    pub fn hash(_: SharedDirContext, key: []const u8) u64 {
        return std.hash.Wyhash.hash(0, key);
    }
    pub fn eql(_: SharedDirContext, a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

fn sharedDirGet(abs_dir: []const u8, hash: u64) ?DirHandle {
    const shard = sharedDirShard(hash);
    shard.mutex.lockRead();
    defer shard.mutex.unlockRead();
    const map = &(shard.map orelse return null);
    const entry = map.getEntryAdapted(SharedDirAdapted{ .hash = hash, .key = abs_dir }, SharedDirAdaptedContext{}) orelse return null;
    const handle = entry.value_ptr.* orelse return null;
    return .{ .handle = handle, .shared = true, .key = entry.key_ptr.* };
}

/// Shared handle for an absolute directory, opening and
/// caching it on first use. Resolver probes (package.json,
/// stat, listings' parent) reuse the same handles module
/// loading uses, so a directory is opened once per build
/// across both. Null past the cap or on open failure;
/// callers fall back to path-based operations.
pub fn sharedDirHandle(allocator: std.mem.Allocator, abs_dir: []const u8) ?std.Io.Dir {
    if (!std.fs.path.isAbsolute(abs_dir)) {
        profile.count(.dir_cache_shared_bypass);
        return null;
    }
    const resolved = (sharedDirOpen(allocator, abs_dir, std.hash.Wyhash.hash(0, abs_dir), .shared) catch return null) orelse return null;
    return if (resolved.shared) resolved.handle else blk: {
        profile.count(.dir_close);
        closeDir(resolved.handle);
        break :blk null;
    };
}

/// Like `sharedDirHandle`, but the caller keeps an uncached
/// handle past the cap (closing it when `shared` is false)
/// and open failures propagate for classification. Directory
/// listings use this so a listed directory's fd is the same
/// one module loading openats through -- one dir open per
/// directory per build, not one for the listing plus one
/// for loads. Null only for a non-absolute path.
pub fn adoptDirHandle(allocator: std.mem.Allocator, abs_dir: []const u8) !?DirHandle {
    if (!std.fs.path.isAbsolute(abs_dir)) return null;
    return sharedDirOpen(allocator, abs_dir, std.hash.Wyhash.hash(0, abs_dir), .shared);
}

/// Rewind a directory handle before iterating it. A shared
/// handle's offset survives a previous listing read (retry
/// after a partial/failed read would see EOF); openat
/// through the handle ignores the offset. Callers must
/// hold whatever exclusion keeps two listings of one
/// directory from interleaving (the listing cache's
/// single-flight slot).
pub fn rewindDir(dir: std.Io.Dir) void {
    if (is_posix) {
        _ = std.posix.system.lseek(dir.handle, 0, std.posix.SEEK.SET);
    }
}

/// Insert `handle` if absent and under the cap. Returns the
/// handle to use and whether the shared cache owns it; on a
/// race the existing handle wins and the caller closes its
/// duplicate. Past the cap the caller owns the handle.
pub const DirHandle = struct { handle: std.Io.Dir, shared: bool, key: []const u8 = "" };
const DirOpenOrigin = enum { shared, load };

fn countDirOpenDuplicate(origin: DirOpenOrigin) void {
    profile.count(switch (origin) {
        .shared => .dir_open_shared_duplicate,
        .load => .dir_open_load_duplicate,
    });
}

fn countDirOpenUncached(origin: DirOpenOrigin) void {
    profile.count(switch (origin) {
        .shared => .dir_open_shared_uncached,
        .load => .dir_open_load_uncached,
    });
}

fn sharedDirPut(
    abs_dir: []const u8,
    hash: u64,
    handle: std.Io.Dir,
    origin: DirOpenOrigin,
) DirHandle {
    var duplicate: ?std.Io.Dir = null;
    const shard = sharedDirShard(hash);
    const result: DirHandle = blk: {
        shard.mutex.lock();
        defer shard.mutex.unlock();
        const map = &shard.map.?;
        if (map.getEntryAdapted(SharedDirAdapted{ .hash = hash, .key = abs_dir }, SharedDirAdaptedContext{})) |entry| {
            if (entry.value_ptr.*) |existing| {
                countDirOpenDuplicate(origin);
                duplicate = handle;
                break :blk .{ .handle = existing, .shared = true, .key = entry.key_ptr.* };
            }
            entry.value_ptr.* = handle;
            break :blk .{ .handle = handle, .shared = true, .key = entry.key_ptr.* };
        }
        countDirOpenUncached(origin);
        break :blk .{ .handle = handle, .shared = false };
    };
    if (duplicate) |dup| {
        profile.count(.dir_close);
        closeDir(dup);
    }
    return result;
}

/// Claim the single-flight open for `abs_dir`. Returns the
/// existing handle, or null with `claimed` set (caller opens,
/// then sharedDirPut / sharedDirAbandon), or null unclaimed
/// when another thread's open is in flight or past the cap.
fn sharedDirClaim(
    allocator: std.mem.Allocator,
    abs_dir: []const u8,
    hash: u64,
    claimed: *bool,
) ?DirHandle {
    claimed.* = false;
    const shard = sharedDirShard(hash);
    shard.mutex.lock();
    defer shard.mutex.unlock();
    if (shard.map == null) {
        shard.map = std.HashMap(
            []const u8,
            ?std.Io.Dir,
            SharedDirContext,
            std.hash_map.default_max_load_percentage,
        ).init(bump.allocator());
        shard.map.?.ensureTotalCapacity(64) catch {};
    }
    const map = &shard.map.?;
    if (map.getEntryAdapted(SharedDirAdapted{ .hash = hash, .key = abs_dir }, SharedDirAdaptedContext{})) |entry| {
        const existing = entry.value_ptr.* orelse return null;
        return .{ .handle = existing, .shared = true, .key = entry.key_ptr.* };
    }
    if (map.count() >= shared_dir_cap / 32) return null;
    const key = allocator.dupe(u8, abs_dir) catch return null;
    const entry = map.getOrPutAdapted(SharedDirAdapted{ .hash = hash, .key = key }, SharedDirAdaptedContext{}) catch return null;
    if (entry.found_existing) return null;
    entry.key_ptr.* = key;
    entry.value_ptr.* = null;
    claimed.* = true;
    return null;
}

fn sharedDirAbandon(abs_dir: []const u8, hash: u64) void {
    const shard = sharedDirShard(hash);
    shard.mutex.lock();
    defer shard.mutex.unlock();
    if (shard.map) |*map| {
        if (map.getEntryAdapted(SharedDirAdapted{ .hash = hash, .key = abs_dir }, SharedDirAdaptedContext{})) |entry| {
            if (entry.value_ptr.* == null) _ = map.removeAdapted(SharedDirAdapted{ .hash = hash, .key = abs_dir }, SharedDirAdaptedContext{});
        }
    }
}

/// Shared directory open, double-checked insert: no lock
/// across openDirAbsolute. A striped single-flight lock
/// here made unrelated directories sharing a stripe wait
/// out a whole open (~100us on macOS) spinning/yielding.
/// Racing opens of one directory both open; sharedDirPut
/// keeps the first and closes the duplicate outside its
/// lock. Opens by absolute path; callers then
/// openat(handle, basename) -- one component, no traversal.
/// A failed open is not negative-cached: callers fall back
/// to path-based operations, which surface any real error
/// (an execute-only directory still stats/opens by path).
fn sharedDirOpen(
    allocator: std.mem.Allocator,
    abs_dir: []const u8,
    hash: u64,
    origin: DirOpenOrigin,
) !?DirHandle {
    if (sharedDirGet(abs_dir, hash)) |found| {
        profile.count(switch (origin) {
            .shared => .dir_cache_shared_hit,
            .load => .dir_cache_load_shared_hit,
        });
        return found;
    }
    profile.count(switch (origin) {
        .shared => .dir_cache_shared_miss,
        .load => .dir_cache_load_shared_miss,
    });
    var claimed = false;
    if (sharedDirClaim(allocator, abs_dir, hash, &claimed)) |found| {
        return found;
    }
    if (!claimed) {
        // Another thread is opening this directory (or the
        // cache is at cap): wait for its handle rather than
        // duplicating the open. The opener always publishes
        // or abandons; the bound is a safety net, after
        // which we open uncached.
        var spins: usize = 0;
        while (spins < 100_000) : (spins += 1) {
            std.Thread.yield() catch {};
            if (sharedDirGet(abs_dir, hash)) |found| {
                return found;
            }
            if (sharedDirClaim(allocator, abs_dir, hash, &claimed)) |found| {
                return found;
            }
            if (claimed) break;
        }
    }
    profile.count(.dir_open);
    profile.count(switch (origin) {
        .shared => .dir_open_shared,
        .load => .dir_open_load,
    });
    const opened = openDirAbsolute(abs_dir) catch |err| {
        if (claimed) sharedDirAbandon(abs_dir, hash);
        return err;
    };
    if (!claimed) {
        countDirOpenUncached(origin);
        const key = allocator.dupe(u8, abs_dir) catch abs_dir;
        return .{ .handle = opened, .shared = false, .key = key };
    }
    return sharedDirPut(abs_dir, hash, opened, origin);
}

/// Lexically clean an absolute path in place into `buf`:
/// collapse empty and `.` components so the same directory
/// shares one cache entry and one open. `..` components are
/// KEPT, never collapsed: collapsing `root/src/../lib` to
/// `root/lib` loads the wrong file when `src` is a symlink
/// (the kernel resolves `..` from the symlink target's
/// parent). Keeping `..` costs a separate cache entry for
/// that spelling; openat traversal resolves it correctly.
/// Returns null on overflow or a form we do not clean
/// (UNC, drive-relative), and the caller falls back to the
/// uncleaned path.
fn cleanAbsPath(buf: []u8, path: []const u8) ?[]const u8 {
    const sep = std.fs.path.sep;
    var rest = path;
    var out_len: usize = 0;
    if (sep == '\\') {
        // Windows: keep a drive prefix (`C:`) verbatim;
        // UNC (`\\server\share`) and drive-relative
        // (`C:foo`) forms fall back uncleaned.
        if (rest.len >= 2 and rest[1] == ':') {
            if (rest.len < 3 or (rest[2] != '\\' and rest[2] != '/')) return null;
            if (buf.len < 2) return null;
            @memcpy(buf[0..2], rest[0..2]);
            out_len = 2;
            rest = rest[2..];
        } else if (rest.len >= 2 and
            (rest[0] == '\\' or rest[0] == '/') and
            (rest[1] == '\\' or rest[1] == '/')) return null;
    }
    var i: usize = 0;
    while (i < rest.len) {
        var j = i;
        while (j < rest.len and rest[j] != '/' and (sep == '/' or rest[j] != '\\')) j += 1;
        const part = rest[i..j];
        i = j + 1;
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (out_len + 1 + part.len > buf.len) return null;
        buf[out_len] = sep;
        @memcpy(buf[out_len + 1 ..][0..part.len], part);
        out_len += 1 + part.len;
    }
    if (out_len == 0 or (sep == '\\' and out_len == 2)) {
        // Filesystem root (or drive root).
        if (out_len + 1 > buf.len) return null;
        buf[out_len] = sep;
        out_len += 1;
    }
    return buf[0..out_len];
}

/// Close shared directory handles between builds. Call only
/// when no worker is loading (graph.build, after discovery
/// joins, before bump.reset unmaps the map buckets/keys).
/// Known limitation: uncached TLS handles from a prior
/// generation are not closed here (only their owning thread
/// may touch them, and it may be gone); they leak one fd
/// per evicted slot per build in a long-lived process. The
/// core is one build per process today.
pub fn resetDirCache() void {
    _ = shared_dir_generation.fetchAdd(1, .release);
    for (&shared_dir_shards) |*shard| {
        shard.mutex.lock();
        defer shard.mutex.unlock();
        if (shard.map) |*map| {
            var it = map.valueIterator();
            while (it.next()) |handle| {
                if (handle.*) |dir| {
                    profile.count(.dir_close);
                    closeDir(dir);
                }
            }
            shard.map = null;
        }
    }
}

const LoadDir = struct {
    handle: std.Io.Dir,
    /// Open basename(path) under handle; otherwise the
    /// caller's fallback sub_path under the fallback dir.
    use_basename: bool,
};

/// Directory resolution for one module load, timed as
/// file_load_dir_cache by the caller: path cleaning, TLS
/// probe, shared-cache shard lock waits, and the dir open
/// on a shared miss. Split from the read so this metric and
/// file_load_open (the openat syscall only) are disjoint.
fn resolveDirForLoad(
    allocator: std.mem.Allocator,
    root: []const u8,
    path: []const u8,
    fallback_dir: std.Io.Dir,
) LoadDir {
    // Resolve the module's directory to a cleaned absolute
    // path, then openat(cached_dir_fd, basename): exactly one
    // path component per file open, no traversal, for both
    // root-relative and absolute module paths.
    const fallback: LoadDir = .{ .handle = fallback_dir, .use_basename = false };
    const dir_part = std.fs.path.dirname(path) orelse {
        profile.count(.dir_cache_load_bypass);
        return fallback;
    };
    var join_buf: [2048]u8 = undefined;
    const joined: []const u8 = if (std.fs.path.isAbsolute(path))
        dir_part
    else blk: {
        const root_trimmed = std.mem.trimEnd(u8, root, "/\\");
        if (root_trimmed.len + 1 + dir_part.len > join_buf.len) {
            profile.count(.dir_cache_load_bypass);
            return fallback;
        }
        @memcpy(join_buf[0..root_trimmed.len], root_trimmed);
        join_buf[root_trimmed.len] = std.fs.path.sep;
        @memcpy(join_buf[root_trimmed.len + 1 ..][0..dir_part.len], dir_part);
        break :blk join_buf[0 .. root_trimmed.len + 1 + dir_part.len];
    };
    var clean_buf: [2048]u8 = undefined;
    const abs_dir = cleanAbsPath(&clean_buf, joined) orelse {
        profile.count(.dir_cache_load_bypass);
        return fallback;
    };
    const hash = std.hash.Wyhash.hash(0, abs_dir);
    const home = @as(usize, @intCast(hash & (dir_cache.len - 1)));
    const generation = shared_dir_generation.load(.acquire);
    var probe: usize = 0;
    while (probe < 8) : (probe += 1) {
        const entry = &dir_cache[(home + probe) & (dir_cache.len - 1)];
        if (entry.handle == null or entry.generation != generation) break;
        if (entry.hash == hash and std.mem.eql(u8, entry.key, abs_dir)) {
            profile.count(.dir_cache_load_tls_hit);
            return .{ .handle = entry.handle.?, .use_basename = true };
        }
    }
    const resolved = (sharedDirOpen(allocator, abs_dir, hash, .load) catch
        return fallback) orelse return fallback;
    var slot = &dir_cache[home];
    probe = 0;
    while (probe < 8) : (probe += 1) {
        const entry = &dir_cache[(home + probe) & (dir_cache.len - 1)];
        if (entry.handle == null or entry.generation != generation) {
            slot = entry;
            break;
        }
    }
    if (slot.handle) |old| {
        if (!slot.shared and slot.generation == generation) {
            profile.count(.dir_close);
            closeDir(old);
        }
    }
    slot.hash = hash;
    slot.key = resolved.key;
    slot.handle = resolved.handle;
    slot.shared = resolved.shared;
    slot.generation = generation;
    return .{ .handle = resolved.handle, .use_basename = true };
}

fn readViaDirCache(
    allocator: std.mem.Allocator,
    root: []const u8,
    path: []const u8,
    fallback_dir: std.Io.Dir,
    sub_path: []const u8,
) ![]u8 {
    const dir_start = profile.begin();
    const resolved = resolveDirForLoad(allocator, root, path, fallback_dir);
    profile.end(.file_load_dir_cache, dir_start);
    const open_path = if (resolved.use_basename)
        std.fs.path.basename(path)
    else
        sub_path;
    return readFileAlloc(allocator, resolved.handle, open_path, null, true);
}
