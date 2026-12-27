// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Programs that `wasm-ld` links for one address, from the same objects that `rekernel seal` fuses into a kernel.
//!
//! A program has an address space of its own, where it is always at `memory_base`, so its code need not be
//! position-independent. What `wasm-ld` makes then differs from what the kernel runs in its frame only, and `frame`
//! puts that right:
//!
//!   - The section "dylink.0" comes first, by which the kernel knows a program and how much memory it wants.
//!   - `__stack_pointer`, which each task has its own of, is imported. The linker makes it the first global that the
//!     module defines. As the last one that is imported it keeps its index, and so does everything else.

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");
const ExternalKind = wasm_codec.ExternalKind;
const Reader = wasm_codec.Reader;
const Section = wasm_codec.Section;
const Writer = wasm_codec.Writer;
const op = wasm_codec.op;

/// The kernel's UK_MMU_DATA_BASE (asm/processor.h). Below it nothing is mapped: null, and small offsets from it.
pub const memory_base = 0x0010_0000;
/// Where its function table has its functions. Pointers to functions have meanings below that: null, SIG_IGN (1) and
/// SIG_HOLD (2), and other small numbers in some programs.
pub const table_base = 16;

const stack_pointer = "__stack_pointer";
/// Where the program's data ends, its zeroed memory too.
const memory_end = "__heap_base";

/// What `wasm-ld` is told besides what all programs need.
pub const linker_args = [_][]const u8{
    std.fmt.comptimePrint("--global-base={d}", .{memory_base}),
    std.fmt.comptimePrint("--table-base={d}", .{table_base}),
    // The kernel gives it one.
    "-z",
    "stack-size=0",
    "--export=" ++ stack_pointer,
    "--export=" ++ memory_end,
};

/// What `frame` needs to know before it writes anything.
const Module = struct {
    imported_globals: u32 = 0,
    table_size: u64 = 0,
    globals: Reader = .{ .buf = "" },
    global_count: u32 = 0,
    stack_pointer: ?u32 = null,
    memory_end: ?u32 = null,

    fn scan(m: *Module, id: Section, payload: []const u8) !void {
        var r: Reader = .{ .buf = payload };
        switch (id) {
            .import => for (0..try r.uleb(usize)) |_| {
                _ = try r.name();
                _ = try r.name();
                switch (@as(ExternalKind, @fromBackingInt(@intCast(try r.byte())))) {
                    .func => try r.skipLeb(),
                    .table => {
                        _ = try r.byte();
                        var limits = r;
                        _ = try limits.byte();
                        m.table_size = try limits.uleb(u64);
                        try r.skipLimits();
                    },
                    .memory => try r.skipLimits(),
                    .global => {
                        _ = try r.take(2);
                        m.imported_globals += 1;
                    },
                    .tag => {
                        _ = try r.byte();
                        try r.skipLeb();
                    },
                    _ => return error.UnsupportedWasmImport,
                }
            },
            .global => {
                m.global_count = try r.uleb(u32);
                m.globals = r;
            },
            .@"export" => for (0..try r.uleb(usize)) |_| {
                const field = try r.name();
                const kind: ExternalKind = @fromBackingInt(@intCast(try r.byte()));
                const index = try r.uleb(u32);
                if (kind != .global) continue;
                if (std.mem.eql(u8, field, stack_pointer)) m.stack_pointer = index;
                if (std.mem.eql(u8, field, memory_end)) m.memory_end = index;
            },
            else => {},
        }
    }

    fn valueOf(m: *const Module, index: u32) !i64 {
        if (index < m.imported_globals) return error.UnsupportedWasmGlobal;
        var r = m.globals;
        for (m.imported_globals..index) |_| _ = try constant(&r);
        return constant(&r);
    }

    /// The value of a global of type i64, which `r` is at.
    fn constant(r: *Reader) !i64 {
        if (!std.mem.eql(u8, try r.take(1), &.{op.val_i64})) return error.UnsupportedWasmGlobal;
        _ = try r.byte();
        if (try r.byte() != op.i64_const) return error.UnsupportedWasmGlobal;
        const value = try r.sleb64();
        if (try r.byte() != op.end) return error.UnsupportedWasmGlobal;
        return value;
    }
};

