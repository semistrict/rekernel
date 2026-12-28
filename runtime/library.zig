// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Images that are a library for other programs (`rekernel seal --lib`): unkernel_w2c.h.

const std = @import("std");
const c = std.c;
const abi = @import("abi.zig");
const block = @import("block.zig");
const Machine = @import("machine.zig").Machine;
const Packet = @import("packet_queue.zig").Packet;
const report = @import("report.zig");
const sandbox = @import("sandbox.zig");
const vsock = @import("vsock.zig");
const wasi = @import("wasi.zig");
const wasm2c = @import("wasm2c.zig");

/// What kw_w2c_run() returns in place of the guest's status.
const err_invalid = -1;
const err_trap = -2;
const err_stopped = -3;

/// kw_w2c_config_t
const Config = extern struct {
    mem_mib: usize,
    cmdline: ?[*:0]const u8,
    initrd: ?[*]const u8,
    initrd_len: usize,
    disks: ?[*]const block.Disk,
    num_disks: usize,
    vsock: ?*const vsock.Peer,
    console_write: @FieldType(wasi.Console, "write"),
    console_context: ?*anyopaque,
    stdin_fd: c.fd_t,
    dax_devices: ?*const anyopaque,
    num_dax_devices: usize,
    dax_total_bytes: u64,
};

/// There is one at a time. The handlers of signals are for one, and so is the compiled code, which has the address of
/// its memory in a variable.
var exists: std.atomic.Value(bool) = .init(false);

export fn kw_w2c_create(config: ?*const Config) callconv(.c) ?*Machine {
    const it = config orelse return null;
    if (it.num_dax_devices > 0) {
        report.say("a library has no DAX devices yet", .{});
        return null;
    }
    if (exists.swap(true, .acquire)) return null;
    return Machine.create(.{
        .mem_mib = if (it.mem_mib > 0) it.mem_mib else wasm2c.uk_meta_embedded_mem_mib(),
        .cmdline = std.mem.span(it.cmdline orelse wasm2c.uk_meta_embedded_cmdline()),
        .initrd = if (it.initrd) |initrd| initrd[0..it.initrd_len] else null,
        .cpus = 1,
        .disks = if (it.disks) |disks| disks[0..it.num_disks] else &.{},
        .vsock = if (it.vsock) |peer| peer.* else null,
        .console = .{
            .write = it.console_write,
            .context = it.console_context,
            .input = if (it.stdin_fd >= 0) it.stdin_fd else null,
        },
    }) catch {
        exists.store(false, .release);
        return null;
    };
}

export fn kw_w2c_destroy(machine: ?*Machine) callconv(.c) void {
    (machine orelse return).destroy();
    exists.store(false, .release);
}

export fn kw_w2c_memory_data(machine: ?*Machine, ram_bytes_out: ?*u64, total_bytes_out: ?*u64) callconv(.c) ?[*]u8 {
    const it = machine orelse return null;
    if (ram_bytes_out) |out| out.* = it.ram_len;
    if (total_bytes_out) |out| out.* = it.memory.size();
    return it.memory.data();
}

export fn kw_w2c_dax_attach(_: ?*Machine, _: ?*const anyopaque) callconv(.c) c_int {
    return -1;
}

export fn kw_w2c_dax_detach(_: ?*Machine) callconv(.c) void {}

export fn kw_w2c_dax_set_disk_size(_: ?*Machine, _: u32, _: u64) callconv(.c) c_int {
    return -1;
}

/// Before the machine runs.
export fn kw_w2c_set_cpus(machine: ?*Machine, cpus: u32) callconv(.c) void {
    if (cpus > 0) (machine orelse return).cpu_count = @min(cpus, abi.max_cpus);
}

export fn kw_w2c_run(machine: ?*Machine) callconv(.c) c_int {
    const end = (machine orelse return err_invalid).run() catch return err_invalid;
    return switch (end) {
        .exited => |status| status,
        .stopped => err_stopped,
        .trapped => err_trap,
    };
}

export fn kw_w2c_last_trap(machine: ?*const Machine) callconv(.c) c_int {
    const threads = &(machine orelse return 0).threads;
    if (!threads.hasEnded() or threads.end != .trapped) return 0;
    return @intCast(@backingInt(threads.end.trapped.why));
}

export fn kw_w2c_request_stop(machine: ?*Machine) callconv(.c) void {
    (machine orelse return).threads.stop(.stopped);
}

export fn kw_w2c_raise_irq(machine: ?*Machine, irq: u32) callconv(.c) void {
    if (irq < abi.irq_count) (machine orelse return).interrupt(@fromBackingInt(@as(u5, @intCast(irq))));
}

export fn kw_w2c_vsock_deliver(machine: ?*Machine, bytes: ?[*]const u8, len: u32) callconv(.c) c_int {
    const it = machine orelse return -1;
    const device = if (it.vsock) |*device| device else return -1;
    if (len < vsock.header_len) return -1;
    const packet = Packet.copyOf(&.{(bytes orelse return -1)[0..len]}) catch return -1;
    device.deliver(it, packet) catch {
        packet.destroy();
        return -1;
    };
    return 0;
}

/// The other end takes packets again.
export fn kw_w2c_vsock_notify(machine: ?*Machine) callconv(.c) void {
    (machine orelse return).interrupt(.vsock);
}

export fn kw_w2c_apply_sandbox() callconv(.c) c_int {
    sandbox.enter() catch |err| {
        if (err == error.Unsupported) c._errno().* = @backingInt(c.E.NOSYS);
        return -1;
    };
    return 0;
}
