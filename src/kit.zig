// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! A kernel kit (`nix/mkKernelKit.nix`): the guest's kernel before it is linked, and the C library of its programs.

const std = @import("std");
const native = @import("native.zig");

/// The kernels that a kit may have.
pub const PageSize = enum(u32) {
    @"4k" = 4 << 10,
    /// For native images with programs, on hosts whose pages are as large: those map the programs' memory.
    @"16k" = 16 << 10,

    /// Where the kit has that kernel.
    fn directory(size: PageSize) []const u8 {
        return switch (size) {
            .@"4k" => "kernel",
            .@"16k" => "kernel-16k",
        };
    }
};

/// How a kernel is linked: its link-kit.json.
pub const Kernel = struct {
    directory: []const u8,
    lds: []const u8,
    flags: []const []const u8,
    inputs: []const []const u8,

    fn read(a: std.mem.Allocator, io: std.Io, directory: []const u8) !?Kernel {
        const path = try std.fmt.allocPrint(a, "{s}/link-kit.json", .{directory});
        if (!native.fileExists(io, path)) return null;
        const Json = struct {
            lds: []const u8,
            flags: []const []const u8,
            inputs: []const []const u8,
        };
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
        const json = (try std.json.parseFromSlice(Json, a, bytes, .{ .ignore_unknown_fields = true })).value;
        return .{ .directory = directory, .lds = json.lds, .flags = json.flags, .inputs = json.inputs };
    }

    /// `a` is an arena.
    pub fn file(kernel: Kernel, a: std.mem.Allocator, name: []const u8) ![]const u8 {
        return std.fs.path.resolve(a, &.{ kernel.directory, name });
    }
};

pub const Kit = struct {
    directory: []const u8,
    /// `include/` and `lib/` of the C library.
    sysroot: []const u8,

    /// `a` is an arena.
    pub fn open(a: std.mem.Allocator, io: std.Io, directory: []const u8) !Kit {
        var kit: Kit = .{ .directory = try std.fs.path.resolve(a, &.{directory}), .sysroot = undefined };
        kit.sysroot = try std.fmt.allocPrint(a, "{s}/sysroot", .{kit.directory});
        for (std.enums.values(PageSize)) |size| {
            if (try kit.kernel(a, io, size) != null) break;
        } else return error.UnikernelKitNotFound;
        if (!native.fileExists(io, try kit.library(a, "libc.a"))) return error.UnikernelSysrootNotFound;
        return kit;
    }

    /// Null if the kit has none with such pages.
    pub fn kernel(kit: Kit, a: std.mem.Allocator, io: std.Io, size: PageSize) !?Kernel {
        return Kernel.read(a, io, try std.fmt.allocPrint(a, "{s}/{s}", .{ kit.directory, size.directory() }));
    }

    pub fn library(kit: Kit, a: std.mem.Allocator, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}/lib/{s}", .{ kit.sysroot, name });
    }
};
