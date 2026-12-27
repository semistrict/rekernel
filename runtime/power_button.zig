// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// SIGTERM and SIGINT, to a machine whose first program can end it in good order. The first of them asks for that.
// The next one does not wait any longer.

const std = @import("std");
const c = std.c;

fn both() c.sigset_t {
    var set: c.sigset_t = undefined;
    _ = c.sigemptyset(&set);
    _ = c.sigaddset(&set, c.SIG.TERM);
    _ = c.sigaddset(&set, c.SIG.INT);
    return set;
}

/// The signals are for PowerButton's thread, or for nobody. Threads and processes that this one makes inherit that:
/// a terminal, or who ends a service, sends them to all processes of the machine, of which the helpers are to work on
/// for as long as the machine does.
pub fn reserveSignals() void {
    const set = both();
    var before: c.sigset_t = undefined;
    _ = c.pthread_sigmask(c.SIG.BLOCK, &set, &before);
}

pub const PowerButton = struct {
    context: *anyopaque,
    ask: *const fn (context: *anyopaque) void,
    end: *const fn (context: *anyopaque, signal: c_int) void,

    /// `self` stays where it is. After reserveSignals().
    pub fn start(self: *PowerButton) error{NoThread}!void {
        var thread: c.pthread_t = undefined;
        if (c.pthread_create(&thread, null, run, self) != .SUCCESS) return error.NoThread;
        _ = c.pthread_detach(thread);
    }

    fn run(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
        const self: *PowerButton = @ptrCast(@alignCast(arg.?));
        var set = both();
        var signal: c_int = 0;
        if (c.sigwait(&set, &signal) == 0) self.ask(self.context);
        if (c.sigwait(&set, &signal) == 0) self.end(self.context, signal);
        return null;
    }
};

test "the first signal asks, and the second ends" {
    const Machine = struct {
        asked: std.atomic.Value(u32) = .init(0),
        ended: std.atomic.Value(c_int) = .init(0),

        fn ask(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.asked.fetchAdd(1, .seq_cst);
        }
        fn end(context: *anyopaque, signal: c_int) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.ended.store(signal, .seq_cst);
        }
    };
    var before: c.sigset_t = undefined;
    var set = both();
    _ = c.pthread_sigmask(c.SIG.BLOCK, &set, &before);
    defer _ = c.pthread_sigmask(c.SIG.SETMASK, &before, &set);
    // A shell has what it starts in the background ignore SIGINT, and nobody can wait for a signal then.
    const usual: c.Sigaction = .{ .handler = .{ .handler = c.SIG.DFL }, .mask = set, .flags = 0 };
    var inherited: c.Sigaction = undefined;
    _ = c.sigaction(.INT, &usual, &inherited);
    defer _ = c.sigaction(.INT, &inherited, null);

    var machine: Machine = .{};
    var button: PowerButton = .{ .context = &machine, .ask = Machine.ask, .end = Machine.end };
    try button.start();
    _ = c.kill(c.getpid(), c.SIG.TERM);
    while (machine.asked.load(.seq_cst) == 0) _ = c.sched_yield();
    try std.testing.expectEqual(0, machine.ended.load(.seq_cst));
    _ = c.kill(c.getpid(), c.SIG.INT);
    while (machine.ended.load(.seq_cst) == 0) _ = c.sched_yield();
    try std.testing.expectEqual(1, machine.asked.load(.seq_cst));
    try std.testing.expectEqual(@as(c_int, @intCast(@backingInt(c.SIG.INT))), machine.ended.load(.seq_cst));
}
