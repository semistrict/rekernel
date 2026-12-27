// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What went wrong, for whoever runs the image.

const std = @import("std");
const descriptors = @import("descriptors.zig");

extern "c" fn strerror(number: c_int) [*:0]const u8;

/// A line, of at most 512 bytes. Also for signal handlers.
pub fn say(comptime format: []const u8, arguments: anytype) void {
    line("rekernel-host: " ++ format, arguments);
}

/// In one piece, whatever else writes there.
pub fn line(comptime format: []const u8, arguments: anytype) void {
    var buffer: [512]u8 = undefined;
    _ = descriptors.writeAll(2, std.fmt.bufPrint(&buffer, format ++ "\n", arguments) catch "rekernel-host: something went wrong\n");
}

/// The same, and after it the reason in errno.
pub fn failed(comptime format: []const u8, arguments: anytype) void {
    const reason = strerror(std.c._errno().*);
    say(format ++ ": {s}", arguments ++ .{reason});
}
