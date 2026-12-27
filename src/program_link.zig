// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Links programs that the guest's kernel runs from files. The toolchain does for the build of a package, and
//! `rekernel seal` for that of an image.

const std = @import("std");
const tc_os = @import("tc_os.zig");
const wasm_fork = @import("wasm_fork.zig");
const wasm_pic = @import("wasm_pic.zig");
const wasm_static = @import("wasm_static.zig");

/// A program imports the kernel's memory, whose maximum must not be above the one that the
/// import declares. The program uses what the kernel gives it, so declare the most there can be.
const max_memory = "17179869184"; // 16 GiB, the most that wasm-ld and the engines allow

/// What the kernel, the passes over programs or the linker itself define.
const kernel_symbols = [_][]const u8{
    // The one system call that is not Linux's, and so has no number.
    "kw_sys_clock_ns",
    "kw_uk_syscall",
    "kw_uk_clone",
    "kw_uk_tls_set",
    "kw_uk_tls_get",
    "kw_uk_tls",
    "kw_uk_current_tls",
    "kw_uk_poll",
    "kw_uk_exit_on_kstack",
    "kw_uk_fork_stack",
    "kw_uk_unmap_exit",
    // crt0_fork.o's, which `wasm_fork.zig` replaces.
    "asyncify_start_unwind",
    "asyncify_stop_unwind",
    "asyncify_start_rewind",
    "asyncify_stop_rewind",
    "asyncify_get_state",
    wasm_pic.preempt_import,
    "__stack_pointer",
    "__indirect_function_table",
    "__memory_base",
    "__table_base",
    "__tls_base",
    "__tls_size",
    "__tls_align",
    "__wasm_init_tls",
    "__wasm_call_ctors",
    "__uk_run_user_ctors",
    "__cp_begin",
    "__cp_end",
    "__cp_cancel",
    "memory",
};

/// Whether a program may leave `symbol` undefined.
pub fn isOfKernel(symbol: []const u8) bool {
    if (std.mem.startsWith(u8, symbol, "kw_sys_")) return true;
    for (kernel_symbols) |known| if (std.mem.eql(u8, symbol, known)) return true;
    return false;
}

/// Where a program has its memory.
pub const Position = enum {
    /// At the one address that all have in an address space of their own.
    own,
    /// Wherever the kernel has room in its memory. All objects have to be position-independent.
    any,
};

pub const Options = struct {
    /// The program's objects and libraries, and what else the linker is told. libc.a comes after them.
    args: []const []const u8,
    position: Position = .own,
    /// It can call `fork()`, which costs only a program that does.
    allow_fork: bool = true,
    allow_undefined: bool = false,
    /// Where the linker writes to.
    path: []const u8,
};