/// The program `linked` (with `linker_args`) as the kernel and the passes over programs take it. The caller owns it.
pub fn frame(gpa: std.mem.Allocator, linked: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, linked, wasm_codec.header)) return error.InvalidWasmMagic;
    var m: Module = .{};
    var sections: Reader = .{ .buf = linked, .pos = wasm_codec.header.len };
    while (!sections.atEnd()) {
        const id: Section = @fromBackingInt(@intCast(try sections.byte()));
        try m.scan(id, try sections.take(try sections.uleb(usize)));
    }
    if (m.stack_pointer != m.imported_globals) return error.UnexpectedStackPointer;
    const end = try m.valueOf(m.memory_end orelse return error.MissingMemoryEndExport);
    if (end < memory_base or m.table_size < table_base) return error.LinkedElsewhere;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Writer = .{ .gpa = gpa };
    errdefer out.out.deinit(gpa);
    try out.bytes(wasm_codec.header);
    try out.customSection("dylink.0", try memoryInfo(arena, @intCast(end - memory_base), m.table_size - table_base));

    sections.pos = wasm_codec.header.len;
    while (!sections.atEnd()) {
        const id: Section = @fromBackingInt(@intCast(try sections.byte()));
        const payload = try sections.take(try sections.uleb(usize));
        var r: Reader = .{ .buf = payload };
        var w: Writer = .{ .gpa = arena };
        switch (id) {
            .import => {
                try w.uleb(try r.uleb(usize) + 1);
                try w.bytes(payload[r.pos..]);
                try w.name("env");
                try w.name(stack_pointer);
                try w.bytes(&.{ @backingInt(ExternalKind.global), op.val_i64, 1 });
            },
            .global => {
                try w.uleb(try r.uleb(usize) - 1);
                _ = try Module.constant(&r);
                try w.bytes(payload[r.pos..]);
            },
            .@"export" => {
                var kept: Writer = .{ .gpa = arena };
                var count: usize = 0;
                for (0..try r.uleb(usize)) |_| {
                    const start = r.pos;
                    const field = try r.name();
                    _ = try r.byte();
                    try r.skipLeb();
                    if (std.mem.eql(u8, field, stack_pointer) or std.mem.eql(u8, field, memory_end)) continue;
                    try kept.bytes(payload[start..r.pos]);
                    count += 1;
                }
                try w.uleb(count);
                try w.bytes(kept.out.items);
            },
            else => {
                try out.section(id, payload);
                continue;
            },
        }
        try out.section(id, w.out.items);
    }
    return out.out.toOwnedSlice(gpa);
}

/// The contents of "dylink.0". It has no alignments, as the address is known.
fn memoryInfo(arena: std.mem.Allocator, mem_size: u64, table_size: u64) ![]const u8 {
    var info: Writer = .{ .gpa = arena };
    for ([_]u64{ mem_size, 0, table_size, 0 }) |field| try info.uleb(field);
    var w: Writer = .{ .gpa = arena };
    try w.uleb(1); // WASM_DYLINK_MEM_INFO
    try w.uleb(info.out.items.len);
    try w.bytes(info.out.items);
    return w.out.items;
}

const testing = std.testing;

/// A module as `wasm-ld` lays it out, whose data ends at `end`, with the global `sp` as its stack pointer.
fn testModule(gpa: std.mem.Allocator, end: i64, sp: u8) ![]u8 {
    var w: Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.bytes(wasm_codec.header);
    try w.section(.import, "\x02" ++ "\x03env\x05table\x01\x70\x04\x15" ++ "\x03env\x09kw_uk_tls\x03\x7e\x01");
    var globals: Writer = .{ .gpa = gpa };
    defer globals.out.deinit(gpa);
    try globals.bytes(&.{ 3, op.val_i64, 1, op.i64_const, 16, op.end, op.val_i64, 0, op.i64_const });
    try globals.sleb(end);
    try globals.bytes(&.{ op.end, op.val_i64, 0, op.i64_const, 5, op.end });
    try w.section(.global, globals.out.items);
    try w.section(.@"export", "\x03" ++ "\x0f__stack_pointer\x03" ++ [_]u8{sp} ++ "\x05start\x00\x00" ++ "\x0b__heap_base\x03\x02");
    try w.section(.start, "\x00");
    return w.out.toOwnedSlice(gpa);
}

test "a program linked for its address gets the frame of a program" {
    const gpa = testing.allocator;
    const linked = try testModule(gpa, memory_base + 300, 1);
    defer gpa.free(linked);
    const program = try frame(gpa, linked);
    defer gpa.free(program);

    var want: Writer = .{ .gpa = gpa };
    defer want.out.deinit(gpa);
    try want.bytes(wasm_codec.header);
    try want.customSection("dylink.0", "\x01\x05" ++ "\xac\x02" ++ "\x00" ++ "\x05" ++ "\x00"); // 300 bytes, 5 functions
    try want.section(.import, "\x03" ++ "\x03env\x05table\x01\x70\x04\x15" ++ "\x03env\x09kw_uk_tls\x03\x7e\x01" ++
        "\x03env\x0f__stack_pointer\x03\x7e\x01");
    // The first is not here any more, and the others have the same indices as before.
    try want.section(.global, &.{ 2, op.val_i64, 0, op.i64_const, 0xac, 0x82, 0xc0, 0x00, op.end, op.val_i64, 0, op.i64_const, 5, op.end });
    try want.section(.@"export", "\x01" ++ "\x05start\x00\x00");
    try want.section(.start, "\x00");
    try testing.expectEqualSlices(u8, want.out.items, program);
}

test "what is not linked for the address is refused" {
    const gpa = testing.allocator;
    const elsewhere = try testModule(gpa, 1024, 1);
    defer gpa.free(elsewhere);
    try testing.expectError(error.LinkedElsewhere, frame(gpa, elsewhere));
    const other_order = try testModule(gpa, memory_base, 2);
    defer gpa.free(other_order);
    try testing.expectError(error.UnexpectedStackPointer, frame(gpa, other_order));
    try testing.expectError(error.InvalidWasmMagic, frame(gpa, "#!/bin/sh"));
}
