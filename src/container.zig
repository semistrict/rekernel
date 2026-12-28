// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Containers: a sealed image with a disk for what its programs write to the root directory, which stays when the
// container has ended. container_cli.zig has the command line, supervisor.zig the process that runs one.

const std = @import("std");
const c = std.c;
const container_state = @import("container_state.zig");
const control = @import("control.zig");
const disk_image = @import("disk_image.zig");
const fds = @import("fds.zig");
const guest_exec = @import("guest_exec.zig");
const supervisor = @import("supervisor.zig");

const Container = container_state.Container;
const State = container_state.State;

/// What all of this needs. The arena is for as long as the process.
pub const Host = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    /// Where the containers are.
    home: []const u8,
    /// Of an error: what the image or its supervisor had to say.
    details: []const u8 = "",

    fn find(self: *const Host, name: []const u8) !Container {
        return .of(self.arena, self.home, name);
    }
};

/// REKERNEL_HOME, or ~/.rekernel.
pub fn homeDirectory(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (environ.get("REKERNEL_HOME")) |home| if (home.len > 0) return home;
    return std.fmt.allocPrint(arena, "{s}/.rekernel", .{environ.get("HOME") orelse "/tmp"});
}

pub const RootDisk = enum {
    /// The guest maps the pages of the host's file, and does not have copies of them: XFS on /dev/kwdax*.
    dax,
    /// A block device: ext4 on /dev/wd*.
    blk,
};

pub const NewContainer = struct {
    name: []const u8,
    image: []const u8,
    /// None: the image's own.
    command: []const []const u8 = &.{},
    /// Of the image, but for its disks.
    options: []const []const u8 = &.{},
    /// PATH[:ro]
    disks: []const []const u8 = &.{},
    dax_disks: []const []const u8 = &.{},
    root: RootDisk = .dax,
    root_size_mib: u32 = 256,
    in_background: bool = false,
};

