// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Runs a program in a guest, over a connection to the server there: unkernel/guest/src/kw_exec_server.h, the part of
// kwtty's protocol without terminals. A frame is a type, flags, the length and the data.

const std = @import("std");
const c = std.c;
const fds = @import("fds.zig");

/// The server's, of AF_VSOCK.
pub const port = 1022;
const version = 1;

const Type = enum(u8) {
    /// To the guest: the program. From it: the program runs.
    open = 1,
    /// Standard input, and standard output.
    data = 2,
    exit = 4,
    /// The program could not be started. Why, in words.
    refused = 5,
    end_of_input = 7,
    stderr = 8,
    _,
};

const Option = enum(u8) {
    env = 2,
    arg = 3,
    cwd = 4,
    pipes = 5,

    /// An older server is to refuse what it does not know, rather than to leave it out.
    const critical = 0x80;
};

pub const Program = struct {
    argv: []const []const u8,
    /// KEY=VALUE. Others are as for the container's command.
    env: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
};

pub const Output = struct {
    stdout: c.fd_t = 1,
    stderr: c.fd_t = 2,
};

pub const End = union(enum) {
    /// As a shell has it.
    exit: u8,
    refused: []const u8,
};

/// As if SIGPIPE had ended the program, which it is about to when the connection has ended.
const nobody_reads: End = .{ .exit = 128 + 13 };

/// Runs `program` until it has ended. `input` is read until its end, or not at all.
pub fn run(arena: std.mem.Allocator, fd: c.fd_t, program: Program, input: ?c.fd_t, output: Output) !End {
    const description = try describe(arena, program);
    // The guest may have ended the connection already whenever this writes: what it said before that is to be read.
    write(fd, .open, description) catch {};

    const buffer = try arena.alloc(u8, std.math.maxInt(u16));
    const kind, const data = try read(fd, buffer);
    switch (kind) {
        .open => {},
        .refused => return .{ .refused = data },
        else => return error.UnknownProtocol,
    }

    if (input) |from| {
        // It may wait for input for as long as this process lives.
        (try std.Thread.spawn(.{}, forwardInput, .{ from, fd })).detach();
    } else {
        write(fd, .end_of_input, "") catch {};
    }
    while (true) {
        const next, const payload = try read(fd, buffer);
        switch (next) {
            .data => fds.write(output.stdout, payload) catch return nobody_reads,
            .stderr => fds.write(output.stderr, payload) catch return nobody_reads,
            .exit => {
                if (payload.len < 2) return error.UnknownProtocol;
                const was_killed = payload[0] != 0;
                return .{ .exit = if (was_killed) 128 +| payload[1] else payload[1] };
            },
            else => {},
        }
    }
}

fn describe(arena: std.mem.Allocator, program: Program) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // The version, and the size of a terminal.
    try out.appendSlice(arena, &.{ version, 0, 24, 0, 80, 0, 0, 0, 0, 0 });
    try append(arena, &out, .pipes, true, "");
    if (program.cwd) |cwd| try append(arena, &out, .cwd, true, cwd);
    for (program.env) |variable| try append(arena, &out, .env, false, variable);
    for (program.argv) |argument| try append(arena, &out, .arg, true, argument);
    if (out.items.len > std.math.maxInt(u16)) return error.CommandTooLong;
    return out.items;
}

fn append(arena: std.mem.Allocator, out: *std.ArrayList(u8), option: Option, is_critical: bool, value: []const u8) !void {
    const len = std.math.cast(u16, value.len) orelse return error.CommandTooLong;
    try out.appendSlice(arena, &.{
        @backingInt(option) | @as(u8, if (is_critical) Option.critical else 0),
        @truncate(len),
        @intCast(len >> 8),
    });
    try out.appendSlice(arena, value);
}

fn forwardInput(from: c.fd_t, fd: c.fd_t) void {
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(from, &buffer, buffer.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        write(fd, .data, buffer[0..@intCast(n)]) catch return;
    }
    write(fd, .end_of_input, "") catch {};
}

fn write(fd: c.fd_t, kind: Type, data: []const u8) !void {
    const len: u16 = @intCast(data.len);
    try fds.write(fd, &.{ @backingInt(kind), 0, @truncate(len), @intCast(len >> 8) });
    try fds.write(fd, data);
}

fn read(fd: c.fd_t, buffer: []u8) !struct { Type, []u8 } {
    var head: [4]u8 = undefined;
    try fds.read(fd, &head);
    const data = buffer[0..std.mem.readInt(u16, head[2..4], .little)];
    try fds.read(fd, data);
    return .{ @fromBackingInt(head[0]), data };
}

test "a program's output, and its exit code" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ends: [2]c.fd_t = undefined;
    try std.testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
    defer for (ends) |end| {
        _ = c.close(end);
    };
    var out: [2]c.fd_t = undefined;
    try std.testing.expectEqual(0, c.pipe(&out));
    defer for (out) |end| {
        _ = c.close(end);
    };

    try write(ends[1], .open, "");
    try write(ends[1], .data, "text");
    try write(ends[1], .exit, &.{ 1, 9, 0 });
    const end = try run(arena, ends[0], .{ .argv = &.{ "echo", "text" }, .cwd = "/" }, null, .{ .stdout = out[1] });
    try std.testing.expectEqual(End{ .exit = 128 + 9 }, end);
    var text: [4]u8 = undefined;
    try fds.read(out[0], &text);
    try std.testing.expectEqualStrings("text", &text);

    const buffer = try arena.alloc(u8, 1000);
    const kind, const description = try read(ends[1], buffer);
    try std.testing.expectEqual(Type.open, kind);
    try std.testing.expectEqualStrings("\x85\x00\x00" ++ "\x84\x01\x00/" ++ "\x83\x04\x00echo" ++ "\x83\x04\x00text", description[10..]);
    try std.testing.expectEqual(Type.end_of_input, (try read(ends[1], buffer))[0]);

    try write(ends[1], .refused, "exec x: No such file or directory");
    const refusal = try run(arena, ends[0], .{ .argv = &.{"x"} }, null, .{});
    try std.testing.expectEqualStrings("exec x: No such file or directory", refusal.refused);
}

test "a program that has ended before it is told that it has no input" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var ends: [2]c.fd_t = undefined;
    try std.testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
    defer _ = c.close(ends[0]);
    try write(ends[1], .open, "");
    try write(ends[1], .exit, &.{ 0, 3, 0 });
    _ = c.close(ends[1]);
    try std.testing.expectEqual(End{ .exit = 3 }, try run(arena_state.allocator(), ends[0], .{ .argv = &.{"x"} }, null, .{}));
}

test "a command that is longer than a frame" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const long = try arena_state.allocator().alloc(u8, 40_000);
    @memset(long, 'x');
    try std.testing.expectError(error.CommandTooLong, describe(arena_state.allocator(), .{ .argv = &.{ long, long } }));
}
