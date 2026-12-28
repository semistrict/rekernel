// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// memory.atomic.wait32 and .notify: CPUs that wait for each other, or for the host. The guest's
// kernel uses them for its idle CPUs, and for locks.

const std = @import("std");
const c = std.c;
const cfg = @import("uk_cfg");
const clock = @import("clock.zig");
const futex = @import("futex.zig");
const machine = @import("machine.zig");
const wasm2c = @import("wasm2c.zig");

pub const hooks: wasm2c.Waits = .{ .wait32 = &wait32, .wait64 = &wait64, .notify = &notify };

/// One that waits for `word`, if there is one, sees a change of it now.
pub fn wake(word: *const u32) void {
    _ = futex.wake(word, 1, .process);
}

/// CPUs often answer each other sooner than the host's kernel stops a thread, and starts it again.
const spin_ns = 2 * std.time.ns_per_us;

/// Until `word` is not `expected` any more, or `wake`, or for no reason at all. No timeout: for as long as it takes.
pub fn wait(word: *const u32, expected: u32, timeout_ns: ?u64) futex.Woken {
    if (@atomicLoad(u32, word, .seq_cst) != expected) return .changed;
    if (timeout_ns == 0) return .timeout;
    const start = clock.now(.MONOTONIC);
    const spin = @min(spin_ns, timeout_ns orelse spin_ns);
    var passed: u64 = 0;
    while (passed < spin) {
        for (0..64) |_| {
            if (@atomicLoad(u32, word, .acquire) != expected) return .changed;
            std.atomic.spinLoopHint();
        }
        passed = clock.now(.MONOTONIC) -| start;
    }
    const rest = if (timeout_ns) |ns| ns -| passed else null;
    if (!cfg.is_lib or !machine.isCpu()) return futex.wait(word, expected, rest, .process);

    // Who waits for the end of all CPUs wakes them again and again: cpu_threads.zig.
    const cpu = machine.currentCpu();
    cpu.waits_for.store(word, .seq_cst);
    cpu.check();
    const woken = futex.wait(word, expected, rest, .process);
    cpu.waits_for.store(null, .seq_cst);
    cpu.check();
    return woken;
}

fn wait32(memory: *wasm2c.Memory, address: u64, expected: u32, timeout_ns: i64) callconv(.c) u32 {
    return @backingInt(wait(wordAt(memory, address), expected, std.math.cast(u64, timeout_ns)));
}

/// The host waits for 32 bits only. Nothing of the guest has a use for more yet, so this looks at the others every
/// now and then.
fn wait64(memory: *wasm2c.Memory, address: u64, expected: u64, timeout_ns: i64) callconv(.c) u32 {
    const low = wordAt(memory, address);
    const both: *const u64 = @ptrCast(@alignCast(low));
    const start = clock.now(.MONOTONIC);
    while (true) {
        if (@atomicLoad(u64, both, .seq_cst) != expected) return @backingInt(futex.Woken.changed);
        const rest = if (std.math.cast(u64, timeout_ns)) |ns| ns -| (clock.now(.MONOTONIC) -| start) else std.math.maxInt(u64);
        if (rest == 0) return @backingInt(futex.Woken.timeout);
        if (wait(low, @truncate(expected), @min(rest, std.time.ns_per_ms)) == .woken) return @backingInt(futex.Woken.woken);
    }
}

fn notify(memory: *wasm2c.Memory, address: u64, count: u32) callconv(.c) u32 {
    return futex.wake(wordAt(memory, address), count, .process);
}

/// wasm2c's runtime looked at `address` before.
fn wordAt(memory: *wasm2c.Memory, address: u64) *const u32 {
    return @ptrCast(@alignCast(memory.data() + address));
}
