// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Pure-Zig wasm64-unknown-linux-musl SMP cross-toolchain driver invoked by
// Nixpkgs `crossSystem` (`nix/pkgs.nix`) and by hand.
// Zero Node.js dependency, sub-millisecond startup. Emits relocatable wasm64 .o
// executables, which `rekernel seal` fuses into a unikernel, or programs that
// the unikernel runs from files (`LinkMode`).

const std = @import("std");
const tc_os = @import("tc_os.zig");
const wasm_obj = @import("wasm_obj.zig");
const wasm_pic = @import("wasm_pic.zig");
const wasm_fork = @import("wasm_fork.zig");
const wasm_mmu = @import("wasm_mmu.zig");
const wasm_window = @import("wasm_window.zig");

const TARGET_TRIPLE = "wasm64-unknown-linux-musl";
const CLANG_TARGET = "wasm64-unknown-unknown";

const WASM_FEATURE_FLAGS = [_][]const u8{
    "-mbulk-memory",
    "-matomics",
    "-msimd128",
    "-mextended-const",
    "-mexception-handling",
    "-mllvm",
    "-wasm-enable-sjlj",
};

/// For programs that the kernel loads at any address of its memory (link mode
/// `pic`). Every symbol is the program's own, so no access needs a GOT, and its
/// TLS block is at a fixed offset from the thread pointer (wasm_pic.zig).
const PIC_FLAGS = [_][]const u8{ "-fPIE", "-ftls-model=local-exec" };

/// A program imports the kernel's memory, whose maximum must not be above the one that the
/// import declares. The program uses what the kernel gives it, so declare the most there can be.
const PROGRAM_MAX_MEMORY = "17179869184"; // 16 GiB, the most that wasm-ld and the engines allow

const ALLOWED_KERNEL_UNDEFS = [_][]const u8{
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

fn isAllowedKernelUndef(sym: []const u8) bool {
    if (std.mem.startsWith(u8, sym, "kw_sys_")) return true;
    // crt0_fork.o's, which Asyncify replaces (`ASYNCIFY_ARGS`).
    if (std.mem.startsWith(u8, sym, "asyncify_")) return true;
    for (ALLOWED_KERNEL_UNDEFS) |allowed| {
        if (std.mem.eql(u8, sym, allowed)) return true;
    }
    return false;
}

/// What linking a program (no -r, no -nostdlib) produces.
const LinkMode = enum {
    /// An object with its libraries but not libc.a, for `rekernel seal` to fuse into a unikernel.
    relocatable,
    /// A position-independent program, which the kernel runs from a file, in the kernel's memory
    /// (without `fork()` instrumentation).
    pic,
    /// Position-independent program with automatic `fork()` instrumentation.
    @"pic-fork",
    /// Position-independent program with software MMU isolation (4 GiB virtual address space)
    /// and automatic copy-on-write `fork()` instrumentation.
    @"pic-mmu",
    /// Alias for `pic-mmu` (kept for compatibility).
    @"pic-fork-mmu",
    /// Program with an address space of its own from the host's MMU, for prototype/host-mmu:
    /// `rekernel` itself cannot run it yet.
    @"pic-fork-window",

    fn isPic(mode: LinkMode) bool {
        return mode != .relocatable;
    }

    fn usesFork(mode: LinkMode) bool {
        return mode == .@"pic-fork" or mode == .@"pic-mmu" or mode == .@"pic-fork-mmu" or mode == .@"pic-fork-window";
    }

    fn usesMmu(mode: LinkMode) bool {
        return mode == .@"pic-mmu" or mode == .@"pic-fork-mmu";
    }

    /// Standard modern Wasm exception handling (`try_table`) across all modes:
    /// our pure-Zig `wasm_fork` pass handles `try_table` natively, so every `.o`
    /// file and library shares one uniform compilation ABI.
    fn ehFlag(mode: LinkMode) []const u8 {
        _ = mode;
        return "-wasm-use-legacy-eh=false";
    }
};

const ToolchainEnv = struct {
    kit_dir: []const u8,
    sysroot_dir: []const u8,
    cxx_sysroot_dir: ?[]const u8,
    extra_include_dir: ?[]const u8,
    extra_lib_dir: ?[]const u8,
    clang: []const u8,
    clang_resource_dir: ?[]const u8,
    llvm_bin: []const u8,
    wasm_ld: []const u8,
    pkg_config: ?[]const u8,
    link_mode: LinkMode,
};

fn getEnvOpt(env_map: *const tc_os.EnvMap, key: []const u8) ?[]const u8 {
    return tc_os.getEnvOpt(env_map, key);
}

fn parseLinkMode(raw: ?[]const u8) !LinkMode {
    const mode = raw orelse return .relocatable;
    return std.meta.stringToEnum(LinkMode, mode) orelse error.InvalidLinkMode;
}

fn resolveToolchainEnv(arena: std.mem.Allocator, io: tc_os.Io, env_map: *const tc_os.EnvMap) !ToolchainEnv {
    const kit_dir = getEnvOpt(env_map, "REKERNEL_KIT") orelse
        getEnvOpt(env_map, "KW_UK_KIT") orelse
        return error.MissingUnikernelKit;
    const sysroot_dir = getEnvOpt(env_map, "REKERNEL_SYSROOT") orelse
        getEnvOpt(env_map, "KW_UK_SYSROOT") orelse
        try std.fmt.allocPrint(arena, "{s}/sysroot", .{kit_dir});

    const cxx_sysroot_dir: ?[]const u8 = getEnvOpt(env_map, "REKERNEL_CXX_SYSROOT") orelse blk: {
        const default_cxx = try std.fmt.allocPrint(arena, "{s}/include/c++/v1", .{sysroot_dir});
        if (tc_os.fileExists(io, default_cxx)) break :blk sysroot_dir;
        const kit_cxx = try std.fmt.allocPrint(arena, "{s}/include/c++/v1", .{kit_dir});
        if (tc_os.fileExists(io, kit_cxx)) break :blk kit_dir;
        break :blk null;
    };

    const extra_include_dir = getEnvOpt(env_map, "REKERNEL_EXTRA_INCLUDE");
    const extra_lib_dir = getEnvOpt(env_map, "REKERNEL_EXTRA_LIB");

    const clang = getEnvOpt(env_map, "REKERNEL_WASM_CLANG") orelse
        getEnvOpt(env_map, "KW_UK_CLANG") orelse
        (if (tc_os.is_wasm64)
            return error.WasmClangNotFound
        else
            (tc_os.findInPath(arena, io, "/usr/lib/llvm-22/bin/clang") orelse
                tc_os.findInPath(arena, io, "clang-22") orelse
                tc_os.findInPath(arena, io, "clang") orelse
                return error.WasmClangNotFound));

    const clang_resource_dir = getEnvOpt(env_map, "REKERNEL_CLANG_RESOURCE_DIR");

    const llvm_bin = getEnvOpt(env_map, "REKERNEL_LLVM_BIN") orelse
        getEnvOpt(env_map, "KW_UK_LLVM_BIN") orelse
        (std.fs.path.dirname(clang) orelse "/usr/bin");

    const wasm_ld = getEnvOpt(env_map, "REKERNEL_WASM_LD") orelse
        getEnvOpt(env_map, "KW_UK_WASM_LD") orelse
        tc_os.findInPath(arena, io, try std.fmt.allocPrint(arena, "{s}/bin/wasm-ld", .{kit_dir})) orelse
        tc_os.findInPath(arena, io, try std.fmt.allocPrint(arena, "{s}/wasm-ld", .{llvm_bin})) orelse
        tc_os.findInPath(arena, io, "wasm-ld") orelse
        return error.WasmLdNotFound;

    const pkg_config = getEnvOpt(env_map, "REKERNEL_PKG_CONFIG") orelse
        getEnvOpt(env_map, "KW_UK_PKG_CONFIG") orelse
        tc_os.findInPath(arena, io, "pkgconf") orelse
        (if (tc_os.is_wasm64) null else tc_os.findInPath(arena, io, "pkg-config"));

    const link_mode = parseLinkMode(getEnvOpt(env_map, "REKERNEL_LINK_MODE")) catch {
        const bad = getEnvOpt(env_map, "REKERNEL_LINK_MODE") orelse "";
        const msg = try std.fmt.allocPrint(
            arena,
            "wasm64-unknown-linux-musl-cc: error: invalid REKERNEL_LINK_MODE '{s}' (expected 'relocatable', 'pic', 'pic-fork', 'pic-mmu', 'pic-fork-mmu' or 'pic-fork-window')\n",
            .{bad},
        );
        try tc_os.writeStderr(io, msg);
        return error.InvalidLinkMode;
    };

    return .{
        .kit_dir = kit_dir,
        .sysroot_dir = sysroot_dir,
        .cxx_sysroot_dir = cxx_sysroot_dir,
        .extra_include_dir = extra_include_dir,
        .extra_lib_dir = extra_lib_dir,
        .clang = clang,
        .clang_resource_dir = clang_resource_dir,
        .llvm_bin = llvm_bin,
        .wasm_ld = wasm_ld,
        .pkg_config = pkg_config,
        .link_mode = link_mode,
    };
}

fn splitShellWords(arena: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (quote != 0) {
            if (ch == '\\' and quote == '"' and i + 1 < s.len) {
                i += 1;
                try cur.append(arena, s[i]);
            } else if (ch == quote) {
                quote = 0;
            } else {
                try cur.append(arena, ch);
            }
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            if (cur.items.len > 0) try out.append(arena, try cur.toOwnedSlice(arena));
        } else {
            try cur.append(arena, ch);
        }
    }
    if (cur.items.len > 0) try out.append(arena, try cur.toOwnedSlice(arena));
    return try out.toOwnedSlice(arena);
}

