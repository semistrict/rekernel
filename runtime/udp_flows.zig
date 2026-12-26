// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// UDP of the guest. A flow is one of its ports and an address that it has sent something to; each has a socket of the
// host, by which the answers find their way back. Nothing says when a flow ends: it is forgotten when it has been idle
// for a minute, or if there are too many and no other has been idle for longer.

const std = @import("std");
const c = std.c;
const descriptors = @import("descriptors.zig");

pub const UdpFlows = struct {
    /// Each costs the host a socket, and the guest may ask for any number.
    pub const max = 1024;
    const idle_ms = 60_000;

    /// The first `len` are in use, in no order.
    flows: [max]Flow = undefined,
    len: usize = 0,

    pub const Address = struct { ip: [4]u8, port: u16 };

    pub const Flow = struct {
        socket: c_int,
        guest: Address,
        guest_mac: [6]u8,
        remote: Address,
        used_ms: u64,
    };

    /// `destination` is what the host calls the remote end. As with UDP anywhere, the datagram may be lost.
    pub fn send(self: *UdpFlows, guest: Address, guest_mac: [6]u8, remote: Address, destination: [4]u8, datagram: []const u8, now_ms: u64) void {
        const flow = self.find(guest, remote) orelse new: {
            const socket = self.connect(.{ .ip = destination, .port = remote.port }) orelse return;
            const flow = &self.flows[self.len];
            self.len += 1;
            flow.* = .{ .socket = socket, .guest = guest, .guest_mac = guest_mac, .remote = remote, .used_ms = undefined };
            break :new flow;
        };
        flow.used_ms = now_ms;
        _ = c.send(flow.socket, datagram.ptr, datagram.len, 0);
    }

    pub const Datagram = struct { flow: *const Flow, bytes: []const u8 };

    /// What has come for the flow at `index`, if something has: since who calls has looked at the sockets, another
    /// flow may have got the index, or none has it.
    pub fn receive(self: *UdpFlows, index: usize, buffer: []u8, now_ms: u64) ?Datagram {
        if (index >= self.len) return null;
        const flow = &self.flows[index];
        const n = c.recv(flow.socket, buffer.ptr, buffer.len, 0);
        if (n < 0) return null;
        flow.used_ms = now_ms;
        return .{ .flow = flow, .bytes = buffer[0..@intCast(n)] };
    }

    pub fn closeIdle(self: *UdpFlows, now_ms: u64) void {
        var i = self.len;
        while (i > 0) {
            i -= 1;
            if (now_ms > self.flows[i].used_ms + idle_ms) self.close(i);
        }
    }

    pub fn closeAll(self: *UdpFlows) void {
        while (self.len > 0) self.close(self.len - 1);
    }

    fn find(self: *UdpFlows, guest: Address, remote: Address) ?*Flow {
        for (self.flows[0..self.len]) |*flow| {
            if (std.meta.eql(flow.guest, guest) and std.meta.eql(flow.remote, remote)) return flow;
        }
        return null;
    }

    /// A socket for one more flow, for which there is room then.
    fn connect(self: *UdpFlows, to: Address) ?c_int {
        if (self.len == max) self.closeLeastUsed();
        var socket = c.socket(c.AF.INET, c.SOCK.DGRAM, 0);
        if (socket < 0 and self.len > 0) { // the host gives this process fewer than `max`
            self.closeLeastUsed();
            socket = c.socket(c.AF.INET, c.SOCK.DGRAM, 0);
        }
        if (socket < 0) return null;
        descriptors.setNonBlocking(socket);
        const address: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, to.port), .addr = @bitCast(to.ip) };
        if (c.connect(socket, @ptrCast(&address), @sizeOf(c.sockaddr.in)) == 0) return socket;
        _ = c.close(socket);
        return null;
    }

    fn closeLeastUsed(self: *UdpFlows) void {
        var least: usize = 0;
        for (self.flows[0..self.len], 0..) |flow, i| {
            if (flow.used_ms < self.flows[least].used_ms) least = i;
        }
        self.close(least);
    }

    fn close(self: *UdpFlows, index: usize) void {
        _ = c.close(self.flows[index].socket);
        self.len -= 1;
        self.flows[index] = self.flows[self.len];
    }
};

// ---- Tests ----

const testing = std.testing;

