// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Messages of a fixed size between two processes, over a pair of connected sockets, those of one side with a
// descriptor if it likes: so a process that may open something gives it to one that may not.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

/// Whether the giver has to keep its own descriptor until the other side has got the message. macOS looks for sockets
/// that only messages have which nobody can receive any more, to end them (unp_gc() in XNU), whenever some process
/// closes a socket of this kind. It can take one that is on its way for such.
const keeps = builtin.os.tag == .macos;

pub const Pair = struct { giver: Giver, taker: Taker };

/// Null: the process or the system has no more descriptors.
pub fn pair() ?Pair {
    var sockets: [2]c_int = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &sockets) != 0) return null;
    var arrivals: [2]c_int = .{ -1, -1 };
    if (keeps and c.pipe(&arrivals) != 0) {
        for (sockets) |fd| _ = c.close(fd);
        return null;
    }
    for (sockets ++ arrivals) |fd| {
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        const flags = c.fcntl(fd, c.F.GETFL);
        _ = c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
    }
    return .{
        .giver = .{ .socket = sockets[0], .arrivals = arrivals[0] },
        .taker = .{ .socket = sockets[1], .arrivals = arrivals[1] },
    };
}

/// The end whose messages can have descriptors.
pub const Giver = struct {
    socket: c_int,
    /// Has a byte for each message that has arrived: `settle`, when it can be read. -1 where nothing is kept.
    arrivals: c_int,
    /// Those of the messages on their way, in turn, around the end of the array. -1 for one without.
    kept: [256]c_int = undefined,
    first: usize = 0,
    count: usize = 0,

    /// Send `message`, with `fd` if there is one, which is not the caller's any more. Waits until there is room.
    pub fn give(self: *Giver, message: anytype, fd: ?c_int) error{Closed}!void {
        defer if (!keeps) if (fd) |it| {
            _ = c.close(it);
        };
        errdefer if (keeps) if (fd) |it| {
            _ = c.close(it);
        };
        while (keeps and self.count == self.kept.len) {
            waitFor(self.arrivals, c.POLL.IN);
            try self.settle();
        }
        _ = try sendAny(self.socket, message, fd, .wait);
        if (!keeps) return;
        self.kept[(self.first + self.count) % self.kept.len] = fd orelse -1;
        self.count += 1;
    }

    /// Close what has arrived.
    pub fn settle(self: *Giver) error{Closed}!void {
        if (!keeps) return;
        var bytes: [256]u8 = undefined;
        const n = c.read(self.arrivals, &bytes, self.count);
        if (n < 0) return switch (@as(c.E, @fromBackingInt(@intCast(c._errno().*)))) {
            .INTR, .AGAIN => {},
            else => error.Closed,
        };
        if (n == 0 and self.count > 0) return error.Closed;
        for (0..@intCast(n)) |_| {
            if (self.kept[self.first] >= 0) _ = c.close(self.kept[self.first]);
            self.first = (self.first + 1) % self.kept.len;
            self.count -= 1;
        }
    }

    pub fn receive(self: *const Giver, comptime Message: type, how: Wait) error{Closed}!?Message {
        const received = try receiveAny(self.socket, Message, how) orelse return null;
        if (received.fd) |fd| _ = c.close(fd);
        return received.message;
    }

    pub fn close(self: *Giver) void {
        for (0..self.count) |i| {
            const fd = self.kept[(self.first + i) % self.kept.len];
            if (fd >= 0) _ = c.close(fd);
        }
        _ = c.close(self.socket);
        if (keeps) _ = c.close(self.arrivals);
    }
};

/// The other end. One thread at a time takes.
pub const Taker = struct {
    socket: c_int,
    arrivals: c_int,

    /// False: there is no room for it now.
    pub fn send(self: Taker, message: anytype, how: Wait) error{Closed}!bool {
        return sendAny(self.socket, message, null, how);
    }

    /// The next message, whose descriptor, if it has one, is the caller's. Null: there is none now.
    pub fn take(self: Taker, comptime Message: type, how: Wait) error{Closed}!?Received(Message) {
        const received = try receiveAny(self.socket, Message, how) orelse return null;
        // There is room: the giver does not have more than so many on their way.
        if (keeps) _ = c.write(self.arrivals, "x", 1);
        return received;
    }

    pub fn close(self: Taker) void {
        _ = c.close(self.socket);
        if (keeps) _ = c.close(self.arrivals);
    }
};

/// Whether to come back without a message sent, or received, when that would take time.
pub const Wait = enum { wait, now };

fn waitFor(socket: c_int, events: i16) void {
    var sockets = [_]c.pollfd{.{ .fd = socket, .events = events, .revents = 0 }};
    _ = c.poll(&sockets, sockets.len, -1);
}

fn sendAny(socket: c_int, message: anytype, fd: ?c_int, how: Wait) error{Closed}!bool {
    const bytes = std.mem.asBytes(&message);
    var part: [1]c.iovec_const = .{.{ .base = bytes, .len = bytes.len }};
    var control: Control = undefined;
    var header: c.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &part,
        .iovlen = part.len,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    if (fd) |it| {
        control = .{ .header = .{ .len = Control.len, .level = c.SOL.SOCKET, .type = c.SCM.RIGHTS }, .fd = it };
        header.control = &control;
        header.controllen = @sizeOf(Control);
    }
    while (true) {
        const n = c.sendmsg(socket, &header, 0);
        if (n == bytes.len) return true;
        if (n >= 0) return error.Closed;
        switch (@as(c.E, @fromBackingInt(@intCast(c._errno().*)))) {
            .INTR => {},
            .AGAIN => if (how == .now) return false else waitFor(socket, c.POLL.OUT),
            else => return error.Closed,
        }
    }
}