/// The flags that Nix's stdenv passes to compilers in the variable `name`. As its wrapper does,
/// split them only at white space: quotes belong to the flags (`-DSYS_BASHRC="/etc/bashrc"`).
fn nixFlags(arena: std.mem.Allocator, env_map: *const tc_os.EnvMap, comptime name: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ name, name ++ "_FOR_TARGET" }) |variable| {
        var words = std.mem.tokenizeAny(u8, getEnvOpt(env_map, variable) orelse "", " \t\r\n");
        while (words.next()) |word| try out.append(arena, word);
    }
    return try out.toOwnedSlice(arena);
}

fn expandResponseFiles(arena: std.mem.Allocator, io: tc_os.Io, argv: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (argv) |a| {
        if (a.len > 1 and a[0] == '@') {
            const p = a[1..];
            if (tc_os.fileExists(io, p)) {
                const content = try tc_os.readFileAlloc(arena, io, p);
                const words = try splitShellWords(arena, content);
                try out.appendSlice(arena, words);
                continue;
            }
        }
        try out.append(arena, a);
    }
    return try out.toOwnedSlice(arena);
}

fn getClangResourceDir(arena: std.mem.Allocator, io: tc_os.Io, tc: ToolchainEnv, compiler: []const u8) ?[]const u8 {
    if (tc.clang_resource_dir) |rd| return rd;
    // Fast stat probe next to clang (`<prefix>/lib/clang/<major>/include/stddef.h`)
    // to avoid spawning a subprocess on every single compilation unit.
    if (std.fs.path.dirname(compiler)) |bin_dir| {
        if (std.fs.path.dirname(bin_dir)) |prefix| {
            const majors = [_][]const u8{ "22", "21", "20", "23", "19" };
            for (majors) |maj| {
                const probe = std.fmt.allocPrint(arena, "{s}/lib/clang/{s}/include/stddef.h", .{ prefix, maj }) catch continue;
                if (tc_os.fileExists(io, probe)) {
                    return std.fmt.allocPrint(arena, "{s}/lib/clang/{s}", .{ prefix, maj }) catch null;
                }
            }
        }
    }
    const out = tc_os.runCaptureStdout(arena, io, &.{ compiler, "--print-resource-dir" }) orelse return null;
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

fn isWasmMagic(arena: std.mem.Allocator, io: tc_os.Io, path: []const u8) bool {
    return tc_os.isWasmMagic(arena, io, path);
}

const FilteredLdFlags = struct {
    flags: []const []const u8,
    allow_undefined: bool,
};

fn isTwoArgElfLdFlag(f: []const u8) bool {
    const flags = [_][]const u8{
        "-z",               "-rpath",          "-rpath-link",      "-soname",
        "-h",               "-Map",            "--version-script", "--dynamic-list",
        "--dynamic-linker", "-dynamic-linker", "-e",               "--entry",
        "-T",               "--script",        "--auxiliary",      "-f",
        "-m",
    };
    for (flags) |x| {
        if (std.mem.eql(u8, f, x)) return true;
    }
    return false;
}

fn filterLinkerFlags(arena: std.mem.Allocator, raw: []const []const u8) !FilteredLdFlags {
    var out: std.ArrayList([]const u8) = .empty;
    var allow_undef = false;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const f = raw[i];
        if (std.mem.eql(u8, f, "--allow-undefined") or std.mem.eql(u8, f, "--import-undefined")) {
            allow_undef = true;
            continue;
        }
        if (std.mem.eql(u8, f, "-r") or std.mem.eql(u8, f, "--relocatable")) {
            try out.append(arena, "-r");
            continue;
        }
        if (std.mem.eql(u8, f, "-L") or std.mem.eql(u8, f, "-l") or
            std.mem.eql(u8, f, "-u") or std.mem.eql(u8, f, "--undefined") or
            std.mem.eql(u8, f, "--wrap"))
        {
            if (i + 1 < raw.len) {
                try out.append(arena, f);
                i += 1;
                try out.append(arena, raw[i]);
            }
            continue;
        }
        if (std.mem.startsWith(u8, f, "-L") or std.mem.startsWith(u8, f, "-l") or
            std.mem.startsWith(u8, f, "-u") or std.mem.startsWith(u8, f, "--undefined=") or
            std.mem.startsWith(u8, f, "--wrap="))
        {
            try out.append(arena, f);
            continue;
        }
        if (std.mem.eql(u8, f, "--whole-archive") or std.mem.eql(u8, f, "--no-whole-archive")) {
            try out.append(arena, f);
            continue;
        }
        if (isTwoArgElfLdFlag(f)) {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, f, "-")) continue;
        try out.append(arena, f);
    }
    return .{
        .flags = try out.toOwnedSlice(arena),
        .allow_undefined = allow_undef,
    };
}

