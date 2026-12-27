// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! The programs of an image that `rekernel seal` is given as objects: made for its kernel, of which they become a part,
//! or linked as files of the image, for address spaces of their own (`spec.Mode`). Both are made of the same objects.
//! An object among the image's files that can be executed is a program too, which something else starts.

const std = @import("std");
const cpio = @import("cpio.zig");
const GuestCompiler = @import("guest_compiler.zig").GuestCompiler;
const Kit = @import("kit.zig").Kit;
const program = @import("program.zig");
const program_link = @import("program_link.zig");
const spec = @import("spec.zig");
const wasm_obj = @import("wasm_obj.zig");

pub const Options = struct {
    /// Null if the image has a kernel that is linked already, which only runs programs.
    kit: ?Kit,
    compiler: ?GuestCompiler,
    mode: spec.Mode,
    /// Source or object of a PID 1 for `Mode.separate`.
    init: ?[]const u8,
    /// For objects, which have to stay there until the kernel is linked.
    directory: []const u8,
};

/// What becomes a part of the kernel, if one of `apps` or `Options.init` does, with the path of a relocatable object.
/// Others become files of `rootfs`, and with its own programs are as the linker left them, for `image_programs.zig` to
/// finish. `a` is an arena.
pub fn place(a: std.mem.Allocator, io: std.Io, apps: []const spec.AppSpec, rootfs: *cpio.RootfsOverlay, options: Options) !?spec.AppSpec {
    var jobs: std.ArrayList(Job) = .empty;
    if (options.mode == .fused) {
        if (apps.len > 1) {
            std.debug.print("rekernel seal: --mode fused is for one program, and there are {d}. With --mode separate they can start each other.\n", .{apps.len});
            return error.ProgramsInFusedImage;
        }
        if (try programFile(a, rootfs, apps)) |path| return refuse(path);
    }
    if (options.init) |path| try jobs.append(a, .{ .source = .{ .init = path }, .index = 0 });
    for (apps) |app| {
        const file = try readIfWasm(a, io, app.path);
        if (file != null and try program.inspect(file.?) != null) {
            // Its package linked it as one already.
            if (options.mode == .fused) return refuse(app.path);
            try rootfs.addFile(app.guest_path, file.?, 0o755);
        } else try jobs.append(a, .{ .source = .{ .app = app }, .index = jobs.items.len });
    }
    if (options.mode == .separate and options.kit != null) {
        for (try executables(a, rootfs, apps)) |file| try jobs.append(a, .{ .source = .{ .file = file }, .index = jobs.items.len });
    }
    if (jobs.items.len == 0) return null;

    const build: Build = .{
        .io = io,
        .compiler = options.compiler orelse return error.MissingUnikernelKit,
        .sysroot = options.kit.?.sysroot,
        .directory = options.directory,
        .mode = options.mode,
    };
    try build.all(a, jobs.items);

    var of_kernel: ?spec.AppSpec = null;
    for (jobs.items) |job| switch (job.source) {
        .init => of_kernel = .{ .name = "init", .guest_path = "/init", .path = job.object },
        .app => |app| if (job.linked) |linked| {
            try rootfs.addFile(app.guest_path, linked, 0o755);
        } else {
            of_kernel = .{ .name = app.name, .guest_path = app.guest_path, .path = job.object };
        },
        // With the owner and the mode that they have.
        .file => |file| for (file.paths) |path| {
            rootfs.map.getPtr(path).?.data = job.linked.?;
        },
    };
    return of_kernel;
}

/// A file of `rootfs`, not in the place of one of `apps`, that is a program, linked or not.
fn programFile(a: std.mem.Allocator, rootfs: *const cpio.RootfsOverlay, apps: []const spec.AppSpec) !?[]const u8 {
    for (try executables(a, rootfs, apps)) |file| return file.paths[0];
    for (try rootfs.regularFiles(a)) |path| {
        if (try program.inspect(rootfs.map.get(path).?.data) != null) return path;
    }
    return null;
}

/// A fused image runs what is in its kernel, and nothing else.
fn refuse(path: []const u8) error{ProgramsInFusedImage} {
    std.debug.print("rekernel seal: {s} is a program from a file, which an image cannot run with --mode fused, but with --mode separate\n", .{path});
    return error.ProgramsInFusedImage;
}

