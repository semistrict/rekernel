// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The host's time, in nanoseconds.

const std = @import("std");
const c = std.c;

pub fn now(clock: c.clockid_t) u64 {
    var time: c.timespec = undefined;
    _ = c.clock_gettime(clock, &time);
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

/// Or less, if a signal comes.
pub fn sleep(ns: u64) void {
    const time: c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    _ = c.nanosleep(&time, null);
}
