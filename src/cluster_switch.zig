// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What is between the machines of a cluster: an Ethernet switch, in which frames take some time.
// Each machine has a time of its own, and may go on to where no other could send it something any
// more that arrives before: the least of all their times, and that of a frame on its way. So they
// run at the same time, and it is the same each time who gets what, and when
// (runtime/cluster_wire.zig).

const std = @import("std");
const wire = @import("host").cluster_wire;
const never = wire.never;

pub const Frame = struct { header: wire.FrameHeader, bytes: []const u8 };
const Frames = std.PriorityQueue(Frame, void, isBefore);

fn isBefore(_: void, a: Frame, b: Frame) std.math.Order {
    return if (a.header.isBefore(&b.header)) .lt else if (b.header.isBefore(&a.header)) .gt else .eq;
}

const Port = struct {
    state: enum { running, asking, gone } = .running,
    /// Of the machine, when it last asked or was answered. It is never before that.
    now: u64 = 0,
    /// When it goes on by itself.
    idle_until: u64 = 0,
    /// Those that it was not told of yet.
    arriving: Frames = .empty,
    /// Queued bytes currently in flight sent by this machine.
    sent_bytes: usize = 0,

    /// It sends nothing before.
    fn earliest(self: *const Port) u64 {
        return switch (self.state) {
            .running => self.now,
            .asking => @max(self.now, @min(self.idle_until, self.nextArrival())),
            .gone => never,
        };
    }

    fn nextArrival(self: *const Port) u64 {
        return if (self.arriving.peek()) |frame| frame.header.arrives else never;
    }
};

pub const Switch = struct {
    gpa: std.mem.Allocator,
    /// One for each machine.
    ports: []Port,
    /// How long a frame takes.
    latency_ns: u64,
    /// How many were sent.
    frames: u64 = 0,
    /// Of those that are on their way.
    queued_bytes: usize = 0,

    /// Per-sender and global caps on queued bytes so one flooding machine cannot exhaust host
    /// memory or tear down the rest of the cluster.
    pub const max_sender_queued_bytes: usize = 16 << 20;
    pub const max_queued_bytes: usize = 128 << 20;

    pub fn init(gpa: std.mem.Allocator, machines: usize, latency_ns: u64) !Switch {
        const ports = try gpa.alloc(Port, machines);
        @memset(ports, .{});
        return .{ .gpa = gpa, .ports = ports, .latency_ns = latency_ns };
    }

    pub fn deinit(self: *Switch) void {
        for (0..self.ports.len) |machine| self.leave(machine);
        self.gpa.free(self.ports);
    }

    /// A machine sent a frame, and says when.
    pub fn send(self: *Switch, from: usize, header: wire.FrameHeader, bytes: []const u8) !void {
        self.frames += 1;
        // Whatever it says: it cannot send anything to where others may be already.
        const sent = @max(header.sent, self.ports[from].now);
        const all: wire.FrameHeader = .{
            .sent = sent,
            .arrives = sent +| self.latency_ns,
            .sequence = header.sequence,
            .source = @intCast(from),
            .len = @intCast(bytes.len),
        };
        const dest = wire.destination(bytes[0..wire.ethernet_header], @intCast(self.ports.len));
        var recipients: usize = 0;
        switch (dest) {
            .all => for (0..self.ports.len) |machine| if (machine != from and self.ports[machine].state != .gone) {
                recipients += 1;
            },
            .node => |machine| if (machine != from and self.ports[machine].state != .gone) {
                recipients = 1;
            },
            .nobody => return,
        }
        const needed = std.math.mul(usize, recipients, bytes.len) catch return error.TooManyFrames;
        if (self.ports[from].sent_bytes + needed > max_sender_queued_bytes or
            self.queued_bytes + needed > max_queued_bytes)
        {
            return error.TooManyFrames;
        }
        switch (dest) {
            .all => for (0..self.ports.len) |machine| if (machine != from) try self.enqueue(from, machine, all, bytes),
            .node => |machine| if (machine != from) try self.enqueue(from, machine, all, bytes),
            .nobody => {},
        }
    }

    fn enqueue(self: *Switch, from: usize, machine: usize, header: wire.FrameHeader, bytes: []const u8) !void {
        const port = &self.ports[machine];
        if (port.state == .gone) return;
        const copy = try self.gpa.dupe(u8, bytes);
        errdefer self.gpa.free(copy);
        try port.arriving.push(self.gpa, .{ .header = header, .bytes = copy });
        self.ports[from].sent_bytes += copy.len;
        self.queued_bytes += copy.len;
    }

    /// A machine waits for an answer.
    pub fn ask(self: *Switch, machine: usize, now: u64, idle_until: u64) void {
        const port = &self.ports[machine];
        port.state = .asking;
        port.now = @max(port.now, now);
        port.idle_until = idle_until;
    }

    /// A machine has ended.
    pub fn leave(self: *Switch, machine: usize) void {
        const port = &self.ports[machine];
        port.state = .gone;
        while (port.arriving.pop()) |frame| self.free(frame);
        port.arriving.deinit(self.gpa);
        port.arriving = .empty;
    }

    /// Until when no frame arrives that is not known. Null: all that are left wait for each other.
    pub fn horizon(self: *const Switch) ?u64 {
        var first: u64 = never;
        for (self.ports) |*port| first = @min(first, port.earliest());
        return if (first == never) null else first +| self.latency_ns;
    }

    /// Whether `machine` asked, and can have `until` for an answer: it has something to do before that. If so, it runs
    /// from here on, and gets the frames that `nextBefore` has.
    pub fn wake(self: *Switch, machine: usize, until: u64) bool {
        const port = &self.ports[machine];
        if (port.state != .asking or port.earliest() >= until) return false;
        port.now = port.earliest();
        port.state = .running;
        return true;
    }

    pub fn countBefore(self: *const Switch, machine: usize, until: u64) u32 {
        var count: u32 = 0;
        for (self.ports[machine].arriving.items) |frame| count += @intFromBool(frame.header.arrives < until);
        return count;
    }

    /// The caller frees it with `free`.
    pub fn nextBefore(self: *Switch, machine: usize, until: u64) ?Frame {
        const port = &self.ports[machine];
        return if (port.nextArrival() < until) port.arriving.pop() else null;
    }

    pub fn free(self: *Switch, frame: Frame) void {
        if (frame.header.source < self.ports.len) self.ports[frame.header.source].sent_bytes -= frame.bytes.len;
        self.queued_bytes -= frame.bytes.len;
        self.gpa.free(frame.bytes);
    }
};

