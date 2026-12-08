//! Build-lifetime bump arena: one thread-safe allocator for
//! everything a build allocates (graph state, module trees and
//! their scratch, resolver caches, emitted code).
//!
//! Why not smp_allocator / per-worker ArenaAllocators: at
//! 19k modules the core did ~1.5 mmap+munmap per module.
//! Every module tree owned an arena backed by smp_allocator,
//! so tree chunk allocations and yuku scratch alloc/free pairs
//! (semantic, traverser) churned smp slabs back to the OS,
//! and system time dominated the build (2.5s system vs 1.25s
//! user on an M1). Here threads carve thread-local blocks
//! (1MB) out of large mmap chunks (16MB doubling to
//! 64MB) with one atomic fetchAdd per block, then bump
//! locally with no atomics at all: a fetchAdd per allocation
//! put every worker on one cache line and resolve time
//! tripled on an M1. Free is a no-op and the whole arena
//! is unmapped wholesale by
//! `reset()` at the start of the next build, after all worker
//! threads have joined. Nothing allocated here may outlive a
//! build: the manifest/error slices returned by graph.build
//! are valid until the next build starts.
//!
//! Growth-heavy structures (ArrayLists, hash maps) leak their
//! old buffers into the arena on growth, exactly as they did
//! under ArenaAllocator; that is the accepted cost of
//! wholesale freeing.

const std = @import("std");
const profile = @import("profile.zig");
const spin = @import("spin.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const Chunk = struct {
    base: [*]u8,
    len: usize,
    offset: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    next: ?*Chunk = null,
};

const first_chunk_len = 16 * 1024 * 1024;
// Capped well below the old 256MB: reserved-but-untouched
// chunk tails (and race-loser chunks from installChunk)
// showed up as >1.5GB reserved for a 6k-module synthetic
// build. 64MB chunks still amortize mmap to noise.
const max_chunk_len = 64 * 1024 * 1024;
/// Thread-local block carved from the global chunk per refill.
const local_block_len = 1024 * 1024;
/// Allocations larger than this bypass the local block (they
/// would waste most of it) and reserve globally.
const local_max_len = 128 * 1024;

var current: std.atomic.Value(?*Chunk) = std.atomic.Value(?*Chunk).init(null);
/// Lock-free stack of every chunk (for reset): CAS push in
/// newChunk, atomic exchange in reset (single-threaded then).
var chunks: std.atomic.Value(?*Chunk) = std.atomic.Value(?*Chunk).init(null);
/// Chunk installs attempted so far (race losers and
/// allocation failures included); sizes double per attempt
/// without a lock around the size counter. Counting
/// attempts only makes later chunks reach the cap sooner.
var chunk_installs: std.atomic.Value(usize) = .init(0);
/// Bumped by reset(); thread-local blocks from an older
/// generation point into unmapped chunks and are discarded.
var generation: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

threadlocal var local_cursor: usize = 0;
threadlocal var local_end: usize = 0;
threadlocal var local_generation: u64 = 0;

/// Per-thread scratch arena for transient per-module work
/// (mangling maps/lists): reset per module and reuse faulted
/// pages instead of accumulating every module's scratch in
/// the build-lifetime bump arena. Callers must not let
/// scratch allocations escape the reset scope.
threadlocal var scratch_arena: ?std.heap.ArenaAllocator = null;

pub fn scratchReset() Allocator {
    if (scratch_arena == null) {
        scratch_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    }
    _ = scratch_arena.?.reset(.retain_capacity);
    return scratch_arena.?.allocator();
}

