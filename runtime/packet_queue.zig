// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Packets on their way to the guest: one thread of the host has them, and a CPU asks for them when it likes.

const std = @import("std");
const c = std.c;

/// In front of its bytes.
pub const Packet = struct {
    next: ?*Packet = null,
    len: u32,

    const alignment: std.mem.Alignment = .of(Packet);

    /// With room for `len` bytes, which the caller fills in.
    pub fn create(len: u32) error{OutOfMemory}!*Packet {
        const memory = try std.heap.c_allocator.alignedAlloc(u8, alignment, @sizeOf(Packet) + @as(usize, len));
        const self: *Packet = @ptrCast(memory.ptr);
        self.* = .{ .len = len };
        return self;
    }

    pub fn copyOf(parts: []const []const u8) error{OutOfMemory}!*Packet {
        var len: usize = 0;
        for (parts) |part| len += part.len;
        const self = try create(std.math.cast(u32, len) orelse return error.OutOfMemory);
        var rest = self.bytes();
        for (parts) |part| {
            @memcpy(rest[0..part.len], part);
            rest = rest[part.len..];
        }
        return self;
    }

    pub fn destroy(self: *Packet) void {
        const memory: [*]align(alignment.toByteUnits()) u8 = @ptrCast(self);
        std.heap.c_allocator.free(memory[0 .. @sizeOf(Packet) + @as(usize, self.len)]);
    }

    pub fn bytes(self: *Packet) []u8 {
        return (@as([*]u8, @ptrCast(self)) + @sizeOf(Packet))[0..self.len];
    }
};

pub const PacketQueue = struct {
    max_packets: usize,
    max_bytes: usize,
    lock: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    first: ?*Packet = null,
    last: ?*Packet = null,
    packets: usize = 0,
    bytes: usize = 0,

    /// The queue takes `packet`, unless there is no room for it.
    pub fn push(self: *PacketQueue, packet: *Packet) error{Full}!void {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        if (self.packets == self.max_packets or packet.len > self.max_bytes - self.bytes) return error.Full;
        packet.next = null;
        if (self.last) |last| last.next = packet else self.first = packet;
        self.last = packet;
        self.packets += 1;
        self.bytes += packet.len;
    }

    /// Of the packet that `take` returns next. 0, if there is none.
    pub fn nextLen(self: *PacketQueue) u32 {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        return if (self.first) |packet| packet.len else 0;
    }

    /// The caller destroys it.
    pub fn take(self: *PacketQueue) ?*Packet {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        const packet = self.first orelse return null;
        self.first = packet.next;
        if (self.first == null) self.last = null;
        self.packets -= 1;
        self.bytes -= packet.len;
        return packet;
    }

    /// `take`, for a guest whose buffer may be too small: the rest is lost. How much `buffer` got.
    pub fn takeInto(self: *PacketQueue, buffer: []u8) usize {
        const packet = self.take() orelse return 0;
        defer packet.destroy();
        const len = @min(packet.len, buffer.len);
        @memcpy(buffer[0..len], packet.bytes()[0..len]);
        return len;
    }

    pub fn deinit(self: *PacketQueue) void {
        while (self.take()) |packet| packet.destroy();
        _ = c.pthread_mutex_destroy(&self.lock);
    }
};

// ---- Tests ----

const testing = std.testing;

test "packets come out as they went in, and no more go in than fit" {
    var queue: PacketQueue = .{ .max_packets = 3, .max_bytes = 10 };
    defer queue.deinit();
    try testing.expectEqual(0, queue.nextLen());
    try testing.expectEqual(null, queue.take());

    try queue.push(try .copyOf(&.{ "one", "", "1" }));
    try queue.push(try .copyOf(&.{"two"}));
    const large = try Packet.copyOf(&.{"four"});
    try testing.expectError(error.Full, queue.push(large));
    large.destroy();
    try queue.push(try .copyOf(&.{"3"}));
    const fourth = try Packet.copyOf(&.{"4"});
    defer fourth.destroy();
    try testing.expectError(error.Full, queue.push(fourth));

    var buffer: [8]u8 = undefined;
    try testing.expectEqual(4, queue.nextLen());
    try testing.expectEqualStrings("one1", buffer[0..queue.takeInto(&buffer)]);
    try testing.expectEqualStrings("tw", buffer[0..queue.takeInto(buffer[0..2])]);
    const last = queue.take().?;
    try testing.expectEqualStrings("3", last.bytes());
    last.destroy();
    try testing.expectEqual(0, queue.takeInto(&buffer));
    try testing.expectEqual(0, queue.bytes);
}
