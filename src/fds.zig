// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// All of a buffer, to or from a descriptor.

const std = @import("std");
const c = std.c;

pub fn write(fd: c.fd_t, data: []const u8) error{WriteFailed}!void {
    var rest = data;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

pub fn read(fd: c.fd_t, buffer: []u8) error{ ReadFailed, EndOfStream }!void {
    var rest = buffer;
    while (rest.len > 0) {
        const n = c.read(fd, rest.ptr, rest.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n < 0) return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        rest = rest[@intCast(n)..];
    }
}

pub fn closeOnExec(fd: c.fd_t) void {
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}
