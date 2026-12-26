// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Programs that the guest's kernel runs from files, from what the linker makes to what a host runs.
//!
//! `wasm-ld -pie` links a program the same for all hosts, and link mode `program` of the toolchain leaves it at
//! that. `rekernel seal` finishes the programs of an image for its target, so that one build of a package serves
//! the browser and native images. Modes `pic*` finish one at once, for a disk of a guest in the browser.

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");
const wasm_fork = @import("wasm_fork.zig");
const wasm_mmu = @import("wasm_mmu.zig");
const wasm_pic = @import("wasm_pic.zig");
const wasm_window = @import("wasm_window.zig");
const Reader = wasm_codec.Reader;

/// Where a program's memory is.
pub const Memory = enum {
    /// In the kernel's, with that of all others.
    kernel,
    /// In an address space that its own code translates (`wasm_mmu.zig`), for JavaScript engines.
    mmu,
    /// In an address space of the host's MMU (`wasm_window.zig`), for native hosts.
    window,
};

/// What the kernel and `seal` read of a program's file.
pub const Info = struct {
    data: wasm_codec.DylinkInfo,
    /// It is as `wasm-ld` left it, for `finish`.
    is_linked_only: bool,
};

/// Null if `file` is no program: that starts with the section "dylink.0", as the kernel wants it to.
pub fn inspect(file: []const u8) !?Info {
    if (!std.mem.startsWith(u8, file, wasm_codec.header ++ "\x00")) return null;
    var sections: Reader = .{ .buf = file, .pos = wasm_codec.header.len + 1 };
    var first: Reader = .{ .buf = try sections.take(try sections.uleb(usize)) };
    if (!std.mem.eql(u8, try first.name(), "dylink.0")) return null;
    var info: Info = .{ .data = try wasm_codec.parseDylink(first.buf[first.pos..]), .is_linked_only = false };
    while (!sections.atEnd()) {
        const id: wasm_codec.Section = @fromBackingInt(@intCast(try sections.byte()));
        var exports: Reader = .{ .buf = try sections.take(try sections.uleb(usize)) };
        if (id != .@"export") continue;
        // `wasm_pic` takes this one away.
        for (0..try exports.uleb(usize)) |_| {
            if (std.mem.eql(u8, try exports.name(), wasm_pic.tls_align_export)) info.is_linked_only = true;
            _ = try exports.byte();
            try exports.skipLeb();
        }
    }
    return info;
}

/// Finish a program that the linker made. Takes `linked`, and returns the program, both of `gpa`. It frees what it
/// is done with as early as it can: programs are large, and a guest that links them small.
pub fn finish(gpa: std.mem.Allocator, linked: []u8, memory: Memory) ![]u8 {
    var program = linked;
    errdefer gpa.free(program);
    const forks = try wasm_fork.importsStartUnwind(program);

    try replace(gpa, &program, (try wasm_pic.finalizeProgram(gpa, program, switch (memory) {
        .kernel, .mmu => .{},
        .window => wasm_window.pic_options,
    })).bytes);
    // After the polls, for no other task may run while the call stack is unwound, and before the translation of
    // addresses, which then has only the few functions to do that save and restore the stack.
    var fork_state: ?u32 = null;
    if (forks) {
        const instrumented = try wasm_fork.instrumentProgram(gpa, program);
        try replace(gpa, &program, instrumented.bytes);
        fork_state = instrumented.state_global;
    }
    switch (memory) {
        .kernel => {},
        .mmu => try replace(gpa, &program, (try wasm_mmu.instrumentProgram(gpa, program)).bytes),
        .window => try replace(gpa, &program, try wasm_window.finalizeProgram(gpa, program, fork_state)),
    }
    return program;
}

fn replace(gpa: std.mem.Allocator, program: *[]u8, by: []u8) !void {
    gpa.free(program.*);
    program.* = by;
}

test "a program is told from other files" {
    const testing = std.testing;
    // "dylink.0" with 5 MiB of data that is aligned to 64 bytes, then an export
    const file = "\x00asm\x01\x00\x00\x00" ++ "\x00\x12\x08dylink.0\x01\x07\x80\x80\xc0\x02\x06\x00\x00";
    const program = (try inspect(file)).?;
    try testing.expectEqual(5 << 20, program.data.mem_size);
    try testing.expectEqual(64, program.data.mem_align);
    try testing.expect(!program.is_linked_only);
    try testing.expect((try inspect(file ++ "\x07\x0f\x01\x0b__tls_align\x03\x02")).?.is_linked_only);
    try testing.expect(!(try inspect(file ++ "\x07\x0f\x01\x0b__tls_other\x03\x02")).?.is_linked_only);

    try testing.expectEqual(null, try inspect("#!/bin/sh"));
    try testing.expectEqual(null, try inspect(""));
    // A relocatable object
    try testing.expectEqual(null, try inspect("\x00asm\x01\x00\x00\x00" ++ "\x01\x04\x01\x60\x00\x00"));
    try testing.expectError(error.TruncatedWasm, inspect(file[0..20]));
}
