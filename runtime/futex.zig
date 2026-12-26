// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Waiting for another thread, or another process, to change a word of memory.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const linux = std.os.linux;

/// Who may wake a waiter: whoever has the same memory, or only threads of this process, which is faster.
pub const Scope = enum { shared, process };

pub const Woken = enum(u32) {
    /// Or for no reason at all.
    woken = 0,
    /// The word was not what the caller expected.
    changed = 1,
    timeout = 2,
};

/// Wait for a `wake`, unless the word is not `expected`. No timeout: for as long as it takes.
pub fn wait(word: *const u32, expected: u32, timeout_ns: ?u64, comptime scope: Scope) Woken {
    if (@atomicLoad(u32, word, .seq_cst) != expected) return .changed;
    if (timeout_ns == 0) return .timeout;
    if (builtin.os.tag == .linux) {
        var time: linux.timespec = undefined;
        if (timeout_ns) |ns| time = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
        const rc = linux.futex_4arg(word, .{ .cmd = .WAIT, .private = scope == .process }, expected, if (timeout_ns != null) &time else null);
        return switch (linux.errno(rc)) {
            .AGAIN => .changed,
            .TIMEDOUT => .timeout,
            else => .woken,
        };
    }
    const flags = @intFromBool(scope == .shared);
    const rc = if (timeout_ns) |ns|
        os_sync_wait_on_address_with_timeout(word, expected, @sizeOf(u32), flags, mach_absolute_time, @max(1, ticks(ns)))
    else
        os_sync_wait_on_address(word, expected, @sizeOf(u32), flags);
    if (rc < 0 and c._errno().* == @intFromEnum(c.E.TIMEDOUT)) return .timeout;
    return .woken;
}

/// Wake up to `count` of those that wait. How many that were, if the host knows.
pub fn wake(word: *const u32, count: u32, comptime scope: Scope) u32 {
    if (count == 0) return 0;
    if (builtin.os.tag == .linux) {
        const rc = linux.futex_3arg(word, .{ .cmd = .WAKE, .private = scope == .process }, @min(count, std.math.maxInt(i32)));
        return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else 0;
    }
    const flags = @intFromBool(scope == .shared);
    const one = count == 1 and scope == .process;
    const rc = if (one) os_sync_wake_by_address_any(word, @sizeOf(u32), flags) else os_sync_wake_by_address_all(word, @sizeOf(u32), flags);
    return if (rc == 0) count else 0;
}

fn ticks(ns: u64) u64 {
    var base: c.mach_timebase_info_data = undefined;
    _ = c.mach_timebase_info(&base);
    return @intCast(@as(u128, ns) * base.denom / base.numer);
}

const mach_absolute_time = 32; // OS_CLOCK_MACH_ABSOLUTE_TIME
extern "c" fn os_sync_wait_on_address(address: *const u32, value: u64, size: usize, flags: u32) c_int;
extern "c" fn os_sync_wait_on_address_with_timeout(address: *const u32, value: u64, size: usize, flags: u32, clock: u32, ticks: u64) c_int;
extern "c" fn os_sync_wake_by_address_any(address: *const u32, size: usize, flags: u32) c_int;
extern "c" fn os_sync_wake_by_address_all(address: *const u32, size: usize, flags: u32) c_int;

// ---- Tests ----

const testing = std.testing;

test "a waiter goes on when the word changes, or in time" {
    inline for (.{ .shared, .process }) |scope| {
        var word: u32 = 0;
        try testing.expectEqual(.changed, wait(&word, 1, null, scope));
        try testing.expectEqual(.timeout, wait(&word, 0, 0, scope));
        try testing.expectEqual(.timeout, wait(&word, 0, std.time.ns_per_ms, scope));
        _ = wake(&word, 1, scope);

        const Waiter = struct {
            fn run(at: *u32) void {
                while (@atomicLoad(u32, at, .seq_cst) == 0) _ = wait(at, 0, null, scope);
            }
        };
        var threads: [4]std.Thread = undefined;
        for (&threads) |*thread| thread.* = try .spawn(.{}, Waiter.run, .{&word});
        @atomicStore(u32, &word, 1, .seq_cst);
        _ = wake(&word, threads.len, scope);
        for (threads) |thread| thread.join();
    }
}
