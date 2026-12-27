// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Several threads that take from the same work until there is none left.

const std = @import("std");

/// Have `at_once` threads call `work`, which returns when there is nothing left to do. This thread is one of them, so
/// all gets done even if the others cannot start.
pub fn run(gpa: std.mem.Allocator, at_once: usize, comptime work: anytype, args: anytype) !void {
    const others = try gpa.alloc(std.Thread, at_once -| 1);
    defer gpa.free(others);
    var started: usize = 0;
    while (started < others.len) : (started += 1) others[started] = std.Thread.spawn(.{}, work, args) catch break;
    @call(.auto, work, args);
    for (others[0..started]) |thread| thread.join();
}

test "all work gets done" {
    const Work = struct {
        next: std.atomic.Value(usize) = .init(0),
        done: [100]std.atomic.Value(u8) = @splat(.init(0)),

        fn do(self: *@This()) void {
            while (true) {
                const i = self.next.fetchAdd(1, .monotonic);
                if (i >= self.done.len) return;
                _ = self.done[i].fetchAdd(1, .monotonic);
            }
        }
    };
    for ([_]usize{ 0, 1, 7 }) |at_once| {
        var work: Work = .{};
        try run(std.testing.allocator, at_once, Work.do, .{&work});
        for (work.done) |times| try std.testing.expectEqual(1, times.raw);
    }
}
