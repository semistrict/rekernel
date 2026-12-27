// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's block devices, /dev/wda to /dev/wdp (drivers/block/kwblk.c): files of the host, or
// what the program has that an image is a library of. A request is done when submitting it returns.

const std = @import("std");
const c = std.c;
const abi = @import("abi.zig");
const descriptors = @import("descriptors.zig");
const report = @import("report.zig");
const storage = @import("storage.zig");
const Cpu = @import("machine.zig").Cpu;
const Machine = @import("machine.zig").Machine;
const errno = abi.errno;

pub const max_disks = 16;

/// kw_w2c_blk_ops of unkernel_w2c.h. The functions return 0, or less.
pub const Disk = extern struct {
    context: ?*anyopaque = null,
    size: u64 = 0,
    flags: u32 = 0,
    /// 0 for 512.
    block_size: u32 = 0,
    read: ?*const fn (?*anyopaque, offset: u64, buffer: [*]u8, len: usize) callconv(.c) c_int = null,
    write: ?*const fn (?*anyopaque, offset: u64, bytes: [*]const u8, len: usize) callconv(.c) c_int = null,
    flush: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    discard: ?*const fn (?*anyopaque, offset: u64, len: usize) callconv(.c) c_int = null,
    write_zeroes: ?*const fn (?*anyopaque, offset: u64, len: usize) callconv(.c) c_int = null,

    pub const read_only = 1 << 0;
    pub const has_flush = 1 << 1;
    /// Its functions can be called by several CPUs at once.
    pub const any_cpu = 1 << 4;
};

pub const Disks = struct {
    all: [max_disks]Disk = @splat(.{}),
    count: usize = 0,

    pub fn init(disks: []const Disk) Disks {
        var self: Disks = .{ .count = @min(disks.len, max_disks) };
        @memcpy(self.all[0..self.count], disks[0..self.count]);
        return self;
    }

    fn get(self: *const Disks, number: u32) ?*const Disk {
        return if (number < self.count) &self.all[number] else null;
    }
};

/// One in a file.
pub const FileDisk = struct {
    fd: c.fd_t,
    /// Linux may have dropped what it could not write, and says so once: nothing makes up for that.
    flush_failed: std.atomic.Value(bool) = .init(false),

    /// `self` stays where it is.
    pub fn open(self: *FileDisk, file: storage.File) error{Failed}!Disk {
        const size = descriptors.fileSize(file.fd) orelse {
            report.failed("the size of a disk", .{});
            return error.Failed;
        };
        self.* = .{ .fd = file.fd };
        return .{
            .context = self,
            .size = size & ~@as(u64, 511),
            .flags = Disk.any_cpu | @as(u32, if (file.read_only) Disk.read_only else Disk.has_flush),
            .read = &read,
            .write = &write,
            .flush = &flush,
        };
    }

    fn of(context: ?*anyopaque) *FileDisk {
        return @ptrCast(@alignCast(context.?));
    }

    fn read(context: ?*anyopaque, offset: u64, buffer: [*]u8, len: usize) callconv(.c) c_int {
        var done: usize = 0;
        while (done < len) {
            const n = c.pread(of(context).fd, buffer + done, len - done, @intCast(offset + done));
            if (n > 0) done += @intCast(n) else if (n == 0) {
                // The file is shorter than it was.
                @memset(buffer[done..len], 0);
                return 0;
            } else if (std.posix.errno(n) != .INTR) return -errno.IO;
        }
        return 0;
    }

    fn write(context: ?*anyopaque, offset: u64, bytes: [*]const u8, len: usize) callconv(.c) c_int {
        const self = of(context);
        if (self.flush_failed.load(.monotonic)) return -errno.IO;
        var done: usize = 0;
        while (done < len) {
            const n = c.pwrite(self.fd, bytes + done, len - done, @intCast(offset + done));
            if (n > 0) done += @intCast(n) else if (n == 0 or std.posix.errno(n) != .INTR) return -errno.IO;
        }
        return 0;
    }

    fn flush(context: ?*anyopaque) callconv(.c) c_int {
        const self = of(context);
        if (!self.flush_failed.load(.monotonic) and storage.sync(self.fd)) return 0;
        self.flush_failed.store(true, .monotonic);
        return -errno.IO;
    }
};

// ---- Host functions of the kernel ----

/// struct kwblk_info
export fn w2c_unkernel_wasm_driver_block_info(cpu: *Cpu, number: u32, info: u64) callconv(.c) u32 {
    const disk = cpu.machine.disks.get(number) orelse return abi.failure(errno.NODEV);
    cpu.machine.write(u64, info, disk.size);
    cpu.machine.write(u32, info + 8, disk.flags);
    cpu.machine.write(u32, info + 12, if (disk.block_size != 0) disk.block_size else 512);
    return 0;
}

/// struct kwblk_req, which the segments follow: an address and a length each.
const Request = extern struct { disk: u32, operation: u32, sector: u64, len: u64, segments: u32, status: i32 };

export fn w2c_unkernel_wasm_driver_block_submit(cpu: *Cpu, address: u64) callconv(.c) u32 {
    const request = std.mem.bytesToValue(Request, cpu.machine.slice(address, @sizeOf(Request)));
    const status = perform(cpu.machine, &request, address +% @sizeOf(Request));
    cpu.machine.write(i32, address + @offsetOf(Request, "status"), status);
    return @bitCast(status);
}

fn perform(machine: *const Machine, request: *const Request, segments: u64) i32 {
    const Operation = enum(u32) { read, write, flush, discard, write_zeroes, _ };
    const max_segments = 256;

    const disk = machine.disks.get(request.disk) orelse return -errno.NODEV;
    const operation: Operation = @fromBackingInt(request.operation);
    if (operation == .flush) return if (disk.flush) |flush| flush(disk.context) else 0;
    if (operation != .read and disk.flags & Disk.read_only != 0) return -errno.ROFS;
    const offset = std.math.mul(u64, request.sector, 512) catch return -errno.IO;
    if (offset > disk.size or request.len > disk.size - offset) return -errno.IO;
    switch (operation) {
        .discard => return if (disk.discard) |discard| discard(disk.context, offset, request.len) else -errno.OPNOTSUPP,
        .write_zeroes => return if (disk.write_zeroes) |zero| zero(disk.context, offset, request.len) else -errno.OPNOTSUPP,
        .read, .write => {},
        else => return -errno.OPNOTSUPP,
    }
    if (request.segments > max_segments) return -errno.INVAL;
    var done: u64 = 0;
    for (0..request.segments) |i| {
        const at = segments +% i * 16;
        const len = machine.read(u64, at +% 8);
        if (len > request.len - done) return -errno.INVAL;
        const memory = machine.slice(machine.read(u64, at), len);
        const status = if (operation == .read)
            (disk.read orelse return -errno.IO)(disk.context, offset + done, memory.ptr, memory.len)
        else
            (disk.write orelse return -errno.ROFS)(disk.context, offset + done, memory.ptr, memory.len);
        if (status < 0) return status;
        done += len;
    }
    return 0;
}

/// Of requests that are not done yet.
export fn w2c_unkernel_wasm_driver_block_reap(_: *Cpu) callconv(.c) u64 {
    return 0;
}
