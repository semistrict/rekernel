// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's AF_VSOCK device (net/vmw_vsock/kwvsock.c): packets of virtio_vsock_hdr and data, which
// whoever runs the machine sends and gets.

const std = @import("std");
const c = std.c;
const abi = @import("abi.zig");
const Cpu = @import("machine.zig").Cpu;
const Machine = @import("machine.zig").Machine;
const Packet = @import("packet_queue.zig").Packet;
const PacketQueue = @import("packet_queue.zig").PacketQueue;
const PacketSocket = @import("packet_socket.zig").PacketSocket;
const report = @import("report.zig");
const wire = @import("host_wire.zig");
const errno = abi.errno;

pub const header_len = 44;

/// The other end: kw_w2c_vsock_ops of unkernel_w2c.h. CPUs call it, several at once.
pub const Peer = extern struct {
    context: ?*anyopaque = null,
    on_init: ?*const fn (?*anyopaque, guest_cid: u32, rx_max: u32) callconv(.c) void = null,
    on_send: ?*const fn (?*anyopaque, header: *const [header_len]u8, data: ?[*]const u8, len: u32) callconv(.c) c_int = null,
};

pub const Device = struct {
    peer: Peer,
    /// By the guest.
    received: PacketQueue = .{ .max_packets = 4096, .max_bytes = 32 << 20 },

    pub fn deinit(self: *Device) void {
        self.received.deinit();
    }

    /// The device takes `packet`, unless the guest has left too many where they are. From any thread.
    pub fn deliver(self: *Device, machine: *Machine, packet: *Packet) error{Full}!void {
        try self.received.push(packet);
        machine.interrupt(.vsock);
    }
};

/// A peer at the other end of a socket, in another process.
pub const Remote = struct {
    socket: PacketSocket,

    const max_packet = 512 << 10;

    /// `self` stays where it is.
    pub fn peer(self: *Remote) Peer {
        return .{ .context = self, .on_send = &send };
    }

    fn send(context: ?*anyopaque, header: *const [header_len]u8, data: ?[*]const u8, len: u32) callconv(.c) c_int {
        const self: *Remote = @ptrCast(@alignCast(context.?));
        return if (self.socket.send(&.{ header, if (data) |bytes| bytes[0..len] else "" })) 0 else -errno.IO;
    }

    /// Give the machine what arrives. When nothing can any more, whoever ran the machine is gone, and could not end it
    /// any more: it ends itself.
    pub fn serve(self: *Remote, machine: *Machine) void {
        while (self.socket.receive(header_len, max_packet)) |packet| {
            // The guest's kernel stops at others.
            if (!wire.validateVsockFrame(packet.bytes())) {
                packet.destroy();
                continue;
            }
            machine.vsock.?.deliver(machine, packet) catch {
                report.say("the guest leaves what it gets over AF_VSOCK where it is", .{});
                packet.destroy();
                break;
            };
        }
        machine.interrupt(.power);
    }
};

// ---- Host functions of the kernel ----

export fn w2c_unkernel_wasm_driver_vsock_init(cpu: *Cpu, guest_cid: u32, rx_max: u32) callconv(.c) u32 {
    const device = if (cpu.machine.vsock) |*it| it else return abi.failure(errno.NODEV);
    if (device.peer.on_init) |on_init| on_init(device.peer.context, guest_cid, rx_max);
    return 0;
}

export fn w2c_unkernel_wasm_driver_vsock_send(cpu: *Cpu, header: u64, data: u64, len: u32) callconv(.c) u32 {
    const device = if (cpu.machine.vsock) |*it| it else return abi.failure(errno.NODEV);
    const on_send = device.peer.on_send orelse return abi.failure(errno.NODEV);
    const bytes = cpu.machine.slice(header, header_len)[0..header_len];
    const payload = if (len > 0) cpu.machine.slice(data, len).ptr else null;
    return @bitCast(on_send(device.peer.context, bytes, payload, len));
}

/// Whether the guest keeps the memory of packets for the host. This one copies.
export fn w2c_unkernel_wasm_driver_vsock_keep(_: *Cpu, _: u32, _: u32) callconv(.c) u32 {
    return 0;
}

export fn w2c_unkernel_wasm_driver_vsock_rx_len(cpu: *Cpu) callconv(.c) u32 {
    return if (cpu.machine.vsock) |*device| device.received.nextLen() else 0;
}

export fn w2c_unkernel_wasm_driver_vsock_recv(cpu: *Cpu, buffer: u64, max: u32) callconv(.c) u32 {
    const device = if (cpu.machine.vsock) |*it| it else return 0;
    return @intCast(device.received.takeInto(cpu.machine.slice(buffer, max)));
}
