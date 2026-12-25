// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// OS abstraction shared by host `rekernel _toolchain` (std.Io) and self-hosted
// guest `rekernel-toolchain` (wasm64-freestanding + musl POSIX via tc_guest_posix.c).

const std = @import("std");
const builtin = @import("builtin");

pub const is_wasm64 = builtin.cpu.arch == .wasm64;
pub const is_guest = builtin.os.tag == .freestanding and builtin.cpu.arch == .wasm64;

pub const Io = if (is_guest) void else std.Io;

const guest_c_malloc = struct {
    extern fn malloc(size: usize) ?*anyopaque;
    extern fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = cAlloc,
        .resize = cResize,
        .remap = cRemap,
        .free = cFree,
    };

    fn cAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const align_bytes = alignment.toByteUnits();
        if (align_bytes <= 16) {
            const ptr = malloc(if (len == 0) 1 else len) orelse return null;
            return @ptrCast(ptr);
        }
        const total = len + align_bytes + @sizeOf(usize);
        const raw = malloc(total) orelse return null;
        const base = @intFromPtr(raw) + @sizeOf(usize);
        const aligned = std.mem.alignForward(usize, base, align_bytes);
        const slot: *usize = @ptrFromInt(aligned - @sizeOf(usize));
        slot.* = @intFromPtr(raw);
        return @ptrFromInt(aligned);
    }

    fn cResize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn cRemap(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
        if (alignment.toByteUnits() <= 16) {
            const ptr = realloc(buf.ptr, if (new_len == 0) 1 else new_len) orelse return null;
            return @ptrCast(ptr);
        }
        return null;
    }

    fn cFree(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, _: usize) void {
        if (alignment.toByteUnits() <= 16) {
            free(buf.ptr);
            return;
        }
        const slot: *usize = @ptrFromInt(@intFromPtr(buf.ptr) - @sizeOf(usize));
        free(@ptrFromInt(slot.*));
    }
};

/// Real freeing backing allocator (C malloc/free on wasm64 guest, page_allocator on host)
/// so multi-pass Wasm instrumentation (`wasm_pic` -> `wasm_fork` -> `wasm_mmu`) frees each
/// pass's intermediate buffers and internal arenas immediately instead of retaining them.
pub const backing_allocator: std.mem.Allocator = if (is_guest)
    .{ .ptr = undefined, .vtable = &guest_c_malloc.vtable }
else
    std.heap.page_allocator;

pub const GuestEnv = struct {
    defaults: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn get(self: *const GuestEnv, key: []const u8) ?[]const u8 {
        var stack_buf: [128]u8 = undefined;
        if (key.len < stack_buf.len) {
            @memcpy(stack_buf[0..key.len], key);
            stack_buf[key.len] = 0;
            if (tc_getenv(@ptrCast(&stack_buf))) |val_c| {
                const s = std.mem.span(val_c);
                if (s.len > 0) return s;
            }
        }
        return self.defaults.get(key);
    }

    pub fn setDefault(self: *GuestEnv, arena: std.mem.Allocator, key: []const u8, val: []const u8) !void {
        try self.defaults.put(arena, key, val);
    }
};

pub const EnvMap = if (is_guest) GuestEnv else std.process.Environ.Map;

pub const EnvOverride = struct {
    key: []const u8,
    value: []const u8,
};

extern fn tc_file_exists(path: [*:0]const u8) c_int;
extern fn tc_read_file(path: [*:0]const u8, out_len: *usize) ?[*]u8;
extern fn tc_write_file(path: [*:0]const u8, data: [*]const u8, len: usize) c_int;
extern fn tc_write_fd(fd: c_int, data: [*]const u8, len: usize) c_int;
extern fn tc_delete_file(path: [*:0]const u8) void;
extern fn tc_delete_tree(path: [*:0]const u8) void;
extern fn tc_mkdir_p(path: [*:0]const u8) c_int;
extern fn tc_chmod_exec(path: [*:0]const u8) void;
extern fn tc_get_random(buf: [*]u8, len: usize) void;
extern fn tc_getpid() c_int;
extern fn tc_getenv(key: [*:0]const u8) ?[*:0]const u8;
extern fn tc_readlink_self(buf: [*]u8, len: usize) isize;
extern fn tc_exec_replace(argv: [*]const ?[*:0]const u8, env_set: ?[*]const ?[*:0]const u8) c_int;
extern fn tc_spawn_wait(argv: [*]const ?[*:0]const u8, env_set: ?[*]const ?[*:0]const u8) c_int;
extern fn tc_spawn_capture(argv: [*]const ?[*:0]const u8, out_len: *usize) ?[*]u8;
extern fn free(ptr: ?*anyopaque) void;

