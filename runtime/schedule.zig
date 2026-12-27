// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Which CPU of a machine that runs the same way each time (replay.zig) runs, and for how long. One
// runs at a time. Time is virtual: it passes with the code that runs, and when all CPUs wait, it is
// at once when the first of them goes on.

const std = @import("std");
const max_cpus = @import("abi.zig").max_cpus;
const Woken = @import("futex.zig").Woken;

/// Of a virtual time.
pub const never = std.math.maxInt(u64);

pub const Options = struct {
    /// For what the guest gets as random.
    seed: u64 = 1,
    /// 0: the CPUs take turns that are all as long. Others give each an order of its own.
    order: u64 = 0,
    /// The units of code that a turn has: calls and rounds of loops.
    quantum: u64 = 100_000,
    unit_ns: u64 = 10,
};

pub const Schedule = struct {
    options: Options,
    now: u64 = 0,
    /// The latest time that the guest was told.
    told: u64 = 0,
    /// Turns that came to their end.
    turns: u64 = 0,
    random: SplitMix64,
    order: SplitMix64,
    cpus: [max_cpus]Cpu = @splat(.{}),

    const Cpu = struct {
        state: union(enum) {
            absent,
            ready,
            waiting: struct { word: usize, until: u64 },
        } = .absent,
        /// What is left of its turn.
        units: u64 = 0,
        /// How its last wait ended.
        woken: Woken = .woken,
    };

    pub fn init(options: Options) Schedule {
        return .{
            .options = options,
            .random = .{ .state = options.seed ^ 0x243f6a8885a308d3 },
            .order = .{ .state = options.seed ^ (options.order *% 0x9e3779b97f4a7c15) ^ 0x13198a2e03707344 },
        };
    }

    pub fn add(self: *Schedule, id: u32) void {
        self.cpus[id] = .{ .state = .ready, .units = self.nextTurn() };
    }
    pub fn remove(self: *Schedule, id: u32) void {
        self.cpus[id].state = .absent;
    }

    /// CPU `id` has run, and has `left` units of its turn. That can be less than none.
    pub fn charge(self: *Schedule, id: u32, left: i64) void {
        const cpu = &self.cpus[id];
        const used: u64 = @intCast(@max(0, @as(i65, @intCast(cpu.units)) - left));
        self.now +|= used *| self.options.unit_ns;
        cpu.units = @intCast(@max(0, left));
    }

    /// The turn of CPU `id` is at its end.
    pub fn renew(self: *Schedule, id: u32) void {
        self.turns += 1;
        self.cpus[id].units = self.nextTurn();
    }

    fn nextTurn(self: *Schedule) u64 {
        const quantum = std.math.clamp(self.options.quantum, 1, 1 << 40);
        if (self.options.order == 0) return quantum;
        const half = @max(1, quantum / 2);
        return half + self.order.next() % (half * 2 + 1);
    }

    /// The time, for the guest. Never the same one twice: it may wait for another.
    pub fn tell(self: *Schedule) u64 {
        if (self.now <= self.told) self.now = self.told + 10;
        self.told = self.now;
        return self.now;
    }

    /// CPU `id` waits for a `wake` of `word`, or for some time.
    pub fn wait(self: *Schedule, id: u32, word: usize, timeout_ns: ?u64) void {
        self.cpus[id].state = .{ .waiting = .{ .word = word, .until = if (timeout_ns) |ns| self.now +| ns else never } };
    }

    /// How many were woken.
    pub fn wake(self: *Schedule, word: usize, count: u32) u32 {
        var woken: u32 = 0;
        for (&self.cpus) |*cpu| {
            if (woken == count) break;
            if (cpu.state != .waiting or cpu.state.waiting.word != word) continue;
            cpu.state = .ready;
            cpu.woken = .woken;
            woken += 1;
        }
        return woken;
    }

    /// The CPU to run after `from`. Null: all wait, until `nextTime`.
    pub fn pick(self: *Schedule, from: u32) ?u32 {
        var ready: [max_cpus]u32 = undefined;
        var count: usize = 0;
        for (&self.cpus, 0..) |*cpu, id| {
            if (cpu.state == .waiting and cpu.state.waiting.until <= self.now) {
                cpu.state = .ready;
                cpu.woken = .timeout;
            }
            if (cpu.state != .ready) continue;
            ready[count] = @intCast(id);
            count += 1;
        }
        if (count == 0) return null;
        if (self.options.order != 0 and count > 1) return ready[self.order.next() % count];
        for (ready[0..count]) |id| if (id > from) return id;
        return ready[0];
    }

    /// When the first of those that wait goes on.
    pub fn nextTime(self: *const Schedule) u64 {
        var first: u64 = never;
        for (&self.cpus) |*cpu| if (cpu.state == .waiting) {
            first = @min(first, cpu.state.waiting.until);
        };
        return first;
    }

    pub fn passTo(self: *Schedule, time: u64) void {
        self.now = @max(self.now, time);
    }
};

