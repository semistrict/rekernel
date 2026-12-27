// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Packets over a stream socket to another process, each behind its length: [len: 4][bytes].

const std = @import("std");
const c = std.c;
const descriptors = @import("descriptors.zig");
const Packet = @import("packet_queue.zig").Packet;

pub const PacketSocket = struct {
    fd: c.fd_t,
    /// Of threads that send.
    lock: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,

    /// One packet, made of `parts`, of which there are at most 3. They may be memory of the guest: only the host's
    /// kernel touches them. False: the other side has gone, or cannot know any more where packets start.
    pub fn send(self: *PacketSocket, parts: []const []const u8) bool {
        var all: [4][]const u8 = undefined;
        var len: u32 = 0;
        for (parts, all[1..][0..parts.len]) |part, *to| {
            to.* = part;
            len += @intCast(part.len);
        }
        const header = std.mem.toBytes(std.mem.nativeToLittle(u32, len));
        all[0] = &header;
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        return descriptors.writeParts(self.fd, all[0 .. parts.len + 1]);
    }

    /// The next packet, which has to have `min` to `max` bytes. One thread receives. Null: there will be no more.
    pub fn receive(self: *PacketSocket, min: u32, max: u32) ?*Packet {
        var header: [4]u8 = undefined;
        if (!descriptors.readAll(self.fd, &header)) return null;
        const len = std.mem.readInt(u32, &header, .little);
        if (len < min or len > max) return null;
        const packet = Packet.create(len) catch return null;
        if (descriptors.readAll(self.fd, packet.bytes())) return packet;
        packet.destroy();
        return null;
    }
};

test "packets arrive as they were sent" {
    var ends: [2]c_int = undefined;
    try std.testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
    defer _ = c.close(ends[0]);
    var from: PacketSocket = .{ .fd = ends[1] };
    var to: PacketSocket = .{ .fd = ends[0] };
    try std.testing.expect(from.send(&.{ "ab", "", "c" }));
    try std.testing.expect(from.send(&.{"defg"}));
    _ = c.close(ends[1]);
    const first = to.receive(1, 3).?;
    defer first.destroy();
    try std.testing.expectEqualStrings("abc", first.bytes());
    try std.testing.expectEqual(null, to.receive(1, 3));
}