fn toZ(arena: std.mem.Allocator, s: []const u8) ![*:0]const u8 {
    const out = try arena.allocSentinel(u8, s.len, 0);
    @memcpy(out, s);
    return out.ptr;
}

pub fn getEnvOpt(env_map: *const EnvMap, key: []const u8) ?[]const u8 {
    if (env_map.get(key)) |v| {
        if (v.len > 0) return v;
    }
    return null;
}

pub fn tempBase() []const u8 {
    if (is_guest) {
        if (tc_getenv("TMPDIR")) |td| {
            const s = std.mem.span(td);
            if (s.len > 0) return std.mem.trimEnd(u8, s, "/");
        }
        return "/tmp";
    } else {
        if (std.c.getenv("TMPDIR")) |td| {
            const s = std.mem.span(td);
            if (s.len > 0) return std.mem.trimEnd(u8, s, "/");
        }
        return "/tmp";
    }
}

pub fn getPid() i32 {
    if (is_guest) return @intCast(tc_getpid());
    return @intCast(std.c.getpid());
}

pub fn randomBytes(io: Io, buf: []u8) void {
    if (is_guest) {
        tc_get_random(buf.ptr, buf.len);
    } else {
        io.random(buf);
    }
}

pub fn fileExists(io: Io, path: []const u8) bool {
    if (is_guest) {
        var stack_buf: [1024]u8 = undefined;
        if (path.len < stack_buf.len) {
            @memcpy(stack_buf[0..path.len], path);
            stack_buf[path.len] = 0;
            return tc_file_exists(@ptrCast(&stack_buf)) != 0;
        }
        return false;
    } else {
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }
}

pub fn findInPath(arena: std.mem.Allocator, io: Io, name: []const u8) ?[]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        if (fileExists(io, name)) return arena.dupe(u8, name) catch null;
        return null;
    }
    const path_env_opt: ?[]const u8 = if (is_guest)
        (if (tc_getenv("PATH")) |p| std.mem.span(p) else null)
    else
        (if (std.c.getenv("PATH")) |p| std.mem.span(p) else null);

    if (path_env_opt) |path_env| {
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const full = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name }) catch continue;
            if (fileExists(io, full)) return full;
        }
    }
    return null;
}

pub fn writeStdout(io: Io, bytes: []const u8) !void {
    if (is_guest) {
        if (bytes.len == 0) return;
        if (tc_write_fd(1, bytes.ptr, bytes.len) != 0) return error.WriteFailed;
    } else {
        try std.Io.File.stdout().writeStreamingAll(io, bytes);
    }
}

pub fn writeStderr(io: Io, bytes: []const u8) !void {
    if (is_guest) {
        if (bytes.len == 0) return;
        if (tc_write_fd(2, bytes.ptr, bytes.len) != 0) return error.WriteFailed;
    } else {
        try std.Io.File.stderr().writeStreamingAll(io, bytes);
    }
}

pub fn readFileAlloc(arena: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    if (is_guest) {
        var len: usize = 0;
        const ptr = tc_read_file(try toZ(arena, path), &len) orelse return error.FileNotFound;
        defer free(ptr);
        const out = try arena.alloc(u8, len);
        if (len > 0) @memcpy(out, ptr[0..len]);
        return out;
    } else {
        return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    }
}

pub fn isWasmMagic(arena: std.mem.Allocator, io: Io, path: []const u8) bool {
    if (is_guest) {
        const z = toZ(arena, path) catch return false;
        var len: usize = 0;
        const ptr = tc_read_file(z, &len) orelse return false;
        defer free(ptr);
        return len >= 4 and std.mem.eql(u8, ptr[0..4], "\x00asm");
    } else {
        var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
        defer file.close(io);
        var hdr: [4]u8 = undefined;
        var r = file.reader(io, &.{});
        const n = r.interface.readSliceShort(&hdr) catch return false;
        return n == 4 and std.mem.eql(u8, &hdr, "\x00asm");
    }
}

pub fn writeFile(arena: std.mem.Allocator, io: Io, path: []const u8, data: []const u8) !void {
    if (is_guest) {
        const ptr: [*]const u8 = if (data.len > 0) data.ptr else "".ptr;
        if (tc_write_file(try toZ(arena, path), ptr, data.len) != 0) return error.WriteFailed;
    } else {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    }
}

