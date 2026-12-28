// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// The process that runs a container: `rekernel run`, or one in the background. The image is its child. It has the
// host's end of the image's --vsock-fd, over which it connects `rekernel exec` to the guest.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const container_state = @import("container_state.zig");
const control = @import("control.zig");
const fds = @import("fds.zig");
const guest_exec = @import("guest_exec.zig");
const vsock = @import("vsock.zig");

/// The guest's first program starts its exec server before the container's command.
const patience_with_the_guest: std.Io.Duration = .fromSeconds(30);
/// For a command to end after SIGTERM.
const patience_with_the_command: std.Io.Duration = .fromSeconds(10);
/// For clients to read the last output of their programs.
const patience_with_clients: std.Io.Duration = .fromSeconds(2);

/// Runs the container until its command has ended, and returns the exit code. The process is to end then: that is
/// what some clients wait for, and there still are threads. `listener` and `lock` are the container's.
pub fn supervise(
    gpa: std.mem.Allocator,
    io: std.Io,
    container: container_state.Container,
    state: container_state.State,
    listener: c.fd_t,
    lock: c.fd_t,
) !u8 {
    // An image that has inherited them would keep the container from being started again.
    fds.closeOnExec(listener);
    fds.closeOnExec(lock);
    var signals = holdSignals();
    if (c.chdir(container.path) != 0) return error.NoSuchContainer;

    const self = try gpa.create(Supervisor);
    self.* = .{ .gpa = gpa, .io = io, .listener = listener, .image = undefined };
    var guest: ?c.fd_t = null;
    self.image, guest = try startImage(gpa, state, &signals);
    errdefer {
        _ = c.kill(self.image, c.SIG.KILL);
        var st: c_int = 0;
        while (c.waitpid(self.image, &st, 0) < 0 and std.posix.errno(@as(c_int, -1)) == .INTR) {}
    }
    if (guest) |fd| self.mux = try .create(gpa, io, fd);
    (try std.Thread.spawn(.{}, Supervisor.takeSignals, .{self})).detach();
    (try std.Thread.spawn(.{}, Supervisor.acceptClients, .{self})).detach();

    const exit_code = self.waitForImage();
    self.waitForClients();
    var ended = state;
    ended.exit_code = exit_code;
    container.save(gpa, io, ended) catch {}; // on a full disk, say: the container has ended all the same
    _ = c.close(lock);
    return exit_code;
}

const Supervisor = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    listener: c.fd_t,
    image: c.pid_t,
    /// Null: the image has no other programs than its command.
    mux: ?*vsock.Mux = null,

    ended: std.Io.Event = .unset,
    /// Once it has ended.
    exit_code: u8 = undefined,

    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// The image's process ID may be another process's from then on.
    is_reaped: bool = false,
    is_asked_to_end: bool = false,
    /// Clients that this still has something to do for.
    clients: u32 = 0,

    fn waitForImage(self: *Supervisor) u8 {
        waitForExit(self.image);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var status: c_int = 0;
        while (c.waitpid(self.image, &status, 0) < 0 and std.posix.errno(@as(c_int, -1)) == .INTR) {}
        self.is_reaped = true;
        self.exit_code = exitCode(@bitCast(status));
        self.ended.set(self.io);
        return self.exit_code;
    }

    fn signalImage(self: *Supervisor, signal: c.SIG) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.is_reaped) _ = c.kill(self.image, signal);
    }

    /// Returns when the image has ended.
    fn stop(self: *Supervisor) void {
        self.mutex.lockUncancelable(self.io);
        const is_first = !self.is_asked_to_end;
        self.is_asked_to_end = true;
        self.mutex.unlock(self.io);
        // An image does not wait for its command any longer when it gets the signal again.
        if (is_first) self.signalImage(c.SIG.TERM);
        self.ended.waitTimeout(self.io, after(patience_with_the_command)) catch self.signalImage(c.SIG.KILL);
        self.ended.waitUncancelable(self.io);
    }

    fn takeSignals(self: *Supervisor) void {
        var set = onlySigterm();
        var signal: c_int = 0;
        while (c.sigwait(&set, &signal) == 0) self.stop();
    }

    fn acceptClients(self: *Supervisor) void {
        while (true) {
            const client = c.accept(self.listener, null, null);
            if (client < 0) {
                switch (std.posix.errno(client)) {
                    .INTR, .CONNABORTED => {},
                    // There are too many clients. Some will leave.
                    else => self.io.sleep(.fromMilliseconds(100), .awake) catch {},
                }
                continue;
            }
            fds.closeOnExec(client);
            self.count(1);
            if (std.Thread.spawn(.{}, serve, .{ self, client })) |thread| {
                thread.detach();
            } else |_| {
                _ = c.close(client);
                self.count(-1);
            }
        }
    }

    fn count(self: *Supervisor, change: i32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.clients = @intCast(@as(i32, @intCast(self.clients)) + change);
        self.changed.broadcast(self.io);
    }

    fn waitForClients(self: *Supervisor) void {
        const timeout = after(patience_with_clients).toDeadline(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.clients > 0) self.changed.waitTimeout(self.io, &self.mutex, timeout) catch return;
    }

    fn serve(self: *Supervisor, client: c.fd_t) void {
        defer self.count(-1);
        const request = control.read(self.gpa, client) catch {
            _ = c.close(client);
            return;
        };
        defer self.gpa.free(request.payload);
        switch (request.kind) {
            .stop => return self.stop(), // and the end of the process closes the connection
            .is_ready => if (self.mux == null) {
                control.write(client, .ready, "") catch {};
            } else {
                const connection = self.connectToGuest(client) orelse return;
                connection.close();
            },
            .exec => {
                const connection = self.connectToGuest(client) orelse return;
                relay(client, connection);
            },
            else => control.write(client, .failed, "unknown request") catch {},
        }
        _ = c.close(client);
    }

    /// Tells the client how that went. Null: the connection to the client is not this thread's any more.
    fn connectToGuest(self: *Supervisor, client: c.fd_t) ?*vsock.Connection {
        const reason = why: {
            const mux = self.mux orelse break :why "the image has no other programs than its command";
            const connection = mux.connect(guest_exec.port, patience_with_the_guest) catch |err| switch (err) {
                error.GuestGone => {
                    self.ended.waitUncancelable(self.io);
                    control.write(client, .ended, &.{self.exit_code}) catch {};
                    return null; // and the end of the process closes it
                },
                error.NoAnswer => break :why "the guest does not answer",
                else => break :why @errorName(err),
            };
            if (control.write(client, .ready, "")) return connection else |_| {}
            connection.close();
            _ = c.close(client);
            return null;
        };
        control.write(client, .failed, reason) catch {};
        _ = c.close(client);
        return null;
    }
};