pub const Linker = struct {
    wasm_ld: []const u8,
    /// `include/` and `lib/` of the C library.
    sysroot: []const u8,

    /// The program as `program.finish` takes it, of `gpa`. If the linker refuses (`LinkFailed`), it has said why.
    pub fn link(linker: Linker, gpa: std.mem.Allocator, arena: std.mem.Allocator, io: tc_os.Io, options: Options) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{
            linker.wasm_ld,
            "-mwasm64",
            "--gc-sections",
            "--no-check-features",
            "--no-entry",
            "--import-memory",
            "--shared-memory",
            "--max-memory=" ++ max_memory,
            // Function names stay, for stack traces: a trap in the program has no other trace.
            "--strip-debug",
            "--import-table",
            // `wasm_pic.zig` drops these exports again.
            "--export=" ++ wasm_pic.tls_base_export,
            "--export=" ++ wasm_pic.tls_size_export,
            "--export=" ++ wasm_pic.tls_align_export,
        });
        try argv.appendSlice(arena, switch (options.position) {
            .own => &wasm_static.linker_args,
            .any => &.{ "--experimental-pic", "-pie" },
        });

        const undefined_symbols = try temporaryPath(arena, io);
        defer tc_os.deleteFile(arena, io, undefined_symbols);
        if (options.allow_undefined) {
            try argv.append(arena, "--allow-undefined");
        } else {
            try tc_os.writeFile(arena, io, undefined_symbols, try linker.kernelSymbols(arena, io));
            try argv.append(arena, try std.fmt.allocPrint(arena, "--allow-undefined-file={s}", .{undefined_symbols}));
        }

        const start = argv.items.len;
        const plain_start = try linker.library(arena, "crt0_program.o");
        const fork_start = try linker.library(arena, "crt0_fork.o");
        const try_fork = options.allow_fork and tc_os.fileExists(io, fork_start);
        try argv.append(arena, if (try_fork) fork_start else plain_start);
        try argv.appendSlice(arena, options.args);
        for ([_][]const u8{ "libc.a", "libcompiler_rt.a" }) |name| {
            const path = try linker.library(arena, name);
            if (tc_os.fileExists(io, path)) try argv.append(arena, path);
        }
        try argv.appendSlice(arena, &.{ "-o", options.path });

        var linked = try runLinker(gpa, arena, io, argv.items, options.path);
        if (try_fork) {
            // With `--gc-sections`, the `fork()` of crt0_fork.o is still there only if the program can get to it.
            // Without it, the program starts as others do, and does not pay for it.
            const forks = wasm_fork.importsStartUnwind(linked) catch |err| {
                gpa.free(linked);
                return err;
            };
            if (!forks) {
                gpa.free(linked);
                argv.items[start] = plain_start;
                linked = try runLinker(gpa, arena, io, argv.items, options.path);
            }
        }
        if (options.position == .any) return linked;
        defer gpa.free(linked);
        return wasm_static.frame(gpa, linked);
    }

    fn runLinker(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: tc_os.Io, argv: []const []const u8, path: []const u8) ![]u8 {
        if (try tc_os.run(arena, io, argv) != 0) {
            tc_os.deleteFile(arena, io, path);
            return error.LinkFailed;
        }
        return tc_os.readFileAlloc(gpa, io, path);
    }

    fn library(linker: Linker, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/lib/{s}", .{ linker.sysroot, name });
    }

    fn temporaryPath(arena: std.mem.Allocator, io: tc_os.Io) ![]const u8 {
        var random: [6]u8 = undefined;
        tc_os.randomBytes(io, &random);
        const hex = std.fmt.bytesToHex(random, .lower);
        return std.fmt.allocPrint(arena, "{s}/rk-syms-{d}-{s}.txt", .{ tc_os.tempBase(), tc_os.getPid(), hex });
    }

    /// For the linker, one in a line: `kernel_symbols`, and `kw_sys_<name>` of all system calls (`__NR_<name>` of
    /// the C library's bits/syscall.h).
    fn kernelSymbols(linker: Linker, arena: std.mem.Allocator, io: tc_os.Io) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (kernel_symbols) |symbol| try out.print(arena, "{s}\n", .{symbol});
        const header = try std.fmt.allocPrint(arena, "{s}/include/bits/syscall.h", .{linker.sysroot});
        const text = tc_os.readFileAlloc(arena, io, header) catch return out.items;
        try appendSystemCalls(arena, &out, text);
        return out.items;
    }
};

fn appendSystemCalls(arena: std.mem.Allocator, out: *std.ArrayList(u8), header: []const u8) !void {
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        if (!std.mem.eql(u8, words.next() orelse continue, "#define")) continue;
        const name = words.next() orelse continue;
        if (std.mem.startsWith(u8, name, "__NR_")) try out.print(arena, "kw_sys_{s}\n", .{name["__NR_".len..]});
    }
}

test "the system calls of a C library's header" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var out: std.ArrayList(u8) = .empty;
    try appendSystemCalls(arena_state.allocator(), &out,
        \\#define __NR_io_setup 0
        \\#define __NR3264_x 5
        \\#define SYS_io_setup 0
        \\/* __NR_close */
        \\  #define   __NR_close  57
        \\#undef __NR_openat
    );
    try std.testing.expectEqualStrings("kw_sys_io_setup\nkw_sys_close\n", out.items);
}

test "what a program may leave to the kernel" {
    try std.testing.expect(isOfKernel("kw_sys_openat"));
    try std.testing.expect(isOfKernel("kw_uk_clone"));
    try std.testing.expect(!isOfKernel("asyncify_other"));
    try std.testing.expect(!isOfKernel("deflate"));
}
