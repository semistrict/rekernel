// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Standalone self-hosted wasm64-unknown-linux-musl `rekernel-toolchain` multicall
// binary. Symlink `cc`, `gcc`, `clang`, `c++`, `g++`, `clang++`, `ld`, `ar`,
// `ranlib`, `nm`, `strip`, `objdump`, `readelf`, `pkg-config` (and their
// `wasm64-unknown-linux-musl-*` aliases) directly to this binary for zero shell
// wrapper overhead and zero fork() overhead.

const std = @import("std");
const tc_os = @import("tc_os.zig");
const toolchain = @import("toolchain.zig");

extern fn abort() noreturn;

pub const panic = std.debug.FullPanic(guestPanic);

fn guestPanic(msg: []const u8, _: ?usize) noreturn {
    tc_os.writeStderr({}, "rekernel-toolchain panic: ") catch {};
    tc_os.writeStderr({}, msg) catch {};
    tc_os.writeStderr({}, "\n") catch {};
    abort();
}

const c_allocator = tc_os.backing_allocator;

fn modeFromArgv0(argv0: []const u8) ?[]const u8 {
    var base = std.fs.path.basename(argv0);
    if (std.mem.startsWith(u8, base, "wasm64-unknown-linux-musl-")) {
        base = base["wasm64-unknown-linux-musl-".len..];
    }
    if (std.mem.eql(u8, base, "cc") or std.mem.eql(u8, base, "gcc") or std.mem.eql(u8, base, "clang")) {
        return "cc";
    }
    if (std.mem.eql(u8, base, "c++") or std.mem.eql(u8, base, "g++") or std.mem.eql(u8, base, "clang++")) {
        return "c++";
    }
    const direct = [_][]const u8{
        "ld", "ar", "ranlib", "nm", "strip", "objdump", "readelf", "pkg-config",
    };
    for (direct) |m| {
        if (std.mem.eql(u8, base, m)) return m;
    }
    return null;
}

fn detectPrefix(arena: std.mem.Allocator, argv0: []const u8) []const u8 {
    if (tc_os.readSelfExe(arena)) |self_path| {
        if (std.fs.path.dirname(self_path)) |bin_dir| {
            if (std.fs.path.dirname(bin_dir)) |prefix| {
                if (prefix.len > 0) return prefix;
            }
        }
    }
    if (std.fs.path.dirname(argv0)) |bin_dir| {
        if (std.fs.path.dirname(bin_dir)) |prefix| {
            if (prefix.len > 0) return prefix;
        }
    }
    return "/opt/w64";
}

fn configureGuestDefaults(arena: std.mem.Allocator, env_map: *tc_os.GuestEnv, prefix: []const u8) !void {
    try env_map.setDefault(arena, "REKERNEL_KIT", prefix);
    try env_map.setDefault(arena, "REKERNEL_LINK_MODE", "pic-mmu");

    const sysroot = try std.fmt.allocPrint(arena, "{s}/sysroot", .{prefix});
    if (tc_os.fileExists({}, sysroot)) {
        try env_map.setDefault(arena, "REKERNEL_SYSROOT", sysroot);
    }

    const cxx_inc = try std.fmt.allocPrint(arena, "{s}/include/c++/v1", .{prefix});
    if (tc_os.fileExists({}, cxx_inc)) {
        try env_map.setDefault(arena, "REKERNEL_CXX_SYSROOT", prefix);
    }

    const libexec_llvm = try std.fmt.allocPrint(arena, "{s}/libexec/llvm", .{prefix});
    const libexec_clang = try std.fmt.allocPrint(arena, "{s}/libexec/llvm/clang", .{prefix});
    const libexec_ld = try std.fmt.allocPrint(arena, "{s}/libexec/llvm/wasm-ld", .{prefix});
    if (tc_os.fileExists({}, libexec_clang)) {
        try env_map.setDefault(arena, "REKERNEL_WASM_CLANG", libexec_clang);
        try env_map.setDefault(arena, "REKERNEL_LLVM_BIN", libexec_llvm);
    }
    if (tc_os.fileExists({}, libexec_ld)) {
        try env_map.setDefault(arena, "REKERNEL_WASM_LD", libexec_ld);
    }

    const majors = [_][]const u8{ "22", "21", "20", "23" };
    for (majors) |maj| {
        const probe = try std.fmt.allocPrint(arena, "{s}/lib/clang/{s}/include/stddef.h", .{ prefix, maj });
        if (tc_os.fileExists({}, probe)) {
            const rd = try std.fmt.allocPrint(arena, "{s}/lib/clang/{s}", .{ prefix, maj });
            try env_map.setDefault(arena, "REKERNEL_CLANG_RESOURCE_DIR", rd);
            break;
        }
    }

    const extra_inc = try std.fmt.allocPrint(arena, "{s}/include", .{prefix});
    if (tc_os.fileExists({}, extra_inc)) {
        try env_map.setDefault(arena, "REKERNEL_EXTRA_INCLUDE", extra_inc);
    }
    const extra_lib = try std.fmt.allocPrint(arena, "{s}/lib", .{prefix});
    if (tc_os.fileExists({}, extra_lib)) {
        try env_map.setDefault(arena, "REKERNEL_EXTRA_LIB", extra_lib);
    }

    const pkgconf_bin = try std.fmt.allocPrint(arena, "{s}/bin/pkgconf", .{prefix});
    if (tc_os.fileExists({}, pkgconf_bin)) {
        try env_map.setDefault(arena, "REKERNEL_PKG_CONFIG", pkgconf_bin);
    }
}

pub export fn tc_guest_main(argc: c_int, argv: [*][*:0]u8) c_int {
    var arena_state = std.heap.ArenaAllocator.init(c_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const n: usize = if (argc > 0) @intCast(argc) else 0;
    const args = arena.alloc([]const u8, n) catch return 1;
    for (0..n) |i| {
        args[i] = std.mem.span(argv[i]);
    }
    const argv0 = if (args.len > 0) args[0] else "rekernel-toolchain";

    var env_map: tc_os.GuestEnv = .{};
    const prefix = detectPrefix(arena, argv0);
    configureGuestDefaults(arena, &env_map, prefix) catch return 1;

    var mode: []const u8 = undefined;
    var rest: []const []const u8 = undefined;
    if (modeFromArgv0(argv0)) |m| {
        mode = m;
        rest = if (args.len > 1) args[1..] else &.{};
    } else if (args.len >= 3 and std.mem.eql(u8, args[1], "_toolchain")) {
        mode = args[2];
        rest = args[3..];
    } else if (args.len >= 2) {
        mode = args[1];
        rest = args[2..];
    } else {
        tc_os.writeStderr({}, "usage: rekernel-toolchain <cc|c++|ld|ar|ranlib|nm|strip|objdump|readelf|pkg-config> [args...]\n") catch {};
        return 2;
    }

    const rc = toolchain.runToolchainCommand(arena, {}, &env_map, mode, rest) catch |err| {
        const msg = std.fmt.allocPrint(arena, "rekernel-toolchain: error: {s}\n", .{@errorName(err)}) catch return 1;
        tc_os.writeStderr({}, msg) catch {};
        return 1;
    };
    return @intCast(rc);
}
