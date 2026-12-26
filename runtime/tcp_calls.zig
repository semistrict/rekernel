// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Host functions of the guest's kernel (net/ipv4/kwtcp.c, asm/wasm.h) for TCP connections that are sockets of the
// host (host_tcp.zig). A machine without those answers ENOSYS.

const std = @import("std");
const host = @import("rekernel_host.zig");
const fd_passing = @import("fd_passing.zig");
const host_tcp = @import("host_tcp.zig");
const PortMapping = @import("host_wire.zig").PortMapping;
const ticker = @import("ticker.zig");
const Cpu = host.Cpu;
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
};

/// For events that come while all CPUs have something to do, so that none is in `wasm_tcp_wait`. Null: there are none.
pub fn watch(vm: *host.KwW2cVm) ?ticker.Watch {
    if (vm.tcp == null) return null;
    return .{ .context = vm, .wait = &interruptForMissed };
}

fn interruptForMissed(context: *anyopaque, ns: u64) void {
    const vm: *host.KwW2cVm = @ptrCast(@alignCast(context));
    if (!vm.tcp.?.host.waitForMissed(ns)) return;
    _ = host.raiseHostIrq(vm, host.KW_W2C_IRQ_TCP);
    // Until the guest has them, and for more to come together with the next.
    ticker.sleep(@min(ns, 100 * std.time.ns_per_us));
}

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
    const tcp = cpu.vm.tcp orelse return -host.KW_ENOSYS;
    const count = @min(tcp.ports.len, max);
    for (tcp.ports[0..count], 0..) |port, i| host.memWriteU32(cpu.vm, ports +% i * 4, port.guest_port);
    return @intCast(count);
}

/// A handle. `address` is as in a packet.
export fn w2c_unkernel_wasm_tcp_connect(cpu: *Cpu, id: u32, address: u32, port: u32) callconv(.c) i32 {
    const tcp = cpu.vm.tcp orelse return -host.KW_ENOSYS;
    if (id >= host_tcp.port_event) return -host.KW_EINVAL;
    return switch (tcp.host.connect(id, @bitCast(address), @truncate(port))) {
        .ok => |handle| @intCast(handle),
        .failed => |err| failure(err),
    };
}

/// A handle; `from` gets the address of the other side, as in a packet, and its port.
export fn w2c_unkernel_wasm_tcp_accept(cpu: *Cpu, listener: u32, id: u32, from: u64) callconv(.c) i32 {
    const tcp = cpu.vm.tcp orelse return -host.KW_ENOSYS;
    if (id >= host_tcp.port_event) return -host.KW_EINVAL;
    switch (tcp.host.accept(listener, id)) {
        .ok => |accepted| {
            host.memWriteU32(cpu.vm, from, @bitCast(accepted.address));
            host.memWriteU32(cpu.vm, from +% 4, accepted.port);
            return @intCast(accepted.handle);
        },
        .failed => |err| return failure(err),
    }
}

export fn w2c_unkernel_wasm_tcp_send(cpu: *Cpu, handle: u32, data: u64, len: u64) callconv(.c) i64 {
    const tcp = cpu.vm.tcp orelse return -host.KW_ENOSYS;
    return lengthOr(tcp.host.send(handle, host.memPtr(cpu.vm, data, len)[0..len]));
}

export fn w2c_unkernel_wasm_tcp_receive(cpu: *Cpu, handle: u32, buffer: u64, len: u64, peek: u32) callconv(.c) i64 {
    const tcp = cpu.vm.tcp orelse return -host.KW_ENOSYS;
    return lengthOr(tcp.host.receive(handle, host.memPtr(cpu.vm, buffer, len)[0..len], if (peek != 0) .peek else .take));
}

export fn w2c_unkernel_wasm_tcp_unread(cpu: *Cpu, handle: u32) callconv(.c) i64 {
    const tcp = cpu.vm.tcp orelse return -host.KW_ENOSYS;
    return lengthOr(tcp.host.unread(handle));
}

export fn w2c_unkernel_wasm_tcp_end(cpu: *Cpu, handle: u32) callconv(.c) void {
    if (cpu.vm.tcp) |tcp| tcp.host.end(handle);
}

export fn w2c_unkernel_wasm_tcp_close(cpu: *Cpu, handle: u32, abort: u32) callconv(.c) void {
    if (cpu.vm.tcp) |tcp| _ = tcp.host.close(handle, abort != 0);
}

/// Seconds, and how often. None, if that is 0 times.
export fn w2c_unkernel_wasm_tcp_keepalive(cpu: *Cpu, handle: u32, idle: u32, interval: u32, count: u32) callconv(.c) void {
    const tcp = cpu.vm.tcp orelse return;
    tcp.host.keepAlive(handle, if (count == 0) null else .{ .idle = idle, .interval = interval, .count = count });
}

/// Why the connection failed, once, or 0.
export fn w2c_unkernel_wasm_tcp_error(cpu: *Cpu, handle: u32) callconv(.c) i32 {
    const tcp = cpu.vm.tcp orelse return 0;
    return host_tcp.linuxNumber(tcp.host.takeError(handle) orelse return 0);
}

/// Wait for events, at most `max`, or until `interrupts`, those of this CPU, are not 0. Without end if `timeout_ns`
/// is less than 0. EBUSY: another CPU does so already.
export fn w2c_unkernel_wasm_tcp_wait(cpu: *Cpu, interrupts: u64, events: u64, max: u32, timeout_ns: i64) callconv(.c) i32 {
    const tcp = cpu.vm.tcp orelse return -host.KW_ENOSYS;
    if (interrupts % @alignOf(u32) != 0) return -host.KW_EINVAL;
    const word: *const u32 = @ptrCast(@alignCast(host.memPtr(cpu.vm, interrupts, @sizeOf(u32))));
    var some: [64]Event = undefined;
    const count = switch (tcp.host.wait(cpu.id, word, some[0..@min(max, some.len)], std.math.cast(u64, timeout_ns))) {
        .ok => |count| count,
        .failed => |err| return failure(err),
    };
    const bytes = std.mem.sliceAsBytes(some[0..count]);
    @memcpy(host.memPtr(cpu.vm, events, bytes.len), bytes);
    return @intCast(count);
}