fn isSkipSingleCompileFlag(f: []const u8) bool {
    const skip = [_][]const u8{
        "-fPIC",              "-fpic",             "-fPIE",       "-fpie",
        "-pie",               "-no-pie",           "-nopie",      "-rdynamic",
        "-export-dynamic",    "-pthread",          "-pthreads",   "-static",
        "-static-libgcc",     "-static-libstdc++", "-static-pie", "-m64",
        "-s",                 "-Bstatic",          "-Bdynamic",   "-Wl,--as-needed",
        "-Wl,--no-as-needed",
    };
    for (skip) |x| {
        if (std.mem.eql(u8, f, x)) return true;
    }
    return false;
}

fn isTwoArgCompileFlag(f: []const u8) bool {
    const flags = [_][]const u8{
        "-I",        "-isystem",  "-iquote", "-idirafter",
        "-include",  "-imacros",  "-D",      "-U",
        "-MT",       "-MQ",       "-MF",     "-Xpreprocessor",
        "-Xclang",   "-mllvm",    "-target", "--target",
        "-isysroot", "--sysroot", "-B",
    };
    for (flags) |x| {
        if (std.mem.eql(u8, f, x)) return true;
    }
    return false;
}

/// What clang defines for a Linux target, which wasm64-unknown-unknown is not one of.
const LINUX_MACRO_FLAGS = [_][]const u8{
    "-D__linux__=1",
    "-D__linux=1",
    "-D__gnu_linux__=1",
    "-D__unix__=1",
    "-D__unix=1",
};

/// Whether the language is the GNU dialect (`-std=gnu17`, or no `-std`), which has the
/// macros `linux` and `unix` too.
fn isGnuMode(compile_flags: []const []const u8) bool {
    var gnu = true;
    for (compile_flags) |f| {
        if (std.mem.eql(u8, f, "-ansi")) gnu = false;
        if (std.mem.startsWith(u8, f, "-std=")) gnu = std.mem.startsWith(u8, f, "-std=gnu");
    }
    return gnu;
}

/// Whether nothing defines `main`. With a program's crt0, libc.a's adapter from
/// `__main_argc_argv` to the other names is there all the same, and lacks one.
fn lacksMain(info: wasm_obj.RelocInspectResult) bool {
    for (info.strong_undefined) |sym| {
        for (wasm_obj.MAIN_SYMBOLS) |name| {
            if (std.mem.eql(u8, sym, name)) return true;
        }
    }
    return !info.has_main;
}

fn appendFilteredUserLdArgs(
    arena: std.mem.Allocator,
    tc: ToolchainEnv,
    out_argv: *std.ArrayList([]const u8),
    ld_args: []const []const u8,
    sysroot_lib_flag: []const u8,
    relocatable: bool,
    nostdlib: bool,
) !void {
    var li: usize = 0;
    while (li < ld_args.len) : (li += 1) {
        const arg = ld_args[li];
        // Skip -l c / -lc / -lgcc_s / -lgcc / -lgcc_eh / -lunwind / -lsupc++ (provided by unikernel musl + compiler_rt + libc++).
        // Remap -lstdc++ -> -lc++ when a libc++ sysroot is available.
        if (std.mem.eql(u8, arg, "-l") and li + 1 < ld_args.len) {
            const lib = ld_args[li + 1];
            if ((!relocatable and !nostdlib and std.mem.eql(u8, lib, "c")) or
                std.mem.eql(u8, lib, "gcc_s") or std.mem.eql(u8, lib, "gcc") or
                std.mem.eql(u8, lib, "gcc_eh") or std.mem.eql(u8, lib, "unwind") or
                std.mem.eql(u8, lib, "supc++"))
            {
                li += 1;
                continue;
            }
            if (tc.cxx_sysroot_dir != null and std.mem.eql(u8, lib, "stdc++")) {
                try out_argv.appendSlice(arena, &.{ "-l", "c++" });
                li += 1;
                continue;
            }
            try out_argv.appendSlice(arena, &.{ arg, lib });
            li += 1;
            continue;
        }
        if ((!relocatable and !nostdlib and std.mem.eql(u8, arg, "-lc")) or
            std.mem.eql(u8, arg, "-lgcc_s") or std.mem.eql(u8, arg, "-lgcc") or
            std.mem.eql(u8, arg, "-lgcc_eh") or std.mem.eql(u8, arg, "-lunwind") or
            std.mem.eql(u8, arg, "-lsupc++"))
        {
            continue;
        }
        if (tc.cxx_sysroot_dir != null and std.mem.eql(u8, arg, "-lstdc++")) {
            try out_argv.append(arena, "-lc++");
            continue;
        }
        try out_argv.append(arena, arg);
    }
    if (!nostdlib) {
        if (tc.extra_lib_dir) |extra_lib| {
            try out_argv.append(arena, try std.fmt.allocPrint(arena, "-L{s}", .{extra_lib}));
        }
        if (tc.cxx_sysroot_dir) |cxx_dir| {
            if (!std.mem.eql(u8, cxx_dir, tc.sysroot_dir)) {
                try out_argv.append(arena, try std.fmt.allocPrint(arena, "-L{s}/lib", .{cxx_dir}));
            }
        }
        try out_argv.append(arena, sysroot_lib_flag);
    }
}

