// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the machines of `rekernel cluster` and the process that connects them (src/cluster.zig) send
// each other. Each machine has a virtual time of its own. A frame that one sends arrives at others
// a fixed time later, so they know all that can arrive until the earliest of the others' times plus
// that: their horizon. They run so far at once, and then ask for a new one.

const std = @import("std");

pub const max_nodes = 64;
/// More than 65535 bytes behind an Ethernet header.
pub const max_frame = 65600;
/// Of a virtual time: never.
pub const never = std.math.maxInt(u64);

/// The first message to a machine.
pub const Hello = extern struct {
    magic: u32 = expected_magic,
    version: u32 = expected_version,
    /// From 0 on.
    node: u32 = 0,
    nodes: u32 = 1,
    seed: u64 = 1,
    epoch_seconds: u64 = 0,
    fuel_quantum: u64 = 0,
    fuel_ns: u64 = 0,
    schedule: u64 = 0,
    verify_hash: u32 = 0,
    _: u32 = 0,

    const expected_magic = 0x524B434C; // "RKCL"
    const expected_version = 2;

    pub fn isValid(self: *const Hello) bool {
        return self.magic == expected_magic and self.version == expected_version and
            self.nodes <= max_nodes and self.node < self.nodes;
    }
};

/// A machine that has nothing to do until some time, or has come to its horizon, or ends. The frames it sent follow.
pub const Request = extern struct {
    now: u64 = 0,
    /// When it does something again if no frame arrives before. `now`, if it is not idle.
    idle_until: u64 = 0,
    kind: Kind = .run,
    exit_code: i32 = 0,
    frames: u32 = 0,
    _: u32 = 0,

    pub const Kind = enum(u32) { run, end, _ };
};

/// The answer, once the horizon is after `now`, and what the machine waits for before it. The frames that arrive
/// before the horizon follow, unless earlier answers had them.
pub const Answer = extern struct {
    horizon: u64 = 0,
    kind: Kind = .run,
    frames: u32 = 0,

    /// `stop`: all machines wait for each other.
    pub const Kind = enum(u32) { run, stop, _ };
};

/// In front of the bytes of a frame.
pub const FrameHeader = extern struct {
    sent: u64 = 0,
    arrives: u64 = 0,
    /// How many `source` sent before.
    sequence: u64 = 0,
    source: u32 = 0,
    len: u32 = 0,

    pub fn isValid(self: *const FrameHeader) bool {
        return self.len >= ethernet_header and self.len <= max_frame;
    }

    /// The order in which they arrive, whoever is faster.
    pub fn isBefore(self: *const FrameHeader, other: *const FrameHeader) bool {
        if (self.arrives != other.arrives) return self.arrives < other.arrives;
        if (self.source != other.source) return self.source < other.source;
        return self.sequence < other.sequence;
    }
};

pub const ethernet_header = 14;

/// Of a machine's Ethernet device.
pub fn deviceAddress(node: u32) [6]u8 {
    return .{ 0x02, 0, 0, 0, 0, @intCast(node + 1) };
}

pub fn ipAddress(node: u32) [4]u8 {
    return .{ 10, 0, 0, @intCast(node + 1) };
}

pub const Destination = union(enum) { all, node: u32, nobody };

/// Who gets a frame.
pub fn destination(frame: *const [ethernet_header]u8, nodes: u32) Destination {
    const address = frame[0..6];
    // Broadcast, and multicast.
    if (address[0] & 1 != 0) return .all;
    if (address[5] == 0 or address[5] > nodes) return .nobody;
    const node = address[5] - 1;
    return if (std.mem.eql(u8, address, &deviceAddress(node))) .{ .node = node } else .nobody;
}

test "who gets a frame" {
    var frame: [ethernet_header]u8 = @splat(0xff);
    try std.testing.expectEqual(Destination.all, destination(&frame, 3));
    frame[0..6].* = deviceAddress(2);
    try std.testing.expectEqual(Destination{ .node = 2 }, destination(&frame, 3));
    try std.testing.expectEqual(Destination.nobody, destination(&frame, 2));
    frame[1] = 1;
    try std.testing.expectEqual(Destination.nobody, destination(&frame, 3));
}

test "the order of frames" {
    const first: FrameHeader = .{ .arrives = 1000, .source = 1, .sequence = 2 };
    try std.testing.expect(first.isBefore(&.{ .arrives = 1000, .source = 2, .sequence = 1 }));
    try std.testing.expect(first.isBefore(&.{ .arrives = 1000, .source = 1, .sequence = 3 }));
    try std.testing.expect(!first.isBefore(&.{ .arrives = 999, .source = 3, .sequence = 9 }));
    try std.testing.expect(!first.isBefore(&first));
}
