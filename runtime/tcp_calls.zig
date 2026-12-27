// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Host functions of the guest's kernel (net/ipv4/kwtcp.c, asm/wasm.h) for TCP connections that are sockets of the
// host (host_tcp.zig). A machine without those answers ENOSYS.

const std = @import("std");
const abi = @import("abi.zig");
const clock = @import("clock.zig");
const fd_passing = @import("fd_passing.zig");
const host_tcp = @import("host_tcp.zig");
const PortMapping = @import("host_wire.zig").PortMapping;
const machine_zig = @import("machine.zig");
const ticker = @import("ticker.zig");
const Cpu = machine_zig.Cpu;
const Event = host_tcp.Event;

/// What a machine has for its TCP connections.
pub const Tcp = struct {
    host: host_tcp.HostTcp,
    /// The guest's ports that are published, each with a listener of the host's.
    ports: []const PortMapping,

    /// Before the sandbox. `listeners` are for `ports`, and `broker` connects to outside: null, if the guest may not.
    /// All of these stay as long as the process.
    pub fn create(ports: []const PortMapping, listeners: []const c_int, broker: ?fd_passing.Taker) error{ OutOfMemory, NoPoller }!*Tcp {
        std.debug.assert(ports.len == listeners.len);
        const self = try std.heap.c_allocator.create(Tcp);
        errdefer std.heap.c_allocator.destroy(self);
        self.* = .{ .host = try .init(listeners, broker), .ports = ports };
        return self;
    }

    /// For events that come while all CPUs have something to do, so that none is in `wasm_tcp_wait`.
    pub fn watch(_: *Tcp, machine: *machine_zig.Machine) ticker.Watch {
        return .{ .context = machine, .wait = &interruptForMissed };
    }

    fn interruptForMissed(context: *anyopaque, ns: u64) void {
        const machine: *machine_zig.Machine = @ptrCast(@alignCast(context));
        if (!machine.tcp.?.host.waitForMissed(ns)) return;
        machine.interrupt(.tcp);
        // Until the guest has them, and for more to come together with the next.
        clock.sleep(@min(ns, 100 * std.time.ns_per_us));
    }
};

fn failure(err: host_tcp.Error) i32 {
    return -host_tcp.linuxNumber(err);
}

fn lengthOr(result: host_tcp.Result(usize)) i64 {
    return switch (result) {
        .ok => |length| @intCast(length),
        .failed => |err| failure(err),
    };
}

/// The published ports go to `ports`, at most `max` of them. The number of each is its place there.
export fn w2c_unkernel_wasm_tcp_init(cpu: *Cpu, ports: u64, max: u32) callconv(.c) i32 {
    const tcp = cpu.machine.tcp orelse return -abi.errno.NOSYS;
    const count = @min(tcp.ports.len, max);
    for (tcp.ports[0..count], 0..) |port, i| cpu.machine.write(u32, ports +% i * 4, port.guest_port);
    return @intCast(count);
}

/// A handle. `address` is as in a packet.
export fn w2c_unkernel_wasm_tcp_connect(cpu: *Cpu, id: u32, address: u32, port: u32) callconv(.c) i32 {
    const tcp = cpu.machine.tcp orelse return -abi.errno.NOSYS;
    if (id >= host_tcp.port_event) return -abi.errno.INVAL;
    return switch (tcp.host.connect(id, @bitCast(address), @truncate(port))) {
        .ok => |handle| @intCast(handle),
        .failed => |err| failure(err),
    };
}

/// A handle; `from` gets the address of the other side, as in a packet, and its port.
export fn w2c_unkernel_wasm_tcp_accept(cpu: *Cpu, listener: u32, id: u32, from: u64) callconv(.c) i32 {
    const tcp = cpu.machine.tcp orelse return -abi.errno.NOSYS;
    if (id >= host_tcp.port_event) return -abi.errno.INVAL;
    switch (tcp.host.accept(listener, id)) {
        .ok => |accepted| {
            cpu.machine.write(u32, from, @bitCast(accepted.address));
            cpu.machine.write(u32, from +% 4, accepted.port);
            return @intCast(accepted.handle);
        },
        .failed => |err| return failure(err),
    }
}

export fn w2c_unkernel_wasm_tcp_send(cpu: *Cpu, handle: u32, data: u64, len: u64) callconv(.c) i64 {
    const tcp = cpu.machine.tcp orelse return -abi.errno.NOSYS;
    return lengthOr(tcp.host.send(handle, cpu.machine.slice(data, len)));
}

export fn w2c_unkernel_wasm_tcp_receive(cpu: *Cpu, handle: u32, buffer: u64, len: u64, peek: u32) callconv(.c) i64 {
    const tcp = cpu.machine.tcp orelse return -abi.errno.NOSYS;
    return lengthOr(tcp.host.receive(handle, cpu.machine.slice(buffer, len), if (peek != 0) .peek else .take));
}

export fn w2c_unkernel_wasm_tcp_unread(cpu: *Cpu, handle: u32) callconv(.c) i64 {
    const tcp = cpu.machine.tcp orelse return -abi.errno.NOSYS;
    return lengthOr(tcp.host.unread(handle));
}

export fn w2c_unkernel_wasm_tcp_end(cpu: *Cpu, handle: u32) callconv(.c) void {
    if (cpu.machine.tcp) |tcp| tcp.host.end(handle);
}

export fn w2c_unkernel_wasm_tcp_close(cpu: *Cpu, handle: u32, abort: u32) callconv(.c) void {
    if (cpu.machine.tcp) |tcp| _ = tcp.host.close(handle, abort != 0);
}

/// Seconds, and how often. None, if that is 0 times.
export fn w2c_unkernel_wasm_tcp_keepalive(cpu: *Cpu, handle: u32, idle: u32, interval: u32, count: u32) callconv(.c) void {
    const tcp = cpu.machine.tcp orelse return;
    tcp.host.keepAlive(handle, if (count == 0) null else .{ .idle = idle, .interval = interval, .count = count });
}

/// Why the connection failed, once, or 0.
export fn w2c_unkernel_wasm_tcp_error(cpu: *Cpu, handle: u32) callconv(.c) i32 {
    const tcp = cpu.machine.tcp orelse return 0;
    return host_tcp.linuxNumber(tcp.host.takeError(handle) orelse return 0);
}

/// Wait for events, at most `max`, or until `interrupts`, those of this CPU, are not 0. Without end if `timeout_ns`
/// is less than 0. EBUSY: another CPU does so already.
export fn w2c_unkernel_wasm_tcp_wait(cpu: *Cpu, interrupts: u64, events: u64, max: u32, timeout_ns: i64) callconv(.c) i32 {
    const tcp = cpu.machine.tcp orelse return -abi.errno.NOSYS;
    const word = cpu.machine.wordAt(interrupts) orelse return -abi.errno.INVAL;
    var some: [64]Event = undefined;
    const count = switch (tcp.host.wait(cpu.id, word, some[0..@min(max, some.len)], std.math.cast(u64, timeout_ns))) {
        .ok => |count| count,
        .failed => |err| return failure(err),
    };
    const bytes = std.mem.sliceAsBytes(some[0..count]);
    @memcpy(cpu.machine.slice(events, bytes.len), bytes);
    return @intCast(count);
}