fn linkRelocatableOutput(
    arena: std.mem.Allocator,
    io: tc_os.Io,
    env_map: *const tc_os.EnvMap,
    tc: ToolchainEnv,
    ld_args: []const []const u8,
    out_path: []const u8,
    nostdlib: bool,
    nodefaultlibs: bool,
    allow_undefined: bool,
    relocatable: bool,
) !u8 {
    if (std.fs.path.dirname(out_path)) |dir| {
        if (dir.len > 0) tc_os.createDirPath(arena, io, dir) catch {};
    }

    const sysroot_lib_flag = try std.fmt.allocPrint(arena, "-L{s}/lib", .{tc.sysroot_dir});
    const libc_a = try std.fmt.allocPrint(arena, "{s}/lib/libc.a", .{tc.sysroot_dir});
    const rt_a = try std.fmt.allocPrint(arena, "{s}/lib/libcompiler_rt.a", .{tc.sysroot_dir});

    const is_program = tc.link_mode.isPic() and !relocatable and !nostdlib;
    const crt0_plain = try std.fmt.allocPrint(arena, "{s}/lib/crt0.o", .{tc.sysroot_dir});
    const crt0_fork = try std.fmt.allocPrint(arena, "{s}/lib/crt0_fork.o", .{tc.sysroot_dir});
    const allow_fork = tc.link_mode.usesFork() and tc_os.fileExists(io, crt0_fork);
    const crt0 = if (allow_fork) crt0_fork else crt0_plain;

    var rand_buf: [6]u8 = undefined;
    tc_os.randomBytes(io, &rand_buf);
    const hex = std.fmt.bytesToHex(rand_buf, .lower);

    // Fast direct link path for PIC programs (`pic`, `pic-fork`, `pic-mmu`):
    // invoke `wasm-ld -pie --gc-sections` directly on the user objects/libraries +
    // crt0 + libc.a + libcompiler_rt.a with `--allow-undefined-file` containing
    // ALLOWED_KERNEL_UNDEFS. This avoids two redundant `wasm-ld -r` passes and
    // full relocatable-object inspection on every link.
    if (is_program) {
        _ = nodefaultlibs;
        const syms_path = try std.fmt.allocPrint(arena, "{s}/rk-syms-{d}-{s}.txt", .{ tc_os.tempBase(), tc_os.getPid(), hex });
        defer tc_os.deleteFile(arena, io, syms_path);
        if (!allow_undefined) {
            var syms_buf: std.ArrayList(u8) = .empty;
            for (ALLOWED_KERNEL_UNDEFS) |sym| {
                try syms_buf.appendSlice(arena, sym);
                try syms_buf.append(arena, '\n');
            }
            // Add every `kw_sys_<name>` defined by the sysroot's `bits/syscall.h`
            // (`#define __NR_<name> ...`) so `wasm-ld` accepts all kernel syscall imports
            // in a single direct link pass without a redundant `-r` probe.
            const syscall_h = try std.fmt.allocPrint(arena, "{s}/include/bits/syscall.h", .{tc.sysroot_dir});
            if (tc_os.readFileAlloc(arena, io, syscall_h)) |hdr| {
                var lines = std.mem.splitScalar(u8, hdr, '\n');
                while (lines.next()) |line| {
                    const trimmed = std.mem.trimStart(u8, line, " \t");
                    if (!std.mem.startsWith(u8, trimmed, "#define")) continue;
                    var rest = std.mem.trimStart(u8, trimmed["#define".len..], " \t");
                    if (!std.mem.startsWith(u8, rest, "__NR_")) continue;
                    rest = rest["__NR_".len..];
                    var end: usize = 0;
                    while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) : (end += 1) {}
                    if (end == 0) continue;
                    try syms_buf.appendSlice(arena, "kw_sys_");
                    try syms_buf.appendSlice(arena, rest[0..end]);
                    try syms_buf.append(arena, '\n');
                }
            } else |_| {}
            try tc_os.writeFile(arena, io, syms_path, syms_buf.items);
        }

        var final_argv: std.ArrayList([]const u8) = .empty;
        try final_argv.appendSlice(arena, &.{
            tc.wasm_ld,
            "-mwasm64",
            "--gc-sections",
            "--no-check-features",
            "--no-entry",
            "--import-memory",
            "--shared-memory",
            "--max-memory=" ++ PROGRAM_MAX_MEMORY,
            // wasm_pic.zig drops the exports of the TLS globals again. Function names stay,
            // for the engine's stack traces: a trap in the program has no other trace.
            "--experimental-pic",
            "-pie",
            "--strip-debug",
            "--import-table",
            "--export=" ++ wasm_pic.tls_base_export,
            "--export=" ++ wasm_pic.tls_size_export,
            "--export=" ++ wasm_pic.tls_align_export,
        });
        if (allow_undefined) {
            try final_argv.append(arena, "--allow-undefined");
        } else {
            try final_argv.append(arena, try std.fmt.allocPrint(arena, "--allow-undefined-file={s}", .{syms_path}));
        }
        const crt0_arg_idx = final_argv.items.len;
        try final_argv.append(arena, crt0);
        try appendFilteredUserLdArgs(arena, tc, &final_argv, ld_args, sysroot_lib_flag, false, false);
        if (tc_os.fileExists(io, libc_a)) try final_argv.append(arena, libc_a);
        if (tc_os.fileExists(io, rt_a)) try final_argv.append(arena, rt_a);
        try final_argv.appendSlice(arena, &.{ "-o", out_path });

        const rc3 = try tc_os.runPassthrough(arena, io, env_map, final_argv.items, &.{});
        if (rc3 != 0) {
            tc_os.deleteFile(arena, io, out_path);
            return rc3;
        }
        const gpa = tc_os.backing_allocator;
        var cur: []u8 = try tc_os.readFileAlloc(gpa, io, out_path);
        defer gpa.free(cur);
        // Automatic fork() detection: with `--gc-sections`, `crt0_fork.o`'s `__uk_fork`
        // (and its `asyncify.start_unwind` import) survives ONLY if the program can
        // actually reach `fork()` / `_Fork()`. If not, re-link with plain `crt0.o` so
        // non-forking programs pay zero fork/asyncify overhead. Plain `pic` mode
        // (`allow_fork == false`) never runs `wasm_fork`.
        const uses_fork = allow_fork and try wasm_fork.importsStartUnwind(cur);
        if (!uses_fork and allow_fork) {
            final_argv.items[crt0_arg_idx] = crt0_plain;
            const rc4 = try tc_os.runPassthrough(arena, io, env_map, final_argv.items, &.{});
            if (rc4 != 0) {
                tc_os.deleteFile(arena, io, out_path);
                return rc4;
            }
            gpa.free(cur);
            cur = &.{};
            cur = try tc_os.readFileAlloc(gpa, io, out_path);
        }
        const mmu = tc.link_mode.usesMmu();
        const window = tc.link_mode == .@"pic-fork-window";
        // Fork unwind/rewind comes after wasm_pic (a poll must not switch tasks while unwound)
        // and before wasm_mmu (so wasm_mmu translates the 10 push/pop helpers once instead of
        // per call site). Free each pass's input buffer immediately to keep peak RSS low.
        {
            const program = try wasm_pic.finalizeProgram(gpa, cur, if (window) wasm_window.pic_options else .{});
            gpa.free(cur);
            cur = program.bytes;
        }
        var fork_state: ?u32 = null;
        if (uses_fork) {
            const fork_res = try wasm_fork.instrumentProgram(gpa, cur);
            gpa.free(cur);
            cur = fork_res.bytes;
            fork_state = fork_res.state_global;
        }
        if (mmu) {
            const mmu_res = try wasm_mmu.instrumentProgram(gpa, cur);
            gpa.free(cur);
            cur = mmu_res.bytes;
        }
        if (window) {
            const program = try wasm_window.finalizeProgram(gpa, cur, fork_state);
            gpa.free(cur);
            cur = program;
        }
        try tc_os.writeFile(arena, io, out_path, cur);
        tc_os.chmodExec(arena, io, out_path);
        return 0;
    }

    // 1. Produce clean relocatable wasm64 .o containing app + its package static libs
    //    (e.g. -lz, -lssl, -lonig), WITHOUT baking libc.a into the executable so
    //    `rekernel seal` can fuse multiple Nix packages into one multicall unikernel.
    var out_argv: std.ArrayList([]const u8) = .empty;
    try out_argv.appendSlice(arena, &.{ tc.wasm_ld, "-mwasm64", "-r", "--no-check-features" });
    try appendFilteredUserLdArgs(arena, tc, &out_argv, ld_args, sysroot_lib_flag, relocatable, nostdlib);
    try out_argv.appendSlice(arena, &.{ "-o", out_path });

    const rc1 = try tc_os.runPassthrough(arena, io, env_map, out_argv.items, &.{});
    if (rc1 != 0) return rc1;
    const objects_argc = out_argv.items.len;
    if (relocatable or nostdlib or allow_undefined) return 0;

    // 2. Validate that all strong undefined symbols resolve against sysroot libc.a +
    //    libcompiler_rt.a + ALLOWED_KERNEL_UNDEFS so autoconf/CMake link probes
    //    (`AC_CHECK_FUNCS`, `AC_SEARCH_LIBS`, etc.) fail accurately on missing symbols!
    //    (Also run when `-nodefaultlibs` is passed by rustc, since step 1 omits `-lc`.)
    _ = nodefaultlibs;

    const check_path = try std.fmt.allocPrint(arena, "{s}/rk-ldchk-{d}-{s}.o", .{ tc_os.tempBase(), tc_os.getPid(), hex });
    defer tc_os.deleteFile(arena, io, check_path);

    var chk_argv: std.ArrayList([]const u8) = .empty;
    try chk_argv.appendSlice(arena, &.{ tc.wasm_ld, "-mwasm64", "-r", "--no-check-features" });
    try chk_argv.append(arena, out_path);
    try chk_argv.append(arena, sysroot_lib_flag);
    if (tc_os.fileExists(io, libc_a)) try chk_argv.append(arena, libc_a);
    if (tc_os.fileExists(io, rt_a)) try chk_argv.append(arena, rt_a);
    try chk_argv.appendSlice(arena, &.{ "-o", check_path });

    const info = while (true) {
        const rc2 = try tc_os.runPassthrough(arena, io, env_map, chk_argv.items, &.{});
        if (rc2 != 0) {
            tc_os.deleteFile(arena, io, out_path);
            return rc2;
        }
        const chk_bytes = try tc_os.readFileAlloc(arena, io, check_path);
        const checked = try wasm_obj.inspectRelocatableObject(arena, chk_bytes);
        if (!lacksMain(checked) or out_argv.items.len != objects_argc) break checked;

        // Nothing in step 1 refers to `main`, so one in a static library was left there:
        // link the objects again and ask for it. (Not the first time: an object's own
        // `main` can have another of these names than that of a library.)
        // -r takes no --undefined; this has the same effect, and exports nothing with -r.
        for (wasm_obj.MAIN_SYMBOLS) |name| {
            try out_argv.append(arena, try std.fmt.allocPrint(arena, "--export-if-defined={s}", .{name}));
        }
        const rc = try tc_os.runPassthrough(arena, io, env_map, out_argv.items, &.{});
        if (rc != 0) return rc;
    };

    var missing_count: usize = 0;
    for (info.strong_undefined) |sym| {
        if (!isAllowedKernelUndef(sym)) {
            const msg = try std.fmt.allocPrint(arena, "wasm64-unknown-linux-musl-ld: error: undefined symbol: {s}\n", .{sym});
            try tc_os.writeStderr(io, msg);
            missing_count += 1;
        }
    }
    if (missing_count > 0) {
        tc_os.deleteFile(arena, io, out_path);
        return 1;
    }
    if (!info.has_main) {
        try tc_os.writeStderr(io, "wasm64-unknown-linux-musl-ld: error: undefined symbol: main\n");
        tc_os.deleteFile(arena, io, out_path);
        return 1;
    }

    // Mark executable so install scripts / configure checks see +x bit.
    tc_os.chmodExec(arena, io, out_path);
    return 0;
}

