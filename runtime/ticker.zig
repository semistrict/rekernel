// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// While some CPU has something to run, this thread watches for what a CPU would wait for if it had nothing to run.
// And it stops programs in windows (windows.zig), again and again, for the guest's kernel to see what time it is and
// what else waits for the CPU: they do not look for interrupts themselves.

const std = @import("std");
const c = std.c;
const clock = @import("clock.zig");
const futex = @import("futex.zig");

pub const Activity = enum(u8) {
    /// The CPU has no task to run, and tells `wake` when it has one again.
    idle,
    /// It has one, which is in the kernel: that looks for interrupts itself.
    kernel,
    /// It runs a program.
    program,
    /// It runs a program, and could not be stopped just now.
    missed,
};

/// What this thread does in place of sleeping.
pub const Watch = struct {
    context: *anyopaque,
    /// Returns once it has told a CPU of something, or after `ns`.
    wait: *const fn (context: *anyopaque, ns: u64) void,
};

/// `Cpu` has `activity() Activity`, and `interrupt() void`, which sends its thread a signal.
pub fn Ticker(comptime Cpu: type) type {
    return struct {
        const Self = @This();

        /// The CPUs, in the order that they start.
        cpus: []const std.atomic.Value(?*Cpu),
        interval_ns: u64 = default_interval_ns,
        watch: ?Watch = null,
        /// Other threads wake this one by a change of it.
        state: std.atomic.Value(u32) = .init(running),

        const running: u32 = 0;
        const asleep: u32 = 1;

        /// From now on, for as long as the process runs.
        pub fn start(self: *Self) error{NoThread}!void {
            var thread: c.pthread_t = undefined;
            if (c.pthread_create(&thread, null, run, self) != .SUCCESS) return error.NoThread;
            _ = c.pthread_detach(thread);
        }

        /// A CPU has something to run. It has to be seen in `activity` before.
        pub fn wake(self: *Self) void {
            if (self.state.load(.seq_cst) != asleep) return;
            if (self.state.cmpxchgStrong(asleep, running, .seq_cst, .monotonic) == null) _ = futex.wake(&self.state.raw, 1, .process);
        }

        fn run(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
            const self: *Self = @ptrCast(@alignCast(arg.?));
            while (true) switch (self.interruptAll()) {
                .idle => {
                    self.state.store(asleep, .seq_cst);
                    // One that got something to run before it could see that this sleeps.
                    if (self.busiest() != .idle) self.state.store(running, .seq_cst);
                    while (self.state.load(.seq_cst) == asleep) _ = futex.wait(&self.state.raw, asleep, null, .process);
                },
                .kernel, .program => self.pause(),
                .missed => clock.sleep(@min(self.interval_ns, retry_ns)),
            };
        }

        fn pause(self: *Self) void {
            const watch = self.watch orelse return clock.sleep(self.interval_ns);
            const start_ns = clock.now(.MONOTONIC);
            while (true) {
                const passed = clock.now(.MONOTONIC) - start_ns;
                if (passed >= self.interval_ns) return;
                watch.wait(watch.context, self.interval_ns - passed);
            }
        }

        fn busiest(self: *Self) Activity {
            var most: Activity = .idle;
            for (self.cpus) |*slot| {
                const cpu = slot.load(.seq_cst) orelse continue;
                most = @fromBackingInt(@max(@backingInt(most), @backingInt(cpu.activity())));
            }
            return most;
        }

        fn interruptAll(self: *Self) Activity {
            var most: Activity = .idle;
            for (self.cpus) |*slot| {
                const cpu = slot.load(.seq_cst) orelse continue;
                const activity = cpu.activity();
                if (activity == .program or activity == .missed) cpu.interrupt();
                most = @fromBackingInt(@max(@backingInt(most), @backingInt(activity)));
            }
            return most;
        }
    };
}

/// As often as the guest's kernel wants to see the time.
const default_interval_ns = 4 * std.time.ns_per_ms;

/// REKERNEL_TICK_US, for tests: the more often programs are stopped, the more places that they are stopped at.
pub fn wantedInterval() u64 {
    const text = c.getenv("REKERNEL_TICK_US") orelse return default_interval_ns;
    const us = std.fmt.parseInt(u32, std.mem.span(text), 10) catch return default_interval_ns;
    return @as(u64, @max(us, 1)) * std.time.ns_per_us;
}

/// Until a program has room on its stack again, or is no longer between two states of fork().
const retry_ns = 50 * std.time.ns_per_us;

// ---- Tests ----

const testing = std.testing;

const TestCpu = struct {
    does: std.atomic.Value(Activity) = .init(.idle),
    interrupts: std.atomic.Value(u32) = .init(0),

    fn activity(self: *TestCpu) Activity {
        return self.does.load(.seq_cst);
    }
    fn interrupt(self: *TestCpu) void {
        _ = self.interrupts.fetchAdd(1, .seq_cst);
    }
    fn waitForInterrupts(self: *TestCpu, count: u32) void {
        const from = self.interrupts.load(.seq_cst);
        while (self.interrupts.load(.seq_cst) -% from < count) clock.sleep(std.time.ns_per_ms / 10);
    }

    /// As something that comes all the time.
    fn watch(context: *anyopaque, ns: u64) void {
        const count: *std.atomic.Value(u32) = @ptrCast(@alignCast(context));
        _ = count.fetchAdd(1, .seq_cst);
        clock.sleep(@min(ns, std.time.ns_per_us));
    }

    // A ticker never ends, nor what it looks at.
    var cpus: [3]TestCpu = @splat(.{});
    var slots: [4]std.atomic.Value(?*TestCpu) = @splat(.init(null));
    var watched: std.atomic.Value(u32) = .init(0);
    var ticker: Ticker(TestCpu) = .{
        .cpus = &slots,
        .interval_ns = std.time.ns_per_ms / 10,
        .watch = .{ .context = &watched, .wait = &watch },
    };
};

test "a program is interrupted, and nobody else" {
    const cpus = &TestCpu.cpus;
    const ticker = &TestCpu.ticker;
    for (TestCpu.slots[0..3], cpus) |*slot, *cpu| slot.store(cpu, .seq_cst);
    try ticker.start();

    // It sleeps while nothing runs, and has to be told when something does.
    while (ticker.state.load(.seq_cst) != 1) clock.sleep(std.time.ns_per_ms / 10);
    for (0..20) |_| {
        cpus[1].does.store(.kernel, .seq_cst);
        cpus[2].does.store(.program, .seq_cst);
        ticker.wake();
        cpus[2].waitForInterrupts(3);
        cpus[2].does.store(.missed, .seq_cst);
        cpus[2].waitForInterrupts(3);
        cpus[1].does.store(.idle, .seq_cst);
        cpus[2].does.store(.idle, .seq_cst);
        while (ticker.state.load(.seq_cst) != 1) clock.sleep(std.time.ns_per_ms / 10);
    }
    try testing.expectEqual(0, cpus[0].interrupts.load(.seq_cst));
    try testing.expectEqual(0, cpus[1].interrupts.load(.seq_cst));
    try testing.expect(TestCpu.watched.load(.seq_cst) > 0);
}
