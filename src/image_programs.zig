// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! The programs among the files of an image (`program.zig`), which `rekernel seal` finishes for its target.
//!
//! In the browser the guest's kernel compiles a program from its file. A native host compiles nothing: the program is
//! compiled with the image, and its file only says which one it is.

const std = @import("std");
const cpio = @import("cpio.zig");
const host_wire = @import("host_wire");
const native = @import("native.zig");
const program = @import("program.zig");
const TargetKind = @import("wasm_opt.zig").TargetKind;

pub const Finished = struct {
    /// Files that were finished.
    files: usize,
    /// For a native host, without the copies of the same one.
    to_compile: []const native.Program,
};

/// What is made of the linker's output, by one of several threads.
const Job = struct {
    linked: []const u8,
    data: program.Info,
    /// The first file that has it.
    path: []const u8,
    result: anyerror![]u8 = error.NotRun,

    fn runAll(jobs: []Job, next: *std.atomic.Value(usize), memory: program.Memory) void {
        while (true) {
            const i = next.fetchAdd(1, .monotonic);
            if (i >= jobs.len) return;
            const job = &jobs[i];
            const linked = std.heap.c_allocator.dupe(u8, job.linked) catch |err| {
                job.result = err;
                continue;
            };
            job.result = program.finish(std.heap.c_allocator, linked, memory);
        }
    }
};

/// Finish all programs of `rootfs` that are as the linker left them, and change their files to what the guest has of
/// them. `a` is an arena.
pub fn finishAll(a: std.mem.Allocator, rootfs: *cpio.RootfsOverlay, target: TargetKind) !Finished {
    var paths: std.ArrayList([]const u8) = .empty;
    var files = rootfs.map.iterator();
    while (files.next()) |file| if (file.value_ptr.mode & 0o170000 == 0o100000) try paths.append(a, file.key_ptr.*);
    // The map has no order, and an image is the same each time.
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan);

    var jobs: std.ArrayList(Job) = .empty;
    var by_content: std.StringHashMapUnmanaged(usize) = .empty;
    var uses: std.ArrayList(struct { path: []const u8, job: usize }) = .empty;
    for (paths.items) |path| {
        const linked = rootfs.map.get(path).?.data;
        const info = try program.inspect(linked) orelse continue;
        if (!info.is_linked_only) {
            if (target == .native) std.debug.print("rekernel: /{s} is a program for the browser, which this image cannot run: link it with REKERNEL_LINK_MODE=program\n", .{path});
            continue;
        }
        const known = try by_content.getOrPutValue(a, linked, jobs.items.len);
        if (known.value_ptr.* == jobs.items.len) try jobs.append(a, .{ .linked = linked, .data = info, .path = path });
        try uses.append(a, .{ .path = path, .job = known.value_ptr.* });
    }

    var next: std.atomic.Value(usize) = .init(0);
    const memory: program.Memory = if (target == .web) .mmu else .window;
    const threads = try a.alloc(std.Thread, @min(jobs.items.len, std.Thread.getCpuCount() catch 4));
    for (threads) |*thread| thread.* = try std.Thread.spawn(.{}, Job.runAll, .{ jobs.items, &next, memory });
    for (threads) |thread| thread.join();

    const finished = try a.alloc([]const u8, jobs.items.len);
    for (jobs.items, finished) |job, *wasm| {
        const bytes = job.result catch |err| {
            std.debug.print("rekernel: /{s}: {t}\n", .{ job.path, err });
            return err;
        };
        defer std.heap.c_allocator.free(bytes);
        wasm.* = try a.dupe(u8, bytes);
    }
    for (uses.items) |use| {
        const job = &jobs.items[use.job];
        const file = rootfs.map.getPtr(use.path).?;
        file.data = if (target == .web) finished[use.job] else try nameFile(a, job);
    }
    if (target == .web) return .{ .files = uses.items.len, .to_compile = &.{} };

    const to_compile = try a.alloc(native.Program, jobs.items.len);
    for (jobs.items, finished, to_compile) |job, wasm, *to| to.* = .{ .name = try guestPath(a, job.path), .wasm = wasm };
    return .{ .files = uses.items.len, .to_compile = to_compile };
}

/// An archive has paths without the first slash.
fn guestPath(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "/{s}", .{path});
}

fn nameFile(a: std.mem.Allocator, job: *const Job) ![]const u8 {
    const name = try guestPath(a, job.path);
    const buf = try a.alloc(u8, name.len + 128);
    return host_wire.writeProgramFile(buf, name, job.data.data.mem_size, job.data.data.mem_align);
}

test "files that are no programs stay" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rootfs = cpio.RootfsOverlay.init(a);
    try rootfs.addFile("/bin/script", "#!/bin/sh\n", 0o755);
    try rootfs.addSymlink("/bin/sh", "\x00asm");
    const finished = try finishAll(a, &rootfs, .web);
    try std.testing.expectEqual(0, finished.files);
    try std.testing.expectEqualStrings("#!/bin/sh\n", rootfs.get("/bin/script").?.data);
}