/// A file of the image that is what the toolchain makes of a program, an object without its C library.
const Executable = struct {
    object: []const u8,
    /// All that have it.
    paths: []const []const u8,
};

/// Those of `rootfs` that are not in the place of one of `apps`.
fn executables(a: std.mem.Allocator, rootfs: *const cpio.RootfsOverlay, apps: []const spec.AppSpec) ![]const Executable {
    var paths_of: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    files: for (try rootfs.regularFiles(a)) |path| {
        const file = rootfs.map.get(path).?;
        if (file.mode & 0o111 == 0 or !std.mem.startsWith(u8, file.data, "\x00asm")) continue;
        for (apps) |app| if (std.mem.eql(u8, try cpio.normalizeCpioPath(a, app.guest_path), path)) continue :files;
        if (!paths_of.contains(file.data)) {
            // Other modules are for other hosts than the guest's kernel.
            const info = wasm_obj.inspectRelocatableObject(a, file.data) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            if (!info.has_main) continue;
        }
        const paths = try paths_of.getOrPutValue(a, file.data, .empty);
        try paths.value_ptr.append(a, path);
    }
    const found = try a.alloc(Executable, paths_of.count());
    for (found, paths_of.keys(), paths_of.values()) |*to, object, paths| to.* = .{ .object = object, .paths = paths.items };
    return found;
}

/// A program that is not linked yet.
const Job = struct {
    source: union(enum) { init: []const u8, app: spec.AppSpec, file: Executable },
    /// For the names of its files.
    index: usize,
    object: []const u8 = "",
    /// Unless it is for the kernel.
    linked: ?[]const u8 = null,
    failed: ?anyerror = null,

    fn name(job: *const Job) []const u8 {
        return switch (job.source) {
            .init => |path| path,
            .app => |app| app.path,
            .file => |file| file.paths[0],
        };
    }
};

const Build = struct {
    io: std.Io,
    compiler: GuestCompiler,
    sysroot: []const u8,
    directory: []const u8,
    mode: spec.Mode,

    /// `a` is an arena, which threads may share.
    fn all(build: *const Build, a: std.mem.Allocator, jobs: []Job) !void {
        var group: std.Io.Group = .init;
        for (jobs) |*job| group.async(build.io, runJob, .{ build, a, job });
        try group.await(build.io);
        for (jobs) |job| if (job.failed) |err| {
            std.debug.print("rekernel seal: {s}: {t}\n", .{ job.name(), err });
            return err;
        };
    }

    fn runJob(build: *const Build, a: std.mem.Allocator, job: *Job) void {
        build.run(a, job) catch |err| {
            job.failed = err;
        };
    }

    fn run(build: *const Build, a: std.mem.Allocator, job: *Job) !void {
        job.object = try std.fmt.allocPrint(a, "{s}/app_{d}.o", .{ build.directory, job.index });
        switch (job.source) {
            .init => |path| return build.compiler.compileApp(a, build.io, path, job.object),
            .app => |app| try build.compiler.compileApp(a, build.io, app.path, job.object),
            .file => |file| try std.Io.Dir.cwd().writeFile(build.io, .{ .sub_path = job.object, .data = file.object }),
        }
        if (build.mode == .fused) return;
        const named = try build.nameMain(a, job);
        const linker: program_link.Linker = .{ .wasm_ld = build.compiler.wasm_ld, .sysroot = build.sysroot };
        job.linked = try linker.link(a, a, build.io, .{
            .args = if (named) |object| &.{ job.object, object } else &.{job.object},
            .path = try std.fmt.allocPrint(a, "{s}/app_{d}.wasm", .{ build.directory, job.index }),
        });
    }

    /// A program starts by the name that clang gives `main` for what it takes (musl's crt: main_void.c, main_envp.c).
    /// Zig calls it `main` in any case, as clang does with -ffreestanding. The object that this makes has the right name.
    fn nameMain(build: *const Build, a: std.mem.Allocator, job: *const Job) !?[]const u8 {
        const object = try std.Io.Dir.cwd().readFileAlloc(build.io, job.object, a, .unlimited);
        const info = try wasm_obj.inspectRelocatableObject(a, object);
        const source = switch (info.main_arity orelse return null) {
            .zero => try mainAssembly(a, "__main_void", ""),
            .two => try mainAssembly(a, "__main_argc_argv", "i32, i64"),
            // This is what is called `main` elsewhere too.
            .three => return null,
        };
        const source_path = try std.fmt.allocPrint(a, "{s}/main_{d}.S", .{ build.directory, job.index });
        const path = try std.fmt.allocPrint(a, "{s}/main_{d}.o", .{ build.directory, job.index });
        try std.Io.Dir.cwd().writeFile(build.io, .{ .sub_path = source_path, .data = source });
        try build.compiler.assemble(a, build.io, source_path, path);
        return path;
    }
};

