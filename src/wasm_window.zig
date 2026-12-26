// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Post-link pass over a wasm64 program that runs in a window: an address space of its own that the host's
//! MMU gives it, inside the kernel's host process (`runtime/windows.zig`). Its loads and stores stay as they are.
//!
//! It keeps the ABI of programs under the software MMU (`wasm_mmu.zig`), so the kernel is the same for both:
//!
//!   - Instantiating the program must not touch its memory, as the kernel can handle a page fault only once the
//!     program runs. So the start function becomes the export `__rk_init_data`, which also relocates the data.
//!   - Its function table is its own, not the kernel's. The kernel calls a thread's or a signal handler's
//!     function through exports (`_rk_call_*`) that look it up there.
//!
//! All that it imports is from one module, `kernel`, for which `program_glue.zig` writes the functions that
//! `wasm2c`'s code calls. An address that the linker left open (module `GOT.mem`) is `kernel`'s `GOT.mem.NAME`.
//!
//! Every program has the same address in its window, `memory_base`, so the table's contents are constant and
//! `wasm2c` needs no copy of it for each instance. (`wasm_pic.zig` makes the addresses in the code constants.)

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");
const ExternalKind = wasm_codec.ExternalKind;
const Reader = wasm_codec.Reader;
const Section = wasm_codec.Section;
const Writer = wasm_codec.Writer;
const op = wasm_codec.op;
const skipImmediates = wasm_codec.skipImmediates;
const wasm_pic = @import("wasm_pic.zig");

/// The kernel's UK_MMU_DATA_BASE (asm/processor.h).
pub const memory_base: i64 = 0x0010_0000;
/// 0 is the null function pointer.
pub const table_base: i64 = 1;
pub const pic_options: wasm_pic.Options = .{
    .memory_base = memory_base,
    .table_base = table_base,
    // The host interrupts it with signals.
    .polls = false,
    .keep_dropped_loads = true,
};

/// The export of the global that is not 0 while the program's call stack is unwound or wound up again, for
/// fork(). None of its functions may be called then, so no signal handler either.
const fork_state_export = "__rk_fork_state";

pub const import_module = "kernel";
const table_import = "__indirect_function_table";
const apply_relocs = "__wasm_apply_data_relocs";

const i32_t = 0x7f;
const i64_t = 0x7e;

/// The functions the pass adds, each with its type, and the type of the function that it calls in the table.
const Added = struct {
    name: []const u8,
    type: []const u8,
    callee: ?[]const u8 = null,
    /// Parameters to pass on to it: all but the first, which is its index.
    params: u32 = 0,
};
const added = [_]Added{
    .{ .name = "__rk_init_data", .type = &.{ 0x60, 0, 0 } },
    .{ .name = "_rk_call_clone", .type = &.{ 0x60, 2, i64_t, i64_t, 1, i32_t }, .callee = &.{ 0x60, 1, i64_t, 1, i32_t }, .params = 1 },
    .{ .name = "_rk_call_sighandler", .type = &.{ 0x60, 2, i64_t, i32_t, 0 }, .callee = &.{ 0x60, 1, i32_t, 0 }, .params = 1 },
    .{ .name = "_rk_call_sigaction", .type = &.{ 0x60, 4, i64_t, i32_t, i64_t, i64_t, 0 }, .callee = &.{ 0x60, 3, i32_t, i64_t, i64_t, 0 }, .params = 3 },
};

