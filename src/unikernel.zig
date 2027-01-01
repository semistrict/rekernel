// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Links the guest's kernel: `vmlinux.o` of a kit, what the guest does before and besides its programs (`guest/`), the
//! C library for that, and with it at most one program (`image_apps.zig`).

const std = @import("std");
const c = std.c;
const GuestCompiler = @import("guest_compiler.zig").GuestCompiler;
const image_source = @import("image_source.zig");
const kit_mod = @import("kit.zig");
const native = @import("native.zig");
const spec = @import("spec.zig");
const wasm_obj = @import("wasm_obj.zig");

pub const Options = struct {
    kit: kit_mod.Kit,
    compiler: GuestCompiler,
    repo_root: []const u8,
    /// A relocatable object (`GuestCompiler.compileApp`): the only program that there is, or PID 1 of others. If null,
    /// that is `guest/init.c`.
    program: ?spec.AppSpec,
    /// The kernel runs programs from files, each in an address space of its own, for which it exports what they import
    /// (`appendProgramAbi`).
    runs_files: bool,
    name: []const u8,
    command: []const []const u8 = &.{},
    environment: []const spec.EnvPair = &.{},
    output_wasm: []const u8,
    lto: bool = false,
    /// Of the kernel's pages, for which the kit has to have one.
    page_size: kit_mod.PageSize = .@"4k",
};

/// Kernel symbols that a program from a file imports besides `kw_sys_*` (`program_link.zig`), and those that only the
/// host calls.
const PROGRAM_ABI = [_][]const u8{
    "__stack_pointer",
    "kw_uk_tls",
    "kw_uk_tls_get",
    "kw_uk_tls_set",
    "kw_uk_syscall",
    "kw_uk_clone",
    "kw_uk_unmap_exit",
    "kw_uk_poll",
    "kw_uk_preempt",
    "kw_uk_fork_stack",
    "kw_uk_trap",
    "kw_uk_yield",
    "kw_uk_program_ended",
};

const PROGRAM_ABI_OPTIONAL = [_][]const u8{
    "kw_uk_usp",
    "kw_uk_mmu_fault_pfn",
};

/// Have the linked kernel offer programs its system calls, and a function table that the host
/// extends with theirs (`unkernel/js/core/programs.ts`).
fn appendProgramAbi(a: std.mem.Allocator, io: std.Io, argv: *std.ArrayList([]const u8), vmlinux_o: []const u8) !void {
    try argv.appendSlice(a, &.{ "--export-table", "--growable-table" });
    for (PROGRAM_ABI) |sym| try argv.append(a, try std.fmt.allocPrint(a, "--export={s}", .{sym}));
    for (PROGRAM_ABI_OPTIONAL) |sym| try argv.append(a, try std.fmt.allocPrint(a, "--export-if-defined={s}", .{sym}));
    const object = try std.Io.Dir.cwd().readFileAlloc(io, vmlinux_o, a, .unlimited);
    for ((try wasm_obj.inspectRelocatableObject(a, object)).defined_functions) |sym| {
        if (std.mem.startsWith(u8, sym, "kw_sys_"))
            try argv.append(a, try std.fmt.allocPrint(a, "--export={s}", .{sym}));
    }
}