/// The function `name`, which takes `parameters` and gives them to `main`.
fn mainAssembly(a: std.mem.Allocator, name: []const u8, parameters: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "\t.functype\tmain ({s}) -> (i32)\n\t.globl\t{s}\n\t.type\t{s},@function\n", .{ parameters, name, name });
    try out.print(a, "{s}:\n\t.functype\t{s} ({s}) -> (i32)\n", .{ name, name, parameters });
    if (parameters.len > 0) try out.appendSlice(a, "\tlocal.get\t0\n\tlocal.get\t1\n");
    try out.appendSlice(a, "\tcall\tmain\n\tend_function\n");
    return out.items;
}

/// The file at `path`, if it is a Wasm module.
fn readIfWasm(a: std.mem.Allocator, io: std.Io, path: []const u8) !?[]const u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var magic: [4]u8 = undefined;
    var r = file.reader(io, &.{});
    if (try r.interface.readSliceShort(&magic) < magic.len or !std.mem.eql(u8, &magic, "\x00asm")) return null;
    return try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
}

test "executable objects with a main are programs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const tool = try wasm_obj.testObject(a, &.{.{ "main", .two }});
    const other = try wasm_obj.testObject(a, &.{.{ "__main_void", .none }});

    var rootfs = cpio.RootfsOverlay.init(a);
    try rootfs.addFile("/usr/bin/tool", tool, 0o755);
    try rootfs.addFile("/bin/tool", tool, 0o4755);
    try rootfs.addFile("/bin/other", other, 0o755);
    try rootfs.addSymlink("/bin/link", "tool");
    // These are none: an app's, one to link something with, a library's, a module for another host, and a script.
    try rootfs.addFile("/bin/app", other, 0o755);
    try rootfs.addFile("/lib/tool.o", tool, 0o644);
    try rootfs.addFile("/lib/library", try wasm_obj.testObject(a, &.{.{ "helper", .two }}), 0o755);
    try rootfs.addFile("/lib/module", "\x00asm\x01\x00\x00\x00", 0o755);
    try rootfs.addFile("/bin/script", "#!/bin/sh\n", 0o755);

    const found = try executables(a, &rootfs, &.{.{ .name = "app", .guest_path = "/bin/app", .path = "app.o" }});
    try std.testing.expectEqual(2, found.len);
    try std.testing.expectEqualStrings(other, found[0].object);
    try std.testing.expectEqualDeep(&[_][]const u8{"bin/other"}, found[0].paths);
    try std.testing.expectEqualStrings(tool, found[1].object);
    try std.testing.expectEqualDeep(&[_][]const u8{ "bin/tool", "usr/bin/tool" }, found[1].paths);
}

test "a program among the files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const object = try wasm_obj.testObject(a, &.{.{ "main", .two }});
    const app: spec.AppSpec = .{ .name = "app", .guest_path = "/bin/app", .path = "app.o" };

    var rootfs = cpio.RootfsOverlay.init(a);
    try rootfs.addFile("/bin/app", object, 0o755);
    try rootfs.addFile("/bin/script", "#!/bin/sh\n", 0o755);
    try std.testing.expectEqual(null, try programFile(a, &rootfs, &.{app}));
    try std.testing.expectEqualStrings("bin/app", (try programFile(a, &rootfs, &.{})).?);
}
