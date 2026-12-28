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
    if (scope == .process) return macWaitProcess(word, expected, timeout_ns);
    const flags = @intFromBool(scope == .shared);
    const rc = if (timeout_ns) |ns|
        os_sync_wait_on_address_with_timeout(word, expected, @sizeOf(u32), flags, mach_absolute_time, @max(1, ns))
    else
        os_sync_wait_on_address(word, expected, @sizeOf(u32), flags);
    if (rc < 0 and c._errno().* == @intFromEnum(c.E.TIMEDOUT)) return .timeout;
    return .woken;
}

/// Wake up to `count` of those that wait. Returns how many were woken for `.process` (and on Linux).
pub fn wake(word: *const u32, count: u32, comptime scope: Scope) u32 {
    if (count == 0) return 0;
    if (builtin.os.tag == .linux) {
        const rc = linux.futex_3arg(word, .{ .cmd = .WAKE, .private = scope == .process }, @min(count, std.math.maxInt(i32)));
        return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else 0;
    }
    if (scope == .process) return macWakeProcess(word, count);
    const flags = @intFromBool(scope == .shared);
    const rc = if (count == 1) os_sync_wake_by_address_any(word, @sizeOf(u32), flags) else os_sync_wake_by_address_all(word, @sizeOf(u32), flags);
    return if (rc == 0) count else 0;
}

/// Darwin's os_sync_wake_by_address_{any,all} neither bounds wakes to `count > 1` nor returns an
/// exact woken count. For in-process waiters (Wasm memory.atomic.wait/notify), track waiters
/// explicitly in a FIFO list and wake each on its own per-waiter word.
const MacWaiter = struct {
    address: *const u32,
    woken: u32 = 0,
    prev: ?*MacWaiter = null,
    next: ?*MacWaiter = null,
};

var mac_lock: u32 = 0; // OS_UNFAIR_LOCK_INIT
var mac_head: ?*MacWaiter = null;
var mac_tail: ?*MacWaiter = null;

fn macUnlink(node: *MacWaiter) void {
    if (node.prev) |p| p.next = node.next else mac_head = node.next;
    if (node.next) |n| n.prev = node.prev else mac_tail = node.prev;
    node.prev = null;
    node.next = null;
}

fn macWaitProcess(word: *const u32, expected: u32, timeout_ns: ?u64) Woken {
    var node: MacWaiter = .{ .address = word };
    os_unfair_lock_lock(&mac_lock);
    if (@atomicLoad(u32, word, .seq_cst) != expected) {
        os_unfair_lock_unlock(&mac_lock);
        return .changed;
    }
    node.prev = mac_tail;
    if (mac_tail) |t| t.next = &node else mac_head = &node;
    mac_tail = &node;
    os_unfair_lock_unlock(&mac_lock);

    const rc = if (timeout_ns) |ns|
        os_sync_wait_on_address_with_timeout(&node.woken, 0, @sizeOf(u32), 0, mach_absolute_time, @max(1, ns))
    else
        os_sync_wait_on_address(&node.woken, 0, @sizeOf(u32), 0);
    const timed_out = rc < 0 and c._errno().* == @intFromEnum(c.E.TIMEDOUT);

    // Reacquire the lock before returning so any wake in progress finishes touching `node` while it is live.
    os_unfair_lock_lock(&mac_lock);
    const was_woken = @atomicLoad(u32, &node.woken, .acquire) != 0;
    if (!was_woken) macUnlink(&node);
    os_unfair_lock_unlock(&mac_lock);

    if (was_woken) return .woken;
    return if (timed_out) .timeout else .woken;
}

fn macWakeProcess(word: *const u32, count: u32) u32 {
    var woken: u32 = 0;
    os_unfair_lock_lock(&mac_lock);
    var cur = mac_head;
    while (cur) |node| {
        const next = node.next;
        if (node.address == word) {
            macUnlink(node);
            @atomicStore(u32, &node.woken, 1, .release);
            _ = os_sync_wake_by_address_any(&node.woken, @sizeOf(u32), 0);
            woken += 1;
            if (woken == count) break;
        }
        cur = next;
    }
    os_unfair_lock_unlock(&mac_lock);
    return woken;
}

