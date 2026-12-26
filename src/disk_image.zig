// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// New disk images, for `rekernel mkdisk` and for the root of a container.

const std = @import("std");
const ext2 = @import("ext2.zig");
const xfs = @import("xfs.zig");

pub const FileSystem = enum {
    /// Made from the embedded template of 64 MiB, which the guest makes as large as the disk (guest/disks.c).
    xfs,
    /// ext2 on disk, which Linux mounts as ext4.
    ext4,
    ext2,
};

/// A sparse image of `size_mib`, that a guest can mount.
pub fn create(gpa: std.mem.Allocator, io: std.Io, path: []const u8, size_mib: u32, label: []const u8, file_system: FileSystem) !void {
    switch (file_system) {
        .xfs => try xfs.mkfsXfs(gpa, io, path, size_mib, label),
        .ext4, .ext2 => try ext2.mkfsExt2(gpa, io, path, size_mib, label),
    }
}

test "an image is as large as it was asked for, and has the file system" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    for ([_]struct { FileSystem, u32, u64, []const u8 }{
        .{ .xfs, 128, 0, "XFSB" },
        .{ .ext4, 8, 1024 + 56, "\x53\xef" },
    }) |case| {
        const file_system, const size_mib, const at, const magic = case;
        const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{t}.img", .{ root, file_system });
        defer std.testing.allocator.free(path);
        try create(std.testing.allocator, io, path, size_mib, "test", file_system);

        var file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        try std.testing.expectEqual(@as(u64, size_mib) << 20, (try file.stat(io)).size);
        var found: [4]u8 = undefined;
        try std.testing.expectEqual(magic.len, try file.readPositionalAll(io, found[0..magic.len], at));
        try std.testing.expectEqualStrings(magic, found[0..magic.len]);
    }
}
