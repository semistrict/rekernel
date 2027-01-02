// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Programs that the guest's kernel runs from files, from what the linker makes to what a host runs.
//!
//! The linker makes the same of a program for all hosts (`program_link.zig`). `rekernel seal` finishes the programs of an
//! image for its target, so that one build of a package serves the browser and native images. Link mode `program` of the
//! toolchain finishes one at once, for a disk of a guest in the browser.

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");
const wasm_fork = @import("wasm_fork.zig");
const wasm_mmu = @import("wasm_mmu.zig");
const wasm_task = @import("wasm_task.zig");
const wasm_window = @import("wasm_window.zig");
const Reader = wasm_codec.Reader;

/// What a program runs on, by which it gets its address space, and the kernel its interrupts.
pub const Host = enum {
    /// A JavaScript engine: the program's own code translates each address (`wasm_mmu.zig`), and asks for interrupts.
    browser,
    /// A native image: the MMU of its host does the one (`wasm_window.zig`), and signals the other.
    native,
    /// A native image whose runs are the same each time. When a signal comes is not, so the program translates its
    /// addresses as in the browser, and calls the kernel once it has done as much as the host lets it.
    replay,

    /// Of native images that count what their code does (`--deterministic-fuel`), or that do not.
    pub fn ofImage(has_fuel: bool) Host {
        return if (has_fuel) .replay else .native;
    }
};

/// What the code of a program should rather be, where that is a choice: `-O2` or `-Os` of a compiler.
pub const Goal = enum { speed, size };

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
        // `wasm_task` takes this one away.
        for (0..try exports.uleb(usize)) |_| {
            if (std.mem.eql(u8, try exports.name(), wasm_task.tls_align_export)) info.is_linked_only = true;
            _ = try exports.byte();
            try exports.skipLeb();
        }
    }
    return info;
}

/// Finish a program that the linker made. Takes `linked`, and returns the program, both of `gpa`. It frees what it
/// is done with as early as it can: programs are large, and a guest that links them small.
pub fn finish(gpa: std.mem.Allocator, linked: []u8, host: Host, goal: Goal) ![]u8 {
    var program = linked;
    errdefer gpa.free(program);
    const forks = try wasm_fork.importsStartUnwind(program);

    try replace(gpa, &program, (try wasm_task.finalizeProgram(gpa, program, switch (host) {
        .browser => .{},
        .native => wasm_window.task_options,
        .replay => .{ .polls = .limited },
    })).bytes);
    // After the polls, for no other task may run while the call stack is unwound, and before the translation of
    // addresses, which then has only the few functions to do that save and restore the stack.
    var fork_state: ?u32 = null;
    if (forks) {
        const instrumented = try wasm_fork.instrumentProgram(gpa, program);
        try replace(gpa, &program, instrumented.bytes);
        fork_state = instrumented.state_global;
    }
    try replace(gpa, &program, switch (host) {
        .browser => (try wasm_mmu.instrumentProgram(gpa, program, .{ .compact = goal == .size })).bytes,
        .replay => (try wasm_mmu.instrumentProgram(gpa, program, .{
            .import_module = wasm_window.import_module,
            .compact = goal == .size,
        })).bytes,
        .native => try wasm_window.finalizeProgram(gpa, program, fork_state),
    });
    return program;
}

fn replace(gpa: std.mem.Allocator, program: *[]u8, by: []u8) !void {
    gpa.free(program.*);
    program.* = by;
}

test "a program is told from other files" {
    const testing = std.testing;
    // "dylink.0" with 5 MiB of data, then an export
    const file = "\x00asm\x01\x00\x00\x00" ++ "\x00\x12\x08dylink.0\x01\x07\x80\x80\xc0\x02\x06\x00\x00";
    const program = (try inspect(file)).?;
    try testing.expectEqual(5 << 20, program.data.mem_size);
    try testing.expect(!program.is_linked_only);
    try testing.expect((try inspect(file ++ "\x07\x0f\x01\x0b__tls_align\x03\x02")).?.is_linked_only);
    try testing.expect(!(try inspect(file ++ "\x07\x0f\x01\x0b__tls_other\x03\x02")).?.is_linked_only);

    try testing.expectEqual(null, try inspect("#!/bin/sh"));
    try testing.expectEqual(null, try inspect(""));
    // A relocatable object
    try testing.expectEqual(null, try inspect("\x00asm\x01\x00\x00\x00" ++ "\x01\x04\x01\x60\x00\x00"));
    try testing.expectError(error.TruncatedWasm, inspect(file[0..20]));
}