const CcInput = union(enum) {
    src: []const u8,
    obj: []const u8,
    ldflag: []const []const u8,
    wl: []const []const u8,
};

fn handleCc(
    arena: std.mem.Allocator,
    io: tc_os.Io,
    env_map: *const tc_os.EnvMap,
    is_cpp: bool,
    raw_argv: []const []const u8,
) !u8 {
    const tc = try resolveToolchainEnv(arena, io, env_map);
    const argv = try expandResponseFiles(arena, io, raw_argv);

    const compiler: []const u8 = if (is_cpp) blk: {
        const dir = std.fs.path.dirname(tc.clang) orelse "";
        const base = std.fs.path.basename(tc.clang);
        if (std.mem.startsWith(u8, base, "clang") and !std.mem.startsWith(u8, base, "clang++")) {
            const suffix = base["clang".len..];
            break :blk if (dir.len > 0)
                try std.fmt.allocPrint(arena, "{s}/clang++{s}", .{ dir, suffix })
            else
                try std.fmt.allocPrint(arena, "clang++{s}", .{suffix});
        }
        break :blk tc.clang;
    } else tc.clang;

    // Fast-path queries used by autoconf, CMake, Meson, and Nix cc-wrapper.
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-dumpmachine")) {
            try tc_os.writeStdout(io, TARGET_TRIPLE ++ "\n");
            return 0;
        }
    }
    if (argv.len == 1 and (std.mem.eql(u8, argv[0], "-v") or
        std.mem.eql(u8, argv[0], "--version") or
        std.mem.eql(u8, argv[0], "-dumpversion")))
    {
        return tc_os.execOrRun(arena, io, env_map, &.{ compiler, argv[0] }, &.{});
    }
    // Meson probes linker version with `cc -Wl,--version` (no input files).
    {
        var has_wl_version = false;
        var has_non_flag_input = false;
        for (argv) |a| {
            if (std.mem.eql(u8, a, "-Wl,--version") or std.mem.eql(u8, a, "-Wl,-v")) {
                has_wl_version = true;
            } else if (!std.mem.startsWith(u8, a, "-")) {
                has_non_flag_input = true;
            }
        }
        if (has_wl_version and !has_non_flag_input) {
            return tc_os.execOrRun(arena, io, env_map, &.{ tc.wasm_ld, "--version" }, &.{});
        }
    }
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-print-search-dirs") or std.mem.eql(u8, a, "--print-search-dirs") or
            std.mem.eql(u8, a, "-print-resource-dir") or std.mem.eql(u8, a, "--print-resource-dir") or
            std.mem.startsWith(u8, a, "-print-prog-name=") or std.mem.startsWith(u8, a, "--print-prog-name=") or
            std.mem.startsWith(u8, a, "-print-file-name=") or std.mem.startsWith(u8, a, "--print-file-name="))
        {
            var q: std.ArrayList([]const u8) = .empty;
            try q.appendSlice(arena, &.{ compiler, "--target=" ++ CLANG_TARGET });
            try q.appendSlice(arena, argv);
            return tc_os.execOrRun(arena, io, env_map, q.items, &.{});
        }
    }
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-shared")) {
            try tc_os.writeStderr(
                io,
                "wasm64-unknown-linux-musl-cc: error: shared libraries (-shared) are not supported; build static libraries\n",
            );
            return 1;
        }
    }

    var compile_only = false;
    var relocatable = false;
    var nostdlib = false;
    var nodefaultlibs = false;
    var nostdinc = false;
    var nostdincxx = false;
    var nostdlibxx = false;
    var has_custom_exceptions = false;
    var output_path: ?[]const u8 = null;

    var compile_flags: std.ArrayList([]const u8) = .empty;
    var inputs: std.ArrayList(CcInput) = .empty;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "-S") or
            std.mem.eql(u8, a, "-fsyntax-only") or std.mem.eql(u8, a, "-E") or
            std.mem.eql(u8, a, "-M") or std.mem.eql(u8, a, "-MM"))
        {
            compile_only = true;
            try compile_flags.append(arena, a);
            continue;
        }
        if (std.mem.eql(u8, a, "-r") or std.mem.eql(u8, a, "--relocatable")) {
            relocatable = true;
            continue;
        }
        if (std.mem.eql(u8, a, "-o") and i + 1 < argv.len) {
            i += 1;
            output_path = argv[i];
            continue;
        }
        if (std.mem.startsWith(u8, a, "-o") and a.len > 2) {
            output_path = a[2..];
            continue;
        }
        if (std.mem.eql(u8, a, "-x") and i + 1 < argv.len) {
            i += 1;
            try compile_flags.appendSlice(arena, &.{ "-x", argv[i] });
            continue;
        }
        if (std.mem.eql(u8, a, "-nostdlib")) {
            nostdlib = true;
            continue;
        }
        if (std.mem.eql(u8, a, "-nostartfiles")) continue;
        if (std.mem.eql(u8, a, "-nodefaultlibs")) {
            nodefaultlibs = true;
            continue;
        }
        if (std.mem.eql(u8, a, "-nostdinc")) {
            nostdinc = true;
            continue;
        }
        if (std.mem.eql(u8, a, "-nostdinc++")) {
            nostdincxx = true;
            continue;
        }
        if (std.mem.eql(u8, a, "-nostdlib++")) {
            nostdlibxx = true;
            continue;
        }
        if (std.mem.startsWith(u8, a, "-stdlib=")) continue;
        if (std.mem.eql(u8, a, "-fwasm-exceptions") or std.mem.eql(u8, a, "-fexceptions")) {
            has_custom_exceptions = true;
            try compile_flags.append(arena, "-fwasm-exceptions");
            continue;
        }
        if (std.mem.eql(u8, a, "-fno-exceptions")) {
            has_custom_exceptions = true;
            try compile_flags.append(arena, a);
            continue;
        }
        if (isSkipSingleCompileFlag(a) or std.mem.startsWith(u8, a, "-fuse-ld=") or std.mem.startsWith(u8, a, "-Wa,--noexecstack")) {
            continue;
        }
        if (std.mem.startsWith(u8, a, "--target=") or std.mem.startsWith(u8, a, "--sysroot=")) continue;
        if (std.mem.eql(u8, a, "-target") or std.mem.eql(u8, a, "--target") or
            std.mem.eql(u8, a, "--sysroot") or std.mem.eql(u8, a, "-isysroot") or
            std.mem.eql(u8, a, "-B"))
        {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, a, "-B") and a.len > 2) continue;
        if ((std.mem.eql(u8, a, "-L") or std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "-u")) and i + 1 < argv.len) {
            i += 1;
            const pair = try arena.dupe([]const u8, &.{ a, argv[i] });
            try inputs.append(arena, .{ .ldflag = pair });
            continue;
        }
        if (std.mem.startsWith(u8, a, "-L") or std.mem.startsWith(u8, a, "-l") or std.mem.startsWith(u8, a, "-u")) {
            const single = try arena.dupe([]const u8, &.{a});
            try inputs.append(arena, .{ .ldflag = single });
            continue;
        }
        if (std.mem.eql(u8, a, "-Xlinker") and i + 1 < argv.len) {
            i += 1;
            if (std.mem.eql(u8, argv[i], "-r") or std.mem.eql(u8, argv[i], "--relocatable")) relocatable = true;
            const single = try arena.dupe([]const u8, &.{argv[i]});
            try inputs.append(arena, .{ .wl = single });
            continue;
        }
        if (std.mem.startsWith(u8, a, "-Wl,")) {
            var parts: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, a[4..], ',');
            while (it.next()) |part| {
                if (part.len == 0) continue;
                if (std.mem.eql(u8, part, "-r") or std.mem.eql(u8, part, "--relocatable")) relocatable = true;
                try parts.append(arena, part);
            }
            try inputs.append(arena, .{ .wl = try parts.toOwnedSlice(arena) });
            continue;
        }
        if (std.mem.startsWith(u8, a, "-Wp,")) {
            try compile_flags.append(arena, a);
            continue;
        }
        if (isTwoArgCompileFlag(a) and i + 1 < argv.len) {
            i += 1;
            try compile_flags.appendSlice(arena, &.{ a, argv[i] });
            continue;
        }
        if (std.mem.eql(u8, a, "-") or !std.mem.startsWith(u8, a, "-")) {
            if (!std.mem.eql(u8, a, "-") and
                (std.mem.endsWith(u8, a, ".o") or std.mem.endsWith(u8, a, ".a") or
                    std.mem.endsWith(u8, a, ".rlib") or
                    std.mem.endsWith(u8, a, ".lo") or std.mem.endsWith(u8, a, ".obj") or
                    isWasmMagic(arena, io, a)))
            {
                try inputs.append(arena, .{ .obj = a });
            } else {
                try inputs.append(arena, .{ .src = a });
            }
            continue;
        }
        try compile_flags.append(arena, a);
    }

    const nix_cflags_words = try nixFlags(arena, env_map, "NIX_CFLAGS_COMPILE");
    const nix_ld = try filterLinkerFlags(arena, try nixFlags(arena, env_map, "NIX_LDFLAGS"));

    const res_dir = getClangResourceDir(arena, io, tc, compiler);

    var base_flags: std.ArrayList([]const u8) = .empty;
    try base_flags.append(arena, "--target=" ++ CLANG_TARGET);
    try base_flags.appendSlice(arena, &WASM_FEATURE_FLAGS);
    try base_flags.appendSlice(arena, &.{ "-mllvm", tc.link_mode.ehFlag() });
    if (tc.link_mode.isPic()) try base_flags.appendSlice(arena, &PIC_FLAGS);
    try base_flags.appendSlice(arena, &.{
        "-D__unkernel__=1",
        "-D__rekernel__=1",
    });
    try base_flags.appendSlice(arena, &LINUX_MACRO_FLAGS);
    if (isGnuMode(compile_flags.items)) try base_flags.appendSlice(arena, &.{ "-Dlinux=1", "-Dunix=1" });
    if (is_cpp and !has_custom_exceptions) {
        try base_flags.append(arena, if (tc.cxx_sysroot_dir != null) "-fwasm-exceptions" else "-fno-exceptions");
    }
    for (nix_cflags_words) |f| {
        if (isSkipSingleCompileFlag(f) or
            std.mem.startsWith(u8, f, "-fstack-protector") or
            std.mem.startsWith(u8, f, "-fzero-call-used-regs") or
            std.mem.startsWith(u8, f, "-fmacro-prefix-map=")) continue;
        try base_flags.append(arena, f);
    }
    try base_flags.append(arena, "-nostdinc");
    if (is_cpp) try base_flags.append(arena, "-nostdinc++");
    if (!nostdinc) {
        if (is_cpp and !nostdincxx) {
            if (tc.cxx_sysroot_dir) |cxx_dir| {
                const cxx_inc = try std.fmt.allocPrint(arena, "{s}/include/c++/v1", .{cxx_dir});
                if (tc_os.fileExists(io, cxx_inc)) {
                    try base_flags.appendSlice(arena, &.{ "-isystem", cxx_inc });
                }
            }
        }
        try base_flags.appendSlice(arena, &.{ "-isystem", try std.fmt.allocPrint(arena, "{s}/include", .{tc.sysroot_dir}) });
        const uapi_inc = try std.fmt.allocPrint(arena, "{s}/uapi-headers/include", .{tc.kit_dir});
        if (tc_os.fileExists(io, uapi_inc)) {
            try base_flags.appendSlice(arena, &.{ "-isystem", uapi_inc });
        }
        if (res_dir) |rd| {
            try base_flags.appendSlice(arena, &.{ "-isystem", try std.fmt.allocPrint(arena, "{s}/include", .{rd}) });
        }
        if (tc.extra_include_dir) |extra_inc| {
            if (tc_os.fileExists(io, extra_inc)) {
                try base_flags.appendSlice(arena, &.{ "-isystem", extra_inc });
            }
        }
    }
    try base_flags.append(arena, "-Qunused-arguments");

    if (compile_only or inputs.items.len == 0) {
        var cmd: std.ArrayList([]const u8) = .empty;
        try cmd.append(arena, compiler);
        try cmd.appendSlice(arena, base_flags.items);
        try cmd.appendSlice(arena, compile_flags.items);
        for (inputs.items) |inp| {
            switch (inp) {
                .src => |p| try cmd.append(arena, p),
                .obj => |p| try cmd.append(arena, p),
                else => {},
            }
        }
        if (output_path) |op| try cmd.appendSlice(arena, &.{ "-o", op });
        return tc_os.execOrRun(arena, io, env_map, cmd.items, &.{});
    }

    // Compile source files to temp .o files, preserving exact argument/library order.
    var rand_buf: [6]u8 = undefined;
    tc_os.randomBytes(io, &rand_buf);
    const hex = std.fmt.bytesToHex(rand_buf, .lower);
    const work = try std.fmt.allocPrint(arena, "{s}/rk-cc-{d}-{s}", .{ tc_os.tempBase(), tc_os.getPid(), hex });
    try tc_os.createDirPath(arena, io, work);
    defer tc_os.deleteTree(arena, io, work);

    var ld_args: std.ArrayList([]const u8) = .empty;
    var allow_undef = nix_ld.allow_undefined;
    var pending_wl: std.ArrayList([]const u8) = .empty;
    var src_idx: usize = 0;

    for (inputs.items) |inp| {
        switch (inp) {
            .wl => |parts| {
                try pending_wl.appendSlice(arena, parts);
                continue;
            },
            else => {},
        }
        if (pending_wl.items.len > 0) {
            const flt = try filterLinkerFlags(arena, pending_wl.items);
            if (flt.allow_undefined) allow_undef = true;
            try ld_args.appendSlice(arena, flt.flags);
            pending_wl.clearRetainingCapacity();
        }
        switch (inp) {
            .src => |src_path| {
                const obj = try std.fmt.allocPrint(arena, "{s}/u{d}.o", .{ work, src_idx });
                src_idx += 1;
                var c_argv: std.ArrayList([]const u8) = .empty;
                try c_argv.append(arena, compiler);
                try c_argv.appendSlice(arena, base_flags.items);
                try c_argv.appendSlice(arena, compile_flags.items);
                try c_argv.appendSlice(arena, &.{ "-c", src_path, "-o", obj });
                const rc = try tc_os.runPassthrough(arena, io, env_map, c_argv.items, &.{});
                if (rc != 0) return rc;
                try ld_args.append(arena, obj);
            },
            .obj => |obj_path| try ld_args.append(arena, obj_path),
            .ldflag => |pair| try ld_args.appendSlice(arena, pair),
            .wl => unreachable,
        }
    }
    if (pending_wl.items.len > 0) {
        const flt = try filterLinkerFlags(arena, pending_wl.items);
        if (flt.allow_undefined) allow_undef = true;
        try ld_args.appendSlice(arena, flt.flags);
    }
    try ld_args.appendSlice(arena, nix_ld.flags);
    if (is_cpp and !relocatable and !nostdlib and !nodefaultlibs and !nostdlibxx) {
        if (tc.cxx_sysroot_dir) |cxx_dir| {
            const libcxx_a = try std.fmt.allocPrint(arena, "{s}/lib/libc++.a", .{cxx_dir});
            if (tc_os.fileExists(io, libcxx_a)) {
                try ld_args.append(arena, libcxx_a);
            }
            const libcxxabi_a = try std.fmt.allocPrint(arena, "{s}/lib/libc++abi.a", .{cxx_dir});
            if (tc_os.fileExists(io, libcxxabi_a)) {
                try ld_args.append(arena, libcxxabi_a);
            }
        }
    }

    return linkRelocatableOutput(
        arena,
        io,
        env_map,
        tc,
        ld_args.items,
        output_path orelse "a.out",
        nostdlib,
        nodefaultlibs,
        allow_undef,
        relocatable,
    );
}

