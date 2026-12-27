// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's RAM on large pages of the host, which its CPUs find with fewer reads of the page tables. Linux
// seldom has any for shared memory by itself, as the RAM has to be: /sys/kernel/mm/transparent_hugepage/
// shmem_enabled is `never` by default. But it makes them when it is asked to, piece by piece.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

/// Of both x86-64 and ARM64, where the other pages are of 4 KiB.
pub const size = 2 << 20;

/// madvise() of Linux 6.1 and later.
const MADV_COLLAPSE = 25;

pub const LargePages = struct {
    memory: []align(std.heap.page_size_min) u8,
    /// By piece, whether Linux was asked. It is asked once: where it cannot, the pages stay as they are.
    asked: []std.atomic.Value(bool),

    /// Null where there are none to be had. `memory` is a mapping of the file with the RAM, from its start on.
    pub fn init(gpa: std.mem.Allocator, memory: []align(std.heap.page_size_min) u8) error{OutOfMemory}!?LargePages {
        if (builtin.os.tag != .linux or std.heap.pageSize() != 4096) return null;
        if (!std.mem.isAligned(@intFromPtr(memory.ptr), size)) return null;
        const asked = try gpa.alloc(std.atomic.Value(bool), memory.len / size);
        @memset(asked, .init(false));
        return .{ .memory = memory, .asked = asked };
    }

    pub fn deinit(self: LargePages, gpa: std.mem.Allocator) void {
        gpa.free(self.asked);
    }

    /// The `len` bytes from `offset` on are for one program now, which has long use for them: put the large pages
    /// that they are made of there. What is in the memory stays. Any thread can call this, and others use the memory.
    pub fn use(self: LargePages, offset: u64, len: u64) void {
        if (offset > self.memory.len or len > self.memory.len - offset) return;
        const first = std.math.divCeil(u64, offset, size) catch unreachable;
        for (first..@max(first, (offset + len) / size)) |piece| {
            if (self.asked[piece].load(.monotonic) or self.asked[piece].swap(true, .monotonic)) continue;
            _ = c.madvise(@ptrCast(@alignCast(self.memory.ptr + piece * size)), size, MADV_COLLAPSE);
        }
    }
};

const testing = std.testing;

fn askedPieces(large: LargePages) usize {
    var n: usize = 0;
    for (large.asked) |*asked| n += @intFromBool(asked.load(.monotonic));
    return n;
}

test "whole pieces become large pages, and keep what is in them" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const fd: c.fd_t = @intCast(linux.memfd_create("rekernel-large-pages", 0));
    defer _ = c.close(fd);
    const len = 4 * size;
    if (c.ftruncate(fd, len) != 0) return error.NoFile;
    // Twice as much of the addresses, for a multiple of the size.
    const reserved = c.mmap(null, 2 * len, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (reserved == c.MAP_FAILED) return error.OutOfMemory;
    defer _ = c.munmap(@alignCast(reserved), 2 * len);
    const at: *align(std.heap.page_size_min) anyopaque = @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(reserved), size));
    if (c.mmap(at, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .FIXED = true }, fd, 0) == c.MAP_FAILED) return error.OutOfMemory;
    const memory = @as([*]align(std.heap.page_size_min) u8, @ptrCast(at))[0..len];

    const large = (try LargePages.init(testing.allocator, memory)) orelse return error.SkipZigTest;
    defer large.deinit(testing.allocator);
    for (0..len / 4096) |page| memory[page * 4096] = @truncate(page % 251);
    // Nothing smaller, and nothing that is not there.
    large.use(0, size - 4096);
    large.use(4096, size);
    large.use(4096, 2 * size - 8192);
    large.use(len, size);
    large.use(0, len + 1);
    large.use(std.math.maxInt(u64), 2);
    try testing.expectEqual(0, askedPieces(large));
    large.use(size - 4096, size + 8192);
    try testing.expectEqual(1, askedPieces(large));
    try testing.expect(large.asked[1].load(.monotonic));
    large.use(0, len);
    try testing.expectEqual(4, askedPieces(large));
    for (0..len / 4096) |page| try testing.expectEqual(page % 251, memory[page * 4096]);
}

test "none at an address that they do not fit" {
    const memory = try testing.allocator.alignedAlloc(u8, .fromByteUnits(size), size + std.heap.page_size_max);
    defer testing.allocator.free(memory);
    try testing.expectEqual(null, try LargePages.init(testing.allocator, @alignCast(memory[std.heap.page_size_max..])));
}