/// What the pass needs to know before it writes anything.
const Module = struct {
    types: u32 = 0,
    imported_funcs: u32 = 0,
    imported_globals: u32 = 0,
    defined_funcs: u32 = 0,
    memory_base: ?u32 = null,
    table_base: ?u32 = null,
    /// The table's element type and address type, as they are encoded.
    table_type: ?[2]u8 = null,
    table_size: u64 = 0,
    start: ?u32 = null,
    relocate: ?u32 = null,

    fn scan(m: *Module, id: Section, payload: []const u8) !void {
        var r: Reader = .{ .buf = payload };
        switch (id) {
            .custom => if (std.mem.eql(u8, try r.name(), "dylink.0")) {
                while (!r.atEnd()) {
                    const kind = try r.byte();
                    var sub: Reader = .{ .buf = try r.take(try r.uleb(usize)) };
                    if (kind != 1) continue; // WASM_DYLINK_MEM_INFO
                    _ = try sub.uleb(u64);
                    _ = try sub.uleb(u32);
                    m.table_size = try sub.uleb(u64);
                }
            },
            .type => m.types = try r.uleb(u32),
            .import => for (0..try r.uleb(usize)) |_| {
                const import = try Import.read(&r);
                switch (import.kind) {
                    .func => m.imported_funcs += 1,
                    .global => {
                        if (std.mem.eql(u8, import.field, wasm_pic.memory_base_import)) m.memory_base = m.imported_globals;
                        if (std.mem.eql(u8, import.field, wasm_pic.table_base_import)) m.table_base = m.imported_globals;
                        m.imported_globals += 1;
                    },
                    .table => {
                        if (!import.isTable()) return error.UnsupportedWasmImport;
                        m.table_type = .{ import.desc[0], import.desc[1] & 0x04 | 0x01 };
                    },
                    else => {},
                }
            },
            .function => m.defined_funcs = try r.uleb(u32),
            .@"export" => for (0..try r.uleb(usize)) |_| {
                const field = try r.name();
                _ = try r.byte();
                const index = try r.uleb(u32);
                if (std.mem.eql(u8, field, apply_relocs)) m.relocate = index;
            },
            .start => m.start = try r.uleb(u32),
            else => {},
        }
    }

    fn constantOf(m: *const Module, global: u32) ?i64 {
        if (m.memory_base == global) return memory_base;
        if (m.table_base == global) return table_base;
        return null;
    }

    /// Copy a constant expression, with its `end`.
    fn writeConstExpr(m: *const Module, r: *Reader, w: *Writer) !void {
        while (true) {
            const start = r.pos;
            const opcode = try r.byte();
            if (opcode == op.global_get) {
                if (m.constantOf(try r.uleb(u32))) |value| {
                    try w.bytes(&.{op.i64_const});
                    try w.sleb(value);
                    continue;
                }
            } else try skipImmediates(r, opcode);
            try w.bytes(r.buf[start..r.pos]);
            if (opcode == op.end) return;
        }
    }

    fn writeAddedBody(m: *const Module, a: *const Added, callee_type: u32, w: *Writer) !void {
        try w.uleb(0); // no locals
        if (a.callee != null) {
            for (1..a.params + 1) |i| {
                try w.bytes(&.{op.local_get});
                try w.uleb(i);
            }
            try w.bytes(&.{ op.local_get, 0, op.call_indirect });
            try w.uleb(callee_type);
            try w.uleb(0);
        } else for ([_]?u32{ m.start, m.relocate }) |maybe| {
            const func = maybe orelse continue;
            try w.bytes(&.{op.call});
            try w.uleb(func);
        }
        try w.bytes(&.{op.end});
    }
};

const Import = struct {
    module: []const u8,
    field: []const u8,
    kind: ExternalKind,
    desc: []const u8,

    fn read(r: *Reader) !Import {
        const module = try r.name();
        const field = try r.name();
        const kind: ExternalKind = @fromBackingInt(@intCast(try r.byte()));
        const start = r.pos;
        switch (kind) {
            .func => try r.skipLeb(),
            .table => {
                _ = try r.byte();
                try r.skipLimits();
            },
            .memory => try r.skipLimits(),
            .global, .tag => {
                _ = try r.byte();
                try r.skipLeb();
            },
            _ => return error.UnsupportedWasmImport,
        }
        return .{ .module = module, .field = field, .kind = kind, .desc = r.buf[start..r.pos] };
    }

    /// As an import from the kernel.
    fn write(import: Import, w: *Writer) !void {
        try w.name(import_module);
        if (std.mem.startsWith(u8, import.module, "GOT.")) {
            try w.uleb(import.module.len + 1 + import.field.len);
            try w.bytes(import.module);
            try w.bytes(".");
            try w.bytes(import.field);
        } else try w.name(import.field);
        try w.byte(@backingInt(import.kind));
        try w.bytes(import.desc);
    }

    fn isTable(import: Import) bool {
        return import.kind == .table and std.mem.eql(u8, import.module, "env") and std.mem.eql(u8, import.field, table_import);
    }
};

fn writeExport(w: *Writer, name: []const u8, kind: ExternalKind, index: u32) !void {
    try w.name(name);
    try w.byte(@backingInt(kind));
    try w.uleb(index);
}

/// Sections in the order that the format wants them.
fn order(id: Section) u8 {
    return switch (id) {
        .tag => 2 * @backingInt(Section.memory) + 1,
        .datacount => 2 * @backingInt(Section.element) + 1,
        else => 2 * @backingInt(id),
    };
}