fn handleLd(
    arena: std.mem.Allocator,
    io: tc_os.Io,
    env_map: *const tc_os.EnvMap,
    raw_argv: []const []const u8,
) !u8 {
    const tc = try resolveToolchainEnv(arena, io, env_map);
    const argv = try expandResponseFiles(arena, io, raw_argv);
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            return tc_os.execOrRun(arena, io, env_map, &.{ tc.wasm_ld, "--version" }, &.{});
        }
    }
    var out_path: []const u8 = "a.out";
    var relocatable = false;
    var raw_flags: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if ((std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--output")) and i + 1 < argv.len) {
            i += 1;
            out_path = argv[i];
            continue;
        }
        if (std.mem.startsWith(u8, a, "--output=")) {
            out_path = a["--output=".len..];
            continue;
        }
        if (std.mem.eql(u8, a, "-r") or std.mem.eql(u8, a, "--relocatable")) {
            relocatable = true;
            continue;
        }
        try raw_flags.append(arena, a);
    }
    const flt = try filterLinkerFlags(arena, raw_flags.items);
    return linkRelocatableOutput(arena, io, env_map, tc, flt.flags, out_path, true, true, flt.allow_undefined, relocatable);
}

fn handleBinutil(
    arena: std.mem.Allocator,
    io: tc_os.Io,
    env_map: *const tc_os.EnvMap,
    tool: []const u8,
    raw_argv: []const []const u8,
) !u8 {
    const tc = try resolveToolchainEnv(arena, io, env_map);
    if (std.mem.eql(u8, tool, "strip")) {
        // Never strip wasm relocatable objects (would destroy linking custom section).
        const argv = try expandResponseFiles(arena, io, raw_argv);
        var has_file = false;
        var all_wasm = true;
        for (argv) |a| {
            if (!std.mem.startsWith(u8, a, "-")) {
                has_file = true;
                if (!isWasmMagic(arena, io, a)) all_wasm = false;
            }
        }
        if (has_file and all_wasm) return 0;
        const bin = tc_os.findInPath(arena, io, try std.fmt.allocPrint(arena, "{s}/llvm-strip", .{tc.llvm_bin})) orelse
            tc_os.findInPath(arena, io, "llvm-strip") orelse return 0;
        var cmd: std.ArrayList([]const u8) = .empty;
        try cmd.append(arena, bin);
        try cmd.appendSlice(arena, argv);
        return tc_os.execOrRun(arena, io, env_map, cmd.items, &.{});
    }

    if (std.mem.eql(u8, tool, "pkg-config")) {
        const pc = tc.pkg_config orelse return error.PkgConfigNotFound;
        var overrides: [1]tc_os.EnvOverride = undefined;
        var override_len: usize = 0;
        if (getEnvOpt(env_map, "PKG_CONFIG_LIBDIR") == null) {
            const pc_dir = if (tc.extra_lib_dir) |extra_lib|
                try std.fmt.allocPrint(arena, "{s}/pkgconfig:{s}/share/pkgconfig:{s}/lib/pkgconfig", .{ extra_lib, tc.kit_dir, tc.sysroot_dir })
            else
                try std.fmt.allocPrint(arena, "{s}/lib/pkgconfig", .{tc.sysroot_dir});
            overrides[0] = .{ .key = "PKG_CONFIG_LIBDIR", .value = pc_dir };
            override_len = 1;
        }
        var cmd: std.ArrayList([]const u8) = .empty;
        try cmd.appendSlice(arena, &.{ pc, "--static" });
        try cmd.appendSlice(arena, raw_argv);
        return tc_os.execOrRun(arena, io, env_map, cmd.items, overrides[0..override_len]);
    }

    const llvm_name = try std.fmt.allocPrint(arena, "llvm-{s}", .{tool});
    const bin = tc_os.findInPath(arena, io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ tc.llvm_bin, llvm_name })) orelse
        tc_os.findInPath(arena, io, llvm_name) orelse
        return error.LlvmToolNotFound;
    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.append(arena, bin);
    try cmd.appendSlice(arena, raw_argv);
    return tc_os.execOrRun(arena, io, env_map, cmd.items, &.{});
}

