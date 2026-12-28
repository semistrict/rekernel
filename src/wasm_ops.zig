// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! The instructions of a function as the passes over programs read them, and what each does to the operand stack.

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");
const Reader = wasm_codec.Reader;
const Writer = wasm_codec.Writer;
const op = wasm_codec.op;

pub const BlockType = struct {
    kind: enum { void_bt, val_bt, type_bt },
    val: u8 = 0,
    type_idx: u32 = 0,

    pub fn params(self: BlockType, types: []const FuncType) []const u8 {
        return switch (self.kind) {
            .void_bt, .val_bt => &.{},
            .type_bt => types[self.type_idx].params,
        };
    }

    pub fn results(self: BlockType, types: []const FuncType, single_buf: *[1]u8) []const u8 {
        return switch (self.kind) {
            .void_bt => &.{},
            .val_bt => {
                single_buf[0] = self.val;
                return single_buf[0..1];
            },
            .type_bt => types[self.type_idx].results,
        };
    }
};

pub const FuncType = struct {
    params: []const u8,
    results: []const u8,
};

pub fn readBlockType(r: *Reader) !BlockType {
    const b = try r.byte();
    switch (b) {
        op.void_block => return .{ .kind = .void_bt },
        op.val_i32, op.val_i64, op.val_f32, op.val_f64, op.val_v128, op.funcref, op.externref, op.exnref => {
            return .{ .kind = .val_bt, .val = b };
        },
        else => {},
    }
    r.pos -= 1;
    const idx = try r.sleb64();
    return .{ .kind = .type_bt, .type_idx = std.math.cast(u32, idx) orelse return error.InvalidBlockType };
}

pub fn writeBlockType(w: *Writer, bt: BlockType) !void {
    switch (bt.kind) {
        .void_bt => try w.byte(op.void_block),
        .val_bt => try w.byte(bt.val),
        .type_bt => try w.sleb(bt.type_idx),
    }
}

/// A constant of the type: 0, or null.
pub fn writeZero(w: *Writer, vt: u8) !void {
    switch (vt) {
        op.val_i32 => try w.bytes(&.{ op.i32_const, 0 }),
        op.val_i64 => try w.bytes(&.{ op.i64_const, 0 }),
        op.val_f32 => try w.bytes(&(.{op.f32_const} ++ @as([4]u8, @splat(0)))),
        op.val_f64 => try w.bytes(&(.{op.f64_const} ++ @as([8]u8, @splat(0)))),
        op.val_v128 => try w.bytes(&(.{ 0xfd, 12 } ++ @as([16]u8, @splat(0)))),
        op.funcref, op.externref, op.exnref => try w.bytes(&.{ op.ref_null, vt }),
        else => return error.UnsupportedValType,
    }
}

/// What an instruction has several of. They are checked when it is read.
pub fn List(comptime Item: type, comptime readItem: fn (r: *Reader) anyerror!Item) type {
    return struct {
        len: usize = 0,
        bytes: []const u8 = &.{},

        fn read(r: *Reader, len: usize) !@This() {
            // Every item consumes at least one byte; refuse counts larger than remaining input.
            if (len > r.buf.len - r.pos) return error.TruncatedWasm;
            const start = r.pos;
            for (0..len) |_| _ = try readItem(r);
            return .{ .len = len, .bytes = r.buf[start..r.pos] };
        }

        pub fn iterate(self: @This()) Iterator {
            return .{ .rest = .{ .buf = self.bytes } };
        }

        pub const Iterator = struct {
            rest: Reader,

            pub fn next(self: *Iterator) ?Item {
                return if (self.rest.atEnd()) null else readItem(&self.rest) catch unreachable;
            }
        };
    };
}

pub const CatchClause = struct {
    kind: Kind,
    tag: u32 = 0,
    label: u32,

    pub const Kind = enum(u8) {
        one = 0,
        one_ref = 1,
        all = 2,
        all_ref = 3,

        pub fn hasTag(kind: Kind) bool {
            return kind == .one or kind == .one_ref;
        }
    };

    fn read(r: *Reader) !CatchClause {
        const kind = std.enums.fromInt(Kind, try r.byte()) orelse return error.UnknownWasmInstruction;
        const tag = if (kind.hasTag()) try r.uleb(u32) else 0;
        return .{ .kind = kind, .tag = tag, .label = try r.uleb(u32) };
    }

    pub fn write(clause: CatchClause, w: *Writer) !void {
        try w.byte(@backingInt(clause.kind));
        if (clause.kind.hasTag()) try w.uleb(clause.tag);
        try w.uleb(clause.label);
    }
};

