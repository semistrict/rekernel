#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Patch a Zig 0.17.x `lib/zig/std` tree to support `wasm64-linux-musl` on rekernel.

Idempotent: safe to run on a freshly copied `lib/zig` directory. Enables stock
Zig (`zig build-obj -target wasm64-linux-musl --zig-lib-dir <dir>`) and
self-hosted wasm64 Zig to compile full Linux/POSIX Zig programs (including
`rekernel` itself and `zig` itself) with `mmap`-backed allocators, musl libc,
and `kw_uk_syscall`/`kw_uk_clone`/`kw_uk_tls_*` imports.
"""

import pathlib
import sys


def replace_once(path: pathlib.Path, marker: str, old: str, new: str) -> None:
    text = path.read_text()
    if marker in text:
        return
    if old not in text:
        sys.exit(f"{path}: expected snippet not found:\n{old}")
    path.write_text(text.replace(old, new, 1))


WASM64_LINUX_ZIG = """const std = @import("../../std.zig");
const SYS = std.os.linux.SYS;

pub const syscall_arg_t = u64;

extern fn kw_uk_syscall(
    n: u64,
    a1: u64,
    a2: u64,
    a3: u64,
    a4: u64,
    a5: u64,
    a6: u64,
) u64;

extern fn kw_uk_clone(
    func: *const fn (arg: usize) callconv(.c) u8,
    stack: usize,
    flags: u32,
    arg: usize,
    ptid: ?*std.os.linux.pid_t,
    tp: usize,
    ctid: ?*std.os.linux.pid_t,
) usize;

pub fn syscall0(number: SYS) u64 {
    return kw_uk_syscall(@backingInt(number), 0, 0, 0, 0, 0, 0);
}

pub fn syscall1(number: SYS, arg1: syscall_arg_t) u64 {
    return kw_uk_syscall(@backingInt(number), arg1, 0, 0, 0, 0, 0);
}

pub fn syscall2(number: SYS, arg1: syscall_arg_t, arg2: syscall_arg_t) u64 {
    return kw_uk_syscall(@backingInt(number), arg1, arg2, 0, 0, 0, 0);
}

pub fn syscall3(number: SYS, arg1: syscall_arg_t, arg2: syscall_arg_t, arg3: syscall_arg_t) u64 {
    return kw_uk_syscall(@backingInt(number), arg1, arg2, arg3, 0, 0, 0);
}

pub fn syscall4(number: SYS, arg1: syscall_arg_t, arg2: syscall_arg_t, arg3: syscall_arg_t, arg4: syscall_arg_t) u64 {
    return kw_uk_syscall(@backingInt(number), arg1, arg2, arg3, arg4, 0, 0);
}

pub fn syscall5(number: SYS, arg1: syscall_arg_t, arg2: syscall_arg_t, arg3: syscall_arg_t, arg4: syscall_arg_t, arg5: syscall_arg_t) u64 {
    return kw_uk_syscall(@backingInt(number), arg1, arg2, arg3, arg4, arg5, 0);
}

pub fn syscall6(number: SYS, arg1: syscall_arg_t, arg2: syscall_arg_t, arg3: syscall_arg_t, arg4: syscall_arg_t, arg5: syscall_arg_t, arg6: syscall_arg_t) u64 {
    return kw_uk_syscall(@backingInt(number), arg1, arg2, arg3, arg4, arg5, arg6);
}

pub fn clone(
    func: *const fn (arg: usize) callconv(.c) u8,
    stack: usize,
    flags: u32,
    arg: usize,
    ptid: ?*std.os.linux.pid_t,
    tp: usize,
    ctid: ?*std.os.linux.pid_t,
) callconv(.c) usize {
    return kw_uk_clone(func, stack, flags, arg, ptid, tp, ctid);
}

pub const restore = restore_rt;

pub fn restore_rt() callconv(.c) void {}

pub const VDSO = void;

