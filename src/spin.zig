//! Spinlock for short critical sections (cache map get/put,
//! name claiming): sections that never wait, never do I/O, and
//! hold for at most a hash-map operation.
//!
//! `std.Io.Mutex` is already futex-free when uncontended, but
//! every contended acquisition is a futex wait/wake pair, and
//! the resolver/graph caches are contended constantly at 10k+
//! modules with a worker per core: futex was the dominant
//! syscall in strace and system time exceeded user time on
//! macOS. Spinning (then yielding) trades a bounded amount of
//! user CPU for those syscalls; the holder is running on
//! another core and releases within nanoseconds-to-microseconds.
//! The spin budget is deliberately short (32 hints): at 20k
//! modules a longer budget showed up as user CPU rivaling the
//! work itself, and yielding sooner frees the core for the
//! holder (or a file open) instead of burning it.
//! Threads that block waiting for work (the discovery queue)
//! sleep on a futex epoch word under this lock (DiscoveryCond
//! in graph.zig), so only actual waiting is a syscall.
//!
//! The lock word is cache-line aligned so adjacent locks (the
//! resolver's per-cache mutexes, graph cache shards) do not
//! false-share a line: with every worker hammering different
//! caches, a shared line would bounce between cores on every
//! acquisition even without logical contention.

const std = @import("std");

/// Spin hints before yielding (see header).
const spin_budget = 32;

pub const Mutex = struct {
    inner: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,

    pub const init: Mutex = .{};

    pub fn lock(self: *Mutex) void {
        if (self.inner.tryLock()) return;
        // Test-and-test-and-set: spin on a plain load so
        // waiters do not bounce the line with failed cmpxchgs,
        // and only attempt acquisition once it looks free.
        var spins: usize = 0;
        while (true) {
            while (@atomicLoad(std.atomic.Mutex, &self.inner, .monotonic) == .locked) {
                if (spins < spin_budget) {
                    std.atomic.spinLoopHint();
                    spins += 1;
                } else {
                    // The holder may have been preempted (more
                    // workers than cores, or a map growth mmap
                    // inside the section): yield instead of
                    // burning a core it could run on.
                    std.Thread.yield() catch {};
                }
            }
            if (self.inner.tryLock()) return;
        }
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock();
    }
};

/// Read-write spinlock for cache maps: gets (the hot path,
/// usually hits) proceed concurrently; puts are exclusive.
/// State: -1 writer held, >=0 reader count. Writer starvation
/// is bounded in practice because readers hold for one hash
/// lookup and puts are comparatively rare; a waiting writer
/// spins/yields like Mutex.
pub const RwMutex = struct {
    state: std.atomic.Value(i32) align(std.atomic.cache_line) = .init(0),

    pub const init: RwMutex = .{};

    pub fn lockRead(self: *RwMutex) void {
        var spins: usize = 0;
        while (true) {
            const current = self.state.load(.monotonic);
            if (current >= 0 and
                self.state.cmpxchgWeak(current, current + 1, .acquire, .monotonic) == null)
            {
                return;
            }
            if (spins < spin_budget) {
                std.atomic.spinLoopHint();
                spins += 1;
            } else {
                std.Thread.yield() catch {};
            }
        }
    }

    pub fn unlockRead(self: *RwMutex) void {
        _ = self.state.fetchSub(1, .release);
    }

    pub fn lock(self: *RwMutex) void {
        var spins: usize = 0;
        while (true) {
            if (self.state.cmpxchgWeak(0, -1, .acquire, .monotonic) == null) return;
            if (spins < spin_budget) {
                std.atomic.spinLoopHint();
                spins += 1;
            } else {
                std.Thread.yield() catch {};
            }
        }
    }

    pub fn unlock(self: *RwMutex) void {
        self.state.store(0, .release);
    }
};