// ---- Tests ----

const testing = std.testing;

fn testFrame(to: u32) [wire.ethernet_header]u8 {
    var frame: [wire.ethernet_header]u8 = @splat(0);
    frame[0..6].* = wire.deviceAddress(to);
    return frame;
}

test "an idle machine does not hold up another, and goes on when a frame arrives" {
    var it: Switch = try .init(testing.allocator, 2, 1000);
    defer it.deinit();
    it.ask(0, 100, never);
    it.ask(1, 5000, 5000);
    try testing.expectEqual(6000, it.horizon());
    try testing.expect(!it.wake(0, 6000));
    try testing.expect(it.wake(1, 6000));

    // It may still send something, from where it was.
    try testing.expectEqual(6000, it.horizon());
    try it.send(1, .{ .sent = 5500 }, &testFrame(0));
    it.ask(1, 6000, 6000);
    try testing.expectEqual(7000, it.horizon());
    try testing.expect(it.wake(0, 7000));
    try testing.expect(it.wake(1, 7000));
    try testing.expectEqual(1, it.countBefore(0, 7000));
    const frame = it.nextBefore(0, 7000).?;
    defer it.free(frame);
    try testing.expectEqual(6500, frame.header.arrives);
    try testing.expectEqual(null, it.nextBefore(0, 7000));
    // The first machine is there now, and what it answers cannot arrive before this.
    it.ask(1, 7000, 7000);
    try testing.expectEqual(7500, it.horizon());
}

test "frames arrive in one order, at all or at one" {
    var it: Switch = try .init(testing.allocator, 3, 10);
    defer it.deinit();
    try it.send(2, .{ .sent = 5, .sequence = 0 }, &testFrame(0));
    var to_all = testFrame(0);
    to_all[0] = 0xff;
    try it.send(1, .{ .sent = 5, .sequence = 0 }, &to_all);
    try it.send(1, .{ .sent = 4, .sequence = 1 }, &testFrame(0));
    try testing.expectEqual(3, it.countBefore(0, 100));
    try testing.expectEqual(0, it.countBefore(1, 100));
    try testing.expectEqual(1, it.countBefore(2, 100));
    for ([_][2]u64{ .{ 14, 1 }, .{ 15, 1 }, .{ 15, 2 } }) |expected| {
        const frame = it.nextBefore(0, 100).?;
        defer it.free(frame);
        try testing.expectEqual(expected, [2]u64{ frame.header.arrives, frame.header.source });
    }
}

test "machines that all wait for each other" {
    var it: Switch = try .init(testing.allocator, 3, 10);
    defer it.deinit();
    it.leave(2);
    it.ask(0, 7, never);
    try testing.expectEqual(10, it.horizon());
    it.ask(1, 9, never);
    try testing.expectEqual(null, it.horizon());
}

test "a flooding sender hits its own limit without stopping another sender" {
    var it: Switch = try .init(testing.allocator, 3, 10);
    defer it.deinit();
    var big: [1500]u8 = @splat(0);
    big[0..6].* = wire.deviceAddress(0);
    var sent: usize = 0;
    while (sent + big.len <= Switch.max_sender_queued_bytes) : (sent += big.len) {
        try it.send(1, .{ .sent = sent }, &big);
    }
    try testing.expectError(error.TooManyFrames, it.send(1, .{ .sent = sent }, &big));
    // Machine 2 still has its own quota.
    try it.send(2, .{ .sent = 0 }, &big);
}