fn readIndex(r: *Reader) !u32 {
    return r.uleb(u32);
}

/// An instruction, and those of its immediates that a pass has use for.
pub const ParsedOp = struct {
    opcode: u8,
    /// After one of the prefixes: 0xfc, 0xfd, 0xfe.
    subop: u32 = 0,
    start: usize,
    end: usize,
    bt: BlockType = .{ .kind = .void_bt },
    /// Of a local, a global, a function, a type, a label, a tag, a table, a segment, or the memory. Some have two.
    imm_u32: u32 = 0,
    imm_u32_2: u32 = 0,
    /// i32.const, i64.const
    value: i64 = 0,
    mem: Reader.MemArg = .{ .align_log2 = 0, .mem_idx = 0, .offset = 0 },
    lane: u8 = 0,
    /// br_table: the last is for all other numbers.
    labels: List(u32, readIndex) = .{},
    catches: List(CatchClause, CatchClause.read) = .{},
    ref_type: u8 = 0,
};

pub fn parseOps(arena: std.mem.Allocator, code: []const u8) ![]ParsedOp {
    var ops: std.ArrayList(ParsedOp) = .empty;
    var r: Reader = .{ .buf = code };
    while (!r.atEnd()) try ops.append(arena, try readOp(&r));
    return ops.items;
}

/// The next instruction. One that is not known is an error: where the next one begins is not known then either.
pub fn readOp(r: *Reader) !ParsedOp {
    const start = r.pos;
    var item: ParsedOp = .{ .opcode = try r.byte(), .start = start, .end = 0 };
    switch (item.opcode) {
        op.block, op.loop, op.@"if", op.@"try" => item.bt = try readBlockType(r),
        op.try_table => {
            item.bt = try readBlockType(r);
            item.catches = try .read(r, try r.uleb(usize));
        },
        op.br, op.br_if, op.delegate, op.rethrow => item.imm_u32 = try r.uleb(u32),
        op.br_table => item.labels = try .read(r, try std.math.add(usize, try r.uleb(usize), 1)),
        op.@"catch", op.throw => item.imm_u32 = try r.uleb(u32),
        op.call, op.return_call, op.ref_func => item.imm_u32 = try r.uleb(u32),
        // a type, and a table
        op.call_indirect, op.return_call_indirect => {
            item.imm_u32 = try r.uleb(u32);
            item.imm_u32_2 = try r.uleb(u32);
        },
        op.local_get, op.local_set, op.local_tee, op.global_get, op.global_set => item.imm_u32 = try r.uleb(u32),
        op.table_get, op.table_set => item.imm_u32 = try r.uleb(u32),
        op.memory_size, op.memory_grow => item.imm_u32 = try r.uleb(u32),
        // its types
        op.select_t => _ = try r.take(try r.uleb(usize)),
        op.i32_load...op.memory_size - 1 => item.mem = try r.memarg(),
        op.i32_const, op.i64_const => item.value = try r.sleb64(),
        op.f32_const => _ = try r.take(4),
        op.f64_const => _ = try r.take(8),
        op.ref_null => {
            item.ref_type = try r.byte();
            switch (item.ref_type) {
                op.funcref, op.externref, op.exnref => {},
                else => return error.UnknownWasmInstruction,
            }
        },
        op.@"unreachable", op.nop, op.@"else", op.throw_ref, op.end, op.@"return", op.catch_all => {},
        op.drop, op.select, op.ref_is_null => {},
        // comparisons, arithmetic, conversions, sign extension
        op.i32_eqz...op.i64_extend32_s => {},
        0xfc => {
            item.subop = try r.uleb(u32);
            switch (item.subop) {
                // saturating truncation
                0...7 => {},
                // data.drop, memory.fill, elem.drop, table.grow, table.size, table.fill
                9, 11, 13, 15, 16, 17 => item.imm_u32 = try r.uleb(u32),
                // memory.init, memory.copy, table.init, table.copy
                8, 10, 12, 14 => {
                    item.imm_u32 = try r.uleb(u32);
                    item.imm_u32_2 = try r.uleb(u32);
                },
                else => return error.UnknownWasmInstruction,
            }
        },
        // SIMD, the relaxed kind too
        0xfd => {
            item.subop = try r.uleb(u32);
            switch (item.subop) {
                0...11, 92, 93 => item.mem = try r.memarg(),
                // v128.const, i8x16.shuffle
                12, 13 => _ = try r.take(16),
                21...34 => item.lane = try r.byte(),
                84...91 => {
                    item.mem = try r.memarg();
                    item.lane = try r.byte();
                },
                14...20, 35...83, 94...0x113 => {},
                else => return error.UnknownWasmInstruction,
            }
        },
        // atomics
        0xfe => {
            item.subop = try r.uleb(u32);
            switch (item.subop) {
                0x03 => _ = try r.byte(),
                0x00...0x02, 0x10...0x4e => item.mem = try r.memarg(),
                else => return error.UnknownWasmInstruction,
            }
        },
        else => return error.UnknownWasmInstruction,
    }
    item.end = r.pos;
    return item;
}