/// What runToolchainCommand() can be, for a usage text.
pub const MODES = "<cc|c++|ld|ar|ranlib|nm|strip|objdump|readelf|pkg-config>";

pub fn runToolchainCommand(
    arena: std.mem.Allocator,
    io: tc_os.Io,
    env_map: *const tc_os.EnvMap,
    mode: []const u8,
    args: []const []const u8,
) !u8 {
    if (std.mem.eql(u8, mode, "cc")) return handleCc(arena, io, env_map, false, args);
    if (std.mem.eql(u8, mode, "c++")) return handleCc(arena, io, env_map, true, args);
    if (std.mem.eql(u8, mode, "ld")) return handleLd(arena, io, env_map, args);
    if (std.mem.eql(u8, mode, "ar") or std.mem.eql(u8, mode, "ranlib") or
        std.mem.eql(u8, mode, "nm") or std.mem.eql(u8, mode, "strip") or
        std.mem.eql(u8, mode, "objdump") or std.mem.eql(u8, mode, "readelf") or
        std.mem.eql(u8, mode, "pkg-config"))
    {
        return handleBinutil(arena, io, env_map, mode, args);
    }
    try tc_os.writeStderr(
        io,
        "usage: rekernel _toolchain <cc|c++|ld|ar|ranlib|nm|strip|objdump|readelf|pkg-config> [args...]\n",
    );
    return 2;
}

