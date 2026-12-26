// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Native wasm64 userspace unikernel linker (CONFIG_KW_UNIKERNEL=y, zero ARM):
// Compiles/localizes one or more wasm64 user apps (.c/.zig/.o/.a), links them
// with musl libc + multicall dispatcher + built-in wasm64 AF_VSOCK port
// forwarder directly into Linux 7.3 vmlinux.o via wasm-ld.

const std = @import("std");
const c = std.c;
const GuestCompiler = @import("guest_compiler.zig").GuestCompiler;
const kit_mod = @import("kit.zig");
const multicall = @import("multicall.zig");
const native = @import("native.zig");
const spec = @import("spec.zig");
const wasm_obj = @import("wasm_obj.zig");

pub const LinkUnikernelOptions = struct {
    kit: kit_mod.Kit,
    compiler: GuestCompiler,
    repo_root: []const u8,
    /// Each is one relocatable object (`GuestCompiler.compileApp`).
    apps: []const spec.AppSpec,
    binary_name: []const u8,
    default_cmd: []const []const u8 = &.{},
    env: []const spec.EnvPair = &.{},
    ports: []const spec.PortSpec = &.{},
    output_wasm: []const u8,
    lto: bool = false,
    /// The kernel runs programs from files, each in an address space of its own, on CPUs that are
    /// threads of the host: in the browser, and on a native host whose image has programs. So it
    ///   - has no memory of its own for each process, which would be a process of the host
    ///     (`__uk_cow_start` stays undefined);
    ///   - exports what the programs import (`appendProgramAbi`);
    ///   - connects through its own TCP/IP (`kwnet`), not through sockets of the host (`uk_hnet`),
    ///     which those processes would have.
    runs_programs: bool = false,
    /// Of the kernel's pages, for which the kit has to have one.
    page_size: kit_mod.PageSize = .@"4k",
    /// PID 1 when the command is a program from a file: the function that `guest/init.c` defines.
    /// Without apps, it always is.
    has_init: bool = false,
};

/// Kernel symbols that a position-independent program imports besides `kw_sys_*`
/// (`toolchain.zig`, link mode `pic`), and those that only the host calls.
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

pub const LinkUnikernelResult = struct {
    wasm_path: []u8,
    wasm_bytes: u64,
    is_smp: bool,
    localized_symbols: usize,
};

fn resolveCowFork(kit_cow_fork: ?bool, is_smp: bool, runs_programs: bool) bool {
    if (runs_programs) return false;
    return kit_cow_fork orelse is_smp;
}

fn sanitizeId(arena: std.mem.Allocator, name: []const u8) ![]u8 {
    var out = try arena.alloc(u8, name.len);
    for (name, 0..) |ch, i| {
        out[i] = if (std.ascii.isAlphanumeric(ch)) ch else '_';
    }
    return out;
}