pub fn Received(comptime Message: type) type {
    return struct { message: Message, fd: ?c_int };
}

fn receiveAny(socket: c_int, comptime Message: type, how: Wait) error{Closed}!?Received(Message) {
    var message: Message = undefined;
    var part: [1]c.iovec = .{.{ .base = std.mem.asBytes(&message), .len = @sizeOf(Message) }};
    var control: Control = undefined;
    var header: c.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &part,
        .iovlen = part.len,
        .control = &control,
        .controllen = @sizeOf(Control),
        .flags = 0,
    };
    while (true) {
        const n = c.recvmsg(socket, &header, 0);
        if (n < 0) switch (@as(c.E, @fromBackingInt(@intCast(c._errno().*)))) {
            .INTR => continue,
            .AGAIN => {
                if (how == .now) return null;
                waitFor(socket, c.POLL.IN);
                continue;
            },
            else => return error.Closed,
        };
        var fd: ?c_int = null;
        if (header.controllen >= Control.len and control.header.level == c.SOL.SOCKET and control.header.type == c.SCM.RIGHTS) {
            fd = control.fd;
            _ = c.fcntl(control.fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        }
        if (n != @sizeOf(Message)) {
            if (fd) |it| _ = c.close(it);
            return error.Closed;
        }
        return .{ .message = message, .fd = fd };
    }
}

const Control = extern struct {
    header: c.cmsghdr,
    fd: c_int,

    /// CMSG_LEN(sizeof(int)), and the size of all of it is CMSG_SPACE(sizeof(int)).
    const len = @offsetOf(Control, "fd") + @sizeOf(c_int);
};

const testing = std.testing;

test "messages arrive one by one, some with a descriptor" {
    const Message = extern struct { number: u32 };
    var ends = pair().?;
    defer ends.taker.close();
    var pipe: [2]c_int = undefined;
    try testing.expectEqual(0, c.pipe(&pipe));

    try testing.expectEqual(null, try ends.taker.take(Message, .now));
    try ends.giver.give(Message{ .number = 1 }, null);
    try ends.giver.give(Message{ .number = 2 }, pipe[1]);
    try ends.giver.give(Message{ .number = 3 }, null);

    const first = (try ends.taker.take(Message, .wait)).?;
    try testing.expectEqual(1, first.message.number);
    try testing.expectEqual(null, first.fd);
    const second = (try ends.taker.take(Message, .now)).?;
    try testing.expectEqual(2, second.message.number);
    try ends.giver.settle();
    try testing.expectEqual(1, c.write(second.fd.?, "x", 1));
    _ = c.close(second.fd.?);
    // Nobody else has it any more.
    var bytes: [2]u8 = undefined;
    try testing.expectEqual(1, c.read(pipe[0], &bytes, bytes.len));
    try testing.expectEqual(0, c.read(pipe[0], &bytes, bytes.len));
    _ = c.close(pipe[0]);
    try testing.expectEqual(3, (try ends.taker.take(Message, .now)).?.message.number);

    try testing.expect(try ends.taker.send(Message{ .number = 4 }, .now));
    try testing.expectEqual(4, (try ends.giver.receive(Message, .wait)).?.number);
    ends.giver.close();
    try testing.expectError(error.Closed, ends.taker.take(Message, .wait));
}

test "sockets arrive as they were, whatever other sockets are closed meanwhile" {
    const Message = extern struct { number: u32 };
    const Others = struct {
        fn run(done: *std.atomic.Value(bool)) void {
            while (!done.load(.acquire)) {
                var sockets: [2]c_int = undefined;
                if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &sockets) != 0) continue;
                for (sockets) |fd| _ = c.close(fd);
            }
        }
        fn give(giver: *Giver, count: usize) !void {
            for (0..count) |i| {
                var sockets: [2]c_int = undefined;
                try testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &sockets));
                try giver.give(Message{ .number = @intCast(i) }, sockets[0]);
                try giver.give(Message{ .number = @intCast(i) }, sockets[1]);
            }
        }
    };
    var ends = pair().?;
    defer ends.taker.close();
    var done: std.atomic.Value(bool) = .init(false);
    const others = try std.Thread.spawn(.{}, Others.run, .{&done});
    const count = 5000;
    const giver = try std.Thread.spawn(.{}, Others.give, .{ &ends.giver, count });
    var ended: usize = 0;
    for (0..count) |_| {
        const sockets = [2]c_int{ (try ends.taker.take(Message, .wait)).?.fd.?, (try ends.taker.take(Message, .wait)).?.fd.? };
        var byte: [1]u8 = undefined;
        for (sockets) |fd| {
            if (c.recv(fd, &byte, 1, c.MSG.DONTWAIT) == 0) ended += 1;
        }
        for (sockets) |fd| _ = c.close(fd);
    }
    done.store(true, .release);
    others.join();
    giver.join();
    ends.giver.close();
    try testing.expectEqual(0, ended);
}
