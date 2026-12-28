// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// A container's directory, HOME/containers/NAME, which has all that there is of it:
//
//   state.json     what it is, and how it ended the last time
//   root.img       what its programs wrote to the root directory
//   console.log    of a container in the background: what its command writes
//   lock           locked by who runs it or changes the directory
//   control.sock   of the supervisor of one that runs (control.zig)

const std = @import("std");
const c = std.c;
const control = @import("control.zig");
const fds = @import("fds.zig");

pub const root_disk = "root.img";
pub const console_log = "console.log";
pub const state_file = "state.json";
const lock_file = "lock";
const control_socket = "control.sock";

/// All that `start` needs to run it as `run` did.
pub const State = struct {
    image: []const u8,
    /// Of the image. They are for a process whose working directory is the container's.
    options: []const []const u8 = &.{},
    /// None: the image's own.
    command: []const []const u8 = &.{},
    /// Whether other programs can run in it than its command.
    has_programs: bool = false,
    /// The last time that the command ended.
    exit_code: ?u8 = null,
};

pub const Container = struct {
    name: []const u8,
    /// Of its directory.
    path: [:0]const u8,

    /// There may be no such container.
    pub fn of(arena: std.mem.Allocator, home: []const u8, name: []const u8) !Container {
        if (!isName(name)) return error.BadName;
        return .{ .name = name, .path = try std.fmt.allocPrintSentinel(arena, "{s}/containers/{s}", .{ home, name }, 0) };
    }

    pub fn create(self: Container, io: std.Io) !void {
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, std.fs.path.dirname(self.path).?);
        cwd.createDir(io, self.path, .default_dir) catch |err| return switch (err) {
            error.PathAlreadyExists => error.NameTaken,
            else => err,
        };
    }

    pub fn delete(self: Container, io: std.Io) !void {
        try std.Io.Dir.cwd().deleteTree(io, self.path);
    }

    pub fn load(self: Container, arena: std.mem.Allocator, io: std.Io) !State {
        const directory = try self.open(io);
        defer directory.close(io);
        const json = directory.readFileAlloc(io, state_file, arena, .limited(1 << 20)) catch return error.NoState;
        return std.json.parseFromSliceLeaky(State, arena, json, .{ .ignore_unknown_fields = true }) catch error.NoState;
    }

    /// All of it, or what was there before.
    pub fn save(self: Container, gpa: std.mem.Allocator, io: std.Io, state: State) !void {
        const json = try std.json.Stringify.valueAlloc(gpa, state, .{ .whitespace = .indent_2 });
        defer gpa.free(json);
        const directory = try self.open(io);
        defer directory.close(io);
        const new = state_file ++ ".new";
        try directory.writeFile(io, .{ .sub_path = new, .data = json });
        try directory.rename(new, directory, state_file, io);
    }

    /// For as long as the descriptor is open, in whatever process. It is not inherited by programs.
    pub fn lock(self: Container, io: std.Io) !c.fd_t {
        const directory = try self.open(io);
        defer directory.close(io);
        const file = try directory.createFile(io, lock_file, .{ .truncate = false });
        errdefer file.close(io);
        fds.closeOnExec(file.handle);
        if (!try file.tryLock(io, .exclusive)) return error.IsRunning;
        return file.handle;
    }

    pub fn listen(self: Container) !c.fd_t {
        return control.listen(self.path, control_socket);
    }

    /// To its supervisor.
    pub fn connect(self: Container) error{NotRunning}!c.fd_t {
        return control.connect(self.path, control_socket) catch error.NotRunning;
    }

    pub fn isRunning(self: Container) bool {
        _ = c.close(self.connect() catch return false);
        return true;
    }

    pub fn open(self: Container, io: std.Io) !std.Io.Dir {
        return std.Io.Dir.cwd().openDir(io, self.path, .{}) catch |err| switch (err) {
            error.FileNotFound => error.NoSuchContainer,
            else => err,
        };
    }
};

/// One is a part of a path.
fn isName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |char| if (!std.ascii.isAlphanumeric(char) and std.mem.indexOfScalar(u8, "_.-", char) == null) return false;
    return true;
}

test "names that are none" {
    for ([_][]const u8{ "", ".", "..", "a/b", "../a", "-f", "a b", "a\n" }) |name| try std.testing.expect(!isName(name));
    for ([_][]const u8{ "a", "pg-17.2_x", "0" }) |name| try std.testing.expect(isName(name));
}

test "a container is there from its creation until its deletion, and one process at a time has the lock" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    const container: Container = try .of(arena, try home.dir.realPathFileAlloc(io, ".", arena), "one");

    try std.testing.expectError(error.NoSuchContainer, container.load(arena, io));
    try container.create(io);
    try std.testing.expectError(error.NameTaken, container.create(io));
    try std.testing.expectError(error.NoState, container.load(arena, io));

    const lock = try container.lock(io);
    try std.testing.expectError(error.IsRunning, container.lock(io));
    _ = c.close(lock);
    _ = c.close(try container.lock(io));

    try container.save(arena, io, .{ .image = "/image", .options = &.{ "--cpus", "4" }, .exit_code = 3 });
    const state = try container.load(arena, io);
    try std.testing.expectEqualStrings("/image", state.image);
    try std.testing.expectEqualStrings("--cpus", state.options[0]);
    try std.testing.expectEqual(3, state.exit_code);

    try std.testing.expect(!container.isRunning());
    const listener = try container.listen();
    try std.testing.expect(container.isRunning());
    _ = c.close(listener);
    try std.testing.expect(!container.isRunning());

    try container.delete(io);
    try std.testing.expectError(error.NoSuchContainer, container.lock(io));
}
