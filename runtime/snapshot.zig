// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Images that start with the memory of a machine that has started already. `rekernel seal --snapshot` boots an
// image until its first program is ready, gets the memory with --snapshot-out, and seals another
// image with it: src/snapshot.zig.

const std = @import("std");
const c = std.c;
const cfg = @import("uk_cfg");
const clock = @import("clock.zig");
const descriptors = @import("descriptors.zig");
const Cpu = @import("machine.zig").Cpu;
const Machine = @import("machine.zig").Machine;
const report = @import("report.zig");
const wasi = @import("wasi.zig");
const wasm2c = @import("wasm2c.zig");
const wire = @import("host_wire.zig");

/// What such an image has: RKSNAP01, of src/snapshot.zig.
pub const Image = struct {
    bytes: []const u8,
    header: wire.SnapHeader,

    pub fn embedded() error{Failed}!Image {
        const bytes = wasm2c.uk_meta_embedded_snapshot()[0..wasm2c.uk_meta_embedded_snapshot_len()];
        const header = wire.parseRksnap01Header(bytes) orelse return broken();
        return .{ .bytes = bytes, .header = header };
    }

    pub fn memMib(self: Image) usize {
        return @intCast(std.math.divCeil(u64, self.header.mem_bytes, 1 << 20) catch unreachable);
    }

    /// Fill `ram`. How much the machine's clock has to be ahead of the host's from here on, to go on where it was.
    pub fn restore(self: Image, ram: []u8) error{Failed}!u64 {
        const header = wire.applyRksnap01ToBuf(self.bytes, ram) orelse return broken();
        return header.mono_ns -% clock.now(.MONOTONIC);
    }

    fn broken() error{Failed} {
        report.say("the snapshot of the image is broken", .{});
        return error.Failed;
    }
};

/// The guest's list of pages, of the size that they have for its kernel, that nobody uses: they are saved as empty ones.
const FreePages = struct {
    machine: *const Machine,
    address: u64,
    count: u64,

    fn has(self: FreePages, page: u64) bool {
        if (self.address == 0 or page >= self.count) return false;
        return self.machine.read(u64, self.address +% (page >> 6) *% 8) >> @intCast(page & 63) & 1 != 0;
    }
};

/// The first program is ready, and nothing else runs. An `err` is why the kernel could not come to that, and `blocker`
/// what was in the way.
export fn w2c_unkernel_wasm_snapshot_point(cpu: *Cpu, err: u32, blocker: u64, free_map: u64, free_count: u64) callconv(.c) u32 {
    const machine = cpu.machine;
    const fd = machine.snapshot_out orelse return 0;
    if (err != 0) {
        const name = if (blocker != 0) machine.slice(blocker, 64) else "";
        var copy: [64]u8 = undefined;
        @memcpy(copy[0..name.len], name);
        report.say("no snapshot because of {s}", .{std.mem.sliceTo(copy[0..name.len], 0)});
        cpu.leave(.{ .exited = 1 });
    }
    const written = write(machine, fd, .{ .machine = machine, .address = free_map, .count = free_count });
    if (!written) report.failed("write the snapshot", .{});
    cpu.leave(.{ .exited = @intFromBool(!written) });
}

/// RKRAW001: the memory as it is.
fn write(machine: *const Machine, fd: c.fd_t, free: FreePages) bool {
    const ram = machine.ram();
    const pages = ram.len / cfg.page_size;
    var free_bytes: u64 = 0;
    for (0..pages) |page| if (free.has(page)) {
        free_bytes += cfg.page_size;
    };
    var header: [32]u8 = undefined;
    header[0..8].* = "RKRAW001".*;
    for ([_]u64{ ram.len, wasi.monotonicTime(machine), free_bytes }, 1..) |number, i| {
        std.mem.writeInt(u64, header[i * 8 ..][0..8], number, .little);
    }
    if (!descriptors.writeAll(fd, &header)) return false;

    const empty: [cfg.page_size]u8 = @splat(0);
    var page: usize = 0;
    while (page < pages) {
        const first = page;
        const is_free = free.has(first);
        page += 1;
        while (!is_free and page < pages and !free.has(page)) page += 1;
        const bytes = if (is_free) &empty else ram[first * cfg.page_size .. page * cfg.page_size];
        if (!descriptors.writeAll(fd, bytes)) return false;
    }
    return c.fsync(fd) == 0 or std.posix.errno(@as(c_int, -1)) == .INVAL;
}