pub fn linkWasmUnikernel(gpa: std.mem.Allocator, io: std.Io, opts: LinkUnikernelOptions) !LinkUnikernelResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    if (opts.apps.len == 0 and !opts.has_init) return error.NoAppsSpecified;

    const compiler = opts.compiler;
    const wasm_ld = compiler.wasm_ld;
    const kernel = try opts.kit.kernel(a, io, opts.page_size) orelse {
        std.debug.print("rekernel: the kit {s} has no kernel with pages of {d} KiB\n", .{ opts.kit.directory, @backingInt(opts.page_size) >> 10 });
        return error.UnikernelKitNotFound;
    };
    const is_smp = kernel.isSmp();
    const cow_fork = resolveCowFork(kernel.cow_fork, is_smp, opts.runs_programs);

    var rand_buf: [6]u8 = undefined;
    io.random(&rand_buf);
    const hex = std.fmt.bytesToHex(rand_buf, .lower);
    const tmp = try std.fmt.allocPrint(a, "{s}/rekernel-uk-{d}-{s}", .{ native.tempBase(), c.getpid(), hex });
    try std.Io.Dir.cwd().createDirPath(io, tmp);
    defer std.Io.Dir.cwd().deleteTree(io, tmp) catch {};

    var prog_specs: std.ArrayList(multicall.MulticallProgramSpec) = .empty;
    var app_local_objs: std.ArrayList([]const u8) = .empty;
    var total_localized: usize = 0;

    for (opts.apps, 0..) |app, idx| {
        const id = try std.fmt.allocPrint(a, "{s}_{d}", .{ try sanitizeId(a, app.name), idx });
        const entry_sym = try std.fmt.allocPrint(a, "kw_prog_{s}_main", .{id});
        const ctor_prefix = try std.fmt.allocPrint(a, "__uk_p{d}_ctor_", .{idx});

        const raw_obj = try std.Io.Dir.cwd().readFileAlloc(io, app.path, a, .unlimited);
        const loc = try wasm_obj.localizeWasmObject(a, raw_obj, .{
            .keep = &.{},
            .renames = &.{
                .{ .from = "main", .to = entry_sym },
                .{ .from = "__main_argc_argv", .to = entry_sym },
                .{ .from = "__main_void", .to = entry_sym },
            },
            .ctor_prefix = ctor_prefix,
            .tag_user_cow_segments = cow_fork,
        });
        total_localized += loc.localized_count;

        const loc_path = try std.fmt.allocPrint(a, "{s}/app_{d}_local.o", .{ tmp, idx });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = loc_path, .data = loc.bytes });
        try app_local_objs.append(a, loc_path);

        var ctor_runner_sym: ?[]const u8 = null;
        if (loc.ctor_names.len > 0) {
            const runner_sym = try std.fmt.allocPrint(a, "kw_prog_{s}_run_ctors", .{id});
            const casm_path = try std.fmt.allocPrint(a, "{s}/app_{d}_ctors.S", .{ tmp, idx });
            const cobj_path = try std.fmt.allocPrint(a, "{s}/app_{d}_ctors.o", .{ tmp, idx });
            const casm = try wasm_obj.generateCtorsAsm(a, runner_sym, loc.ctor_names);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = casm_path, .data = casm });
            try compiler.assemble(a, io, casm_path, cobj_path);
            try app_local_objs.append(a, cobj_path);
            ctor_runner_sym = runner_sym;
        }

        try prog_specs.append(a, .{
            .guest_path = app.guest_path,
            .name = app.name,
            .id = id,
            .entry_symbol = entry_sym,
            .entry_arity = loc.main_arity,
            .ctor_runner_symbol = ctor_runner_sym,
        });
    }

    const guest_sources: []const []const u8 = if (opts.has_init) &.{ "disks", "init" } else &.{"disks"};
    for (guest_sources) |name| {
        const source = try std.fmt.allocPrint(a, "{s}/guest/{s}.c", .{ opts.repo_root, name });
        const object = try std.fmt.allocPrint(a, "{s}/{s}.o", .{ tmp, name });
        try compiler.compileC(a, io, source, object);
        try app_local_objs.append(a, object);
    }

    // Generate & compile multicall dispatcher (includes native wasm64 netd thread).
    // Split execve()/rk_execve_dynamic_wasm() into a lazy --start-lib object so
    // unikernels that never call execve() don't pull kw_uk_syscall/sys_call_table.
    const disp_c = try std.fmt.allocPrint(a, "{s}/multicall_dispatch.c", .{tmp});
    const disp_o = try std.fmt.allocPrint(a, "{s}/multicall_dispatch.o", .{tmp});
    const exec_c = try std.fmt.allocPrint(a, "{s}/multicall_exec.c", .{tmp});
    const exec_o = try std.fmt.allocPrint(a, "{s}/multicall_exec.o", .{tmp});
    const disp_src = try multicall.generateMulticallDispatchC(a, .{
        .programs = prog_specs.items,
        .has_init = opts.has_init,
        .binary_name = opts.binary_name,
        .default_cmd = opts.default_cmd,
        .env = opts.env,
        .ports = opts.ports,
    });
    var has_direct_sys = false;
    for (kernel.inputs) |inp| {
        if (std.mem.endsWith(u8, inp, "libuk_dynsys.a")) {
            has_direct_sys = true;
            break;
        }
    }
    const disp_noexec_src = try std.fmt.allocPrint(a, "{s}{s}#define RK_MULTICALL_NO_EXEC 1\n{s}", .{
        if (has_direct_sys) "#define RK_HAS_DIRECT_SYS 1\n" else "",
        if (cow_fork) "#define RK_COW_FORK 1\n" else "",
        disp_src,
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = disp_c, .data = disp_noexec_src });
    try compiler.compileC(a, io, disp_c, disp_o);

    const exec_marker = "#ifndef RK_MULTICALL_NO_EXEC\n";
    const exec_end_marker = "#endif /* !RK_MULTICALL_NO_EXEC */";
    var has_exec_obj = false;
    if (std.mem.indexOf(u8, disp_src, exec_marker)) |sidx| {
        if (std.mem.indexOf(u8, disp_src[sidx..], exec_end_marker)) |rel_eidx| {
            const exec_body = disp_src[sidx + exec_marker.len .. sidx + rel_eidx];
            const exec_src = try std.fmt.allocPrint(a,
                \\#define _GNU_SOURCE
                \\{s}#include <elf.h>
                \\#include <errno.h>
                \\#include <fcntl.h>
                \\#include <limits.h>
                \\#include <signal.h>
                \\#include <stdint.h>
                \\#include <stdio.h>
                \\#include <stdlib.h>
                \\#include <string.h>
                \\#include <sys/mman.h>
                \\#include <sys/random.h>
                \\#include <sys/stat.h>
                \\#include <unistd.h>
                \\#include "kw_unikernel.h"
                \\extern char **environ;
                \\extern void __init_libc(char **envp, char *pn);
                \\#define RK_AUXV_WORDS 20
                \\extern size_t *rk_write_auxv(size_t *w, size_t random);
                \\extern int rk_describe_tls(size_t *auxv);
                \\extern void __uk_run_user_ctors(void);
                \\extern unsigned char __uk_cow_start[], _end[]; /* with RK_COW_FORK */
                \\typedef int (*kw_prog_tramp_t)(int, char **, char **);
                \\typedef struct {{ const char *path; const char *name; kw_prog_tramp_t tramp; }} kw_prog_entry_t;
                \\extern const kw_prog_entry_t *kw_multicall_lookup(const char *arg);
                \\extern const kw_prog_entry_t *kw_multicall_lookup_exact(const char *arg);
                \\{s}
                \\
            , .{ if (cow_fork) "#define RK_COW_FORK 1\n" else "", exec_body });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exec_c, .data = exec_src });
            try compiler.compileC(a, io, exec_c, exec_o);
            has_exec_obj = true;
        }
    }

    // Relocatable-link user bundle (dispatcher + localized apps + lazy execve + musl libc.a + compiler_rt.a).
    const user_reloc = try std.fmt.allocPrint(a, "{s}/user_bundle.o", .{tmp});
    var r_argv: std.ArrayList([]const u8) = .empty;
    try r_argv.appendSlice(a, &.{ wasm_ld, "-mwasm64", "-r" });
    if (opts.lto) try r_argv.appendSlice(a, &.{ "--lto-O3", "--lto-CGO3" });
    if (is_smp) try r_argv.append(a, "--no-check-features");
    try r_argv.append(a, disp_o);
    try r_argv.appendSlice(a, app_local_objs.items);
    if (has_exec_obj) try r_argv.appendSlice(a, &.{ "--start-lib", exec_o, "--end-lib" });
    try r_argv.append(a, try opts.kit.library(a, "libc.a"));
    const compiler_rt = try opts.kit.library(a, "libcompiler_rt.a");
    if (native.fileExists(io, compiler_rt)) try r_argv.append(a, compiler_rt);
    try r_argv.appendSlice(a, &.{ "-o", user_reloc });
    try native.runChecked(a, io, r_argv.items);

    // Localize the entire user bundle so ZERO symbols collide with Linux 7.3 vmlinux.o!
    const bundle_raw = try std.Io.Dir.cwd().readFileAlloc(io, user_reloc, a, .unlimited);
    const bundle_loc = try wasm_obj.localizeWasmObject(a, bundle_raw, .{
        .keep = &.{ "kw_unikernel_entry", "kw_uk_only_init" },
        .ctor_prefix = "__uk_user_ctor_",
        .tag_user_cow_segments = cow_fork,
    });
    total_localized += bundle_loc.localized_count;

    const bundle_local = try std.fmt.allocPrint(a, "{s}/user_bundle_local.o", .{tmp});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = bundle_local, .data = bundle_loc.bytes });

    // Generate __uk_run_user_ctors.o
    const uctors_asm = try std.fmt.allocPrint(a, "{s}/user_ctors.S", .{tmp});
    const uctors_o = try std.fmt.allocPrint(a, "{s}/user_ctors.o", .{tmp});
    const uctors_src = try wasm_obj.generateCtorsAsm(a, "__uk_run_user_ctors", bundle_loc.ctor_names);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = uctors_asm, .data = uctors_src });
    try compiler.assemble(a, io, uctors_asm, uctors_o);

    // Final link with Linux 7.3 arch/wasm vmlinux.o using link-kit.json!
    if (std.fs.path.dirname(opts.output_wasm)) |parent| {
        if (parent.len > 0) std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    const raw_lds_path = if (std.fs.path.isAbsolute(kernel.lds))
        kernel.lds
    else
        try std.fmt.allocPrint(a, "{s}/{s}", .{ kernel.directory, kernel.lds });

    // In SMP (--shared-memory) builds:
    // 1. wasm-ld requires TLS input sections (.tdata/.tbss with WASM_SEG_FLAG_TLS)
    //    to land in its native .tdata TLS template section rather than being
    //    swallowed into .uk.user.data/.bss.
    // 2. When __uk_cow_start is defined (process-split COW fork()), strip any
    //    pre-__uk_cow_start `.bss..uk_user` catch-all from vmlinux.lds.S so
    //    `*(.uk.user.bss)` stays inside `.uk.user.bss` after `__uk_cow_start`.
    const lds_path = blk: {
        if (!is_smp) break :blk raw_lds_path;
        const lds_text = std.Io.Dir.cwd().readFileAlloc(io, raw_lds_path, a, .unlimited) catch break :blk raw_lds_path;
        const patched = try patchSmpLinkerScript(a, lds_text, cow_fork);
        if (patched == null) break :blk raw_lds_path;
        const patched_lds = try std.fmt.allocPrint(a, "{s}/vmlinux.smp.lds", .{tmp});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = patched_lds, .data = patched.? });
        break :blk patched_lds;
    };

    var kwnet_wrap_o: ?[]const u8 = null;
    if (opts.runs_programs) {
        const wrap_c = try std.fmt.allocPrint(a, "{s}/kwnet_wrap.c", .{tmp});
        const wrap_o = try std.fmt.allocPrint(a, "{s}/kwnet_wrap.o", .{tmp});
        const wrap_src =
            \\extern long __se_sys_connect(long a0, long a1, long a2);
            \\extern long __se_sys_sendto(long a0, long a1, long a2, long a3, long a4, long a5);
            \\extern long __se_sys_sendmsg(long a0, long a1, long a2);
            \\extern int uk_syscall_epilogue_slow(long *retp);
            \\
            \\long __wrap___uk_kstack_connect(long a0, long a1, long a2) {
            \\    long ret;
            \\    for (;;) {
            \\        ret = __se_sys_connect(a0, a1, a2);
            \\        if (!uk_syscall_epilogue_slow(&ret)) return ret;
            \\    }
            \\}
            \\long __wrap___uk_kstack_sendto(long a0, long a1, long a2, long a3, long a4, long a5) {
            \\    long ret;
            \\    for (;;) {
            \\        ret = __se_sys_sendto(a0, a1, a2, a3, a4, a5);
            \\        if (!uk_syscall_epilogue_slow(&ret)) return ret;
            \\    }
            \\}
            \\long __wrap___uk_kstack_sendmsg(long a0, long a1, long a2) {
            \\    long ret;
            \\    for (;;) {
            \\        ret = __se_sys_sendmsg(a0, a1, a2);
            \\        if (!uk_syscall_epilogue_slow(&ret)) return ret;
            \\    }
            \\}
            \\
        ;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wrap_c, .data = wrap_src });
        try compiler.compileC(a, io, wrap_c, wrap_o);
        kwnet_wrap_o = wrap_o;
    }

    var f_argv: std.ArrayList([]const u8) = .empty;
    try f_argv.appendSlice(a, &.{
        wasm_ld,
        "-mwasm64",
        try std.fmt.allocPrint(a, "--script={s}", .{lds_path}),
        "--gc-sections",
    });
    if (opts.lto) try f_argv.appendSlice(a, &.{ "--lto-O3", "--lto-CGO3" });
    if (is_smp) try f_argv.append(a, "--no-check-features");
    if (kwnet_wrap_o != null) {
        try f_argv.appendSlice(a, &.{
            "--wrap=__uk_kstack_connect",
            "--wrap=__uk_kstack_sendto",
            "--wrap=__uk_kstack_sendmsg",
        });
    }
    for (kernel.flags) |flag| {
        // rekernel_host never accesses an exported indirect function table;
        // omitting --export-table lets wasm2c prove the table is statically
        // immutable and emit a compact L1d-resident direct CALL_INDIRECT table.
        if (std.mem.eql(u8, flag, "--export-table")) continue;
        try f_argv.append(a, flag);
    }
    var kit_archives: std.ArrayList([]const u8) = .empty;
    for (kernel.inputs) |inp| {
        const resolved = if (std.mem.startsWith(u8, inp, "-") or std.fs.path.isAbsolute(inp))
            inp
        else
            try std.fmt.allocPrint(a, "{s}/{s}", .{ kernel.directory, inp });
        if (std.mem.endsWith(u8, resolved, ".a")) {
            try kit_archives.append(a, resolved);
        } else {
            try f_argv.append(a, resolved);
        }
    }
    if (opts.runs_programs) try appendProgramAbi(a, io, &f_argv, try std.fmt.allocPrint(a, "{s}/vmlinux.o", .{kernel.directory}));
    try f_argv.appendSlice(a, &.{ bundle_local, uctors_o });
    if (kwnet_wrap_o) |wo| try f_argv.append(a, wo);
    try f_argv.appendSlice(a, kit_archives.items);
    try f_argv.appendSlice(a, &.{ "-o", opts.output_wasm });
    try native.runChecked(a, io, f_argv.items);

    const st = try std.Io.Dir.cwd().statFile(io, opts.output_wasm, .{});
    return .{
        .wasm_path = try gpa.dupe(u8, opts.output_wasm),
        .wasm_bytes = st.size,
        .is_smp = is_smp,
        .localized_symbols = total_localized,
    };
}