const mach_absolute_time = 32; // OS_CLOCK_MACH_ABSOLUTE_TIME
extern "c" fn os_unfair_lock_lock(lock: *u32) void;
extern "c" fn os_unfair_lock_unlock(lock: *u32) void;
extern "c" fn os_sync_wait_on_address(address: *const u32, value: u64, size: usize, flags: u32) c_int;
extern "c" fn os_sync_wait_on_address_with_timeout(address: *const u32, value: u64, size: usize, flags: u32, clock: u32, timeout_ns: u64) c_int;
extern "c" fn os_sync_wake_by_address_any(address: *const u32, size: usize, flags: u32) c_int;
extern "c" fn os_sync_wake_by_address_all(address: *const u32, size: usize, flags: u32) c_int;

// ---- Tests ----

const testing = std.testing;
const clock = @import("clock.zig");

test "a waiter goes on when the word changes, or in time" {
    inline for (.{ .shared, .process }) |scope| {
        var word: u32 = 0;
        try testing.expectEqual(.changed, wait(&word, 1, null, scope));
        try testing.expectEqual(.timeout, wait(&word, 0, 0, scope));
        const before = clock.now(.MONOTONIC);
        try testing.expectEqual(.timeout, wait(&word, 0, 20 * std.time.ns_per_ms, scope));
        const elapsed = clock.now(.MONOTONIC) -| before;
        try testing.expect(elapsed >= 15 * std.time.ns_per_ms);
        try testing.expectEqual(@as(u32, 0), wake(&word, 1, scope));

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

fn macWaiterCount(word: *const u32) u32 {
    var n: u32 = 0;
    os_unfair_lock_lock(&mac_lock);
    var cur = mac_head;
    while (cur) |node| : (cur = node.next) {
        if (node.address == word) n += 1;
    }
    os_unfair_lock_unlock(&mac_lock);
    return n;
}

test "wake respects count limit and reports actual waiters woken" {
    const State = struct {
        word: u32 = 0,
        entering: std.atomic.Value(u32) = .init(0),
        exited: std.atomic.Value(u32) = .init(0),
    };
    var state: State = .{};
    const Waiter = struct {
        fn run(s: *State) void {
            _ = s.entering.fetchAdd(1, .seq_cst);
            _ = wait(&s.word, 0, 5 * std.time.ns_per_s, .process);
            _ = s.exited.fetchAdd(1, .seq_cst);
        }
    };
    var threads: [3]std.Thread = undefined;
    var started: usize = 0;
    defer {
        @atomicStore(u32, &state.word, 1, .seq_cst);
        _ = wake(&state.word, @intCast(started), .process);
        for (threads[0..started]) |t| t.join();
    }
    for (&threads) |*t| {
        t.* = try .spawn(.{}, Waiter.run, .{&state});
        started += 1;
    }
    const ready_deadline = clock.now(.MONOTONIC) + 500 * std.time.ns_per_ms;
    if (builtin.os.tag == .linux) {
        while (state.entering.load(.seq_cst) < 3 and clock.now(.MONOTONIC) < ready_deadline) {
            clock.sleep(std.time.ns_per_ms);
        }
        clock.sleep(20 * std.time.ns_per_ms);
    } else {
        while (macWaiterCount(&state.word) < 3 and clock.now(.MONOTONIC) < ready_deadline) {
            clock.sleep(std.time.ns_per_ms);
        }
        try testing.expectEqual(@as(u32, 3), macWaiterCount(&state.word));
    }

    const first = wake(&state.word, 2, .process);
    try testing.expectEqual(@as(u32, 2), first);
    const deadline = clock.now(.MONOTONIC) + 500 * std.time.ns_per_ms;
    while (state.exited.load(.seq_cst) < 2 and clock.now(.MONOTONIC) < deadline) {
        clock.sleep(std.time.ns_per_ms);
    }
    clock.sleep(20 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 2), state.exited.load(.seq_cst));

    const second = wake(&state.word, 10, .process);
    try testing.expectEqual(@as(u32, 1), second);
    try testing.expectEqual(@as(u32, 0), wake(&state.word, 10, .process));
    const end_deadline = clock.now(.MONOTONIC) + 500 * std.time.ns_per_ms;
    while (state.exited.load(.seq_cst) < 3 and clock.now(.MONOTONIC) < end_deadline) {
        clock.sleep(std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(u32, 3), state.exited.load(.seq_cst));
}
