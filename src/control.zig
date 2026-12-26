// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// The Unix socket by which `rekernel exec`, `stop` and `run -d` talk to the supervisor of a container. A connection
// is for one request, which its first frame makes.

const std = @import("std");
const c = std.c;
const fds = @import("fds.zig");

pub const Kind = enum(u8) {
    // Requests.
    /// After `ready` the connection is one to the guest's exec server (guest_exec.zig).
    exec = 1,
    /// End the container. That is done when the connection has ended.
    stop = 2,
    /// Answered by `ready` once programs can run in the container.
    is_ready = 3,

    // Answers.
    ready = 10,
    /// Why not, in words.
    failed = 11,
    /// The container's command has ended before. One byte: its exit code. The connection ends as for `stop`.
    ended = 12,
    _,
};

pub const Frame = struct {
    kind: Kind,
    payload: []u8,
};

const max_payload = 4096;

pub fn write(fd: c.fd_t, kind: Kind, payload: []const u8) !void {
    var head: [5]u8 = undefined;
    head[0] = @backingInt(kind);
    std.mem.writeInt(u32, head[1..5], @intCast(payload.len), .little);
    try fds.write(fd, &head);
    try fds.write(fd, payload);
}

pub fn read(gpa: std.mem.Allocator, fd: c.fd_t) !Frame {
    var head: [5]u8 = undefined;
    try fds.read(fd, &head);
    const len = std.mem.readInt(u32, head[1..5], .little);
    if (len > max_payload) return error.FrameTooLarge;
    const payload = try gpa.alloc(u8, len);
    errdefer gpa.free(payload);
    try fds.read(fd, payload);
    return .{ .kind = @fromBackingInt(head[0]), .payload = payload };
}

/// In place of a socket that was there before.
pub fn listen(directory: [:0]const u8, name: []const u8) !c.fd_t {
    const address = try addressOf(name);
    const here = try enter(directory);
    defer leave(here);
    const fd = try socket();
    errdefer _ = c.close(fd);
    _ = c.unlink(@ptrCast(&address.path));
    if (c.bind(fd, @ptrCast(&address), @sizeOf(c.sockaddr.un)) != 0) return error.BindFailed;
    if (c.listen(fd, 64) != 0) return error.ListenFailed;
    return fd;
}

pub fn connect(directory: [:0]const u8, name: []const u8) !c.fd_t {
    const address = try addressOf(name);
    const here = try enter(directory);
    defer leave(here);
    const fd = try socket();
    errdefer _ = c.close(fd);
    if (c.connect(fd, @ptrCast(&address), @sizeOf(c.sockaddr.un)) != 0) return error.ConnectFailed;
    return fd;
}

fn socket() !c.fd_t {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    fds.closeOnExec(fd);
    return fd;
}

fn addressOf(name: []const u8) !c.sockaddr.un {
    var address: c.sockaddr.un = std.mem.zeroes(c.sockaddr.un);
    address.family = c.AF.UNIX;
    if (name.len >= address.path.len) return error.NameTooLong;
    @memcpy(address.path[0..name.len], name);
    return address;
}

/// The path of a socket has no more than about 100 bytes, which that of a home directory may well be longer than.
/// So the sockets have names in the directory that the process is in for a moment.
fn enter(directory: [:0]const u8) !c.fd_t {
    const here = c.open(".", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (here < 0) return error.NoWorkingDirectory;
    if (c.chdir(directory) != 0) {
        _ = c.close(here);
        return error.NoSuchDirectory;
    }
    return here;
}

fn leave(here: c.fd_t) void {
    _ = c.fchdir(here);
    _ = c.close(here);
}

test "a frame arrives as it was sent, through a socket whose path is longer than its address could have" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const long: [120]u8 = @splat('d');
    try tmp.dir.createDir(io, &long, .default_dir);
    const path = try tmp.dir.realPathFileAlloc(io, &long, gpa);
    defer gpa.free(path);
    const directory = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(directory);

    try std.testing.expectError(error.ConnectFailed, connect(directory, "socket"));
    // The one of a supervisor that was killed is still there.
    _ = c.close(try listen(directory, "socket"));
    try std.testing.expectError(error.ConnectFailed, connect(directory, "socket"));
    const listener = try listen(directory, "socket");
    defer _ = c.close(listener);
    const one = try connect(directory, "socket");
    defer _ = c.close(one);
    const other = c.accept(listener, null, null);
    defer _ = c.close(other);

    try write(one, .failed, "text");
    try write(one, .ready, "");
    for ([_]struct { Kind, []const u8 }{ .{ .failed, "text" }, .{ .ready, "" } }) |expected| {
        const frame = try read(gpa, other);
        defer gpa.free(frame.payload);
        try std.testing.expectEqual(expected[0], frame.kind);
        try std.testing.expectEqualStrings(expected[1], frame.payload);
    }
}