/// What an instruction does to the operand stack.
pub const StackEffect = struct {
    pops: usize = 0,
    push: ?u8 = null,
    unconditional_transfer: bool = false,
};

/// What an atomic instruction, but for `atomic.fence`, takes after its address, and what it leaves.
pub const AtomicType = struct {
    /// Of these, `n_operands` are operands.
    operand_types: [2]u8,
    n_operands: u2,
    result: ?u8,
    /// Which its address has to have, and that the instruction has to name.
    align_log2: u2,

    /// How many numbers there are of such instructions.
    pub const count = 0x4f;

    pub fn of(sub: u32) !AtomicType {
        switch (sub) {
            0x00 => return .{ .operand_types = .{ op.val_i32, undefined }, .n_operands = 1, .result = op.val_i32, .align_log2 = 2 }, // notify
            0x01 => return .{ .operand_types = .{ op.val_i32, op.val_i64 }, .n_operands = 2, .result = op.val_i32, .align_log2 = 2 }, // wait32
            0x02 => return .{ .operand_types = @splat(op.val_i64), .n_operands = 2, .result = op.val_i32, .align_log2 = 3 }, // wait64
            0x10...count - 1 => {},
            else => return error.UnsupportedAtomicOp,
        }
        // Each does the same for i32, i64, i32 as 8 and 16 bits, and i64 as 8, 16 and 32.
        const form = (sub - 0x10) % 7;
        const value: u8 = if (([7]bool{ false, true, false, false, true, true, true })[form]) op.val_i64 else op.val_i32;
        const n_operands: u2, const result: ?u8 = switch (sub) {
            0x10...0x16 => .{ 0, value }, // load
            0x17...0x1d => .{ 1, null }, // store
            0x1e...0x47 => .{ 1, value }, // read, modify, write
            else => .{ 2, value }, // cmpxchg
        };
        return .{
            .operand_types = @splat(value),
            .n_operands = n_operands,
            .result = result,
            .align_log2 = ([7]u2{ 2, 3, 0, 1, 0, 1, 2 })[form],
        };
    }

    pub fn operands(t: *const AtomicType) []const u8 {
        return t.operand_types[0..t.n_operands];
    }

    pub fn writes(sub: u32) bool {
        return sub >= 0x17;
    }
};

pub fn atomicEffect(sub: u32) !StackEffect {
    if (sub == 0x03) return .{}; // fence
    const t = try AtomicType.of(sub);
    return .{ .pops = 1 + @as(u32, t.n_operands), .push = t.result };
}

