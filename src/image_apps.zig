// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Which programs of an image are part of its kernel, and which have address spaces of their own.
//!
//! One program that starts no other needs no address space besides the kernel's: fused into it, its system calls are
//! calls, and the compiler optimises both as one. As soon as there can be two processes, each has an address space.
//! Both are made of the same objects, so what a program does decides, unless the user has. An object among the image's
//! files that can be executed is a program too, which something else starts.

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
    fuse: spec.Fuse,
    /// Something else that is asked of the image rules out programs with address spaces of their own.
    only_fused: bool,
    /// For objects, which have to stay there until the kernel is linked.
    directory: []const u8,
};

/// The apps to fuse into the kernel, whose paths are those of relocatable objects then. The others become files of
/// `rootfs`, and with its own programs are as the linker left them, for `image_programs.zig` to finish. `a` is an arena.
pub fn place(a: std.mem.Allocator, io: std.Io, apps: []const spec.AppSpec, rootfs: *cpio.RootfsOverlay, options: Options) ![]const spec.AppSpec {
    var jobs: std.ArrayList(Job) = .empty;
    for (apps) |app| {
        const file = try readIfWasm(a, io, app.path);
        if (file != null and try program.inspect(file.?) != null) {
            // Its package linked it as one already.
            try rootfs.addFile(app.guest_path, file.?, 0o755);
        } else try jobs.append(a, .{ .source = .{ .app = app }, .index = jobs.items.len });
    }
    const apps_len = jobs.items.len;

    const can_be_programs = !options.only_fused and options.kit != null and try options.kit.?.linksPrograms(a, io);
    if (can_be_programs and options.fuse != .always) {
        for (try executables(a, rootfs, apps)) |file| try jobs.append(a, .{ .source = .{ .file = file }, .index = jobs.items.len });
    }
    if (jobs.items.len == 0) return &.{};

    const build: Build = .{
        .io = io,
        .compiler = options.compiler orelse return error.MissingUnikernelKit,
        .sysroot = options.kit.?.sysroot,
        .directory = options.directory,
        .link = switch (options.fuse) {
            .always => .no,
            .never => .yes,
            .auto => if (!can_be_programs)
                .no
            else if (jobs.items.len > 1 or apps_len == 0 or try hasProgram(a, rootfs))
                .yes
            else
                .to_see,
        },
    };
    try build.all(a, jobs.items);
    const separate = switch (build.link) {
        .no => false,
        .yes => true,
        .to_see => try program.startsProcesses(jobs.items[0].linked.?),
    };
    if (!separate) {
        const fused = try a.alloc(spec.AppSpec, apps_len);
        for (jobs.items[0..apps_len], fused) |job, *app| {
            app.* = job.source.app;
            app.path = job.object;
        }
        return fused;
    }
    if (build.link == .to_see) jobs.items[0].linked = try build.linkProgram(a, &jobs.items[0], false);
    for (jobs.items) |job| switch (job.source) {
        .app => |app| try rootfs.addFile(app.guest_path, job.linked.?, 0o755),
        // With the owner and the mode that they have.
        .file => |file| for (file.paths) |path| {
            rootfs.map.getPtr(path).?.data = job.linked.?;
        },
    };
    return &.{};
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

/// Whether `rootfs` has a program that is linked already.
fn hasProgram(a: std.mem.Allocator, rootfs: *const cpio.RootfsOverlay) !bool {
    for (try rootfs.regularFiles(a)) |path| if (try program.inspect(rootfs.map.get(path).?.data) != null) return true;
    return false;
}

/// A program that is not linked yet.
const Job = struct {
    source: union(enum) { app: spec.AppSpec, file: Executable },
    /// For the names of its files.
    index: usize,
    object: []const u8 = "",
    /// For a program: the object, and what else it starts with.
    linker_args: []const []const u8 = &.{},
    linked: ?[]const u8 = null,
    failed: ?anyerror = null,

    fn name(job: *const Job) []const u8 {
        return switch (job.source) {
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
    link: enum {
        no,
        yes,
        /// Only for `startsProcesses`. What a program lacks may be functions of the kernel, which it can only be
        /// fused with, and is not said here.
        to_see,
    },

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
            .app => |app| try build.compiler.compileApp(a, build.io, app.path, job.object),
            .file => |file| try std.Io.Dir.cwd().writeFile(build.io, .{ .sub_path = job.object, .data = file.object }),
        }
        if (build.link == .no) return;
        job.linker_args = if (try build.nameMain(a, job)) |named| try a.dupe([]const u8, &.{ job.object, named }) else try a.dupe([]const u8, &.{job.object});
        job.linked = try build.linkProgram(a, job, build.link == .to_see);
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

    fn linkProgram(build: *const Build, a: std.mem.Allocator, job: *const Job, allow_undefined: bool) ![]u8 {
        const linker: program_link.Linker = .{ .wasm_ld = build.compiler.wasm_ld, .sysroot = build.sysroot };
        return linker.link(a, a, build.io, .{
            .args = job.linker_args,
            .allow_undefined = allow_undefined,
            .path = try std.fmt.allocPrint(a, "{s}/app_{d}.wasm", .{ build.directory, job.index }),
        });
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