/// Profile-only allocation accounting: bytes/calls requested
/// through the allocator interface (tree-arena chunk requests
/// included, so this is capacity asked for, not live data),
/// and bytes reserved from the OS in chunks. The gap between
/// requested and peak RSS is untouched chunk tails; the gap
/// between requested and live data is arena/hash-map growth
/// waste retained until reset.
var stat_requested_bytes: std.atomic.Value(u64) = .init(0);
var stat_alloc_calls: std.atomic.Value(u64) = .init(0);
var stat_reserved_bytes: std.atomic.Value(u64) = .init(0);
var stat_chunks: std.atomic.Value(u64) = .init(0);
/// Requested bytes/calls by size bucket (<=64, <=256, <=1K,
/// <=4K, <=16K, <=64K, >64K): tells arena-chunk capacity
/// (large buckets) from hash-map/list growth (small).
var stat_bucket_bytes: [7]std.atomic.Value(u64) = @splat(.init(0));
var stat_bucket_calls: [7]std.atomic.Value(u64) = @splat(.init(0));
/// Cursor advance not in requested: tree slack reservations
/// and resize growth into them (touched, so RSS-relevant).
var stat_slack_bytes: std.atomic.Value(u64) = .init(0);
var stat_resize_bytes: std.atomic.Value(u64) = .init(0);
threadlocal var tls_gen: u64 = 0;
threadlocal var tls_requested: u64 = 0;
threadlocal var tls_calls: u64 = 0;
threadlocal var tls_bucket_bytes: [7]u64 = @splat(0);
threadlocal var tls_bucket_calls: [7]u64 = @splat(0);
fn tlsCheck() void {
    const gen = generation.load(.acquire);
    if (tls_gen != gen) {
        tls_gen = gen;
        tls_requested = 0;
        tls_calls = 0;
        tls_bucket_bytes = @splat(0);
        tls_bucket_calls = @splat(0);
    }
}
pub fn flushTls() void {
    if (!profile.enabled()) return;
    tlsCheck();
    if (tls_requested != 0) _ = stat_requested_bytes.fetchAdd(tls_requested, .monotonic);
    if (tls_calls != 0) _ = stat_alloc_calls.fetchAdd(tls_calls, .monotonic);
    for (0..7) |i| {
        if (tls_bucket_bytes[i] != 0) _ = stat_bucket_bytes[i].fetchAdd(tls_bucket_bytes[i], .monotonic);
        if (tls_bucket_calls[i] != 0) _ = stat_bucket_calls[i].fetchAdd(tls_bucket_calls[i], .monotonic);
        tls_bucket_bytes[i] = 0;
        tls_bucket_calls[i] = 0;
    }
    tls_requested = 0;
    tls_calls = 0;
}

pub const Stats = struct {
    requested_bytes: u64,
    alloc_calls: u64,
    reserved_bytes: u64,
    chunks: u64,
    bucket_bytes: [7]u64,
    bucket_calls: [7]u64,
    slack_bytes: u64 = 0,
    resize_bytes: u64 = 0,
};

pub fn stats() Stats {
    flushTls();
    var bucket_bytes: [7]u64 = undefined;
    var bucket_calls: [7]u64 = undefined;
    for (0..7) |i| {
        bucket_bytes[i] = stat_bucket_bytes[i].load(.monotonic);
        bucket_calls[i] = stat_bucket_calls[i].load(.monotonic);
    }
    return .{
        .requested_bytes = stat_requested_bytes.load(.monotonic),
        .alloc_calls = stat_alloc_calls.load(.monotonic),
        .reserved_bytes = stat_reserved_bytes.load(.monotonic),
        .chunks = stat_chunks.load(.monotonic),
        .bucket_bytes = bucket_bytes,
        .bucket_calls = bucket_calls,
        .slack_bytes = stat_slack_bytes.load(.monotonic),
        .resize_bytes = stat_resize_bytes.load(.monotonic),
    };
}

/// Unmap every chunk. Call only when no thread is allocating
/// (build start, after discovery/parallel workers joined).
pub fn reset() void {
    _ = generation.fetchAdd(1, .release);
    var chunk = chunks.swap(null, .acq_rel);
    while (chunk) |c| {
        const next = c.next;
        std.heap.page_allocator.free(c.base[0..c.len]);
        std.heap.page_allocator.destroy(c);
        chunk = next;
    }
    current.store(null, .release);
    chunk_installs.store(0, .release);
    stat_requested_bytes.store(0, .monotonic);
    stat_alloc_calls.store(0, .monotonic);
    stat_reserved_bytes.store(0, .monotonic);
    stat_chunks.store(0, .monotonic);
    stat_slack_bytes.store(0, .monotonic);
    stat_resize_bytes.store(0, .monotonic);
    for (&stat_bucket_bytes) |*value| value.store(0, .monotonic);
    for (&stat_bucket_calls) |*value| value.store(0, .monotonic);
}

pub fn allocator() Allocator {
    return .{ .ptr = undefined, .vtable = &vtable };
}

const vtable: Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

