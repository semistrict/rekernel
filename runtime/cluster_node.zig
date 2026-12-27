// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// A machine's connection to the others of its cluster: cluster_wire.zig says how that works.

const std = @import("std");
const c = std.c;
const descriptors = @import("descriptors.zig");
const Packet = @import("packet_queue.zig").Packet;
const wire = @import("cluster_wire.zig");
const gpa = std.heap.c_allocator;

pub const Error = error{
    /// The process that connects them is gone, or there is no memory for what it sends.
    Gone,
    /// All machines wait for each other.
    Stop,
};

pub const ClusterNode = struct {
    fd: c.fd_t,
    hello: wire.Hello,
    /// Before this, no frames arrive but those of `arriving`.
    horizon: u64 = 0,
    arriving: std.Deque(Arrival) = .empty,
    /// How many frames the machine sent.
    sent: u64 = 0,
    /// Those that the others do not have yet, each behind its header.
    batch: std.ArrayList(u8) = .empty,
    batch_frames: u32 = 0,

    const Arrival = struct { time: u64, frame: *Packet };
    const max_batch = 4 << 20;

    /// The socket is the machine's from here on.
    pub fn join(fd: c.fd_t) error{Gone}!ClusterNode {
        var hello: wire.Hello = undefined;
        if (!descriptors.readAll(fd, std.mem.asBytes(&hello)) or !hello.isValid()) return error.Gone;
        return .{ .fd = fd, .hello = hello };
    }

    /// The machine sends `frame` at time `now`.
    pub fn send(self: *ClusterNode, now: u64, frame: []const u8) Error!void {
        if (self.batch.items.len >= max_batch) try self.sync(now, now);
        const header: wire.FrameHeader = .{ .sent = now, .source = self.hello.node, .sequence = self.sent, .len = @intCast(frame.len) };
        self.batch.ensureUnusedCapacity(gpa, @sizeOf(wire.FrameHeader) + frame.len) catch return error.Gone;
        self.batch.appendSliceAssumeCapacity(std.mem.asBytes(&header));
        self.batch.appendSliceAssumeCapacity(frame);
        self.batch_frames += 1;
        self.sent += 1;
    }

    /// The next frame that has arrived by `now`, which is before the horizon.
    pub fn take(self: *ClusterNode, now: u64) ?*Packet {
        std.debug.assert(now < self.horizon);
        if (self.nextArrival() > now) return null;
        return self.arriving.popFront().?.frame;
    }

    pub fn nextArrival(self: *const ClusterNode) u64 {
        return if (self.arriving.front()) |arrival| arrival.time else wire.never;
    }

    /// Get a horizon after `now`, and if the machine is idle until later, after that or the next frame.
    pub fn sync(self: *ClusterNode, now: u64, idle_until: u64) Error!void {
        const answer = try self.ask(.{ .now = now, .idle_until = @min(idle_until, self.nextArrival()) });
        if (answer.kind != .run) return error.Stop;
        for (0..answer.frames) |_| {
            var header: wire.FrameHeader = undefined;
            if (!descriptors.readAll(self.fd, std.mem.asBytes(&header)) or !header.isValid()) return error.Gone;
            const frame = Packet.create(header.len) catch return error.Gone;
            errdefer frame.destroy();
            if (!descriptors.readAll(self.fd, frame.bytes())) return error.Gone;
            self.arriving.pushBack(gpa, .{ .time = header.arrives, .frame = frame }) catch return error.Gone;
        }
        self.horizon = answer.horizon;
    }

    /// The machine has ended.
    pub fn leave(self: *ClusterNode, now: u64, exit_code: i32) void {
        _ = self.ask(.{ .now = now, .idle_until = now, .kind = .end, .exit_code = exit_code }) catch {};
        _ = c.close(self.fd);
    }

    fn ask(self: *ClusterNode, question: wire.Request) error{Gone}!wire.Answer {
        var request = question;
        request.frames = self.batch_frames;
        if (!descriptors.writeParts(self.fd, &.{ std.mem.asBytes(&request), self.batch.items })) return error.Gone;
        self.batch.clearRetainingCapacity();
        self.batch_frames = 0;
        var answer: wire.Answer = undefined;
        if (!descriptors.readAll(self.fd, std.mem.asBytes(&answer))) return error.Gone;
        return answer;
    }
};

// ---- Tests ----

const testing = std.testing;

test "a machine sends frames, and gets others when they arrive" {
    var ends: [2]c_int = undefined;
    try testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
    const other = ends[1];
    const hello: wire.Hello = .{ .node = 1, .nodes = 2 };
    try testing.expect(descriptors.writeAll(other, std.mem.asBytes(&hello)));
    var node: ClusterNode = try .join(ends[0]);
    defer node.arriving.deinit(gpa);
    defer node.batch.deinit(gpa);

    const frame = "to all from one";
    try node.send(5, frame);
    // The answer can be there before the question.
    const answer: wire.Answer = .{ .horizon = 100, .frames = 1 };
    const header: wire.FrameHeader = .{ .arrives = 50, .len = frame.len };
    try testing.expect(descriptors.writeParts(other, &.{ std.mem.asBytes(&answer), std.mem.asBytes(&header), frame }));
    try node.sync(10, 200);

    var request: wire.Request = undefined;
    try testing.expect(descriptors.readAll(other, std.mem.asBytes(&request)));
    try testing.expectEqual(wire.Request{ .now = 10, .idle_until = 200, .frames = 1 }, request);
    var sent: wire.FrameHeader = undefined;
    try testing.expect(descriptors.readAll(other, std.mem.asBytes(&sent)));
    try testing.expectEqual(wire.FrameHeader{ .sent = 5, .source = 1, .len = frame.len }, sent);
    var bytes: [frame.len]u8 = undefined;
    try testing.expect(descriptors.readAll(other, &bytes));

    try testing.expectEqual(null, node.take(49));
    try testing.expectEqual(50, node.nextArrival());
    const arrived = node.take(50).?;
    defer arrived.destroy();
    try testing.expectEqualStrings(frame, arrived.bytes());
    try testing.expectEqual(wire.never, node.nextArrival());

    _ = c.close(other);
    // Writing to it would end the process otherwise.
    const ignore: c.Sigaction = .{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
    _ = c.sigaction(.PIPE, &ignore, null);
    try testing.expectError(error.Gone, node.sync(60, 60));
    node.leave(60, 0);
}