pub fn simdEffect(sub: u32) StackEffect {
    return switch (sub) {
        0...10, 92, 93 => .{ .pops = 1, .push = op.val_v128 }, // loads / load_splat / load_zero
        11 => .{ .pops = 2, .push = null }, // v128.store
        12 => .{ .pops = 0, .push = op.val_v128 }, // v128.const
        13 => .{ .pops = 2, .push = op.val_v128 }, // i8x16.shuffle
        15...20 => .{ .pops = 1, .push = op.val_v128 }, // splats
        21, 22, 24, 25, 27 => .{ .pops = 1, .push = op.val_i32 }, // extract_lane i32
        29 => .{ .pops = 1, .push = op.val_i64 },
        31 => .{ .pops = 1, .push = op.val_f32 },
        33 => .{ .pops = 1, .push = op.val_f64 },
        23, 26, 28, 30, 32, 34 => .{ .pops = 2, .push = op.val_v128 }, // replace_lane
        77 => .{ .pops = 1, .push = op.val_v128 }, // v128.not
        82 => .{ .pops = 3, .push = op.val_v128 }, // v128.bitselect
        83, 99, 100, 131, 132, 163, 164, 195, 196 => .{ .pops = 1, .push = op.val_i32 }, // any_true/all_true/bitmask
        84...87 => .{ .pops = 2, .push = op.val_v128 }, // load*_lane
        88...91 => .{ .pops = 2, .push = null }, // store*_lane
        // Unary v128 -> v128 ops (Wasm SIMD 1.0 + relaxed SIMD):
        94...98, // f32x4.demote_f64x2_zero, f64x2.promote_low_f32x4, i8x16.{abs,neg,popcnt}
        103...106, // f32x4.{ceil,floor,trunc,nearest}
        116,
        117,
        122,
        148, // f64x2.{ceil,floor,trunc,nearest} (123 is binary i8x16.avgr_u)
        124...129, // i16x8/i32x4.extadd_pairwise_*, i16x8.{abs,neg}
        135...138, // i16x8.extend_{low,high}_i8x16_{s,u}
        160,
        161, // i32x4.{abs,neg}
        167...170, // i32x4.extend_{low,high}_i16x8_{s,u}
        192,
        193, // i64x2.{abs,neg}
        199...202, // i64x2.extend_{low,high}_i32x4_{s,u}
        224,
        225,
        227, // f32x4.{abs,neg,sqrt}
        236,
        237,
        239, // f64x2.{abs,neg,sqrt}
        248...255, // i32x4.trunc_sat_f32x4_*, f32x4.convert_i32x4_*, i32x4.trunc_sat_f64x2_*_zero, f64x2.convert_low_i32x4_*
        0x101...0x104, // relaxed trunc_f32x4/f64x2
        => .{ .pops = 1, .push = op.val_v128 },
        // Ternary relaxed SIMD (madd/nmadd/laneselect/dot_add):
        0x105...0x10c, 0x113 => .{ .pops = 3, .push = op.val_v128 },
        else => .{ .pops = 2, .push = op.val_v128 },
    };
}

pub fn scalarOpEffect(
    item: ParsedOp,
    local_types: []const u8,
    global_types: []const u8,
    mem64: bool,
    table64: bool,
) !StackEffect {
    const idx_t: u8 = if (mem64) op.val_i64 else op.val_i32;
    const tidx_t: u8 = if (table64) op.val_i64 else op.val_i32;
    return switch (item.opcode) {
        op.@"unreachable", op.@"return", op.throw, op.rethrow, op.throw_ref => .{ .unconditional_transfer = true },
        op.nop => .{},
        op.drop => .{ .pops = 1 },
        op.local_get => .{ .push = local_types[item.imm_u32] },
        op.local_set => .{ .pops = 1 },
        op.local_tee => .{ .pops = 1, .push = local_types[item.imm_u32] },
        op.global_get => .{ .push = global_types[item.imm_u32] },
        op.global_set => .{ .pops = 1 },
        op.table_get => .{ .pops = 1, .push = op.funcref },
        op.table_set => .{ .pops = 2 },
        op.i32_load, 0x2c, 0x2d, 0x2e, 0x2f => .{ .pops = 1, .push = op.val_i32 },
        op.i64_load, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => .{ .pops = 1, .push = op.val_i64 },
        op.f32_load => .{ .pops = 1, .push = op.val_f32 },
        op.f64_load => .{ .pops = 1, .push = op.val_f64 },
        0x36...0x3e => .{ .pops = 2 },
        op.memory_size => .{ .push = idx_t },
        op.memory_grow => .{ .pops = 1, .push = idx_t },
        op.i32_const => .{ .push = op.val_i32 },
        op.i64_const => .{ .push = op.val_i64 },
        op.f32_const => .{ .push = op.val_f32 },
        op.f64_const => .{ .push = op.val_f64 },
        0x45, 0x50 => .{ .pops = 1, .push = op.val_i32 },
        0x46...0x4f, 0x51...0x66 => .{ .pops = 2, .push = op.val_i32 },
        0x67...0x69 => .{ .pops = 1, .push = op.val_i32 },
        0x6a...0x78 => .{ .pops = 2, .push = op.val_i32 },
        0x79...0x7b => .{ .pops = 1, .push = op.val_i64 },
        0x7c...0x8a => .{ .pops = 2, .push = op.val_i64 },
        0x8b...0x91 => .{ .pops = 1, .push = op.val_f32 },
        0x92...0x98 => .{ .pops = 2, .push = op.val_f32 },
        0x99...0x9f => .{ .pops = 1, .push = op.val_f64 },
        0xa0...0xa6 => .{ .pops = 2, .push = op.val_f64 },
        0xa7...0xab, 0xbc, 0xc0, 0xc1 => .{ .pops = 1, .push = op.val_i32 },
        0xac...0xb1, 0xbd, 0xc2...0xc4 => .{ .pops = 1, .push = op.val_i64 },
        0xb2...0xb6, 0xbe => .{ .pops = 1, .push = op.val_f32 },
        0xb7...0xbb, 0xbf => .{ .pops = 1, .push = op.val_f64 },
        op.ref_null => .{ .push = item.ref_type },
        op.ref_is_null => .{ .pops = 1, .push = op.val_i32 },
        op.ref_func => .{ .push = op.funcref },
        0xfc => switch (item.subop) {
            0...3 => .{ .pops = 1, .push = op.val_i32 },
            4...7 => .{ .pops = 1, .push = op.val_i64 },
            8, 10, 11, 12, 14, 17 => .{ .pops = 3 },
            9, 13 => .{},
            15 => .{ .pops = 2, .push = tidx_t },
            16 => .{ .push = tidx_t },
            else => return error.UnsupportedMiscOp,
        },
        0xfd => simdEffect(item.subop),
        0xfe => try atomicEffect(item.subop),
        else => return error.UnsupportedOpcode,
    };
}

