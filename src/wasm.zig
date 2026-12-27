// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Custom sections of a kernel for the browser, which hold what else an image has.

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");

/// What the first custom section named `name` holds, if `module` has one.
pub fn readCustomSection(module: []const u8, name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, module, wasm_codec.header)) return null;
    var r: wasm_codec.Reader = .{ .buf = module, .pos = wasm_codec.header.len };
    while (!r.atEnd()) {
        const id = r.byte() catch return null;
        var section: wasm_codec.Reader = .{ .buf = r.name() catch return null };
        if (id != @backingInt(wasm_codec.Section.custom)) continue;
        const its_name = section.name() catch continue;
        if (std.mem.eql(u8, its_name, name)) return section.buf[section.pos..];
    }
    return null;
}

pub fn attachUnkernelSections(
    gpa: std.mem.Allocator,
    kernel: []const u8,
    initrd: []const u8,
    cmdline: []const u8,
    memory_mib: u32,
) ![]u8 {
    if (!std.mem.startsWith(u8, kernel, wasm_codec.header)) return error.InvalidWasmMagic;
    var w: wasm_codec.Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.bytes(kernel);
    try w.customSection("unkernel.initrd", initrd);
    try w.customSection("unkernel.cmdline", cmdline);
    const meta = try std.fmt.allocPrint(gpa, "{{\"version\":1,\"name\":\"rekernel\",\"memoryMiB\":{d}}}", .{memory_mib});
    defer gpa.free(meta);
    try w.customSection("unkernel.unikernel", meta);
    return w.out.toOwnedSlice(gpa);
}

test "sections that were attached are read" {
    const gpa = std.testing.allocator;
    const module = try attachUnkernelSections(gpa, wasm_codec.header, "files", "quiet", 128);
    defer gpa.free(module);
    try std.testing.expectEqualStrings("files", readCustomSection(module, "unkernel.initrd").?);
    try std.testing.expectEqualStrings("quiet", readCustomSection(module, "unkernel.cmdline").?);
    try std.testing.expectEqual(null, readCustomSection(module, "unkernel"));
    try std.testing.expectEqual(null, readCustomSection(module[0 .. wasm_codec.header.len + 4], "unkernel.initrd"));
}