/// Numbers that look random, and are the same for the same start.
pub const SplitMix64 = struct {
    state: u64,

    pub fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    pub fn fill(self: *SplitMix64, buffer: []u8) void {
        var rest = buffer;
        while (rest.len > 0) {
            const bytes = std.mem.toBytes(std.mem.nativeToLittle(u64, self.next()));
            const len = @min(rest.len, bytes.len);
            @memcpy(rest[0..len], bytes[0..len]);
            rest = rest[len..];
        }
    }
};

// ---- Tests ----

const testing = std.testing;

test "CPUs take turns" {
    var schedule: Schedule = .init(.{ .quantum = 100, .unit_ns = 10 });
    for (0..3) |id| schedule.add(@intCast(id));
    try testing.expectEqual(1, schedule.pick(0));
    try testing.expectEqual(2, schedule.pick(1));
    try testing.expectEqual(0, schedule.pick(2));

    schedule.charge(0, 40);
    try testing.expectEqual(600, schedule.now);
    schedule.charge(0, 40);
    try testing.expectEqual(600, schedule.now);
    // The code sees that there is nothing left a little too late.
    schedule.charge(0, -1);
    try testing.expectEqual(1010, schedule.now);
    schedule.renew(0);
    try testing.expectEqual(100, schedule.cpus[0].units);
    try testing.expectEqual(1, schedule.turns);
}

test "CPUs that wait go on when they are woken, or in time" {
    var schedule: Schedule = .init(.{});
    schedule.add(0);
    schedule.add(1);
    schedule.wait(1, 0x1000, null);
    try testing.expectEqual(0, schedule.pick(0));
    schedule.wait(0, 0x2000, 500);
    try testing.expectEqual(null, schedule.pick(0));
    try testing.expectEqual(500, schedule.nextTime());
    schedule.passTo(500);
    try testing.expectEqual(0, schedule.pick(1));
    try testing.expectEqual(.timeout, schedule.cpus[0].woken);

    try testing.expectEqual(0, schedule.wake(0x2000, 1));
    try testing.expectEqual(0, schedule.wake(0x1000, 0));
    try testing.expectEqual(1, schedule.wake(0x1000, 5));
    try testing.expectEqual(1, schedule.pick(0));
    try testing.expectEqual(.woken, schedule.cpus[1].woken);
    try testing.expectEqual(never, schedule.nextTime());
}

test "the guest never sees the same time twice" {
    var schedule: Schedule = .init(.{});
    const first = schedule.tell();
    const second = schedule.tell();
    try testing.expect(second > first);
    schedule.passTo(second + 1000);
    try testing.expectEqual(second + 1000, schedule.tell());
}

test "an order is the same for the same number, and another for others" {
    var ways: [3][64]u32 = undefined;
    for (&ways, [_]u64{ 7, 7, 8 }) |*way, order| {
        var schedule: Schedule = .init(.{ .order = order });
        for (0..4) |id| schedule.add(@intCast(id));
        var id: u32 = 0;
        for (way) |*next| {
            id = schedule.pick(id).?;
            next.* = id;
        }
    }
    try testing.expectEqualSlices(u32, &ways[0], &ways[1]);
    try testing.expect(!std.mem.eql(u32, &ways[0], &ways[2]));
}