/// The guest's part of what is linked, in a directory of its own.
const Guest = struct {
    a: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    directory: []const u8,
    objects: std.ArrayList([]const u8) = .empty,

    fn file(guest: *Guest, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(guest.a, "{s}/{s}", .{ guest.directory, name });
    }

    fn write(guest: *Guest, name: []const u8, data: []const u8) ![]const u8 {
        const path = try guest.file(name);
        try std.Io.Dir.cwd().writeFile(guest.io, .{ .sub_path = path, .data = data });
        return path;
    }

    fn compile(guest: *Guest, name: []const u8, source: []const u8) !void {
        const object = try guest.file(try std.fmt.allocPrint(guest.a, "{s}.o", .{name}));
        try guest.options.compiler.compileC(guest.a, guest.io, source, object);
        try guest.objects.append(guest.a, object);
    }

    /// A function that calls all constructors of an object, whose linker would have the kernel call them.
    fn constructors(guest: *Guest, function: []const u8, names: []const []const u8) ![]const u8 {
        const source = try guest.write(
            try std.fmt.allocPrint(guest.a, "{s}.S", .{function}),
            try wasm_obj.generateCtorsAsm(guest.a, function, names),
        );
        const object = try guest.file(try std.fmt.allocPrint(guest.a, "{s}.o", .{function}));
        try guest.options.compiler.assemble(guest.a, guest.io, source, object);
        return object;
    }

    /// Adds the program with no name of its own but that of its main(), so that none is one of the C library's.
    fn addProgram(guest: *Guest, program: spec.AppSpec) !image_source.Program {
        const main = "rk_program_main";
        const run_constructors = "rk_program_constructors";
        const object = try std.Io.Dir.cwd().readFileAlloc(guest.io, program.path, guest.a, .unlimited);
        const local = try wasm_obj.localizeWasmObject(guest.a, object, .{
            .keep = &.{},
            .renames = &.{
                .{ .from = "main", .to = main },
                .{ .from = "__main_argc_argv", .to = main },
                .{ .from = "__main_void", .to = main },
            },
            .ctor_prefix = "__uk_p0_ctor_",
        });
        try guest.objects.append(guest.a, try guest.write("app.o", local.bytes));
        try guest.objects.append(guest.a, try guest.constructors(run_constructors, local.ctor_names));
        return .{ .path = program.guest_path, .name = program.name, .main = main, .arity = local.main_arity, .constructors = run_constructors };
    }

    /// All in one object, which has no name in common with the kernel but its entry, and one that calls its
    /// constructors.
    fn link(guest: *Guest) ![2][]const u8 {
        const options = guest.options;
        const a = guest.a;
        const program = if (options.program) |program| try guest.addProgram(program) else null;
        const sources = try std.fmt.allocPrint(a, "{s}/guest", .{options.repo_root});
        for ([_][]const u8{ "entry", "disks", "net", if (program != null) "program" else "init" }) |name|
            try guest.compile(name, try std.fmt.allocPrint(a, "{s}/{s}.c", .{ sources, name }));
        try guest.compile("image", try guest.write("image.c", try image_source.generate(a, .{
            .headers = sources,
            .name = options.name,
            .page_size = @backingInt(options.page_size),
            .command = options.command,
            .environment = options.environment,
            .program = program,
            .runs_files = options.runs_files,
        })));

        const together = try guest.file("guest.o");
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ options.compiler.wasm_ld, "-mwasm64", "-r", "--no-check-features" });
        if (options.lto) try argv.appendSlice(a, &.{ "--lto-O3", "--lto-CGO3" });
        try argv.appendSlice(a, guest.objects.items);
        try argv.append(a, try options.kit.library(a, "libc.a"));
        const compiler_rt = try options.kit.library(a, "libcompiler_rt.a");
        if (native.fileExists(guest.io, compiler_rt)) try argv.append(a, compiler_rt);
        try argv.appendSlice(a, &.{ "-o", together });
        try native.runChecked(a, guest.io, argv.items);

        const local = try wasm_obj.localizeWasmObject(a, try std.Io.Dir.cwd().readFileAlloc(guest.io, together, a, .unlimited), .{
            .keep = &.{ "kw_unikernel_entry", "kw_uk_only_init" },
            .ctor_prefix = "__uk_user_ctor_",
        });
        return .{ try guest.write("guest_local.o", local.bytes), try guest.constructors("__uk_run_user_ctors", local.ctor_names) };
    }
};

/// Writes `Options.output_wasm`.
pub fn link(gpa: std.mem.Allocator, io: std.Io, options: Options) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const kernel = try options.kit.kernel(a, io, options.page_size) orelse {
        std.debug.print("rekernel: the kit {s} has no kernel with pages of {d} KiB\n", .{ options.kit.directory, @backingInt(options.page_size) >> 10 });
        return error.UnikernelKitNotFound;
    };

    var rand_buf: [6]u8 = undefined;
    io.random(&rand_buf);
    const tmp = try std.fmt.allocPrint(a, "{s}/rekernel-uk-{d}-{s}", .{ native.tempBase(), c.getpid(), std.fmt.bytesToHex(rand_buf, .lower) });
    try std.Io.Dir.cwd().createDirPath(io, tmp);
    defer std.Io.Dir.cwd().deleteTree(io, tmp) catch {};
    var guest: Guest = .{ .a = a, .io = io, .options = &options, .directory = tmp };
    const guest_objects = try guest.link();

    if (std.fs.path.dirname(options.output_wasm)) |parent| {
        if (parent.len > 0) std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{
        options.compiler.wasm_ld,
        "-mwasm64",
        try std.fmt.allocPrint(a, "--script={s}", .{try kernel.file(a, kernel.lds)}),
        "--gc-sections",
        "--no-check-features",
    });
    if (options.lto) try argv.appendSlice(a, &.{ "--lto-O3", "--lto-CGO3" });
    for (kernel.flags) |flag| {
        // No host needs the function table of a kernel without programs from files;
        // omitting --export-table lets wasm2c prove the table is statically
        // immutable and emit a compact L1d-resident direct CALL_INDIRECT table.
        if (!std.mem.eql(u8, flag, "--export-table")) try argv.append(a, flag);
    }
    // An archive is for what those before it have not defined.
    var archives: std.ArrayList([]const u8) = .empty;
    for (kernel.inputs) |input| {
        const list = if (std.mem.endsWith(u8, input, ".a")) &archives else &argv;
        try list.append(a, if (std.mem.startsWith(u8, input, "-")) input else try kernel.file(a, input));
    }
    if (options.runs_files) try appendProgramAbi(a, io, &argv, try kernel.file(a, "vmlinux.o"));
    try argv.appendSlice(a, &guest_objects);
    try argv.appendSlice(a, archives.items);
    try argv.appendSlice(a, &.{ "-o", options.output_wasm });
    try native.runChecked(a, io, argv.items);
}