/// Rewrite a program after `wasm_pic` (with `pic_options`) and, if it can fork(), `wasm_fork`, whose global
/// `fork_state` is. The caller owns the result.
pub fn finalizeProgram(gpa: std.mem.Allocator, wasm: []const u8, fork_state: ?u32) ![]u8 {
    if (wasm.len < 8 or !std.mem.eql(u8, wasm[0..8], "\x00asm\x01\x00\x00\x00")) return error.InvalidWasmMagic;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var m: Module = .{};
    var sections: Reader = .{ .buf = wasm, .pos = 8 };
    while (!sections.atEnd()) {
        const id: Section = @fromBackingInt(@intCast(try sections.byte()));
        try m.scan(id, try sections.take(try sections.uleb(usize)));
    }

    var out: Writer = .{ .gpa = gpa };
    errdefer out.out.deinit(gpa);
    try out.bytes(wasm[0..8]);
    var table_type = m.table_type;
    sections = .{ .buf = wasm, .pos = 8 };
    while (!sections.atEnd()) {
        const id: Section = @fromBackingInt(@intCast(try sections.byte()));
        const payload = try sections.take(try sections.uleb(usize));
        if (table_type) |t| if (id != .custom and order(id) > order(.table)) {
            var w: Writer = .{ .gpa = arena };
            try w.uleb(1);
            try w.bytes(&t);
            for (0..2) |_| try w.uleb(m.table_size + @as(u64, table_base));
            try out.section(.table, w.out.items);
            table_type = null;
        };

        var r: Reader = .{ .buf = payload };
        var w: Writer = .{ .gpa = arena };
        switch (id) {
            .type => {
                try w.uleb(try r.uleb(usize) + 2 * added.len);
                try w.bytes(payload[r.pos..]);
                for (added) |a| {
                    try w.bytes(a.type);
                    try w.bytes(a.callee orelse a.type);
                }
            },
            .import => {
                const count = try r.uleb(usize);
                try w.uleb(count - @intFromBool(m.table_type != null));
                for (0..count) |_| {
                    const import = try Import.read(&r);
                    if (!import.isTable()) try import.write(&w);
                }
            },
            .function => {
                try w.uleb(try r.uleb(usize) + added.len);
                try w.bytes(payload[r.pos..]);
                for (0..added.len) |i| try w.uleb(m.types + 2 * i);
            },
            .table => return error.ProgramHasTables,
            .global => {
                const count = try r.uleb(usize);
                try w.uleb(count);
                for (0..count) |_| {
                    try w.bytes(try r.take(2));
                    try m.writeConstExpr(&r, &w);
                }
            },
            .@"export" => {
                try w.uleb(try r.uleb(usize) + added.len + @intFromBool(fork_state != null));
                try w.bytes(payload[r.pos..]);
                for (added, 0..) |a, i| try writeExport(&w, a.name, .func, @intCast(m.imported_funcs + m.defined_funcs + i));
                if (fork_state) |global| try writeExport(&w, fork_state_export, .global, global);
            },
            .start => continue,
            .element => {
                const count = try r.uleb(usize);
                try w.uleb(count);
                for (0..count) |_| {
                    if (try r.uleb(u32) != 0) return error.UnsupportedElementSegment;
                    try w.uleb(0);
                    try m.writeConstExpr(&r, &w);
                    const start = r.pos;
                    for (0..try r.uleb(usize)) |_| try r.skipLeb();
                    try w.bytes(payload[start..r.pos]);
                }
            },
            .code => {
                try out.bytes(&.{@backingInt(id)});
                var tail: Writer = .{ .gpa = arena };
                for (&added, 0..) |*a, i| {
                    var body: Writer = .{ .gpa = arena };
                    try m.writeAddedBody(a, @intCast(m.types + 2 * i + 1), &body);
                    try tail.uleb(body.out.items.len);
                    try tail.bytes(body.out.items);
                }
                try w.uleb(try r.uleb(usize) + added.len);
                // Not through the arena: the code is most of the program.
                try out.uleb(w.out.items.len + (payload.len - r.pos) + tail.out.items.len);
                try out.bytes(w.out.items);
                try out.bytes(payload[r.pos..]);
                try out.bytes(tail.out.items);
                continue;
            },
            .data => {
                // wasm-ld makes the segments of a program with a shared memory passive.
                for (0..try r.uleb(usize)) |_| {
                    if (try r.uleb(u32) != 1) return error.ActiveDataSegment;
                    _ = try r.take(try r.uleb(usize));
                }
                try out.section(id, payload);
                continue;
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

// ---------------------------------------------------------------------------

const testing = std.testing;

fn testModule(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    var w: Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.bytes("\x00asm\x01\x00\x00\x00");
    // 16 bytes of memory, 2 table entries
    try w.section(.custom, "\x08dylink.0" ++ "\x01\x04\x10\x02\x02\x00");
    try w.section(.type, "\x01\x60\x00\x00");
    try w.section(.import, "\x04" ++
        "\x03env\x0d__memory_base\x03\x7e\x00" ++ "\x03env\x0c__table_base\x03\x7e\x00" ++
        "\x03env\x19__indirect_function_table\x01\x70\x04\x02" ++ "\x07GOT.mem\x04weak\x03\x7e\x01");
    try w.section(.function, "\x02\x00\x00");
    try w.section(.global, &.{ 1, i64_t, 0, op.global_get, 0, op.i64_const, 8, op.i64_add, op.end });
    try w.section(.@"export", "\x01" ++ "\x18" ++ apply_relocs ++ "\x00\x01");
    try w.section(.start, &.{0});
    try w.section(.element, &.{ 1, 0, op.global_get, 1, op.end, 2, 0, 1 });
    try w.section(.code, &.{ 2, 2, 0, op.end, 2, 0, op.end });
    try w.section(.data, data);
    return w.out.toOwnedSlice(gpa);
}

fn sectionOf(wasm: []const u8, id: Section) !?[]const u8 {
    var r: Reader = .{ .buf = wasm, .pos = 8 };
    var last: u8 = 0;
    var found: ?[]const u8 = null;
    while (!r.atEnd()) {
        const got: Section = @fromBackingInt(@intCast(try r.byte()));
        const payload = try r.take(try r.uleb(usize));
        if (got == id) found = payload;
        if (got == .custom) continue;
        try testing.expect(order(got) > last);
        last = order(got);
    }
    return found;
}

test "a program's data, table and start wait for the kernel" {
    const gpa = testing.allocator;
    const module = try testModule(gpa, "\x01\x01\x02hi");
    defer gpa.free(module);
    const res = try finalizeProgram(gpa, module, 2);
    defer gpa.free(res);

    try testing.expectEqual(null, try sectionOf(res, .start));
    try testing.expectEqualSlices(u8, &.{ 1, 0x70, 0x05, 3, 3 }, (try sectionOf(res, .table)).?);
    try testing.expectEqualSlices(u8, "\x03" ++ "\x06kernel\x0d__memory_base\x03\x7e\x00" ++ "\x06kernel\x0c__table_base\x03\x7e\x00" ++
        "\x06kernel\x0cGOT.mem.weak\x03\x7e\x01", (try sectionOf(res, .import)).?);
    try testing.expectEqualSlices(u8, &.{ 1, i64_t, 0, op.i64_const, 0x80, 0x80, 0xc0, 0x00, op.i64_const, 8, op.i64_add, op.end }, (try sectionOf(res, .global)).?);
    try testing.expectEqualSlices(u8, &.{ 1, 0, op.i64_const, 1, op.end, 2, 0, 1 }, (try sectionOf(res, .element)).?);
    try testing.expect(std.mem.endsWith(u8, (try sectionOf(res, .@"export")).?, "\x0f" ++ fork_state_export ++ "\x03\x02"));
    // The two functions, then: start and relocations; the calls through the table.
    try testing.expectEqualSlices(u8, &([_]u8{ 6, 2, 0, op.end, 2, 0, op.end } ++
        [_]u8{ 6, 0, op.call, 0, op.call, 1, op.end } ++
        [_]u8{ 9, 0, op.local_get, 1, op.local_get, 0, op.call_indirect, 4, 0, op.end } ++
        [_]u8{ 9, 0, op.local_get, 1, op.local_get, 0, op.call_indirect, 6, 0, op.end } ++
        [_]u8{ 13, 0, op.local_get, 1, op.local_get, 2, op.local_get, 3, op.local_get, 0, op.call_indirect, 8, 0, op.end }), (try sectionOf(res, .code)).?);
}

test "a program must not write its memory when it is instantiated" {
    const gpa = testing.allocator;
    const module = try testModule(gpa, &.{ 1, 0, op.i64_const, 0, op.end, 1, 'x' });
    defer gpa.free(module);
    try testing.expectError(error.ActiveDataSegment, finalizeProgram(gpa, module, null));
}
