// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's Ethernet device, eth0 (drivers/net/kwnet.c). At its other end is a process that has a
// network for the guest (kwnet_broker.zig), or the other machines of a cluster.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const abi = @import("abi.zig");
const broker = @import("kwnet_broker.zig");
const ClusterNode = @import("cluster_node.zig").ClusterNode;
const fd_passing = @import("fd_passing.zig");
const Cpu = @import("machine.zig").Cpu;
const Machine = @import("machine.zig").Machine;
const Packet = @import("packet_queue.zig").Packet;
const PacketQueue = @import("packet_queue.zig").PacketQueue;
const PacketSocket = @import("packet_socket.zig").PacketSocket;
const report = @import("report.zig");

const header_len = 14;
pub const max_frame = broker.MAX_FRAME_LEN;

pub const Ethernet = struct {
    end: union(enum) {
        broker: *PacketSocket,
        cluster: *ClusterNode,
        /// Frames that the guest sends are lost.
        nothing,
    },
    address: [6]u8,
    /// By the guest.
    received: PacketQueue = .{ .max_packets = 1024, .max_bytes = 16 << 20 },

    /// The guest gets `frame`, or loses it if it has left too many where they are.
    pub fn deliver(self: *Ethernet, machine: *Machine, frame: *Packet) void {
        self.received.push(frame) catch return frame.destroy();
        machine.interrupt(.net);
    }

    /// Give the machine what comes from the broker, for as long as there is one.
    pub fn serve(self: *Ethernet, machine: *Machine) void {
        while (self.end.broker.receive(header_len, max_frame)) |frame| self.deliver(machine, frame);
    }

    fn send(self: *Ethernet, cpu: *Cpu, frame: []const u8) bool {
        switch (self.end) {
            .broker => |socket| return socket.send(&.{frame}),
            .cluster => cpu.machine.replay.?.send(cpu, frame),
            .nothing => {},
        }
        return true;
    }
};

/// Start the process that has the network of the guest, and may do there what `allowed` says. `connections` are for the
/// guest's TCP connections, which it opens. It closes `not_its`, which others wait for the machine to close.
pub fn startBroker(allowed: []const [*:0]const u8, connections: *fd_passing.Pair, not_its: []const c.fd_t) error{Failed}!PacketSocket {
    var ends: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends) != 0) {
        report.failed("a socket for the network", .{});
        return error.Failed;
    }
    for (ends) |fd| {
        const size: c_int = 1 << 20;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDBUF, &size, @sizeOf(c_int));
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVBUF, &size, @sizeOf(c_int));
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    }
    const pid = c.fork();
    if (pid < 0) {
        report.failed("a process for the network", .{});
        return error.Failed;
    }
    if (pid == 0) {
        // It ends when the machine's end is closed, and also when that is in the middle of something.
        if (builtin.os.tag == .linux) _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_PDEATHSIG), @backingInt(c.SIG.KILL), 0, 0, 0);
        _ = c.close(ends[1]);
        for (not_its) |fd| _ = c.close(fd);
        connections.taker.close();
        broker.brokerLoop(ends[0], &connections.giver, allowed);
    }
    _ = c.close(ends[0]);
    connections.giver.close();
    return .{ .fd = ends[1] };
}

// ---- Host functions of the kernel ----

export fn w2c_unkernel_wasm_driver_net_init(cpu: *Cpu, address: u64) callconv(.c) i64 {
    const ethernet = cpu.machine.ethernet orelse return -abi.errno.NODEV;
    @memcpy(cpu.machine.slice(address, 6), &ethernet.address);
    return 0;
}

export fn w2c_unkernel_wasm_driver_net_send(cpu: *Cpu, frame: u64, len: u64) callconv(.c) u64 {
    const ethernet = cpu.machine.ethernet orelse return 0;
    if (len < header_len or len > max_frame) return 0;
    return if (ethernet.send(cpu, cpu.machine.slice(frame, len))) len else 0;
}

export fn w2c_unkernel_wasm_driver_net_rx_len(cpu: *Cpu) callconv(.c) u64 {
    return if (cpu.machine.ethernet) |ethernet| ethernet.received.nextLen() else 0;
}

export fn w2c_unkernel_wasm_driver_net_recv(cpu: *Cpu, buffer: u64, max: u64) callconv(.c) u64 {
    const ethernet = cpu.machine.ethernet orelse return 0;
    return ethernet.received.takeInto(cpu.machine.slice(buffer, max));
}
