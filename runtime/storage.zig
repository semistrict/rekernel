// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Files of the host that are disks of the guest.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const report = @import("report.zig");

pub const File = struct {
    fd: c.fd_t,
    read_only: bool,

    /// PATH[:ro], or what went wrong was reported. A file that one machine writes to is no other machine's: each has
    /// its own idea of what the file system on it is like.
    pub fn open(spec: []const u8) error{Failed}!File {
        const path, const read_only = parse(spec);
        var buffer: [c.PATH_MAX]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buffer, "{s}", .{path}, 0) catch {
            report.say("the path of the disk is too long", .{});
            return error.Failed;
        };
        const fd = c.open(name, .{ .ACCMODE = if (read_only) .RDONLY else .RDWR, .CLOEXEC = true });
        if (fd < 0) {
            report.failed("disk {s}", .{path});
            return error.Failed;
        }
        // For as long as any process of the machine has it. Not every file system knows of locks.
        const locked = c.flock(fd, c.LOCK.NB | @as(c_int, if (read_only) c.LOCK.SH else c.LOCK.EX));
        if (locked != 0 and std.posix.errno(locked) == .AGAIN) {
            report.say("another machine uses the disk {s}", .{path});
            return error.Failed;
        }
        return .{ .fd = fd, .read_only = read_only };
    }

    /// FD[:ro], one that the process was started with.
    pub fn inherited(spec: []const u8) error{Failed}!File {
        const number, const read_only = parse(spec);
        const fd = std.fmt.parseInt(c.fd_t, number, 10) catch -1;
        if (fd < 0) {
            report.say("no descriptor of a disk: {s}", .{spec});
            return error.Failed;
        }
        return .{ .fd = fd, .read_only = read_only };
    }

    fn parse(spec: []const u8) struct { []const u8, bool } {
        const suffix = ":ro";
        const read_only = std.mem.endsWith(u8, spec, suffix);
        return .{ if (read_only) spec[0 .. spec.len - suffix.len] else spec, read_only };
    }
};

/// A new file, or an old one that is empty now.
pub fn createFile(path: [*:0]const u8) error{Failed}!c.fd_t {
    const fd = c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
    if (fd >= 0) return fd;
    report.failed("{s}", .{path});
    return error.Failed;
}

/// What was written to the file is on the disk, for all that is known.
pub fn sync(fd: c.fd_t) bool {
    while (true) {
        // fsync() of macOS leaves it in the disk's own memory.
        const result = if (builtin.os.tag == .macos) c.fcntl(fd, c.F.FULLFSYNC, @as(c_int, 0)) else c.fdatasync(fd);
        if (result >= 0) return true;
        if (std.posix.errno(result) != .INTR) return false;
    }
}

test "how a disk is given" {
    const path, const read_only = File.parse("/a/b:ro");
    try std.testing.expectEqualStrings("/a/b", path);
    try std.testing.expect(read_only);
    try std.testing.expect(!File.parse("/a:rob").@"1");
    try std.testing.expectEqual(File{ .fd = 5, .read_only = true }, try File.inherited("5:ro"));
}