/// Patch `vmlinux.lds` for SMP (`--shared-memory`) builds:
/// - Place the programs' thread-local data, which a kernel has none of, in one section.
/// - When `cow_fork` is true (native process-split COW host), inject `__uk_cow_start`
///   and `.uk.user.*` COW segments and strip any pre-`__uk_cow_start` `.bss..uk_user`.
/// - When `cow_fork` is false (`runs_programs`), leave `__uk_cow_start` undefined so SMP
///   bringup and cross-CPU scheduling stay active.
pub fn patchSmpLinkerScript(a: std.mem.Allocator, lds_text: []const u8, cow_fork: bool) !?[]const u8 {
    var cur: []const u8 = lds_text;
    var modified = false;

    if (!cow_fork and std.mem.indexOf(u8, cur, "__uk_cow_start") != null) {
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, cur, '\n');
        var first = true;
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "__uk_cow_start") and
                std.mem.indexOfScalar(u8, trimmed, '=') != null)
            {
                modified = true;
                continue;
            }
            if (!first) try out.append(a, '\n');
            first = false;
            try out.appendSlice(a, line);
        }
        cur = out.items;
    }

    const end_marker = "\n _end = .;";
    if (cow_fork and std.mem.indexOf(u8, cur, "__uk_cow_start") == null) {
        if (std.mem.indexOf(u8, cur, ".bss..uk_user")) |uk_pos| {
            if (std.mem.indexOfPos(u8, cur, uk_pos, "}")) |close_pos| {
                cur = try std.fmt.allocPrint(a, "{s}{s}", .{ cur[0..uk_pos], cur[close_pos + 1 ..] });
                modified = true;
            }
        }
        if (std.mem.indexOf(u8, cur, end_marker)) |end_pos| {
            cur = try std.fmt.allocPrint(
                a,
                "{s}\n . = ALIGN(65536);\n __uk_cow_start = .;\n .uk.user.data : AT(ADDR(.uk.user.data) - 0) {{ *(.uk.user.data .uk.user.data.* .data.uk_*) }}\n .uk.user.bss  : AT(ADDR(.uk.user.bss)  - 0) {{ *(.uk.user.bss  .uk.user.bss.*) }}\n . = ALIGN(65536);\n _end = .;{s}",
                .{ cur[0..end_pos], cur[end_pos + end_marker.len ..] },
            );
            modified = true;
        }
    }

    if (std.mem.indexOf(u8, cur, "__uk_cow_start") != null and
        std.mem.indexOf(u8, cur, ".uk.user.bss") != null)
    {
        if (std.mem.indexOf(u8, cur, ".bss..uk_user")) |uk_pos| {
            const cow_pos = std.mem.indexOf(u8, cur, "__uk_cow_start").?;
            if (uk_pos < cow_pos) {
                if (std.mem.indexOfPos(u8, cur, uk_pos, "}")) |close_pos| {
                    cur = try std.fmt.allocPrint(a, "{s}{s}", .{ cur[0..uk_pos], cur[close_pos + 1 ..] });
                    modified = true;
                }
            }
        }
    }

    if (std.mem.indexOf(u8, cur, ".uk.user.") != null) {
        var cleaned: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, cur, '\n');
        var first = true;
        var stripped_tls = false;
        while (it.next()) |line| {
            var out_line = line;
            if (std.mem.indexOf(u8, line, ".uk.user.") != null and
                (std.mem.indexOf(u8, line, " .tdata .tdata.*") != null or
                    std.mem.indexOf(u8, line, " .tbss  .tbss.*") != null or
                    std.mem.indexOf(u8, line, " .tbss .tbss.*") != null))
            {
                const s1 = try std.mem.replaceOwned(u8, a, out_line, " .tdata .tdata.*", "");
                const s2 = try std.mem.replaceOwned(u8, a, s1, " .tbss  .tbss.*", "");
                out_line = try std.mem.replaceOwned(u8, a, s2, " .tbss .tbss.*", "");
                stripped_tls = true;
            }
            if (!first) try cleaned.append(a, '\n');
            first = false;
            try cleaned.appendSlice(a, out_line);
        }
        if (stripped_tls) {
            cur = cleaned.items;
            modified = true;
        }
    }

    // Before the memory that fork() copies: what is linked is only what a thread's copy starts as.
    if (std.mem.indexOf(u8, cur, ".tdata :") == null) {
        const cow_pos = std.mem.indexOf(u8, cur, "\n __uk_cow_start = .;");
        if (cow_pos orelse std.mem.indexOf(u8, cur, end_marker)) |pos| {
            // That memory starts on a page of any host.
            const alignment = if (cow_pos != null) "\n . = ALIGN(65536);" else "";
            cur = try std.fmt.allocPrint(
                a,
                "{s}\n .tdata : {{ *(.tdata .tdata.* .tbss .tbss.*) }}{s}{s}",
                .{ cur[0..pos], alignment, cur[pos..] },
            );
            modified = true;
        }
    }

    if (!modified) return null;
    return cur;
}

