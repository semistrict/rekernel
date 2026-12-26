// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Compiles what `rekernel seal` has as source: apps of the user's, and rekernel's own part of the guest.

const std = @import("std");
const c = std.c;
const native = @import("native.zig");
const Kit = @import("kit.zig").Kit;

pub const GuestCompiler = struct {
    clang: []const u8,
    wasm_ld: []const u8,
    /// Of the C library.
    include: []const u8,
    opt: []const u8,
    is_smp: bool,
    pgo_use: ?[]const u8,

    pub const Options = struct {
        repo_root: []const u8,
        opt: []const u8,
        pgo_use: ?[]const u8 = null,
        clang: ?[]const u8 = null,
        wasm_ld: ?[]const u8 = null,
    };

    /// `a` is an arena, here and below.
    pub fn init(a: std.mem.Allocator, io: std.Io, kit: Kit, options: Options) !GuestCompiler {
        const vendored = try std.fmt.allocPrint(a, "{s}/unkernel/vendor", .{options.repo_root});
        return .{
            .clang = try find(a, io, options.clang, "REKERNEL_WASM_CLANG", &.{
                try std.fmt.allocPrint(a, "{s}/bin/clang", .{kit.directory}),
                try std.fmt.allocPrint(a, "{s}/toolchain/bin/clang", .{vendored}),
                "/usr/lib/llvm-22/bin/clang",
                "/usr/lib/llvm-21/bin/clang",
                "/opt/homebrew/opt/llvm/bin/clang",
                "clang-22",
                "clang",
            }) orelse return error.WasmClangNotFound,
            .wasm_ld = try find(a, io, options.wasm_ld, "REKERNEL_WASM_LD", &.{
                try std.fmt.allocPrint(a, "{s}/bin/wasm-ld", .{kit.directory}),
                try std.fmt.allocPrint(a, "{s}/toolchain/bin/wasm-ld", .{vendored}),
                try std.fmt.allocPrint(a, "{s}/build/lld22/bin/wasm-ld", .{vendored}),
                "wasm-ld",
            }) orelse return error.WasmLdNotFound,
            .include = try std.fmt.allocPrint(a, "{s}/include", .{kit.sysroot}),
            .opt = options.opt,
            .is_smp = kit.is_smp,
            .pgo_use = options.pgo_use,
        };
    }

    fn find(a: std.mem.Allocator, io: std.Io, given: ?[]const u8, variable: [*:0]const u8, candidates: []const []const u8) !?[]const u8 {
        if (given) |path| return path;
        if (c.getenv(variable)) |value| if (value[0] != 0) return try a.dupe(u8, std.mem.span(value));
        for (candidates) |candidate| if (native.findInPath(a, io, candidate)) |found| return found;
        return null;
    }

    pub fn compileC(compiler: GuestCompiler, a: std.mem.Allocator, io: std.Io, source: []const u8, object: []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            compiler.clang,
            "--target=wasm64-unknown-unknown",
            try std.fmt.allocPrint(a, "-{s}", .{compiler.opt}),
            "-mbulk-memory",
            "-msimd128",
            "-mtail-call",
            "-mextended-const",
            "-mexception-handling",
            "-mllvm",
            "-wasm-enable-sjlj",
            "-mllvm",
            "-wasm-use-legacy-eh=false",
            "-ffreestanding",
            "-fno-builtin",
            "-fno-stack-protector",
            "-ffunction-sections",
            "-fdata-sections",
            "-D__linux__",
            "-D__unix__",
            "-isystem",
            compiler.include,
        });
        if (compiler.is_smp) try argv.appendSlice(a, &.{ "-matomics", "-pthread" });
        if (compiler.pgo_use) |profile| try argv.append(a, try std.fmt.allocPrint(a, "-fprofile-instr-use={s}", .{profile}));
        try argv.appendSlice(a, &.{ "-c", source, "-o", object });
        try native.runChecked(a, io, argv.items);
    }

    pub fn assemble(compiler: GuestCompiler, a: std.mem.Allocator, io: std.Io, source: []const u8, object: []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ compiler.clang, "--target=wasm64-unknown-unknown", "-mbulk-memory" });
        if (compiler.is_smp) try argv.append(a, "-matomics");
        try argv.appendSlice(a, &.{ "-c", source, "-o", object });
        try native.runChecked(a, io, argv.items);
    }

    fn compileZig(compiler: GuestCompiler, a: std.mem.Allocator, io: std.Io, source: []const u8, object: []const u8) !void {
        const features = "mvp+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals";
        try native.runChecked(a, io, &.{
            try native.findZig(a, io),
            "build-obj",
            "-target",
            "wasm64-freestanding",
            "-mcpu",
            if (compiler.is_smp) features ++ "+atomics" else features,
            "-OReleaseFast",
            try std.fmt.allocPrint(a, "-femit-bin={s}", .{object}),
            source,
        });
    }

    /// One relocatable object of what the user gives as an app: C or Zig source, an object, an archive, or a program
    /// of a Nix package (link mode `relocatable` of the toolchain).
    pub fn compileApp(compiler: GuestCompiler, a: std.mem.Allocator, io: std.Io, path: []const u8, object: []const u8) !void {
        if (std.mem.endsWith(u8, path, ".c")) return compiler.compileC(a, io, path, object);
        if (std.mem.endsWith(u8, path, ".zig")) return compiler.compileZig(a, io, path, object);
        if (!std.mem.endsWith(u8, path, ".o") and !std.mem.endsWith(u8, path, ".a") and !isObjectOrArchive(io, path))
            return error.UnsupportedAppInput;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ compiler.wasm_ld, "-mwasm64", "-r" });
        if (compiler.is_smp) try argv.append(a, "--no-check-features");
        try argv.appendSlice(a, &.{ path, "-o", object });
        try native.runChecked(a, io, argv.items);
    }
};

fn isObjectOrArchive(io: std.Io, path: []const u8) bool {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var magic: [8]u8 = undefined;
    var r = file.reader(io, &.{});
    const n = r.interface.readSliceShort(&magic) catch return false;
    return std.mem.startsWith(u8, magic[0..n], "\x00asm") or std.mem.eql(u8, magic[0..n], "!<arch>\n");
}