/// The exit code of the command, or 0 as soon as programs can run in a container in the background. After an error
/// there is no container.
pub fn run(host: *Host, new: NewContainer) !u8 {
    const container = try host.find(new.name);
    const image = std.Io.Dir.cwd().realPathFileAlloc(host.io, new.image, host.arena) catch return error.NoSuchImage;
    const state: State = .{
        .image = image,
        .options = try imageOptions(host, new),
        .command = new.command,
        .has_programs = try hasPrograms(host, image),
    };
    try container.create(host.io);
    const lock = try container.lock(host.io);
    var held_lock: ?c.fd_t = lock;
    var owns_dir = false;
    // Delete the directory only after verifying it has no existing state or disk,
    // while still holding the lock, then release the lock.
    errdefer if (held_lock) |fd| {
        if (owns_dir) container.delete(host.io) catch {};
        _ = c.close(fd);
    };
    {
        const directory = try container.open(host.io);
        defer directory.close(host.io);
        for ([_][]const u8{ container_state.state_file, container_state.root_disk }) |file| {
            if (directory.statFile(host.io, file, .{})) |_| {
                return error.NameTaken;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        }
    }
    owns_dir = true;
    const disk = try std.fmt.allocPrint(host.arena, "{s}/{s}", .{ container.path, container_state.root_disk });
    try disk_image.create(host.arena, host.io, disk, new.root_size_mib, "rekernel", switch (new.root) {
        .dax => .xfs,
        .blk => .ext4,
    });
    try container.save(host.arena, host.io, state);
    const listener = try container.listen();
    var owns_listener = true;
    errdefer if (owns_listener) {
        _ = c.close(listener);
    };
    if (!new.in_background) {
        held_lock = null;
        owns_listener = false;
        return supervisor.supervise(std.heap.smp_allocator, host.io, container, state, listener, lock) catch |err| {
            _ = c.close(listener);
            _ = c.close(lock);
            deleteIfUnlocked(host.io, container);
            return err;
        };
    }
    held_lock = null;
    owns_listener = false;
    startInBackground(host, container, listener, lock) catch |err| {
        deleteIfUnlocked(host.io, container);
        return err;
    };
    return 0;
}

/// Again, and in the background.
pub fn start(host: *Host, name: []const u8) !void {
    const container = try host.find(name);
    const lock = try container.lock(host.io);
    var owns_lock = true;
    errdefer if (owns_lock) {
        _ = c.close(lock);
    };
    var state = try container.load(host.arena, host.io);
    state.has_programs = try hasPrograms(host, state.image);
    state.exit_code = null;
    try container.save(host.arena, host.io, state);
    const listener = try container.listen();
    owns_lock = false;
    try startInBackground(host, container, listener, lock);
}

/// Returns when it has ended, which it may have before.
pub fn stop(host: *Host, name: []const u8) !void {
    const container = try host.find(name);
    (try container.open(host.io)).close(host.io);
    const connect_deadline = std.Io.Clock.awake.now(host.io).addDuration(.fromSeconds(5));
    const supervisor_fd = while (true) {
        if (container.connect()) |fd| break fd else |_| {}
        // The lock is the lifetime of the container; if it is free, no supervisor is running or starting.
        if (container.lock(host.io)) |held| {
            _ = c.close(held);
            return;
        } else |err| switch (err) {
            error.IsRunning => {},
            else => return err,
        }
        if (std.Io.Clock.awake.now(host.io).nanoseconds >= connect_deadline.nanoseconds) return error.SupervisorFailed;
        host.io.sleep(.fromMilliseconds(10), .awake) catch {};
    };
    defer _ = c.close(supervisor_fd);
    control.write(supervisor_fd, .stop, "") catch {};
    waitForEnd(supervisor_fd);
    // Confirm the supervisor released the lock rather than dropping the connection while still running.
    const exit_deadline = std.Io.Clock.awake.now(host.io).addDuration(.fromSeconds(2));
    while (true) {
        if (container.lock(host.io)) |held| {
            _ = c.close(held);
            return;
        } else |err| switch (err) {
            error.IsRunning => {},
            else => return err,
        }
        if (std.Io.Clock.awake.now(host.io).nanoseconds >= exit_deadline.nanoseconds) return error.SupervisorFailed;
        host.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

pub fn remove(host: *Host, name: []const u8, is_running_too: bool) !void {
    const container = try host.find(name);
    const lock = container.lock(host.io) catch |err| again: {
        if (err != error.IsRunning or !is_running_too) return err;
        try stop(host, name);
        break :again try container.lock(host.io);
    };
    defer _ = c.close(lock);
    try container.delete(host.io);
}

/// Runs a program in the container until it has ended.
pub fn exec(host: *Host, name: []const u8, program: guest_exec.Program, input: ?c.fd_t) !guest_exec.End {
    const container = try host.find(name);
    (try container.open(host.io)).close(host.io);
    const connection = try container.connect();
    defer _ = c.close(connection);
    try control.write(connection, .exec, "");
    const answer = try control.read(host.arena, connection);
    switch (answer.kind) {
        .ready => return guest_exec.run(host.arena, connection, program, input, .{}),
        .ended => return error.NotRunning,
        else => {
            host.details = answer.payload;
            return error.CannotExec;
        },
    }
}

pub const Entry = struct {
    name: []const u8,
    status: []const u8,
    image: []const u8,
};

pub fn list(host: *Host) ![]const Entry {
    var entries: std.ArrayList(Entry) = .empty;
    const path = try std.fmt.allocPrint(host.arena, "{s}/containers", .{host.home});
    const directory = std.Io.Dir.cwd().openDir(host.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer directory.close(host.io);
    var names = directory.iterate();
    while (try names.next(host.io)) |file| {
        const name = try host.arena.dupe(u8, file.name);
        const container = host.find(name) catch continue;
        const state: ?State = container.load(host.arena, host.io) catch |err| switch (err) {
            error.NoState => null, // of a `run` that was killed, or of another version
            else => continue,
        };
        try entries.append(host.arena, .{
            .name = name,
            .status = if (container.isRunning())
                "running"
            else if (state == null)
                "unusable"
            else if (state.?.exit_code) |code|
                try std.fmt.allocPrint(host.arena, "exited ({d})", .{code})
            else
                "stopped", // with the host, or its supervisor was killed
            .image = if (state) |it| it.image else "",
        });
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn isBefore(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.isBefore);
    return entries.items;
}

/// A path that is the same from any working directory.
pub fn absolutePath(host: *const Host, path: []const u8) ![]const u8 {
    return std.fs.path.resolve(host.arena, &.{ try std.process.currentPathAlloc(host.io, host.arena), path });
}

fn imageOptions(host: *const Host, new: NewContainer) ![]const []const u8 {
    var options: std.ArrayList([]const u8) = .empty;
    try options.appendSlice(host.arena, new.options);
    for (new.disks) |disk| try options.appendSlice(host.arena, &.{ "--disk", try absoluteDisk(host, disk) });
    for (new.dax_disks) |disk| try options.appendSlice(host.arena, &.{ "--dax", try absoluteDisk(host, disk) });
    // The last one, so that the others have the names that they would have without it.
    const option, const device = switch (new.root) {
        .dax => .{ "--dax", try std.fmt.allocPrint(host.arena, "kwdax{d}", .{new.dax_disks.len}) },
        .blk => .{ "--disk", try std.fmt.allocPrint(host.arena, "wd{c}", .{
            if (new.disks.len < 26) 'a' + @as(u8, @intCast(new.disks.len)) else return error.TooManyDisks,
        }) },
    };
    try options.appendSlice(host.arena, &.{
        option,  container_state.root_disk,
        "--env", try std.fmt.allocPrint(host.arena, "REKERNEL_ROOT=/dev/{s}", .{device}),
    });
    return options.items;
}

fn absoluteDisk(host: *const Host, disk: []const u8) ![]const u8 {
    const suffix = ":ro";
    if (!std.mem.endsWith(u8, disk, suffix)) return absolutePath(host, disk);
    const path = try absolutePath(host, disk[0 .. disk.len - suffix.len]);
    return std.mem.concat(host.arena, u8, &.{ path, suffix });
}

/// Asks the image whether other programs can run in it than its command.
fn hasPrograms(host: *Host, image: []const u8) !bool {
    const answer = std.process.run(host.arena, host.io, .{
        .argv = &.{ image, "--rekernel-describe" },
        .stdout_limit = .limited(4096),
        // One of an earlier rekernel does not know the option, and starts.
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch return error.NotAnImage;
    const Description = struct { programs: bool };
    const description = std.json.parseFromSliceLeaky(Description, host.arena, answer.stdout, .{
        .ignore_unknown_fields = true,
    }) catch return error.NotAnImage;
    return description.programs;
}

/// Returns when programs can run in the container, or its command has ended well.
fn startInBackground(host: *Host, container: Container, listener: c.fd_t, lock: c.fd_t) !void {
    const pid = try startSupervisor(host, container, listener, lock);
    errdefer stopChildSupervisor(host.io, pid);
    const connection = try container.connect();
    defer _ = c.close(connection);
    try control.write(connection, .is_ready, "");
    const answer = control.read(host.arena, connection) catch {
        host.details = lastOutput(host, container);
        return error.SupervisorFailed;
    };
    switch (answer.kind) {
        .ready => {},
        .ended => {
            waitForEnd(connection);
            if (answer.payload.len == 1 and answer.payload[0] == 0) return;
            host.details = lastOutput(host, container);
            return error.EndedAtOnce;
        },
        else => {
            host.details = answer.payload;
            return error.NotReady;
        },
    }
}

/// Stop and reap a background supervisor we just forked, escalating to SIGKILL on its session.
fn stopChildSupervisor(io: std.Io, pid: c.pid_t) void {
    var status: c_int = 0;
    if (c.waitpid(pid, &status, c.W.NOHANG) == pid) return;
    _ = c.kill(pid, c.SIG.TERM);
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(12));
    while (std.Io.Clock.awake.now(io).nanoseconds < deadline.nanoseconds) {
        const got = c.waitpid(pid, &status, c.W.NOHANG);
        if (got == pid or (got < 0 and std.posix.errno(got) != .INTR)) return;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    // The supervisor called setsid(), so -pid reaches both it and its image.
    _ = c.kill(-pid, c.SIG.KILL);
    while (c.waitpid(pid, &status, 0) < 0 and std.posix.errno(@as(c_int, -1)) == .INTR) {}
}

/// Delete a container directory only if we hold its lock (no supervisor owns it).
fn deleteIfUnlocked(io: std.Io, container: Container) void {
    const held = container.lock(io) catch return;
    defer _ = c.close(held);
    container.delete(io) catch {};
}

extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

/// `listener` and `lock` are the supervisor's then. Returns the supervisor's PID.
fn startSupervisor(host: *Host, container: Container, listener: c.fd_t, lock: c.fd_t) !c.pid_t {
    defer _ = c.close(listener);
    defer _ = c.close(lock);
    const arena = host.arena;
    const program = try std.process.executablePathAlloc(host.io, arena);
    const argv = [_:null]?[*:0]const u8{
        program,
        "_supervise",
        try arena.dupeSentinel(u8, container.name, 0),
        container.path,
        try std.fmt.allocPrintSentinel(arena, "{d}", .{listener}, 0),
        try std.fmt.allocPrintSentinel(arena, "{d}", .{lock}, 0),
    };
    const nothing = c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (nothing < 0) return error.NoInput;
    defer _ = c.close(nothing);
    const directory = try container.open(host.io);
    defer directory.close(host.io);
    const log = try directory.createFile(host.io, container_state.console_log, .{});
    defer log.close(host.io);

    const pid = c.fork();
    if (pid < 0) return error.NoProcess;
    if (pid == 0) {
        // Away from this terminal, and from who waits for this process.
        _ = c.setsid();
        for ([_]c.fd_t{ nothing, log.handle, log.handle }, 0..) |fd, i| _ = c.dup2(fd, @intCast(i));
        for ([_]c.fd_t{ listener, lock }) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, 0));
        _ = execv(program, &argv);
        c._exit(127);
    }
    return pid;
}

/// Nobody types at the terminal of a container in the background, but its input does not end either: a shell would end
/// with it. This process has the other end for as long as it lives.
fn openIdleInput() !void {
    var ends: [2]c.fd_t = undefined;
    if (c.pipe(&ends) != 0) return error.NoInput;
    fds.closeOnExec(ends[1]);
    defer _ = c.close(ends[0]);
    if (c.dup2(ends[0], c.STDIN_FILENO) < 0) return error.NoInput;
}

/// What startSupervisor() starts.
pub fn superviseMain(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) !u8 {
    if (args.len != 4) return error.InvalidArguments;
    const container: Container = .{ .name = args[0], .path = try arena.dupeSentinel(u8, args[1], 0) };
    const listener = try std.fmt.parseInt(c.fd_t, args[2], 10);
    const lock = try std.fmt.parseInt(c.fd_t, args[3], 10);
    const state = try container.load(arena, io);
    try openIdleInput();
    return supervisor.supervise(std.heap.smp_allocator, io, container, state, listener, lock);
}

/// Of the supervisor at the other end.
fn waitForEnd(connection: c.fd_t) void {
    var rest: [64]u8 = undefined;
    while (true) {
        const n = c.read(connection, &rest, rest.len);
        if (n == 0 or (n < 0 and std.posix.errno(n) != .INTR)) return;
    }
}

fn lastOutput(host: *const Host, container: Container) []const u8 {
    const directory = container.open(host.io) catch return "";
    defer directory.close(host.io);
    const file = directory.openFile(host.io, container_state.console_log, .{}) catch return "";
    defer file.close(host.io);
    const size = (file.stat(host.io) catch return "").size;
    const tail = host.arena.alloc(u8, @min(size, 4096)) catch return "";
    const len = file.readPositionalAll(host.io, tail, size - tail.len) catch return "";
    return std.mem.trimEnd(u8, tail[0..len], "\n");
}

test "the options of an image: its disks have the names that they would have without the one for the root" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const host: Host = .{ .arena = arena_state.allocator(), .io = std.testing.io, .home = "/" };
    const Case = struct { NewContainer, []const []const u8 };
    for ([_]Case{
        .{
            .{ .name = "a", .image = "b", .options = &.{ "--cpus", "4" }, .dax_disks = &.{ "/x", "/y/../z:ro" } },
            &.{ "--cpus", "4", "--dax", "/x", "--dax", "/z:ro", "--dax", "root.img", "--env", "REKERNEL_ROOT=/dev/kwdax2" },
        },
        .{
            .{ .name = "a", .image = "b", .root = .blk, .disks = &.{"/x"}, .dax_disks = &.{"/y"} },
            &.{ "--disk", "/x", "--dax", "/y", "--disk", "root.img", "--env", "REKERNEL_ROOT=/dev/wdb" },
        },
    }) |case| {
        const options = try imageOptions(&host, case[0]);
        try std.testing.expectEqual(case[1].len, options.len);
        for (case[1], options) |expected, option| try std.testing.expectEqualStrings(expected, option);
    }
}

test "stop waits while locked without a socket and deleteIfUnlocked keeps locked directories" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    const home_path = try home.dir.realPathFileAlloc(io, ".", arena);
    var host: Host = .{ .arena = arena, .io = io, .home = home_path };
    const container = try host.find("locked");
    try container.create(io);

    // While locked, deleteIfUnlocked must leave the directory intact.
    const held = try container.lock(io);
    deleteIfUnlocked(io, container);
    (try container.open(io)).close(io);

    // Releasing the lock asynchronously lets stop() finish instead of returning early.
    const Releaser = struct {
        fn run(fd: c.fd_t, io_inner: std.Io) void {
            io_inner.sleep(.fromMilliseconds(100), .awake) catch {};
            _ = c.close(fd);
        }
    };
    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    const t = try std.Thread.spawn(.{}, Releaser.run, .{ held, io });
    defer t.join();
    try stop(&host, "locked");
    const elapsed_ns = std.Io.Clock.awake.now(io).nanoseconds - start_ns;
    try std.testing.expect(elapsed_ns >= 80 * std.time.ns_per_ms);

    // Now unlocked, deleteIfUnlocked removes the directory.
    deleteIfUnlocked(io, container);
    try std.testing.expectError(error.NoSuchContainer, container.open(io));
}