fn newChunk(len: usize) ?*Chunk {
    const base = std.heap.page_allocator.alloc(u8, len) catch return null;
    const chunk = std.heap.page_allocator.create(Chunk) catch {
        std.heap.page_allocator.free(base);
        return null;
    };
    chunk.* = .{ .base = base.ptr, .len = len };
    if (profile.enabled()) {
        _ = stat_reserved_bytes.fetchAdd(len, .monotonic);
        _ = stat_chunks.fetchAdd(1, .monotonic);
    }
    while (true) {
        const head = chunks.load(.acquire);
        chunk.next = head;
        if (chunks.cmpxchgWeak(head, chunk, .acq_rel, .acquire) == null) break;
    }
    return chunk;
}

var install_mutex: spin.Mutex = .init;

/// Install a fresh current chunk unless another thread beat
/// us to it. Serialized: racing installers used to each mmap
/// a 64MB chunk before the CAS and strand the losers fully
/// unused (reserved, never touched) until reset.
fn installChunk(stale: ?*Chunk) ?*Chunk {
    install_mutex.lock();
    defer install_mutex.unlock();
    const cur = current.load(.acquire);
    if (cur != stale) return cur;
    const installs = chunk_installs.fetchAdd(1, .monotonic);
    const shift: u6 = @intCast(@min(installs, 2));
    const size = @min(@as(usize, first_chunk_len) << shift, @as(usize, max_chunk_len));
    const chunk = newChunk(size) orelse return null;
    current.store(chunk, .release);
    return chunk;
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    account(len);
    const align_bytes = alignment.toByteUnits();
    if (len <= local_max_len) {
        const gen = generation.load(.acquire);
        if (local_generation != gen) {
            local_generation = gen;
            local_cursor = 0;
            local_end = 0;
        }
        const addr = std.mem.alignForward(usize, local_cursor, align_bytes);
        if (addr + len <= local_end) {
            local_cursor = addr + len;
            return @ptrFromInt(addr);
        }
        // Refill: one global reservation serves thousands of
        // local bumps. The old block's tail is wasted (at
        // most one block per thread per build phase).
        const block = allocGlobal(local_block_len, 64) orelse
            return allocGlobal(len, align_bytes);
        local_cursor = @intFromPtr(block);
        local_end = local_cursor + local_block_len;
        const aligned = std.mem.alignForward(usize, local_cursor, align_bytes);
        local_cursor = aligned + len;
        return @ptrFromInt(aligned);
    }
    return allocGlobal(len, align_bytes);
}

fn allocGlobal(len: usize, align_bytes: usize) ?[*]u8 {
    // Oversized allocations get a dedicated chunk so they do
    // not evict the current chunk's remaining space.
    if (len + align_bytes > max_chunk_len / 2) {
        const chunk = newChunk(len + align_bytes) orelse return null;
        return @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(chunk.base), align_bytes));
    }
    while (true) {
        const chunk = current.load(.acquire) orelse
            installChunk(null) orelse return null;
        // Reserve len + alignment slack, then align up inside
        // the reservation. Racing threads that reserve past
        // the end waste only the chunk tail.
        const reserve = len + align_bytes;
        const start = chunk.offset.fetchAdd(reserve, .monotonic);
        const addr = std.mem.alignForward(usize, @intFromPtr(chunk.base) + start, align_bytes);
        if (addr + len <= @intFromPtr(chunk.base) + chunk.len) {
            return @ptrFromInt(addr);
        }
        _ = installChunk(chunk) orelse return null;
    }
}

fn resize(_: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
    if (new_len <= memory.len) return true;
    // Grow in place when this allocation is the most recent
    // bump on this thread: the bytes after it are the unused
    // tail of the thread-local block. This is the tree-arena
    // case -- yuku's ArenaAllocator asks its child (this
    // allocator) to resize its chunk before allocating a new
    // 1.5x chunk, and a module is prepared on one thread, so
    // the chunk is normally the last bump. Without this,
    // every tree paid a chain of ever-larger arena chunks
    // (requested bytes ~100KB for a 500-byte module), all
    // retained until reset. Shrinking does not rewind the
    // cursor: the freed tail may already have been handed
    // out as part of a later allocation's alignment slack,
    // and callers that shrink then grow again (ArrayList)
    // still see their full original slice.
    const gen = generation.load(.acquire);
    if (local_generation != gen) return false;
    const start = @intFromPtr(memory.ptr);
    if (start + memory.len != local_cursor) return false;
    if (start + new_len > local_end) return false;
    local_cursor = start + new_len;
    return true;
}

fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    return if (resize(undefined, memory, alignment, new_len, ret_addr))
        memory.ptr
    else
        null;
}

fn free(_: *anyopaque, _: []u8, _: Alignment, _: usize) void {}

/// Child allocator for one yuku tree arena, with virtual slack.
///
/// A tree's ArenaAllocator grows geometrically: each new chunk
/// is 1.5x (previous + need), and every chunk is retained
/// until build end. For a ~500-byte module that requested
/// ~76KB in two 16-64KB chunks (synthetic histogram: bucket5
/// was 460MB of 613MB requested) for maybe 35KB live, and the
/// touched pages of those chunks are the page-fault/system
/// cost at 19k modules. ArenaAllocator first tries to resize
/// its current chunk in place through the child allocator;
/// that only succeeds when the chunk happens to be the last
/// bump on the thread, which interleaved graph allocations
/// usually defeat.
///
/// This wrapper reserves slack after the arena's first chunk:
/// the reservation advances the bump cursor (virtual space in
/// already-mmap'd chunks; untouched pages never fault), and
/// resize of that chunk then always succeeds up to the
/// reservation, so the arena stays a single chunk sized to
/// what the tree actually touches. Requested-bytes accounting
/// counts what the arena asked for, not the slack; reserved
/// bytes show the virtual cost.
///
/// Sizing: live tree bytes scale with yuku's node capacity
/// estimate (max(256, len/2) nodes) plus semantic arrays.
/// The first chunk is already 1.5x the node buffer; semantic
/// growth past it is a fraction of the chunk for typical
/// modules, so reserve max(48KB, 2x first chunk) capped at
/// 8MB (was 64KB/4x: ~120KB virtual per small tree, the
/// dominant reserved-bytes term at 20k modules); beyond
/// that the arena allocates further chunks normally.
const TreeChild = struct {
    base: ?[*]u8 = null,
    capacity: usize = 0,

    const vtable: Allocator.VTable = .{
        .alloc = treeAlloc,
        .resize = treeResize,
        .remap = treeRemap,
        .free = free,
    };

    fn treeAlloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TreeChild = @ptrCast(@alignCast(ctx));
        // First large allocation is the arena's first chunk
        // (node capacity); reserve slack behind it. Small
        // allocations (direct scratch via child_allocator)
        // and later arena chunks go through the bump arena.
        if (self.base == null and len >= 4096) {
            // Clamp before multiplying (len * 4 overflows for
            // a huge first chunk); honor alignments past 64.
            const capped: usize = @min(len, 4 * 1024 * 1024);
            const reserve = @max(len, @min(@max(48 * 1024, capped * 2), 8 * 1024 * 1024));
            const ptr = allocGlobal(reserve, @max(64, alignment.toByteUnits())) orelse return null;
            self.base = ptr;
            self.capacity = reserve;
            account(len);
            if (profile.enabled()) _ = stat_slack_bytes.fetchAdd(reserve - len, .monotonic);
            return ptr;
        }
        return alloc(undefined, len, alignment, ret_addr);
    }

    fn treeResize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TreeChild = @ptrCast(@alignCast(ctx));
        if (self.base != null and memory.ptr == self.base.?) {
            if (new_len > self.capacity) return false;
            if (profile.enabled() and new_len > memory.len)
                _ = stat_resize_bytes.fetchAdd(new_len - memory.len, .monotonic);
            return true;
        }
        return resize(undefined, memory, alignment, new_len, ret_addr);
    }

    fn treeRemap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (treeResize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }
};

fn account(len: usize) void {
    if (!profile.enabled()) return;
    tlsCheck();
    tls_requested += len;
    tls_calls += 1;
    const bucket: usize = if (len <= 64)
        0
    else if (len <= 256)
        1
    else if (len <= 1024)
        2
    else if (len <= 4096)
        3
    else if (len <= 16384)
        4
    else if (len <= 65536)
        5
    else
        6;
    tls_bucket_bytes[bucket] += len;
    tls_bucket_calls[bucket] += 1;
}

/// Allocator to pass as a yuku tree's child allocator. The
/// wrapper state lives in the bump arena (build lifetime).
pub fn treeAllocator() Allocator {
    const child = allocator().create(TreeChild) catch
        return allocator();
    child.* = .{};
    return .{ .ptr = child, .vtable = &TreeChild.vtable };
}