test "patchSmpLinkerScript omits __uk_cow_start when cow_fork is disabled (--target web)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sample_lds =
        \\SECTIONS {
        \\ __init_end = .;
        \\ .bss : { *(.bss) }
        \\ .bss..uk_user : { *(.uk.user.bss) }
        \\ _end = .;
        \\}
    ;

    // --target web passes cow_fork = false: must NOT inject __uk_cow_start, only .tdata.
    const web_patched = (try patchSmpLinkerScript(a, sample_lds, false)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        \\SECTIONS {
        \\ __init_end = .;
        \\ .bss : { *(.bss) }
        \\ .bss..uk_user : { *(.uk.user.bss) }
        \\ .tdata : { *(.tdata .tdata.* .tbss .tbss.*) }
        \\ _end = .;
        \\}
    , web_patched);
    try std.testing.expect(try patchSmpLinkerScript(a, web_patched, false) == null);

    // Native process-split COW host passes cow_fork = true: must inject __uk_cow_start,
    // preserve .tbss inside .tdata, and strip the pre-__uk_cow_start .bss..uk_user catch-all.
    const native_patched = (try patchSmpLinkerScript(a, sample_lds, true)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, native_patched, "__uk_cow_start = .;") != null);
    try std.testing.expect(std.mem.indexOf(u8, native_patched, ".tdata : { *(.tdata .tdata.* .tbss .tbss.*) }\n . = ALIGN(65536);\n __uk_cow_start = .;") != null);
    try std.testing.expect(std.mem.indexOf(u8, native_patched, ".bss..uk_user") == null);
    try std.testing.expect(std.mem.indexOf(u8, native_patched, ".uk.user.data") != null);

    // Preconfigured kit script that already defines __uk_cow_start must have that
    // definition stripped under --target web (cow_fork = false) while keeping layout & .tbss.
    const web_from_cow = (try patchSmpLinkerScript(a, native_patched, false)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, web_from_cow, "__uk_cow_start") == null);
    try std.testing.expect(std.mem.indexOf(u8, web_from_cow, ".tdata : { *(.tdata .tdata.* .tbss .tbss.*) }") != null);
    try std.testing.expect(std.mem.indexOf(u8, web_from_cow, ".uk.user.data") != null);

    // Scripts that already define .tdata (like unkernel/kernel/build.sh kits) must
    // not get a duplicate .tdata output section when injecting __uk_cow_start.
    const pre_tdata_lds =
        \\SECTIONS {
        \\ .bss..uk_user : { *(.uk.user.bss) }
        \\ . = ALIGN(16); .tdata : AT(ADDR(.tdata) - 0) { *(.tdata .tdata.*) }
        \\ . = ALIGN(16); .tbss : AT(ADDR(.tbss) - 0) { *(.tbss .tbss.*) }
        \\ _end = .;
        \\}
    ;
    const pre_tdata_patched = (try patchSmpLinkerScript(a, pre_tdata_lds, true)) orelse return error.TestUnexpectedResult;
    const first_tdata = std.mem.indexOf(u8, pre_tdata_patched, ".tdata :").?;
    try std.testing.expect(std.mem.indexOfPos(u8, pre_tdata_patched, first_tdata + 1, ".tdata :") == null);
    try std.testing.expect(std.mem.indexOf(u8, pre_tdata_patched, "__uk_cow_start = .;") != null);
}

test "resolveCowFork enables COW fork by default for native SMP kits and disables it for programs from files" {
    try std.testing.expect(resolveCowFork(null, true, false));
    try std.testing.expect(!resolveCowFork(null, false, false));
    try std.testing.expect(!resolveCowFork(null, true, true));
    try std.testing.expect(!resolveCowFork(true, true, true));
    try std.testing.expect(!resolveCowFork(false, true, false));
    try std.testing.expect(resolveCowFork(true, true, false));
}