/// Until one of the two has ended the connection.
fn relay(client: c.fd_t, connection: *vsock.Connection) void {
    defer connection.close();
    const other_way = std.Thread.spawn(.{}, relayToGuest, .{ client, connection }) catch return;
    defer other_way.join();
    defer _ = c.shutdown(client, c.SHUT.RDWR);
    var buffer: [32 * 1024]u8 = undefined;
    while (true) {
        const n = connection.read(&buffer);
        if (n == 0) return;
        fds.write(client, buffer[0..n]) catch return;
    }
}

fn relayToGuest(client: c.fd_t, connection: *vsock.Connection) void {
    // The guest ends the program then.
    defer connection.hangUp();
    var buffer: [32 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(client, &buffer, buffer.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return;
        connection.writeAll(buffer[0..@intCast(n)]) catch return;
    }
}

fn after(duration: std.Io.Duration) std.Io.Timeout {
    return .{ .duration = .{ .raw = duration, .clock = .awake } };
}

fn onlySigterm() c.sigset_t {
    var set: c.sigset_t = undefined;
    _ = c.sigemptyset(&set);
    _ = c.sigaddset(&set, c.SIG.TERM);
    return set;
}

/// SIGTERM is for takeSignals(). SIGINT comes from a terminal, which sends it to the image too, and that ends the
/// container. Returns the mask from before, for the image.
fn holdSignals() c.sigset_t {
    var before: c.sigset_t = undefined;
    const set = onlySigterm();
    _ = c.pthread_sigmask(c.SIG.BLOCK, &set, &before);
    setAction(c.SIG.INT, c.SIG.IGN);
    setAction(c.SIG.PIPE, c.SIG.IGN);
    return before;
}

fn setAction(signal: c.SIG, handler: ?c.Sigaction.handler_fn) void {
    var action: c.Sigaction = std.mem.zeroes(c.Sigaction);
    action.handler = .{ .handler = handler };
    _ = c.sigaction(signal, &action, null);
}

extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

/// The process, and the host's end of its AF_VSOCK if there are programs to run in it.
fn startImage(gpa: std.mem.Allocator, state: container_state.State, signals: *c.sigset_t) !struct { c.pid_t, ?c.fd_t } {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ends: [2]c.fd_t = .{ -1, -1 };
    if (state.has_programs) {
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends) != 0) return error.NoSocketPair;
        for (ends) |end| fds.closeOnExec(end);
    }
    errdefer if (state.has_programs) {
        _ = c.close(ends[0]);
    };
    defer if (state.has_programs) {
        _ = c.close(ends[1]);
    };

    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    try argv.append(arena, try arena.dupeSentinel(u8, state.image, 0));
    for (state.options) |option| try argv.append(arena, try arena.dupeSentinel(u8, option, 0));
    if (state.has_programs) {
        try argv.appendSlice(arena, &.{ "--vsock-fd", try std.fmt.allocPrintSentinel(arena, "{d}", .{ends[1]}, 0) });
    }
    if (state.command.len > 0) try argv.append(arena, "--");
    for (state.command) |argument| try argv.append(arena, try arena.dupeSentinel(u8, argument, 0));
    try argv.append(arena, null);

    const pid = c.fork();
    if (pid < 0) return error.NoProcess;
    if (pid == 0) {
        if (state.has_programs) _ = c.fcntl(ends[1], c.F.SETFD, @as(c_int, 0));
        setAction(c.SIG.INT, c.SIG.DFL);
        setAction(c.SIG.PIPE, c.SIG.DFL);
        _ = c.pthread_sigmask(c.SIG.SETMASK, signals, signals);
        _ = execv(argv.items[0].?, @ptrCast(argv.items.ptr));
        const message = "rekernel: the image cannot be executed\n";
        _ = c.write(2, message, message.len);
        c._exit(126);
    }
    return .{ pid, if (state.has_programs) ends[0] else null };
}

extern "c" fn waitid(id_type: c_int, id: c_uint, info: *align(8) [128]u8, options: c_int) c_int;

/// The process stays a zombie, so that its ID is still its own.
fn waitForExit(pid: c.pid_t) void {
    const p_pid = 1;
    const wexited = 4;
    const wnowait = if (builtin.os.tag == .linux) 0x01000000 else 0x20;
    var info: [128]u8 align(8) = undefined;
    while (waitid(p_pid, @intCast(pid), &info, wexited | wnowait) != 0 and std.posix.errno(@as(c_int, -1)) == .INTR) {}
}

/// As a shell has it.
fn exitCode(status: u32) u8 {
    if (c.W.IFEXITED(status)) return c.W.EXITSTATUS(status);
    return 128 +| @as(u8, @intCast(@backingInt(c.W.TERMSIG(status))));
}