pub const time_t = i64;
"""


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit("usage: patch-zig-wasm64.py <path/to/lib/zig>")
    lib_dir = pathlib.Path(sys.argv[1])
    std_dir = lib_dir / "std"
    if not std_dir.is_dir():
        sys.exit(f"not a Zig lib dir (missing std/): {lib_dir}")

    # 1. std/os/linux/wasm64.zig
    (std_dir / "os" / "linux" / "wasm64.zig").write_text(WASM64_LINUX_ZIG)

    # 2. std/os/linux.zig
    linux_zig = std_dir / "os" / "linux.zig"
    replace_once(
        linux_zig,
        'linux/wasm64.zig',
        '    .aarch64, .aarch64_be => @import("linux/aarch64.zig"),',
        '    .aarch64, .aarch64_be => @import("linux/aarch64.zig"),\n'
        '    .wasm64 => @import("linux/wasm64.zig"),',
    )
    replace_once(
        linux_zig,
        '.aarch64, .aarch64_be, .wasm64 => syscalls.Arm64,',
        '    .aarch64, .aarch64_be => syscalls.Arm64,',
        '    .aarch64, .aarch64_be, .wasm64 => syscalls.Arm64,',
    )
    replace_once(
        linux_zig,
        '.aarch64, .aarch64_be, .wasm64, .arm, .armeb, .thumb, .thumbeb => packed struct(u32) {',
        '    .aarch64, .aarch64_be, .arm, .armeb, .thumb, .thumbeb => packed struct(u32) {\n        TYPE: MAP_TYPE,',
        '    .aarch64, .aarch64_be, .wasm64, .arm, .armeb, .thumb, .thumbeb => packed struct(u32) {\n        TYPE: MAP_TYPE,',
    )
    replace_once(
        linux_zig,
        '.aarch64, .aarch64_be, .wasm64, .arm, .armeb, .thumb, .thumbeb => packed struct(u32) {\n        ACCMODE: ACCMODE = .RDONLY,',
        '    .aarch64, .aarch64_be, .arm, .armeb, .thumb, .thumbeb => packed struct(u32) {\n        ACCMODE: ACCMODE = .RDONLY,',
        '    .aarch64, .aarch64_be, .wasm64, .arm, .armeb, .thumb, .thumbeb => packed struct(u32) {\n        ACCMODE: ACCMODE = .RDONLY,',
    )
    replace_once(
        linux_zig,
        '    .aarch64,\n    .aarch64_be,\n    .wasm64,\n    => 5120,',
        '    .aarch64,\n    .aarch64_be,\n    => 5120,',
        '    .aarch64,\n    .aarch64_be,\n    .wasm64,\n    => 5120,',
    )
    replace_once(
        linux_zig,
        '    .aarch64,\n    .aarch64_be,\n    .wasm64,\n    .loongarch32,',
        '    .aarch64,\n    .aarch64_be,\n    .loongarch32,',
        '    .aarch64,\n    .aarch64_be,\n    .wasm64,\n    .loongarch32,',
    )
    replace_once(
        linux_zig,
        '            .aarch64, .wasm64 => .AARCH64,',
        '            .aarch64 => .AARCH64,',
        '            .aarch64, .wasm64 => .AARCH64,',
    )

    # 3. std/os/linux/tls.zig
    tls_zig = std_dir / "os" / "linux" / "tls.zig"
    replace_once(
        tls_zig,
        '    .wasm64,\n    => .I_original,',
        '    .xtensaeb,\n    => .I_original,',
        '    .xtensaeb,\n    .wasm64,\n    => .I_original,',
    )
    replace_once(
        tls_zig,
        'kw_uk_tls_set',
        '        .aarch64, .aarch64_be => {\n            asm volatile (\n                \\\\ msr tpidr_el0, %[addr]',
        '        .wasm64 => {\n'
        '            const Extern = struct {\n'
        '                extern fn kw_uk_tls_set(usize) void;\n'
        '            };\n'
        '            Extern.kw_uk_tls_set(addr);\n'
        '        },\n'
        '        .aarch64, .aarch64_be => {\n            asm volatile (\n                \\\\ msr tpidr_el0, %[addr]',
    )
    replace_once(
        tls_zig,
        'kw_uk_tls_get',
        '        .aarch64, .aarch64_be => asm (\n            \\\\ mrs %[ret], tpidr_el0',
        '        .wasm64 => (struct {\n'
        '            extern fn kw_uk_tls_get() usize;\n'
        '        }).kw_uk_tls_get(),\n'
        '        .aarch64, .aarch64_be => asm (\n            \\\\ mrs %[ret], tpidr_el0',
    )

    # 4. std/start.zig
    start_zig = std_dir / "start.zig"
    replace_once(
        start_zig,
        'else if (is_wasm and native_os == .linux)',
        '        } else if (is_wasm and native_os == .freestanding) {',
        '        } else if (is_wasm and native_os == .linux) {\n'
        '            if (@hasDecl(root, "main")) @export(&mainWithoutEnv, .{ .name = "__main_argc_argv" });\n'
        '        } else if (is_wasm and native_os == .freestanding) {',
    )
    replace_once(
        start_zig,
        '.wasi, .emscripten, .linux => environ: {',
        '        .wasi, .emscripten => environ: {',
        '        .wasi, .emscripten, .linux => environ: {',
    )
    replace_once(
        start_zig,
        'const is_wasm_non_linux = is_wasm and native_os != .linux;',
        'const use_safe_allocator = !is_wasm and switch (builtin.mode) {',
        'const is_wasm_non_linux = is_wasm and native_os != .linux;\n'
        'const use_safe_allocator = !is_wasm_non_linux and switch (builtin.mode) {',
    )
    replace_once(
        start_zig,
        'else if (is_wasm_non_linux)\n        std.heap.wasm_allocator',
        '    else if (is_wasm)\n        std.heap.wasm_allocator',
        '    else if (is_wasm_non_linux)\n        std.heap.wasm_allocator',
    )
    replace_once(
        start_zig,
        'const arena_backing_allocator = if (is_wasm_non_linux) gpa else std.heap.page_allocator;',
        '    const arena_backing_allocator = if (is_wasm) gpa else std.heap.page_allocator;',
        '    const arena_backing_allocator = if (is_wasm_non_linux) gpa else std.heap.page_allocator;',
    )

    # 5. std/heap.zig
    heap_zig = std_dir / "heap.zig"
    replace_once(
        heap_zig,
        'builtin.target.cpu.arch.isWasm() and builtin.os.tag != .linux',
        'else if (builtin.target.cpu.arch.isWasm()) .{',
        'else if (builtin.target.cpu.arch.isWasm() and builtin.os.tag != .linux) .{',
    )
    # Add `.wasm64 => 4 << 10,` to both page_size_min_default (.linux) and page_size_max_default (.linux).
    heap_text = heap_zig.read_text()
    if ".wasm64 => 4 << 10," not in heap_text:
        target_line = "        .xtensa, .xtensaeb => 4 << 10,"
        count = heap_text.count(target_line)
        if count < 2:
            sys.exit(f"{heap_zig}: expected at least 2 occurrences of {target_line!r}, found {count}")
        heap_text = heap_text.replace(
            target_line,
            target_line + "\n        .wasm64 => 4 << 10,",
        )
        heap_zig.write_text(heap_text)

    # 6. std/debug.zig & std/Thread.zig
    debug_zig = std_dir / "debug.zig"
    replace_once(
        debug_zig,
        'if (builtin.cpu.arch.isWasm()) false else switch (native_os)',
        'pub const have_segfault_handling_support = switch (native_os) {',
        'pub const have_segfault_handling_support = if (builtin.cpu.arch.isWasm()) false else switch (native_os) {',
    )
    thread_zig = std_dir / "Thread.zig"
    replace_once(
        thread_zig,
        'if (builtin.target.cpu.arch.isWasm()) return;',
        '    switch (builtin.target.os.tag) {\n        // TODO: Windows vectored exception handlers',
        '    if (builtin.target.cpu.arch.isWasm()) return;\n'
        '    switch (builtin.target.os.tag) {\n        // TODO: Windows vectored exception handlers',
    )

    # 7. std/Io/Threaded.zig: use Linux FUTEX syscall (not raw wasm memory.atomic.wait32)
    #    on wasm64-linux-musl so blocked threads yield to the Linux kernel scheduler.
    threaded_zig = std_dir / "Io" / "Threaded.zig"
    if threaded_zig.is_file():
        threaded_text = threaded_zig.read_text()
        marker = "else if (builtin.cpu.arch.isWasm() and builtin.os.tag != .linux) {"
        if marker not in threaded_text:
            old_line = "        } else if (builtin.cpu.arch.isWasm()) {"
            count = threaded_text.count(old_line)
            if count < 2:
                sys.exit(f"{threaded_zig}: expected at least 2 occurrences of {old_line!r}, found {count}")
            threaded_zig.write_text(
                threaded_text.replace(
                    old_line,
                    "        } else if (builtin.cpu.arch.isWasm() and builtin.os.tag != .linux) {",
                )
            )


if __name__ == "__main__":
    main()