pub fn deleteFile(arena: std.mem.Allocator, io: Io, path: []const u8) void {
    if (is_guest) {
        const z = toZ(arena, path) catch return;
        tc_delete_file(z);
    } else {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
}

pub fn deleteTree(arena: std.mem.Allocator, io: Io, path: []const u8) void {
    if (is_guest) {
        const z = toZ(arena, path) catch return;
        tc_delete_tree(z);
    } else {
        std.Io.Dir.cwd().deleteTree(io, path) catch {};
    }
}

pub fn createDirPath(arena: std.mem.Allocator, io: Io, path: []const u8) !void {
    if (is_guest) {
        if (tc_mkdir_p(try toZ(arena, path)) != 0) return error.MkdirFailed;
    } else {
        try std.Io.Dir.cwd().createDirPath(io, path);
    }
}

pub fn chmodExec(arena: std.mem.Allocator, io: Io, path: []const u8) void {
    if (is_guest) {
        const z = toZ(arena, path) catch return;
        tc_chmod_exec(z);
    } else {
        if (std.Io.Dir.cwd().openFile(io, path, .{})) |f| {
            f.setPermissions(io, std.Io.File.Permissions.fromMode(0o755)) catch {};
            f.close(io);
        } else |_| {}
    }
}

fn buildGuestArgv(arena: std.mem.Allocator, argv: []const []const u8) ![*]const ?[*:0]const u8 {
    const out = try arena.alloc(?[*:0]const u8, argv.len + 1);
    for (argv, 0..) |a, i| out[i] = try toZ(arena, a);
    out[argv.len] = null;
    return out.ptr;
}

fn buildGuestEnvSet(arena: std.mem.Allocator, overrides: []const EnvOverride) !?[*]const ?[*:0]const u8 {
    if (overrides.len == 0) return null;
    const out = try arena.alloc(?[*:0]const u8, overrides.len * 2 + 1);
    for (overrides, 0..) |ov, i| {
        out[i * 2] = try toZ(arena, ov.key);
        out[i * 2 + 1] = try toZ(arena, ov.value);
    }
    out[overrides.len * 2] = null;
    return out.ptr;
}

/// Spawn a child process, wait for it, and return its exit code.
pub fn runPassthrough(
    arena: std.mem.Allocator,
    io: Io,
    env_map: *const EnvMap,
    argv: []const []const u8,
    overrides: []const EnvOverride,
) !u8 {
    if (is_guest) {
        const c_argv = try buildGuestArgv(arena, argv);
        const c_env = try buildGuestEnvSet(arena, overrides);
        const rc = tc_spawn_wait(c_argv, c_env);
        return if (rc < 0) 1 else @intCast(@min(rc, 255));
    } else {
        var child_env_opt: ?std.process.Environ.Map = null;
        if (overrides.len > 0) {
            var cloned = try env_map.clone(arena);
            for (overrides) |ov| try cloned.put(ov.key, ov.value);
            child_env_opt = cloned;
        }
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = if (child_env_opt) |*ce| ce else null,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        });
        switch (try child.wait(io)) {
            .exited => |code| return code,
            .signal => |signal| std.debug.print("rekernel: {s} was ended by signal {d}\n", .{ argv[0], @intFromEnum(signal) }),
            else => std.debug.print("rekernel: {s} did not exit\n", .{argv[0]}),
        }
        return 1;
    }
}

/// Tail-call `execvp` on guest (zero extra child process for `-c`/binutils!);
/// on host uses `runPassthrough` so `rekernel` stays test-safe.
pub fn execOrRun(
    arena: std.mem.Allocator,
    io: Io,
    env_map: *const EnvMap,
    argv: []const []const u8,
    overrides: []const EnvOverride,
) !u8 {
    if (is_guest) {
        const c_argv = try buildGuestArgv(arena, argv);
        const c_env = try buildGuestEnvSet(arena, overrides);
        const rc = tc_exec_replace(c_argv, c_env);
        return if (rc < 0) 1 else @intCast(@min(rc, 255));
    } else {
        return runPassthrough(arena, io, env_map, argv, overrides);
    }
}

pub fn runCaptureStdout(arena: std.mem.Allocator, io: Io, argv: []const []const u8) ?[]u8 {
    if (is_guest) {
        const c_argv = buildGuestArgv(arena, argv) catch return null;
        var len: usize = 0;
        const ptr = tc_spawn_capture(c_argv, &len) orelse return null;
        defer free(ptr);
        const out = arena.alloc(u8, len) catch return null;
        if (len > 0) @memcpy(out, ptr[0..len]);
        return out;
    } else {
        const res = std.process.run(arena, io, .{ .argv = argv }) catch return null;
        switch (res.term) {
            .exited => |code| if (code != 0) return null,
            else => return null,
        }
        return res.stdout;
    }
}

pub fn readSelfExe(arena: std.mem.Allocator) ?[]u8 {
    if (!is_guest) return null;
    var buf: [4096]u8 = undefined;
    const n = tc_readlink_self(&buf, buf.len);
    if (n <= 0) return null;
    return arena.dupe(u8, buf[0..@intCast(n)]) catch null;
}