// ---- Tests ----

const testing = std.testing;

test "each instruction ends where the next one begins" {
    const all = [_][]const u8{
        &.{ op.block, op.void_block },
        &.{ op.loop, op.val_i64 },
        &.{ op.@"if", 0x80, 0x01 },
        &.{ op.try_table, op.void_block, 4, 0, 5, 1, 1, 6, 2, 2, 0, 3, 0x83, 0x01 },
        &.{ op.br_table, 2, 0, 0x81, 0x01, 7 },
        &.{ op.call_indirect, 0x82, 0x01, 1 },
        &.{ op.select_t, 1, op.val_i32 },
        &.{ op.i64_load, 3, 0x80, 0x80, 0x80, 0x80, 0x10 },
        &.{ op.i32_store, 0x42, 1, 8 },
        &.{ op.i64_const, 0x7f },
        &.{ op.f64_const, op.end, op.end, op.end, op.end, op.end, op.end, op.end, op.end },
        &.{ op.ref_null, op.exnref },
        &.{ 0xfc, 0 },
        &.{ 0xfc, 10, 0, 1 },
        &.{ 0xfc, 11, 0 },
        &([_]u8{ 0xfd, 12 } ++ @as([16]u8, @splat(op.end))),
        &.{ 0xfd, 86, 2, 4, 3 },
        &.{ 0xfd, 0x93, 0x02 },
        &.{ 0xfe, 0x03, 0 },
        &.{ 0xfe, 0x48, 2, 16 },
        &.{op.end},
    };
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(testing.allocator);
    for (all) |one| try code.appendSlice(testing.allocator, one);
    var r: Reader = .{ .buf = code.items };
    for (all) |one| {
        const item = try readOp(&r);
        try testing.expectEqualSlices(u8, one, code.items[item.start..item.end]);
    }
    try testing.expect(r.atEnd());
}

test "what an instruction has several of" {
    var r: Reader = .{ .buf = &.{ op.br_table, 1, 0x81, 0x01, 7, op.try_table, op.void_block, 2, 1, 5, 6, 2, 3 } };
    const labels = (try readOp(&r)).labels;
    try testing.expectEqual(2, labels.len);
    var label = labels.iterate();
    try testing.expectEqual(129, label.next());
    try testing.expectEqual(7, label.next());
    try testing.expectEqual(null, label.next());

    const catches = (try readOp(&r)).catches;
    try testing.expectEqual(2, catches.len);
    var clause = catches.iterate();
    try testing.expectEqual(CatchClause{ .kind = .one_ref, .tag = 5, .label = 6 }, clause.next());
    try testing.expectEqual(CatchClause{ .kind = .all, .label = 3 }, clause.next());
    try testing.expectEqual(null, clause.next());
}

test "an instruction that is not known is an error" {
    for ([_][]const u8{
        &.{0x16},
        &.{0x27},
        &.{0xc5},
        &.{0xff},
        &.{ op.try_table, op.void_block, 1, 4, 0 },
        &.{ op.ref_null, 5 },
        &.{ 0xfc, 18 },
        &.{ 0xfd, 0x94, 0x02 },
        &.{ 0xfe, 0x4f, 0, 0 },
    }) |code| {
        var r: Reader = .{ .buf = code };
        try testing.expectError(error.UnknownWasmInstruction, readOp(&r));
    }
    var short: Reader = .{ .buf = &.{ op.i64_load, 3 } };
    try testing.expectError(error.TruncatedWasm, readOp(&short));
}