test "filterLinkerFlags strips ELF-only flags and keeps library search flags" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const flt = try filterLinkerFlags(a, &.{
        "-z",          "relro",             "-rpath",          "/nix/store/x/lib", "-L/tmp/lib",         "-lz",
        "--as-needed", "--allow-undefined", "--whole-archive", "foo.a",            "--no-whole-archive",
    });
    try std.testing.expect(flt.allow_undefined);
    try std.testing.expectEqual(@as(usize, 5), flt.flags.len);
    try std.testing.expectEqualStrings("-L/tmp/lib", flt.flags[0]);
    try std.testing.expectEqualStrings("-lz", flt.flags[1]);
    try std.testing.expectEqualStrings("--whole-archive", flt.flags[2]);
    try std.testing.expectEqualStrings("foo.a", flt.flags[3]);
    try std.testing.expectEqualStrings("--no-whole-archive", flt.flags[4]);
}

test "nixFlags keeps quotes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env_map = std.process.Environ.Map.init(arena);
    try env_map.put("NIX_CFLAGS_COMPILE", "-DSYS_BASHRC=\"/etc/bashrc\"\n  -O2 ");
    try env_map.put("NIX_CFLAGS_COMPILE_FOR_TARGET", "-g");
    const flags = try nixFlags(arena, &env_map, "NIX_CFLAGS_COMPILE");
    try std.testing.expectEqual(3, flags.len);
    try std.testing.expectEqualStrings("-DSYS_BASHRC=\"/etc/bashrc\"", flags[0]);
    try std.testing.expectEqualStrings("-O2", flags[1]);
    try std.testing.expectEqualStrings("-g", flags[2]);
}

test "isGnuMode follows the last -std" {
    try std.testing.expect(isGnuMode(&.{"-O2"}));
    try std.testing.expect(isGnuMode(&.{ "-std=c99", "-std=gnu11" }));
    try std.testing.expect(!isGnuMode(&.{ "-std=gnu11", "-std=c++17" }));
    try std.testing.expect(!isGnuMode(&.{"-ansi"}));
}

test "lacksMain sees through the adapter of libc.a" {
    var none = [_][]const u8{};
    var printf = [_][]const u8{"printf"};
    var adapted = [_][]const u8{ "printf", "main" };
    try std.testing.expect(!lacksMain(.{ .strong_undefined = &none, .has_main = true }));
    try std.testing.expect(!lacksMain(.{ .strong_undefined = &printf, .has_main = true }));
    try std.testing.expect(lacksMain(.{ .strong_undefined = &printf, .has_main = false }));
    try std.testing.expect(lacksMain(.{ .strong_undefined = &adapted, .has_main = true }));
}

test "parseLinkMode accepts valid modes and rejects typos" {
    try std.testing.expectEqual(LinkMode.relocatable, try parseLinkMode(null));
    try std.testing.expectEqual(LinkMode.relocatable, try parseLinkMode("relocatable"));
    try std.testing.expectEqual(LinkMode.pic, try parseLinkMode("pic"));
    try std.testing.expectEqual(LinkMode.@"pic-fork", try parseLinkMode("pic-fork"));
    try std.testing.expectError(error.InvalidLinkMode, parseLinkMode("standalne"));
}
