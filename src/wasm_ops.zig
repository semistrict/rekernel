// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! The instructions of a function, parsed, and what each does to the operand stack: for the passes that must know
//! more of a function than where its instructions are (`wasm_fork_function.zig`, `wasm_liveness.zig`).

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

pub const CatchClause = struct {
    kind: u8, // 0=catch, 1=catch_ref, 2=catch_all, 3=catch_all_ref
    tag: u32 = 0,
    label: u32 = 0,
};

pub const ParsedOp = struct {
    opcode: u8,
    subop: u32 = 0,
    start: usize,
    end: usize,
    bt: BlockType = .{ .kind = .void_bt },
    imm_u32: u32 = 0,
    imm_u32_2: u32 = 0,
    labels: []const u32 = &.{},
    catches: []const CatchClause = &.{},
    select_types: []const u8 = &.{},
    ref_ht: u8 = 0,
};

pub fn parseOps(arena: std.mem.Allocator, code: []const u8) ![]ParsedOp {
    var ops: std.ArrayList(ParsedOp) = .empty;
    var r: Reader = .{ .buf = code };
    while (!r.atEnd()) {
        const start = r.pos;
        const c = try r.byte();
        var item: ParsedOp = .{ .opcode = c, .start = start, .end = 0 };
        switch (c) {
            op.block, op.loop, op.@"if", op.@"try" => {
                item.bt = try readBlockType(&r);
            },
            op.try_table => {
                item.bt = try readBlockType(&r);
                const nc = try r.uleb(usize);
                const cs = try arena.alloc(CatchClause, nc);
                for (cs) |*cc| {
                    const kind = try r.byte();
                    cc.* = .{ .kind = kind };
                    if (kind == 0 or kind == 1) cc.tag = try r.uleb(u32);
                    cc.label = try r.uleb(u32);
                }
                item.catches = cs;
            },
            op.br,
            op.br_if,
            op.@"catch",
            op.throw,
            op.rethrow,
            op.delegate,
            op.call,
            op.return_call,
            op.local_get,
            op.local_set,
            op.local_tee,
            op.global_get,
            op.global_set,
            op.table_get,
            op.table_set,
            op.ref_func,
            => {
                item.imm_u32 = try r.uleb(u32);
            },
            op.br_table => {
                const cnt = try r.uleb(usize);
                const ls = try arena.alloc(u32, cnt + 1);
                for (ls) |*l| l.* = try r.uleb(u32);
                item.labels = ls;
            },
            op.call_indirect, op.return_call_indirect => {
                item.imm_u32 = try r.uleb(u32); // type idx
                item.imm_u32_2 = try r.uleb(u32); // table idx
            },
            op.select_t => {
                const cnt = try r.uleb(usize);
                item.select_types = try r.take(cnt);
            },
            0x28...0x3e => {
                try r.skipMemarg();
            },
            op.memory_size, op.memory_grow => {
                item.imm_u32 = try r.uleb(u32);
            },
            op.i32_const => {
                _ = try r.sleb64();
            },
            op.i64_const => {
                _ = try r.sleb64();
            },
            op.f32_const => {
                _ = try r.take(4);
            },
            op.f64_const => {
                _ = try r.take(8);
            },
            op.ref_null => {
                item.ref_ht = try r.byte();
            },
            0xfc => {
                const sub = try r.uleb(u32);
                item.subop = sub;
                switch (sub) {
                    0...7 => {},
                    8 => {
                        _ = try r.uleb(u32);
                        _ = try r.uleb(u32);
                    },
                    9, 11, 13, 15, 16, 17 => {
                        _ = try r.uleb(u32);
                    },
                    10, 12, 14 => {
                        _ = try r.uleb(u32);
                        _ = try r.uleb(u32);
                    },
                    else => return error.UnsupportedMiscOp,
                }
            },
            0xfd => {
                const sub = try r.uleb(u32);
                item.subop = sub;
                if (sub <= 11 or (sub >= 84 and sub <= 93)) {
                    try r.skipMemarg();
                    if (sub >= 84 and sub <= 91) _ = try r.byte();
                } else if (sub == 12 or sub == 13) {
                    _ = try r.take(16);
                } else if (sub >= 21 and sub <= 34) {
                    _ = try r.byte();
                }
            },
            0xfe => {
                const sub = try r.uleb(u32);
                item.subop = sub;
                if (sub == 3) {
                    _ = try r.byte();
                } else {
                    try r.skipMemarg();
                }
            },
            else => {},
        }
        item.end = r.pos;
        try ops.append(arena, item);
    }
    return ops.items;
}

/// What an instruction does to the operand stack.
pub const StackEffect = struct {
    pops: usize = 0,
    push: ?u8 = null,
    unconditional_transfer: bool = false,
};

pub fn atomicEffect(sub: u32) !StackEffect {
    return switch (sub) {
        0x00 => .{ .pops = 2, .push = op.val_i32 }, // notify
        0x01, 0x02 => .{ .pops = 3, .push = op.val_i32 }, // wait32/wait64
        0x03 => .{}, // fence
        0x10, 0x12, 0x13 => .{ .pops = 1, .push = op.val_i32 }, // i32 loads
        0x11, 0x14, 0x15, 0x16 => .{ .pops = 1, .push = op.val_i64 }, // i64 loads
        0x17...0x1d => .{ .pops = 2, .push = null }, // stores
        0x1e, 0x20, 0x21, 0x25, 0x27, 0x28, 0x2c, 0x2e, 0x2f, 0x33, 0x35, 0x36, 0x3a, 0x3c, 0x3d, 0x41, 0x43, 0x44 => .{ .pops = 2, .push = op.val_i32 },
        0x1f, 0x22, 0x23, 0x24, 0x26, 0x29, 0x2a, 0x2b, 0x2d, 0x30, 0x31, 0x32, 0x34, 0x37, 0x38, 0x39, 0x3b, 0x3e, 0x3f, 0x40, 0x42, 0x45, 0x46, 0x47 => .{ .pops = 2, .push = op.val_i64 },
        0x48, 0x4a, 0x4b => .{ .pops = 3, .push = op.val_i32 }, // i32 cmpxchg
        0x49, 0x4c, 0x4d, 0x4e => .{ .pops = 3, .push = op.val_i64 }, // i64 cmpxchg
        else => error.UnsupportedAtomicOp,
    };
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
        op.ref_null => .{ .push = item.ref_ht },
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