/// A server here that sends back what it gets, and a guest that has a flow to it from each of its ports.
const Echo = struct {
    flows: UdpFlows = .{},
    socket: c_int,
    address: UdpFlows.Address,

    fn init() !Echo {
        const socket = c.socket(c.AF.INET, c.SOCK.DGRAM, 0);
        try testing.expect(socket >= 0);
        descriptors.setNonBlocking(socket);
        var address: c.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        var size: c.socklen_t = @sizeOf(c.sockaddr.in);
        try testing.expectEqual(0, c.bind(socket, @ptrCast(&address), size));
        try testing.expectEqual(0, c.getsockname(socket, @ptrCast(&address), &size));
        return .{ .socket = socket, .address = .{ .ip = .{ 127, 0, 0, 1 }, .port = std.mem.bigToNative(u16, address.port) } };
    }

    fn deinit(self: *Echo) void {
        self.flows.closeAll();
        _ = c.close(self.socket);
    }

    const remote_ip: [4]u8 = .{ 10, 0, 2, 2 };

    /// The guest sends the number of its port, which comes back to the server's socket.
    fn send(self: *Echo, port: u16, now_ms: u64) !void {
        const guest: UdpFlows.Address = .{ .ip = .{ 10, 0, 2, 15 }, .port = port };
        const remote: UdpFlows.Address = .{ .ip = remote_ip, .port = self.address.port };
        self.flows.send(guest, @splat(2), remote, self.address.ip, std.mem.asBytes(&port), now_ms);
        try waitFor(self.socket);
        var from: c.sockaddr.in = undefined;
        var size: c.socklen_t = @sizeOf(c.sockaddr.in);
        var back: [2]u8 = undefined;
        try testing.expectEqual(2, c.recvfrom(self.socket, &back, back.len, 0, @ptrCast(&from), &size));
        try testing.expectEqual(2, c.sendto(self.socket, &back, back.len, 0, @ptrCast(&from), size));
    }

    /// Every flow has the answer to what its port has sent.
    fn expectAnswers(self: *Echo, now_ms: u64) !void {
        for (0..self.flows.len) |i| {
            try waitFor(self.flows.flows[i].socket);
            var buffer: [8]u8 = undefined;
            const datagram = self.flows.receive(i, &buffer, now_ms).?;
            try testing.expectEqualSlices(u8, std.mem.asBytes(&datagram.flow.guest.port), datagram.bytes);
            try testing.expectEqual(null, self.flows.receive(i, &buffer, now_ms));
        }
    }

    fn has(self: *Echo, port: u16) bool {
        for (self.flows.flows[0..self.flows.len]) |flow| if (flow.guest.port == port) return true;
        return false;
    }

    fn waitFor(socket: c_int) !void {
        var poll = [_]c.pollfd{.{ .fd = socket, .events = c.POLL.IN, .revents = 0 }};
        try testing.expectEqual(1, c.poll(&poll, 1, 10_000));
    }
};

test "answers find their way back to the port that asked, for as many flows as there are" {
    var echo: Echo = try .init();
    defer echo.deinit();
    for (1..201) |port| try echo.send(@intCast(port), port);
    try testing.expectEqual(200, echo.flows.len);
    try echo.expectAnswers(300);
    // The same flows again.
    for (1..201) |port| try echo.send(@intCast(port), 400 + port);
    try testing.expectEqual(200, echo.flows.len);
    try echo.expectAnswers(700);

    var buffer: [8]u8 = undefined;
    try testing.expectEqual(null, echo.flows.receive(200, &buffer, 700));
}

test "the flow that has been idle for longest makes room for another, and none stays for ever" {
    var echo: Echo = try .init();
    defer echo.deinit();
    // Fewer sockets than flows, as a host may have it.
    var limit: c.rlimit = undefined;
    try testing.expectEqual(0, c.getrlimit(.NOFILE, &limit));
    try testing.expectEqual(0, c.setrlimit(.NOFILE, &.{ .cur = 64, .max = limit.max }));
    defer _ = c.setrlimit(.NOFILE, &limit);

    for (1..101) |port| {
        try echo.send(@intCast(port), port);
        try echo.send(1, port); // is in use all the time
    }
    const len = echo.flows.len;
    try testing.expect(len > 2 and len < 64);
    try testing.expect(echo.has(1));
    for (100 - (len - 2)..101) |port| try testing.expect(echo.has(@intCast(port)));

    echo.flows.closeIdle(100 + 60_000);
    try testing.expectEqual(2, echo.flows.len);
    echo.flows.closeIdle(101 + 60_000);
    try testing.expectEqual(0, echo.flows.len);
}

test "there is a most of them" {
    var echo: Echo = try .init();
    defer echo.deinit();
    for (1..UdpFlows.max + 11) |port| try echo.send(@intCast(port), port);
    try testing.expect(echo.flows.len <= UdpFlows.max);
    try testing.expect(echo.has(UdpFlows.max + 10));
    try testing.expect(!echo.has(10));
}
