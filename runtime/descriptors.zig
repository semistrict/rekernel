// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors

const std = @import("std");
const c = std.c;

/// Nor does a program that this process may execute get it.
pub fn setNonBlocking(fd: c_int) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags >= 0) _ = c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}

/// All of `bytes`. False: errno has the reason.
pub fn writeAll(fd: c_int, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n > 0) rest = rest[@intCast(n)..] else if (n == 0 or !canRetry(n, fd, c.POLL.OUT)) return false;
    }
    return true;
}

/// All of `parts`, one after the other, together if the host has room for that.
pub fn writeParts(fd: c_int, parts: []const []const u8) bool {
    var vectors: [4]std.posix.iovec_const = undefined;
    for (vectors[0..parts.len], parts) |*vector, part| vector.* = .{ .base = part.ptr, .len = part.len };
    var rest = vectors[0..parts.len];
    while (true) {
        while (rest.len > 0 and rest[0].len == 0) rest = rest[1..];
        if (rest.len == 0) return true;
        const n = writev(fd, rest.ptr, @intCast(rest.len));
        if (n <= 0) {
            if (n == 0 or !canRetry(n, fd, c.POLL.OUT)) return false;
            continue;
        }
        var written: usize = @intCast(n);
        for (rest) |*vector| {
            const len = @min(written, vector.len);
            vector.base += len;
            vector.len -= len;
            written -= len;
        }
    }
}
extern "c" fn writev(fd: c_int, vectors: [*]const std.posix.iovec_const, count: c_int) isize;

/// As much as `buffer` holds. False: there is no more, or errno has the reason.
pub fn readAll(fd: c_int, buffer: []u8) bool {
    var rest = buffer;
    while (rest.len > 0) {
        const n = c.read(fd, rest.ptr, rest.len);
        if (n > 0) rest = rest[@intCast(n)..] else if (n == 0 or !canRetry(n, fd, c.POLL.IN)) return false;
    }
    return true;
}

/// After a call that did nothing. Waits for `event` if the call did not.
fn canRetry(result: isize, fd: c_int, event: i16) bool {
    switch (std.posix.errno(result)) {
        .INTR => return true,
        .AGAIN => {
            var polled = [_]c.pollfd{.{ .fd = fd, .events = event, .revents = 0 }};
            _ = c.poll(&polled, 1, -1);
            return true;
        },
        else => return false,
    }
}

/// How much the file has. That is read from its start on after this.
pub fn fileSize(fd: c_int) ?u64 {
    const end = c.lseek(fd, 0, c.SEEK.END);
    if (end < 0) return null;
    _ = c.lseek(fd, 0, c.SEEK.SET);
    return @intCast(end);
}

test "all of it is written, and read" {
    var ends: [2]c_int = undefined;
    try std.testing.expectEqual(0, c.pipe(&ends));
    for (ends) |fd| setNonBlocking(fd);
    defer _ = c.close(ends[0]);
    const text = "of a kernel";
    try std.testing.expect(writeAll(ends[1], text[0..2]));
    try std.testing.expect(writeParts(ends[1], &.{ "", text[2..5], "", text[5..] }));
    _ = c.close(ends[1]);
    var got: [text.len]u8 = undefined;
    try std.testing.expect(readAll(ends[0], got[0..3]));
    try std.testing.expect(readAll(ends[0], got[3..]));
    try std.testing.expectEqualStrings(text, &got);
    try std.testing.expect(!readAll(ends[0], got[0..1]));
}
