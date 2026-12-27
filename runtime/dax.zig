// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Files of the host that are part of the guest's memory, /dev/kwdax0 to /dev/kwdax15
// (drivers/block/kwdax.c): its file systems on them, and programs, use the pages of the host's page
// cache where they are. They are above the RAM, from 4 GiB on.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const abi = @import("abi.zig");
const descriptors = @import("descriptors.zig");
const machine_zig = @import("machine.zig");
const report = @import("report.zig");
const storage = @import("storage.zig");
const wasm2c = @import("wasm2c.zig");
const Cpu = machine_zig.Cpu;
const errno = abi.errno;

pub const max_devices = 16;
pub const File = storage.File;

const first_start = 4 << 30;
/// Where the kernel's code can reach still.
const end = 16 << 30;
/// The kernel has page descriptors for so much at a time, or a part of it.
const section = 128 << 20;
const subsection = 2 << 20;

const Device = struct {
    fd: c.fd_t,
    read_only: bool,
    /// Its guest address.
    start: u64,
    size: u64,
    window: u64,
    /// As in block.zig.
    flush_failed: std.atomic.Value(bool) = .init(false),
};

pub const Devices = struct {
    all: [max_devices]Device = undefined,
    count: usize = 0,

    /// What went wrong was reported.
    pub fn attach(self: *Devices, memory: *wasm2c.Memory, files: []const File) error{Failed}!void {
        if (files.len > max_devices) {
            report.say("more than {d} files for DAX", .{max_devices});
            return error.Failed;
        }
        var start: u64 = first_start;
        for (files) |file| {
            const file_size = descriptors.fileSize(file.fd) orelse {
                report.failed("the size of a file for DAX", .{});
                return error.Failed;
            };
            const size = std.mem.alignBackward(u64, file_size, std.heap.pageSize());
            if (size == 0) {
                report.say("a file for DAX is smaller than a page", .{});
                return error.Failed;
            }
            const window = std.mem.alignForward(u64, size, subsection);
            if (window > end - start) {
                report.say("files for DAX of more than {d} GiB", .{(end - first_start) >> 30});
                return error.Failed;
            }
            if (memory.mapDax(start, size, window, file.fd, @intFromBool(file.read_only)) != 0) {
                report.failed("memory for DAX", .{});
                return error.Failed;
            }
            self.all[self.count] = .{ .fd = file.fd, .read_only = file.read_only, .start = start, .size = size, .window = window };
            self.count += 1;
            start = @min(end, start + std.mem.alignForward(u64, window, section));
        }
    }

    pub fn slice(self: *Devices) []Device {
        return self.all[0..self.count];
    }

    /// Whether all of that is one's.
    pub fn has(self: *const Devices, address: u64, len: u64) bool {
        for (self.all[0..self.count]) |*device| if (machine_zig.isIn(address, len, device.start, device.size)) return true;
        return false;
    }
};

// ---- Host functions of the kernel ----

const flag_read_only = 1 << 0;

fn get(cpu: *Cpu, number: u32) ?*Device {
    return if (number < cpu.machine.dax.count) &cpu.machine.dax.all[number] else null;
}

/// struct kwdax_info
export fn w2c_unkernel_wasm_driver_dax_info(cpu: *Cpu, number: u32, info: u64) callconv(.c) i32 {
    const device = get(cpu, number) orelse return -errno.NODEV;
    for ([_]u64{ device.start, device.window, device.size }, 0..) |value, i| cpu.machine.write(u64, info + i * 8, value);
    cpu.machine.write(u32, info + 24, @intCast(std.heap.pageSize()));
    cpu.machine.write(u32, info + 28, if (device.read_only) flag_read_only else 0);
    return 0;
}

/// What the guest wrote there has to be on the disk.
export fn w2c_unkernel_wasm_driver_dax_commit(cpu: *Cpu, number: u32, _: u64) callconv(.c) i32 {
    const device = get(cpu, number) orelse return -errno.NODEV;
    if (device.read_only) return 0;
    if (device.flush_failed.load(.monotonic)) return -errno.IO;
    // Linux knows which pages of the file were written, however that was. macOS has to look for them first.
    const written = builtin.os.tag == .linux or writeBack(cpu.machine.base[device.start..][0..device.size]);
    if (written and storage.sync(device.fd)) return 0;
    device.flush_failed.store(true, .monotonic);
    return -errno.IO;
}

fn writeBack(memory: []u8) bool {
    while (true) {
        const result = c.msync(@ptrCast(@alignCast(memory.ptr)), memory.len, c.MSF.SYNC);
        if (result == 0) return true;
        if (std.posix.errno(result) != .INTR) return false;
    }
}

/// The guest has no use for what is there.
export fn w2c_unkernel_wasm_driver_dax_unmap(cpu: *Cpu, number: u32, offset: u64, len: u64, _: u64) callconv(.c) i32 {
    const device = get(cpu, number) orelse return -errno.NODEV;
    if (device.read_only) return -errno.ROFS;
    if (!machine_zig.isIn(offset, len, 0, device.size)) return -errno.INVAL;
    if (builtin.os.tag == .linux and len > 0) {
        const keep_size = 1;
        const punch_hole = 2;
        // Where the file system cannot, the file only stays as large.
        _ = c.fallocate(device.fd, punch_hole | keep_size, @intCast(offset), @intCast(len));
    }
    return 0;
}

/// Commits are done when they return, and the files do not grow.
export fn w2c_unkernel_wasm_driver_dax_reap(_: *Cpu, _: u64) callconv(.c) i32 {
    return 0;
}
export fn w2c_unkernel_wasm_driver_dax_changed(_: *Cpu) callconv(.c) u32 {
    return 0;
}

/// The guest writes everything back, because the host asked for that.
export fn w2c_unkernel_wasm_sync_begin(_: *Cpu) callconv(.c) void {}
export fn w2c_unkernel_wasm_sync_end(_: *Cpu) callconv(.c) void {}
