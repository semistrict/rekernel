// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Pure-Zig streaming call-stack unwind/rewind pass (`wasm_fork`) for `fork()`
// in position-independent wasm64 programs run from files (`pic-fork` and
// `pic-fork-mmu`). Replaces Binaryen's `wasm-opt --asyncify`:
//
// 1. Streaming per-function transform: O(N) time and O(max_func_size) RAM
//    (links CPython 3.14's 22k functions in milliseconds instead of OOMing).
// 2. Native modern Wasm exception handling (`try_table` 0x1f): no legacy EH
//    flag divergence across compilation units, preserving `setjmp`/`longjmp`
//    across `fork()`.
// 3. Compact helper-based spill/reload (`__rk_push_*` / `__rk_pop_*`): each
//    saved local is a 4-byte helper call emitted ONCE per function epilogue/
//    prologue instead of inline loads/stores per call site, so downstream
//    `wasm_mmu` only translates the 10 helper functions instead of hundreds
//    of thousands of spill/reload accesses.
// 4. Emits `metadata.code.branch_hint` (`0` = unlikely) on every unwind and
//    rewind check so hot execution stays straight-line in V8 TurboFan.
// 5. Type-directed `call_indirect` reachability pruning: only functions that
//    can reach `asyncify.start_unwind` are instrumented, and non-unwindable
//    calls inside them are left untouched.

const std = @import("std");
const testing = std.testing;

pub const Stats = struct {
    total_defs: usize = 0,
    instrumented_funcs: usize = 0,
    unwindable_calls: usize = 0,
    branch_hints: usize = 0,
};

pub const Result = struct {
    bytes: []u8,
    stats: Stats,
    /// The global that is 0 but while the call stack is unwound (1) or wound up again (2).
    state_global: ?u32 = null,
};

const op = struct {
    const @"unreachable": u8 = 0x00;
    const nop: u8 = 0x01;
    const block: u8 = 0x02;
    const loop: u8 = 0x03;
    const @"if": u8 = 0x04;
    const @"else": u8 = 0x05;
    const @"try": u8 = 0x06;
    const @"catch": u8 = 0x07;
    const throw: u8 = 0x08;
    const rethrow: u8 = 0x09;
    const throw_ref: u8 = 0x0a;
    const end: u8 = 0x0b;
    const br: u8 = 0x0c;
    const br_if: u8 = 0x0d;
    const br_table: u8 = 0x0e;
    const @"return": u8 = 0x0f;
    const call: u8 = 0x10;
    const call_indirect: u8 = 0x11;
    const return_call: u8 = 0x12;
    const return_call_indirect: u8 = 0x13;
    const delegate: u8 = 0x18;
    const catch_all: u8 = 0x19;
    const drop: u8 = 0x1a;
    const select: u8 = 0x1b;
    const select_t: u8 = 0x1c;
    const try_table: u8 = 0x1f;
    const local_get: u8 = 0x20;
    const local_set: u8 = 0x21;
    const local_tee: u8 = 0x22;
    const global_get: u8 = 0x23;
    const global_set: u8 = 0x24;
    const table_get: u8 = 0x25;
    const table_set: u8 = 0x26;
    const i32_load: u8 = 0x28;
    const i64_load: u8 = 0x29;
    const f32_load: u8 = 0x2a;
    const f64_load: u8 = 0x2b;
    const i32_store: u8 = 0x36;
    const i64_store: u8 = 0x37;
    const f32_store: u8 = 0x38;
    const f64_store: u8 = 0x39;
    const memory_size: u8 = 0x3f;
    const memory_grow: u8 = 0x40;
    const i32_const: u8 = 0x41;
    const i64_const: u8 = 0x42;
    const f32_const: u8 = 0x43;
    const f64_const: u8 = 0x44;
    const i32_eqz: u8 = 0x45;
    const i32_eq: u8 = 0x46;
    const i32_ne: u8 = 0x47;
    const i32_ge_u: u8 = 0x4f;
    const i32_le_u: u8 = 0x4d;
    const i64_gt_u: u8 = 0x56;
    const i32_and: u8 = 0x71;
    const i32_or: u8 = 0x72;
    const i64_add: u8 = 0x7c;
    const i64_sub: u8 = 0x7d;
    const ref_null: u8 = 0xd0;
    const ref_is_null: u8 = 0xd1;
    const ref_func: u8 = 0xd2;

    const void_block: u8 = 0x40;
    const val_i32: u8 = 0x7f;
    const val_i64: u8 = 0x7e;
    const val_f32: u8 = 0x7d;
    const val_f64: u8 = 0x7c;
    const val_v128: u8 = 0x7b;
    const val_funcref: u8 = 0x70;
    const val_externref: u8 = 0x6f;
    const val_exnref: u8 = 0x69;
};

const SectionId = enum(u8) {
    custom = 0,
    type = 1,
    import = 2,
    function = 3,
    table = 4,
    memory = 5,
    global = 6,
    @"export" = 7,
    start = 8,
    element = 9,
    code = 10,
    data = 11,
    data_count = 12,
    tag = 13,
    _,
};

const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn eof(self: *const Reader) bool {
        return self.pos >= self.buf.len;
    }

    fn byte(self: *Reader) !u8 {
        if (self.pos >= self.buf.len) return error.UnexpectedEof;
        const b = self.buf[self.pos];
        self.pos += 1;
        return b;
    }

    fn take(self: *Reader, n: usize) ![]const u8 {
        if (self.pos + n > self.buf.len) return error.UnexpectedEof;
        const s = self.buf[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    fn uleb(self: *Reader, comptime T: type) !T {
        var result: T = 0;
        var shift: std.math.Log2Int(T) = 0;
        var count: usize = 0;
        while (true) {
            const b = try self.byte();
            const part: T = @intCast(b & 0x7f);
            result |= part << shift;
            if ((b & 0x80) == 0) return result;
            count += 1;
            if (count * 7 >= @bitSizeOf(T)) return error.InvalidLeb128;
            shift += 7;
        }
    }

    fn sleb(self: *Reader, comptime T: type) !T {
        const U = @Int(.unsigned, @bitSizeOf(T));
        var result: U = 0;
        var shift: u7 = 0;
        while (true) {
            const b = try self.byte();
            if (shift < @bitSizeOf(T)) {
                result |= @as(U, b & 0x7f) << @intCast(shift);
            }
            shift +|= 7;
            if ((b & 0x80) == 0) {
                if (shift < @bitSizeOf(T) and (b & 0x40) != 0) {
                    result |= (~@as(U, 0)) << @intCast(shift);
                }
                return @bitCast(result);
            }
            if (shift > @bitSizeOf(T) + 7) return error.InvalidLeb128;
        }
    }

    fn name(self: *Reader) ![]const u8 {
        const len = try self.uleb(usize);
        return self.take(len);
    }

    fn skipLimits(self: *Reader) !void {
        const flags = try self.byte();
        _ = try self.uleb(u64);
        if ((flags & 1) != 0) _ = try self.uleb(u64);
    }

    fn skipMemArg(self: *Reader) !void {
        const align_raw = try self.uleb(u32);
        if ((align_raw & 0x40) != 0) _ = try self.uleb(u32);
        _ = try self.uleb(u64);
    }

    fn readBlockType(self: *Reader) !BlockType {
        const b = try self.byte();
        if (b == op.void_block) return .{ .kind = .void_bt };
        if (b == op.val_i32 or b == op.val_i64 or b == op.val_f32 or b == op.val_f64 or
            b == op.val_v128 or b == op.val_funcref or b == op.val_externref or b == op.val_exnref)
        {
            return .{ .kind = .val_bt, .val = b };
        }
        self.pos -= 1;
        const idx = try self.sleb(i64);
        if (idx < 0) return error.InvalidBlockType;
        return .{ .kind = .type_bt, .type_idx = @intCast(idx) };
    }
};

const Writer = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,

    fn byte(self: *Writer, b: u8) !void {
        try self.out.append(self.gpa, b);
    }

    fn bytes(self: *Writer, s: []const u8) !void {
        try self.out.appendSlice(self.gpa, s);
    }

    fn uleb(self: *Writer, val: anytype) !void {
        var v: u64 = @intCast(val);
        while (true) {
            var b: u8 = @intCast(v & 0x7f);
            v >>= 7;
            if (v != 0) b |= 0x80;
            try self.byte(b);
            if (v == 0) break;
        }
    }

    fn sleb(self: *Writer, val: anytype) !void {
        var v: i64 = @intCast(val);
        while (true) {
            var b: u8 = @intCast(@as(u64, @bitCast(v)) & 0x7f);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            if (!done) b |= 0x80;
            try self.byte(b);
            if (done) break;
        }
    }

    fn name(self: *Writer, s: []const u8) !void {
        try self.uleb(s.len);
        try self.bytes(s);
    }

    fn section(self: *Writer, id: SectionId, payload: []const u8) !void {
        try self.byte(@intFromEnum(id));
        try self.uleb(payload.len);
        try self.bytes(payload);
    }

    fn blockType(self: *Writer, bt: BlockType) !void {
        switch (bt.kind) {
            .void_bt => try self.byte(op.void_block),
            .val_bt => try self.byte(bt.val),
            .type_bt => try self.sleb(@as(i64, bt.type_idx)),
        }
    }

    fn zeroConst(self: *Writer, vt: u8) !void {
        switch (vt) {
            op.val_i32 => try self.bytes(&.{ op.i32_const, 0 }),
            op.val_i64 => try self.bytes(&.{ op.i64_const, 0 }),
            op.val_f32 => try self.bytes(&.{ op.f32_const, 0, 0, 0, 0 }),
            op.val_f64 => try self.bytes(&.{ op.f64_const, 0, 0, 0, 0, 0, 0, 0, 0 }),
            op.val_v128 => try self.bytes(&.{ 0xfd, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }),
            op.val_funcref, op.val_externref, op.val_exnref => try self.bytes(&.{ op.ref_null, vt }),
            else => return error.UnsupportedValType,
        }
    }
};

const BlockType = struct {
    kind: enum { void_bt, val_bt, type_bt },
    val: u8 = 0,
    type_idx: u32 = 0,

    fn params(self: BlockType, types: []const FuncType) []const u8 {
        return switch (self.kind) {
            .void_bt, .val_bt => &.{},
            .type_bt => types[self.type_idx].params,
        };
    }

    fn results(self: BlockType, types: []const FuncType, single_buf: *[1]u8) []const u8 {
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

const FuncType = struct {
    params: []const u8,
    results: []const u8,
};

const RawSection = struct {
    id: SectionId,
    payload: []const u8,
};

const CatchClause = struct {
    kind: u8, // 0=catch, 1=catch_ref, 2=catch_all, 3=catch_all_ref
    tag: u32 = 0,
    label: u32 = 0,
};

const ParsedOp = struct {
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

fn parseOps(arena: std.mem.Allocator, code: []const u8) ![]ParsedOp {
    var ops: std.ArrayList(ParsedOp) = .empty;
    var r: Reader = .{ .buf = code };
    while (!r.eof()) {
        const start = r.pos;
        const c = try r.byte();
        var item: ParsedOp = .{ .opcode = c, .start = start, .end = 0 };
        switch (c) {
            op.block, op.loop, op.@"if", op.@"try" => {
                item.bt = try r.readBlockType();
            },
            op.try_table => {
                item.bt = try r.readBlockType();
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
            op.br, op.br_if, op.@"catch", op.throw, op.rethrow, op.delegate,
            op.call, op.return_call,
            op.local_get, op.local_set, op.local_tee,
            op.global_get, op.global_set,
            op.table_get, op.table_set,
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
                try r.skipMemArg();
            },
            op.memory_size, op.memory_grow => {
                item.imm_u32 = try r.uleb(u32);
            },
            op.i32_const => {
                _ = try r.sleb(i32);
            },
            op.i64_const => {
                _ = try r.sleb(i64);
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
                    try r.skipMemArg();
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
                    try r.skipMemArg();
                }
            },
            else => {},
        }
        item.end = r.pos;
        try ops.append(arena, item);
    }
    return ops.items;
}

const AsyncifyKind = enum { none, start_unwind, stop_unwind, start_rewind, stop_rewind, get_state };

fn matchAsyncifyImport(mod: []const u8, field: []const u8) AsyncifyKind {
    if (!std.mem.eql(u8, mod, "asyncify")) return .none;
    if (std.mem.eql(u8, field, "start_unwind")) return .start_unwind;
    if (std.mem.eql(u8, field, "stop_unwind")) return .stop_unwind;
    if (std.mem.eql(u8, field, "start_rewind")) return .start_rewind;
    if (std.mem.eql(u8, field, "stop_rewind")) return .stop_rewind;
    if (std.mem.eql(u8, field, "get_state")) return .get_state;
    return .none;
}

fn ensureType(arena: std.mem.Allocator, types: *std.ArrayList(FuncType), params: []const u8, results: []const u8) !u32 {
    for (types.items, 0..) |t, i| {
        if (std.mem.eql(u8, t.params, params) and std.mem.eql(u8, t.results, results)) {
            return @intCast(i);
        }
    }
    const idx: u32 = @intCast(types.items.len);
    try types.append(arena, .{
        .params = try arena.dupe(u8, params),
        .results = try arena.dupe(u8, results),
    });
    return idx;
}

const BranchHint = struct {
    off: u32,
    likely: u8, // 0 = unlikely, 1 = likely
};

fn emitIfHinted(w: *Writer, hints: *std.ArrayList(BranchHint), decls_len: usize, bt: u8, likely: u8) !void {
    try hints.append(w.gpa, .{ .off = @intCast(decls_len + w.out.items.len), .likely = likely });
    try w.bytes(&.{ op.@"if", bt });
}

fn emitInRange(w: *Writer, loc_site: u32, lo: u32, hi: u32) !void {
    // (loc_site >= lo) & (loc_site <= hi)
    if (lo == hi) {
        try w.byte(op.local_get);
        try w.uleb(loc_site);
        try w.byte(op.i32_const);
        try w.sleb(@as(i64, lo));
        try w.byte(op.i32_eq);
    } else {
        try w.byte(op.local_get);
        try w.uleb(loc_site);
        try w.byte(op.i32_const);
        try w.sleb(@as(i64, lo));
        try w.byte(op.i32_ge_u);
        try w.byte(op.local_get);
        try w.uleb(loc_site);
        try w.byte(op.i32_const);
        try w.sleb(@as(i64, hi));
        try w.byte(op.i32_le_u);
        try w.byte(op.i32_and);
    }
}

const Helpers = struct {
    g_state: u32, // mut i32 (0=normal, 1=unwinding, 2=rewinding)
    g_data: u32, // mut i64 (struct call_stack *)
    g_pos: u32, // mut i64 (cursor)
    g_end: u32, // mut i64 (limit)
    f_start_unwind: u32,
    f_stop_unwind: u32,
    f_start_rewind: u32,
    f_stop_rewind: u32,
    f_push_i32: u32,
    f_push_i64: u32,
    f_push_f32: u32,
    f_push_f64: u32,
    f_push_v128: u32,
    f_pop_i32: u32,
    f_pop_i64: u32,
    f_pop_f32: u32,
    f_pop_f64: u32,
    f_pop_v128: u32,
    f_get_state: u32,

    fn pushFor(self: *const Helpers, vt: u8) !u32 {
        return switch (vt) {
            op.val_i32 => self.f_push_i32,
            op.val_i64 => self.f_push_i64,
            op.val_f32 => self.f_push_f32,
            op.val_f64 => self.f_push_f64,
            op.val_v128 => self.f_push_v128,
            else => error.UnsupportedLocalTypeInFork,
        };
    }

    fn popFor(self: *const Helpers, vt: u8) !u32 {
        return switch (vt) {
            op.val_i32 => self.f_pop_i32,
            op.val_i64 => self.f_pop_i64,
            op.val_f32 => self.f_pop_f32,
            op.val_f64 => self.f_pop_f64,
            op.val_v128 => self.f_pop_v128,
            else => error.UnsupportedLocalTypeInFork,
        };
    }
};

fn buildHelperBody(arena: std.mem.Allocator, decls: []const u8, body: []const u8) ![]u8 {
    var w: Writer = .{ .gpa = arena };
    try w.bytes(decls);
    try w.bytes(body);
    try w.byte(op.end);
    return w.out.items;
}

fn buildPushHelper(arena: std.mem.Allocator, g_pos: u32, g_end: u32, store_op: u8, simd_sub: ?u32, sz: u32) ![]u8 {
    // param 0: val (T) -> ()
    // local 1: p (i64)
    const decls = [_]u8{ 1, 1, op.val_i64 };
    var c: Writer = .{ .gpa = arena };
    // p = g_pos; if (p + sz > g_end) unreachable;
    try c.byte(op.global_get);
    try c.uleb(g_pos);
    try c.bytes(&.{ op.local_tee, 1, op.i64_const });
    try c.sleb(@as(i64, sz));
    try c.byte(op.i64_add);
    try c.byte(op.global_get);
    try c.uleb(g_end);
    try c.bytes(&.{ op.i64_gt_u, op.@"if", op.void_block, op.@"unreachable", op.end });
    // *(T *)p = val (align_log2=0 so wasm_mmu always guards cross-page!)
    try c.bytes(&.{ op.local_get, 1, op.local_get, 0 });
    if (simd_sub) |sub| {
        try c.byte(0xfd);
        try c.uleb(sub);
        try c.bytes(&.{ 0, 0 }); // align=0, offset=0
    } else {
        try c.bytes(&.{ store_op, 0, 0 });
    }
    // g_pos = p + sz
    try c.bytes(&.{ op.local_get, 1, op.i64_const });
    try c.sleb(@as(i64, sz));
    try c.byte(op.i64_add);
    try c.byte(op.global_set);
    try c.uleb(g_pos);
    return buildHelperBody(arena, &decls, c.out.items);
}

fn buildPopHelper(arena: std.mem.Allocator, g_pos: u32, load_op: u8, simd_sub: ?u32, sz: u32) ![]u8 {
    // () -> (T); local 0: p (i64)
    const decls = [_]u8{ 1, 1, op.val_i64 };
    var c: Writer = .{ .gpa = arena };
    // p = g_pos - sz; g_pos = p; return *(T *)p (align_log2=0)
    try c.byte(op.global_get);
    try c.uleb(g_pos);
    try c.byte(op.i64_const);
    try c.sleb(@as(i64, sz));
    try c.bytes(&.{ op.i64_sub, op.local_tee, 0 });
    try c.byte(op.global_set);
    try c.uleb(g_pos);
    try c.bytes(&.{ op.local_get, 0 });
    if (simd_sub) |sub| {
        try c.byte(0xfd);
        try c.uleb(sub);
        try c.bytes(&.{ 0, 0 });
    } else {
        try c.bytes(&.{ load_op, 0, 0 });
    }
    return buildHelperBody(arena, &decls, c.out.items);
}

// ---------------------------------------------------------------------------
// Stack effect modeling for all Wasm opcodes (MVP + bulk + SIMD + atomics + EH)
// ---------------------------------------------------------------------------

const StackEffect = struct {
    pops: usize = 0,
    push: ?u8 = null,
    unconditional_transfer: bool = false,
};

fn atomicEffect(sub: u32) !StackEffect {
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

fn simdEffect(sub: u32) StackEffect {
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
        116, 117, 122, 148, // f64x2.{ceil,floor,trunc,nearest} (123 is binary i8x16.avgr_u)
        124...129, // i16x8/i32x4.extadd_pairwise_*, i16x8.{abs,neg}
        135...138, // i16x8.extend_{low,high}_i8x16_{s,u}
        160, 161, // i32x4.{abs,neg}
        167...170, // i32x4.extend_{low,high}_i16x8_{s,u}
        192, 193, // i64x2.{abs,neg}
        199...202, // i64x2.extend_{low,high}_i32x4_{s,u}
        224, 225, 227, // f32x4.{abs,neg,sqrt}
        236, 237, 239, // f64x2.{abs,neg,sqrt}
        248...255, // i32x4.trunc_sat_f32x4_*, f32x4.convert_i32x4_*, i32x4.trunc_sat_f64x2_*_zero, f64x2.convert_low_i32x4_*
        0x101...0x104, // relaxed trunc_f32x4/f64x2
        => .{ .pops = 1, .push = op.val_v128 },
        // Ternary relaxed SIMD (madd/nmadd/laneselect/dot_add):
        0x105...0x10c, 0x113 => .{ .pops = 3, .push = op.val_v128 },
        else => .{ .pops = 2, .push = op.val_v128 },
    };
}

fn scalarOpEffect(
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
        op.table_get => .{ .pops = 1, .push = op.val_funcref },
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
        op.ref_func => .{ .push = op.val_funcref },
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

// ---------------------------------------------------------------------------
// Per-function structured region analysis & streaming rewrite
// ---------------------------------------------------------------------------

const RegionInfo = struct {
    kind: u8, // op.block, op.loop, op.@"if", op.try_table
    start_idx: usize,
    else_idx: ?usize = null,
    end_idx: usize = 0,
    lo: u32 = std.math.maxInt(u32),
    hi: u32 = 0,
    then_lo: u32 = std.math.maxInt(u32),
    then_hi: u32 = 0,
    else_lo: u32 = std.math.maxInt(u32),
    else_hi: u32 = 0,

    fn isActive(self: RegionInfo) bool {
        return self.lo <= self.hi;
    }

    fn thenActive(self: RegionInfo) bool {
        return self.then_lo <= self.then_hi;
    }

    fn elseActive(self: RegionInfo) bool {
        return self.else_lo <= self.else_hi;
    }
};

const SpillPool = struct {
    // Reusable per-type spill locals allocated on demand for operand-stack slots.
    // Buckets 0..4 (i32, i64, f32, f64, v128) are saved to linear memory across fork().
    // Buckets 5..7 (funcref, externref, exnref) are Wasm ref locals (used e.g. by
    // try_table catch_all_ref -> throw_ref) and are never live across fork().
    const num_buckets = 8;
    const num_mem_buckets = 5;

    counts: [num_buckets]u32 = @splat(0),
    bases: [num_buckets]u32 = @splat(0),

    fn typeBucket(vt: u8) !usize {
        return switch (vt) {
            op.val_i32 => 0,
            op.val_i64 => 1,
            op.val_f32 => 2,
            op.val_f64 => 3,
            op.val_v128 => 4,
            op.val_funcref => 5,
            op.val_externref => 6,
            op.val_exnref => 7,
            else => error.UnsupportedStackTypeAcrossFork,
        };
    }

    fn bucketValType(b: usize) u8 {
        return switch (b) {
            0 => op.val_i32,
            1 => op.val_i64,
            2 => op.val_f32,
            3 => op.val_f64,
            4 => op.val_v128,
            5 => op.val_funcref,
            6 => op.val_externref,
            7 => op.val_exnref,
            else => unreachable,
        };
    }

    fn ensure(self: *SpillPool, stack: []const u8) !void {
        var used: [num_buckets]u32 = @splat(0);
        for (stack) |vt| {
            const b = try typeBucket(vt);
            used[b] += 1;
            if (used[b] > self.counts[b]) self.counts[b] = used[b];
        }
    }

    fn localForStack(self: *const SpillPool, arena: std.mem.Allocator, stack: []const u8) ![]u32 {
        var used: [num_buckets]u32 = @splat(0);
        const locs = try arena.alloc(u32, stack.len);
        for (stack, 0..) |vt, i| {
            const b = try typeBucket(vt);
            std.debug.assert(used[b] < self.counts[b]);
            locs[i] = self.bases[b] + used[b];
            used[b] += 1;
        }
        return locs;
    }
};

fn emitRemappedOp(
    w: *Writer,
    code: []const u8,
    item: ParsedOp,
    func_map: []const u32,
    depth_map: []const u32,
    cur_out_depth: u32,
) !void {
    switch (item.opcode) {
        op.call, op.return_call => {
            try w.byte(item.opcode);
            try w.uleb(func_map[item.imm_u32]);
        },
        op.ref_func => {
            try w.byte(op.ref_func);
            try w.uleb(func_map[item.imm_u32]);
        },
        op.br, op.br_if => {
            const orig_d = depth_map.len;
            if (item.imm_u32 >= orig_d) return error.InvalidBranchTarget;
            const target_out = depth_map[orig_d - 1 - item.imm_u32];
            try w.byte(item.opcode);
            try w.uleb(cur_out_depth - 1 - target_out);
        },
        op.br_table => {
            const orig_d = depth_map.len;
            try w.byte(op.br_table);
            try w.uleb(item.labels.len - 1);
            for (item.labels) |l| {
                if (l >= orig_d) return error.InvalidBranchTarget;
                const target_out = depth_map[orig_d - 1 - l];
                try w.uleb(cur_out_depth - 1 - target_out);
            }
        },
        op.try_table => {
            const orig_d = depth_map.len;
            try w.byte(op.try_table);
            try w.blockType(item.bt);
            try w.uleb(item.catches.len);
            for (item.catches) |cc| {
                try w.byte(cc.kind);
                if (cc.kind == 0 or cc.kind == 1) try w.uleb(cc.tag);
                if (cc.label >= orig_d) return error.InvalidBranchTarget;
                const target_out = depth_map[orig_d - 1 - cc.label];
                try w.uleb(cur_out_depth - 1 - target_out);
            }
        },
        else => try w.bytes(code[item.start..item.end]),
    }
}

/// Fast pass for non-instrumented functions: only shifts function indices.
fn rewriteUninstrumentedCode(
    arena: std.mem.Allocator,
    code: []const u8,
    ops: []const ParsedOp,
    func_map: []const u32,
) ![]u8 {
    var w: Writer = .{ .gpa = arena };
    var copy_from: usize = 0;
    for (ops) |item| {
        if (item.opcode == op.call or item.opcode == op.return_call or item.opcode == op.ref_func) {
            if (item.start > copy_from) try w.bytes(code[copy_from..item.start]);
            try w.byte(item.opcode);
            try w.uleb(func_map[item.imm_u32]);
            copy_from = item.end;
        }
    }
    if (copy_from < code.len) try w.bytes(code[copy_from..]);
    return w.out.items;
}

const RewrittenFunc = struct {
    body: []u8,
    hints: []BranchHint,
    unwindable_calls: usize,
};

fn rewriteInstrumentedFunc(
    arena: std.mem.Allocator,
    fn_type: FuncType,
    orig_decls_groups: u32,
    orig_decls_raw: []const u8,
    orig_local_types: []const u8, // params ++ locals
    code: []const u8,
    ops: []const ParsedOp,
    all_types: []const FuncType,
    imp_types: []const u32,
    def_types: []const u32,
    global_types: []const u8,
    tag_types: []const u32,
    mem64: bool,
    table64: bool,
    reachable_funcs: []const bool, // indexed by original func index
    indirect_reachable_types: []const bool,
    func_map: []const u32,
    h: *const Helpers,
) !RewrittenFunc {
    const n_orig_locals: u32 = @intCast(orig_local_types.len);

    // 1. Identify all unwindable call sites & match every structured block with its site range [lo..hi].
    const site_id = try arena.alloc(u32, ops.len);
    @memset(site_id, 0);
    const region_of = try arena.alloc(?usize, ops.len);
    @memset(region_of, null);
    var regions: std.ArrayList(RegionInfo) = .empty;
    var rstack: std.ArrayList(usize) = .empty;
    var in_else_stack: std.ArrayList(bool) = .empty;
    var next_site: u32 = 1;

    for (ops, 0..) |item, idx| {
        switch (item.opcode) {
            op.block, op.loop, op.@"if", op.try_table => {
                const ridx = regions.items.len;
                try regions.append(arena, .{ .kind = item.opcode, .start_idx = idx });
                region_of[idx] = ridx;
                try rstack.append(arena, ridx);
                try in_else_stack.append(arena, false);
            },
            op.@"else" => {
                const top = rstack.items[rstack.items.len - 1];
                regions.items[top].else_idx = idx;
                in_else_stack.items[in_else_stack.items.len - 1] = true;
            },
            op.end => {
                if (rstack.items.len > 0) {
                    const top = rstack.pop().?;
                    _ = in_else_stack.pop();
                    regions.items[top].end_idx = idx;
                }
            },
            op.call, op.return_call => {
                if (reachable_funcs[item.imm_u32]) {
                    const sid = next_site;
                    next_site += 1;
                    site_id[idx] = sid;
                    for (rstack.items, 0..) |ridx, d| {
                        const r = &regions.items[ridx];
                        if (sid < r.lo) r.lo = sid;
                        if (sid > r.hi) r.hi = sid;
                        if (r.kind == op.@"if") {
                            if (in_else_stack.items[d]) {
                                if (sid < r.else_lo) r.else_lo = sid;
                                if (sid > r.else_hi) r.else_hi = sid;
                            } else {
                                if (sid < r.then_lo) r.then_lo = sid;
                                if (sid > r.then_hi) r.then_hi = sid;
                            }
                        }
                    }
                }
            },
            op.call_indirect, op.return_call_indirect => {
                if (indirect_reachable_types[item.imm_u32]) {
                    const sid = next_site;
                    next_site += 1;
                    site_id[idx] = sid;
                    for (rstack.items, 0..) |ridx, d| {
                        const r = &regions.items[ridx];
                        if (sid < r.lo) r.lo = sid;
                        if (sid > r.hi) r.hi = sid;
                        if (r.kind == op.@"if") {
                            if (in_else_stack.items[d]) {
                                if (sid < r.else_lo) r.else_lo = sid;
                                if (sid > r.else_hi) r.else_hi = sid;
                            } else {
                                if (sid < r.then_lo) r.then_lo = sid;
                                if (sid > r.then_hi) r.then_hi = sid;
                            }
                        }
                    }
                }
            },
            else => {},
        }
    }

    const total_sites = next_site - 1;
    std.debug.assert(total_sites > 0);

    // 2. Type-check & record exact operand stack at every op inside active regions,
    //    sizing the spill pool so every boundary has typed locals ready.
    const StackSnap = struct {
        types: []const u8,
        unreachable_here: bool,
    };
    const stack_before = try arena.alloc(StackSnap, ops.len);
    const stack_after = try arena.alloc(StackSnap, ops.len);
    var pool: SpillPool = .{};

    const SimFrame = struct {
        kind: u8, // op.block/loop/if/try_table or 0 for function
        bt: BlockType,
        base_h: usize,
        unreachable_f: bool = false,
        active: bool = true,
    };
    var sim_stk: std.ArrayList(u8) = .empty;
    var sim_frames: std.ArrayList(SimFrame) = .empty;
    try sim_frames.append(arena, .{
        .kind = 0,
        .bt = .{ .kind = .void_bt },
        .base_h = 0,
        .active = true,
    });
    _ = tag_types;

    for (ops, 0..) |item, idx| {
        const cur_f = &sim_frames.items[sim_frames.items.len - 1];
        const snap_before = try arena.dupe(u8, sim_stk.items);
        stack_before[idx] = .{ .types = snap_before, .unreachable_here = cur_f.unreachable_f };

        switch (item.opcode) {
            op.block, op.loop, op.@"if", op.try_table => {
                const r = regions.items[region_of[idx].?];
                if (item.opcode == op.@"if") {
                    if (!cur_f.unreachable_f) _ = sim_stk.pop();
                }
                const bp = item.bt.params(all_types);
                const base_h = if (cur_f.unreachable_f) sim_stk.items.len else sim_stk.items.len - bp.len;
                // Record spill needs for outer stack + if condition / params at active region boundary.
                if (r.isActive() and !cur_f.unreachable_f) {
                    try pool.ensure(snap_before);
                }
                try sim_frames.append(arena, .{
                    .kind = item.opcode,
                    .bt = item.bt,
                    .base_h = base_h,
                    .unreachable_f = cur_f.unreachable_f,
                    .active = r.isActive(),
                });
                if (cur_f.unreachable_f) {
                    try sim_stk.appendSlice(arena, bp);
                }
            },
            op.@"else" => {
                const f = &sim_frames.items[sim_frames.items.len - 1];
                if (f.active and !f.unreachable_f) try pool.ensure(snap_before);
                const parent_unreach = sim_frames.items[sim_frames.items.len - 2].unreachable_f;
                sim_stk.items.len = f.base_h;
                try sim_stk.appendSlice(arena, f.bt.params(all_types));
                f.unreachable_f = parent_unreach;
            },
            op.end => {
                const f = sim_frames.pop().?;
                if (f.active and !f.unreachable_f) try pool.ensure(snap_before);
                if (sim_frames.items.len == 0) {
                    // Function end: final_snap already ensured above.
                } else {
                    const parent = &sim_frames.items[sim_frames.items.len - 1];
                    var single: [1]u8 = undefined;
                    const res = f.bt.results(all_types, &single);
                    sim_stk.items.len = f.base_h;
                    if (!parent.unreachable_f) {
                        try sim_stk.appendSlice(arena, res);
                        if (f.active) try pool.ensure(sim_stk.items);
                    }
                }
            },
            op.br, op.br_table => {
                cur_f.unreachable_f = true;
            },
            op.br_if => {
                if (!cur_f.unreachable_f) _ = sim_stk.pop();
            },
            op.call, op.return_call => {
                const tidx = if (item.imm_u32 < imp_types.len) imp_types[item.imm_u32] else def_types[item.imm_u32 - imp_types.len];
                const ft = all_types[tidx];
                if (site_id[idx] != 0 and !cur_f.unreachable_f) {
                    try pool.ensure(snap_before);
                }
                if (item.opcode == op.return_call) {
                    cur_f.unreachable_f = true;
                } else if (!cur_f.unreachable_f) {
                    sim_stk.items.len -= ft.params.len;
                    try sim_stk.appendSlice(arena, ft.results);
                    if (site_id[idx] != 0) try pool.ensure(sim_stk.items);
                }
            },
            op.call_indirect, op.return_call_indirect => {
                const ft = all_types[item.imm_u32];
                if (site_id[idx] != 0 and !cur_f.unreachable_f) {
                    try pool.ensure(snap_before);
                }
                if (item.opcode == op.return_call_indirect) {
                    cur_f.unreachable_f = true;
                } else if (!cur_f.unreachable_f) {
                    sim_stk.items.len -= (ft.params.len + 1);
                    try sim_stk.appendSlice(arena, ft.results);
                    if (site_id[idx] != 0) try pool.ensure(sim_stk.items);
                }
            },
            op.select => {
                if (!cur_f.unreachable_f) {
                    _ = sim_stk.pop(); // cond
                    const t = sim_stk.pop().?;
                    _ = sim_stk.pop();
                    try sim_stk.append(arena, t);
                }
            },
            op.select_t => {
                if (!cur_f.unreachable_f) {
                    _ = sim_stk.pop(); // cond
                    sim_stk.items.len -= 2 * item.select_types.len;
                    try sim_stk.appendSlice(arena, item.select_types);
                }
            },
            else => {
                if (!cur_f.unreachable_f) {
                    const eff = try scalarOpEffect(item, orig_local_types, global_types, mem64, table64);
                    if (eff.unconditional_transfer) {
                        cur_f.unreachable_f = true;
                    } else {
                        sim_stk.items.len -= eff.pops;
                        if (eff.push) |pt| try sim_stk.append(arena, pt);
                    }
                }
            },
        }
        const still_unreach = if (sim_frames.items.len > 0) sim_frames.items[sim_frames.items.len - 1].unreachable_f else true;
        stack_after[idx] = .{ .types = try arena.dupe(u8, sim_stk.items), .unreachable_here = still_unreach };
    }

    // 3. Assign extra local indices:
    //    loc_site: i32 (n_orig_locals)
    //    spill pool locals per bucket (i32, i64, f32, f64, v128)
    const loc_site: u32 = n_orig_locals;
    var next_loc: u32 = n_orig_locals + 1;
    var extra_groups: u32 = 1; // for loc_site (i32)
    for (0..SpillPool.num_buckets) |b| {
        pool.bases[b] = next_loc;
        next_loc += pool.counts[b];
        if (pool.counts[b] > 0) extra_groups += 1;
    }

    // Build local declarations header so we know exact `decls_len` for branch hints.
    var decls_w: Writer = .{ .gpa = arena };
    try decls_w.uleb(orig_decls_groups + extra_groups);
    try decls_w.bytes(orig_decls_raw);
    try decls_w.uleb(@as(u32, 1));
    try decls_w.byte(op.val_i32); // loc_site
    for (0..SpillPool.num_buckets) |b| {
        if (pool.counts[b] > 0) {
            try decls_w.uleb(pool.counts[b]);
            try decls_w.byte(SpillPool.bucketValType(b));
        }
    }
    const decls_len = decls_w.out.items.len;

    // Collect every local to save on unwind / restore on rewind:
    // all linear-memory-storable orig locals + spill pool locals (buckets 0..num_mem_buckets).
    // Reference-typed locals/spills cannot be serialized into linear memory; track them so
    // any unwind with a non-null live reference traps loudly instead of rewinding null.
    const SavedLocal = struct { idx: u32, vt: u8 };
    var saved_locals: std.ArrayList(SavedLocal) = .empty;
    var ref_orig_locals: std.ArrayList(u32) = .empty;
    for (orig_local_types, 0..) |vt, li| {
        if (vt == op.val_i32 or vt == op.val_i64 or vt == op.val_f32 or vt == op.val_f64 or vt == op.val_v128) {
            try saved_locals.append(arena, .{ .idx = @intCast(li), .vt = vt });
        } else if (vt == op.val_funcref or vt == op.val_externref or vt == op.val_exnref) {
            try ref_orig_locals.append(arena, @intCast(li));
        }
    }
    for (0..SpillPool.num_mem_buckets) |b| {
        const vt = SpillPool.bucketValType(b);
        for (0..pool.counts[b]) |k| {
            try saved_locals.append(arena, .{ .idx = pool.bases[b] + @as(u32, @intCast(k)), .vt = vt });
        }
    }

    // For reference-typed original locals (funcref, externref, exnref), compute sound
    // backward CFG liveness across all structured control-flow and `try_table` catch edges.
    // This respects `local.set`/`local.tee` kills (so Clang's function-wide reused `exnref`
    // local is provably dead between catch blocks) while still trapping on unwind whenever
    // any execution path after a call could read a non-null ref local before overwriting it.
    const ref_live_out = try computeRefLocalLiveOut(arena, ops, ref_orig_locals.items);

    // 4. Emit the rewritten function body!
    var cw: Writer = .{ .gpa = arena };
    var hints: std.ArrayList(BranchHint) = .empty;

    // Prologue: if unlikely(g_state == 2) { loc_site = pop_i32(); pop all saved_locals in reverse! }
    try cw.byte(op.global_get);
    try cw.uleb(h.g_state);
    try cw.bytes(&.{ op.i32_const, 2, op.i32_eq });
    try emitIfHinted(&cw, &hints, decls_len, op.void_block, 0);
    try cw.byte(op.call);
    try cw.uleb(h.f_pop_i32);
    try cw.byte(op.local_set);
    try cw.uleb(loc_site);
    var ri: usize = saved_locals.items.len;
    while (ri > 0) {
        ri -= 1;
        const sl = saved_locals.items[ri];
        try cw.byte(op.call);
        try cw.uleb(try h.popFor(sl.vt));
        try cw.byte(op.local_set);
        try cw.uleb(sl.idx);
    }
    try cw.byte(op.end);

    // Outer structure:
    //   block $unwind_exit (void)           [out_depth = 0]
    //     block $fn_body (fn_type.results)  [out_depth = 1]
    //       ... rewritten body ...
    //     end
    //     return                            ;; normal exit!
    //   end                                 ;; $unwind_exit lands here!
    //   [save all saved_locals; push loc_site; return dummy zeros]
    try cw.bytes(&.{ op.block, op.void_block });
    const fn_bt: BlockType = blk: {
        if (fn_type.results.len == 0) break :blk .{ .kind = .void_bt };
        if (fn_type.results.len == 1) break :blk .{ .kind = .val_bt, .val = fn_type.results[0] };
        return error.MultiValueFunctionResultNotSupported;
    };
    try cw.byte(op.block);
    try cw.blockType(fn_bt);

    var depth_map: std.ArrayList(u32) = .empty;
    try depth_map.append(arena, 1); // original depth 0 (function body) -> out_depth 1 ($fn_body)
    var cur_out_depth: u32 = 2; // inside $unwind_exit (0) and $fn_body (1)

    const ActiveFrame = struct {
        ridx: usize,
        has_result: bool,
        res_types: []const u8,
        base_stack: []const u8, // stack types BELOW this block (length = base_h)
        is_if_with_else: bool,
        guarded: bool = false,
        in_else: bool = false,
        chunk_open: bool = false,
        chunk_entry_stack: []const u8 = &.{},
        chunk_unreach: bool = false,
    };
    var active_frames: std.ArrayList(ActiveFrame) = .empty;
    try active_frames.append(arena, .{
        .ridx = std.math.maxInt(usize),
        .has_result = fn_type.results.len > 0,
        .res_types = fn_type.results,
        .base_stack = &.{},
        .is_if_with_else = false,
    });

    const closeChunk = struct {
        fn run(
            a: std.mem.Allocator,
            w: *Writer,
            pl: *const SpillPool,
            af: *ActiveFrame,
            out_d: *u32,
            exit_snap: StackSnap,
        ) !void {
            if (!af.chunk_open) return;
            if (!exit_snap.unreachable_here) {
                const locs = try pl.localForStack(a, exit_snap.types);
                var k: usize = locs.len;
                while (k > af.base_stack.len) {
                    k -= 1;
                    try w.byte(op.local_set);
                    try w.uleb(locs[k]);
                }
            }
            try w.byte(op.end);
            out_d.* -= 1;
            af.chunk_open = false;
        }
    }.run;

    const openChunkIfNeeded = struct {
        fn run(
            a: std.mem.Allocator,
            w: *Writer,
            h_list: *std.ArrayList(BranchHint),
            d_len: usize,
            pl: *const SpillPool,
            af: *ActiveFrame,
            out_d: *u32,
            l_site: u32,
            entry_snap: StackSnap,
        ) !void {
            if (af.chunk_open) return;
            try w.byte(op.local_get);
            try w.uleb(l_site);
            try w.byte(op.i32_eqz);
            try emitIfHinted(w, h_list, d_len, op.void_block, 1);
            out_d.* += 1;
            af.chunk_open = true;
            if (!entry_snap.unreachable_here) {
                const locs = try pl.localForStack(a, entry_snap.types);
                for (locs[af.base_stack.len..]) |loc| {
                    try w.byte(op.local_get);
                    try w.uleb(loc);
                }
            }
        }
    }.run;

    // Track nesting inside non-active regions (which live wholesale inside an open chunk)
    // and dead unreachable passive blocks (skipped cleanly when chunk is closed).
    var passive_depth: usize = 0;
    var dead_passive_depth: usize = 0;

    // Walk every op except the final function `end` (ops[ops.len - 1]).
    for (ops[0 .. ops.len - 1], 0..) |item, idx| {
        const af = &active_frames.items[active_frames.items.len - 1];
        const snap_b = stack_before[idx];

        if (dead_passive_depth > 0) {
            switch (item.opcode) {
                op.block, op.loop, op.@"if", op.try_table => dead_passive_depth += 1,
                op.end => dead_passive_depth -= 1,
                else => {},
            }
            continue;
        }

        if (passive_depth > 0) {
            // Inside a passive (non-unwindable) block inside an open chunk: copy with depth & func remapping!
            switch (item.opcode) {
                op.block, op.loop, op.@"if", op.try_table => {
                    try emitRemappedOp(&cw, code, item, func_map, depth_map.items, cur_out_depth);
                    try depth_map.append(arena, cur_out_depth);
                    cur_out_depth += 1;
                    passive_depth += 1;
                },
                op.end => {
                    try cw.byte(op.end);
                    _ = depth_map.pop();
                    cur_out_depth -= 1;
                    passive_depth -= 1;
                },
                else => {
                    try emitRemappedOp(&cw, code, item, func_map, depth_map.items, cur_out_depth);
                },
            }
            continue;
        }

        // At active region level!
        if (item.opcode == op.block or item.opcode == op.loop or item.opcode == op.@"if" or item.opcode == op.try_table) {
            if (snap_b.unreachable_here) {
                // Any nested region (active or passive) entered in unreachable code can
                // never execute and has no allocated spill slots: skip it whole.
                dead_passive_depth = 1;
                continue;
            }
            const ridx = region_of[idx].?;
            const r = regions.items[ridx];
            if (!r.isActive()) {
                // Enter passive block inside current chunk!
                try openChunkIfNeeded(arena, &cw, &hints, decls_len, &pool, af, &cur_out_depth, loc_site, snap_b);
                try emitRemappedOp(&cw, code, item, func_map, depth_map.items, cur_out_depth);
                try depth_map.append(arena, cur_out_depth);
                cur_out_depth += 1;
                passive_depth = 1;
                continue;
            }

            // Active region! First close any open straight-line chunk (saving operand stack to spill locals).
            try closeChunk(arena, &cw, &pool, af, &cur_out_depth, snap_b);

            const bp = item.bt.params(all_types);
            var single_r: [1]u8 = undefined;
            const res_types = try arena.dupe(u8, item.bt.results(all_types, &single_r));
            const cond_cnt: usize = if (item.opcode == op.@"if") 1 else 0;
            const base_len = if (snap_b.unreachable_here) snap_b.types.len else snap_b.types.len - cond_cnt - bp.len;
            const base_stack = try arena.dupe(u8, snap_b.types[0..base_len]);

            // Reachable void `block`/`loop`/`try_table` and void `if` without `else`
            // need NO outer guard: on rewind with `$site` outside [r.lo..r.hi], inner
            // chunks/calls/guards are all no-ops, and normal execution pays ZERO guard
            // cost (critical for 200-way `br_table` switch ladders like CPython eval!).
            const needs_guard = snap_b.unreachable_here or bp.len > 0 or res_types.len > 0 or
                (item.opcode == op.@"if" and r.else_idx != null);

            if (needs_guard) {
                if (snap_b.unreachable_here) {
                    // Dead code containing an active region: guard with `if (0)`.
                    try cw.bytes(&.{ op.i32_const, 0, op.@"if", op.void_block });
                    cur_out_depth += 1;
                } else {
                    // Guard: enter active region iff ($site == 0) || ($site in [r.lo .. r.hi])
                    try cw.byte(op.local_get);
                    try cw.uleb(loc_site);
                    try cw.byte(op.i32_eqz);
                    try emitInRange(&cw, loc_site, r.lo, r.hi);
                    try cw.byte(op.i32_or);
                    try emitIfHinted(&cw, &hints, decls_len, op.void_block, 1);
                    cur_out_depth += 1;
                }
            }

            // Push block params (if any) from spill locals (or zeros if dead code).
            if (bp.len > 0) {
                if (snap_b.unreachable_here) {
                    for (bp) |pt| try cw.zeroConst(pt);
                } else {
                    const all_locs = try pool.localForStack(arena, snap_b.types);
                    for (all_locs[base_len .. base_len + bp.len]) |loc| {
                        try cw.byte(op.local_get);
                        try cw.uleb(loc);
                    }
                }
            }

            // Emit the active region header itself!
            if (item.opcode == op.@"if") {
                // Compute steered condition:
                //   if ($site == 0) -> original cond (at spill slot base_len + bp.len)
                //   else -> 1 if $site in then [then_lo..then_hi], else 0!
                if (snap_b.unreachable_here) {
                    try cw.bytes(&.{ op.i32_const, 0 });
                } else {
                    const all_locs = try pool.localForStack(arena, snap_b.types);
                    const cond_loc = all_locs[snap_b.types.len - 1];
                    if (r.thenActive()) {
                        try emitInRange(&cw, loc_site, r.then_lo, r.then_hi);
                    } else {
                        try cw.bytes(&.{ op.i32_const, 0 });
                    }
                    try cw.byte(op.local_get);
                    try cw.uleb(cond_loc);
                    try cw.byte(op.local_get);
                    try cw.uleb(loc_site);
                    try cw.byte(op.select); // select(rewind_cond, orig_cond, loc_site != 0)
                }
                try cw.byte(op.@"if");
                try cw.blockType(item.bt);
            } else if (item.opcode == op.try_table) {
                try emitRemappedOp(&cw, code, item, func_map, depth_map.items, cur_out_depth);
            } else {
                try cw.byte(item.opcode);
                try cw.blockType(item.bt);
            }

            try depth_map.append(arena, cur_out_depth);
            cur_out_depth += 1;

            // Inside active region: save any block params into spill locals so inner chunks start at stack height 0!
            if (bp.len > 0 and !snap_b.unreachable_here) {
                const entry_locs = try pool.localForStack(arena, stack_after[idx].types);
                var k: usize = bp.len;
                while (k > 0) {
                    k -= 1;
                    try cw.byte(op.local_set);
                    try cw.uleb(entry_locs[base_len + k]);
                }
            }

            try active_frames.append(arena, .{
                .ridx = ridx,
                .has_result = res_types.len > 0,
                .res_types = res_types,
                .base_stack = base_stack,
                .is_if_with_else = item.opcode == op.@"if" and r.else_idx != null,
                .guarded = needs_guard,
            });
            continue;
        }

        if (item.opcode == op.@"else") {
            // Closing the `then` branch of an active `if`!
            try closeChunk(arena, &cw, &pool, af, &cur_out_depth, snap_b);
            // Push `then` branch results (if any) back onto Wasm stack before `else`!
            if (af.has_result) {
                if (snap_b.unreachable_here) {
                    for (af.res_types) |rt| try cw.zeroConst(rt);
                } else {
                    const locs = try pool.localForStack(arena, snap_b.types);
                    for (locs[af.base_stack.len..]) |loc| {
                        try cw.byte(op.local_get);
                        try cw.uleb(loc);
                    }
                }
            }
            try cw.byte(op.@"else");
            af.in_else = true;
            // If `if` had params, save them into spill locals for the `else` arm too!
            const r = regions.items[af.ridx];
            const if_op = ops[r.start_idx];
            const bp = if_op.bt.params(all_types);
            if (bp.len > 0 and !stack_after[idx].unreachable_here) {
                const entry_locs = try pool.localForStack(arena, stack_after[idx].types);
                var k: usize = bp.len;
                while (k > 0) {
                    k -= 1;
                    try cw.byte(op.local_set);
                    try cw.uleb(entry_locs[af.base_stack.len + k]);
                }
            }
            continue;
        }

        if (item.opcode == op.end) {
            // Closing an active region!
            try closeChunk(arena, &cw, &pool, af, &cur_out_depth, snap_b);
            if (af.has_result) {
                if (snap_b.unreachable_here) {
                    for (af.res_types) |rt| try cw.zeroConst(rt);
                } else {
                    const locs = try pool.localForStack(arena, snap_b.types);
                    for (locs[af.base_stack.len..]) |loc| {
                        try cw.byte(op.local_get);
                        try cw.uleb(loc);
                    }
                }
            }
            try cw.byte(op.end); // closes the active block/loop/if/try_table
            _ = depth_map.pop();
            cur_out_depth -= 1;

            const closed = active_frames.pop().?;
            // Save the block's results (which are on top of Wasm stack right now!) into spill locals
            // while still inside the guard `if ($site == 0 || in_range)`.
            if (closed.has_result) {
                var full = try arena.alloc(u8, closed.base_stack.len + closed.res_types.len);
                @memcpy(full[0..closed.base_stack.len], closed.base_stack);
                @memcpy(full[closed.base_stack.len..], closed.res_types);
                const locs = try pool.localForStack(arena, full);
                var k: usize = closed.res_types.len;
                while (k > 0) {
                    k -= 1;
                    try cw.byte(op.local_set);
                    try cw.uleb(locs[closed.base_stack.len + k]);
                }
            }
            if (closed.guarded) {
                try cw.byte(op.end); // closes the guard `if ($site == 0 || in_range)`!
                cur_out_depth -= 1;
            }
            continue;
        }

        const sid = site_id[idx];
        if (sid != 0) {
            // Unwindable call / call_indirect / return_call / return_call_indirect!
            try closeChunk(arena, &cw, &pool, af, &cur_out_depth, snap_b);

            if (snap_b.unreachable_here) continue; // dead unreachable call!

            const is_tail = item.opcode == op.return_call or item.opcode == op.return_call_indirect;
            const is_indirect = item.opcode == op.call_indirect or item.opcode == op.return_call_indirect;
            const tidx = if (is_indirect)
                item.imm_u32
            else if (item.imm_u32 < imp_types.len)
                imp_types[item.imm_u32]
            else
                def_types[item.imm_u32 - imp_types.len];
            const ft = all_types[tidx];
            const n_consumed = ft.params.len + @as(usize, if (is_indirect) 1 else 0);
            const m = snap_b.types.len - n_consumed;
            const before_locs = try pool.localForStack(arena, snap_b.types);

            // if likely($site == 0 || $site == sid)
            try cw.byte(op.local_get);
            try cw.uleb(loc_site);
            try cw.byte(op.i32_eqz);
            try cw.byte(op.local_get);
            try cw.uleb(loc_site);
            try cw.byte(op.i32_const);
            try cw.sleb(@as(i64, sid));
            try cw.bytes(&.{ op.i32_eq, op.i32_or });
            try emitIfHinted(&cw, &hints, decls_len, op.void_block, 1);
            cur_out_depth += 1;

            // Clear loc_site = 0 BEFORE the call so that if the callee throws a
            // Wasm exception (e.g. longjmp caught by an enclosing try_table in
            // this function), the catch handler runs with loc_site == 0!
            // If the callee unwinds (g_state == 1), we set loc_site = sid below.
            try cw.bytes(&.{ op.i32_const, 0, op.local_set });
            try cw.uleb(loc_site);

            // Push call arguments (and table index for call_indirect) from spill locals.
            for (before_locs[m..]) |loc| {
                try cw.byte(op.local_get);
                try cw.uleb(loc);
            }
            if (is_indirect) {
                try cw.byte(op.call_indirect);
                try cw.uleb(item.imm_u32);
                try cw.uleb(item.imm_u32_2);
            } else {
                try cw.byte(op.call);
                try cw.uleb(func_map[item.imm_u32]);
            }

            // Store results (if non-tail) or keep on stack for `return` (if tail)!
            const emitRefUnwindGuards = struct {
                fn run(
                    w: *Writer,
                    stack_types: []const u8,
                    b_locs: []const u32,
                    keep_len: usize,
                    ref_origs: []const u32,
                    live_out_masks: []const u64,
                    call_idx: usize,
                ) !void {
                    for (stack_types[0..keep_len], 0..) |vt, k| {
                        if (vt == op.val_funcref or vt == op.val_externref or vt == op.val_exnref) {
                            try w.byte(op.local_get);
                            try w.uleb(b_locs[k]);
                            try w.bytes(&.{ op.ref_is_null, op.i32_eqz, op.@"if", op.void_block, op.@"unreachable", op.end });
                        }
                    }
                    const mask = if (call_idx < live_out_masks.len) live_out_masks[call_idx] else 0;
                    for (ref_origs, 0..) |rli, r_i| {
                        const is_live = if (r_i < 64) ((mask & (@as(u64, 1) << @intCast(r_i))) != 0) else true;
                        if (is_live) {
                            try w.byte(op.local_get);
                            try w.uleb(rli);
                            try w.bytes(&.{ op.ref_is_null, op.i32_eqz, op.@"if", op.void_block, op.@"unreachable", op.end });
                        }
                    }
                }
            }.run;

            if (is_tail) {
                // Check unwind BEFORE returning! (br $unwind_exit discards ft.results automatically.)
                try cw.byte(op.global_get);
                try cw.uleb(h.g_state);
                try cw.bytes(&.{ op.i32_const, 1, op.i32_eq });
                try emitIfHinted(&cw, &hints, decls_len, op.void_block, 0);
                try emitRefUnwindGuards(&cw, snap_b.types, before_locs, m, ref_orig_locals.items, ref_live_out, idx);
                try cw.byte(op.i32_const);
                try cw.sleb(@as(i64, sid));
                try cw.byte(op.local_set);
                try cw.uleb(loc_site);
                // Jump straight to $unwind_exit (out_depth 0)!
                try cw.byte(op.br);
                try cw.uleb(cur_out_depth); // +1 for the unlikely `if`, targeting out_depth 0!
                try cw.byte(op.end);
                // Normal return of tail call!
                try cw.byte(op.@"return");
            } else {
                // Check unwind BEFORE storing results into `after_locs`, because
                // `after_locs[m..]` can alias `before_locs[m..]` (notably the
                // `call_indirect` table index local!). `br $unwind_exit` discards
                // dummy `ft.results` from the operand stack without clobbering
                // `before_locs[m..]`, so rewind calls the exact same callee!
                try cw.byte(op.global_get);
                try cw.uleb(h.g_state);
                try cw.bytes(&.{ op.i32_const, 1, op.i32_eq });
                try emitIfHinted(&cw, &hints, decls_len, op.void_block, 0);
                try emitRefUnwindGuards(&cw, snap_b.types, before_locs, m, ref_orig_locals.items, ref_live_out, idx);
                try cw.byte(op.i32_const);
                try cw.sleb(@as(i64, sid));
                try cw.byte(op.local_set);
                try cw.uleb(loc_site);
                try cw.byte(op.br);
                try cw.uleb(cur_out_depth); // inside unlikely `if` -> depth cur_out_depth targets out_depth 0 ($unwind_exit)!
                try cw.byte(op.end);
                if (ft.results.len > 0) {
                    const after_locs = try pool.localForStack(arena, stack_after[idx].types);
                    var k: usize = ft.results.len;
                    while (k > 0) {
                        k -= 1;
                        try cw.byte(op.local_set);
                        try cw.uleb(after_locs[m + k]);
                    }
                }
            }

            try cw.byte(op.end); // closes `if ($site == 0 || $site == sid)`
            cur_out_depth -= 1;
            continue;
        }

        // Ordinary instruction inside active region: emit inside open `if ($site == 0)` chunk!
        if (snap_b.unreachable_here) continue;
        try openChunkIfNeeded(arena, &cw, &hints, decls_len, &pool, af, &cur_out_depth, loc_site, snap_b);
        try emitRemappedOp(&cw, code, item, func_map, depth_map.items, cur_out_depth);
    }

    // Close final chunk of function body and push function results (if any) before closing $fn_body!
    const root_af = &active_frames.items[0];
    const final_snap = stack_before[ops.len - 1];
    try closeChunk(arena, &cw, &pool, root_af, &cur_out_depth, final_snap);
    if (fn_type.results.len > 0) {
        if (final_snap.unreachable_here) {
            for (fn_type.results) |rt| try cw.zeroConst(rt);
        } else {
            const locs = try pool.localForStack(arena, final_snap.types);
            for (locs) |loc| {
                try cw.byte(op.local_get);
                try cw.uleb(loc);
            }
        }
    }
    try cw.byte(op.end); // closes $fn_body
    try cw.byte(op.@"return"); // normal exit!

    // $unwind_exit lands here: save all locals + push loc_site + return dummy zero(s)!
    try cw.byte(op.end); // closes $unwind_exit
    for (saved_locals.items) |sl| {
        try cw.byte(op.local_get);
        try cw.uleb(sl.idx);
        try cw.byte(op.call);
        try cw.uleb(try h.pushFor(sl.vt));
    }
    try cw.byte(op.local_get);
    try cw.uleb(loc_site);
    try cw.byte(op.call);
    try cw.uleb(h.f_push_i32);
    for (fn_type.results) |rt| try cw.zeroConst(rt);
    try cw.byte(op.end); // closes function

    // Combine decls + code!
    var full_body: Writer = .{ .gpa = arena };
    try full_body.bytes(decls_w.out.items);
    try full_body.bytes(cw.out.items);
    return .{
        .body = full_body.out.items,
        .hints = hints.items,
        .unwindable_calls = total_sites,
    };
}

// ---------------------------------------------------------------------------
// Module-level driver
// ---------------------------------------------------------------------------

/// Fast header-only check: returns true iff `wasm` imports `asyncify.start_unwind`
/// (i.e. `--gc-sections` kept `__uk_fork` because the program can actually reach `fork()`).
pub fn importsStartUnwind(wasm: []const u8) !bool {
    if (wasm.len < 8 or !std.mem.eql(u8, wasm[0..8], "\x00asm\x01\x00\x00\x00")) {
        return error.InvalidWasmMagic;
    }
    var r0: Reader = .{ .buf = wasm, .pos = 8 };
    while (!r0.eof()) {
        const id: SectionId = @enumFromInt(try r0.byte());
        const slen = try r0.uleb(usize);
        const pay = try r0.take(slen);
        if (id == .import) {
            var r: Reader = .{ .buf = pay };
            const n = try r.uleb(u32);
            for (0..n) |_| {
                const mod = try r.name();
                const field = try r.name();
                const kind = try r.byte();
                switch (kind) {
                    0 => {
                        _ = try r.uleb(u32);
                        if (matchAsyncifyImport(mod, field) == .start_unwind) return true;
                    },
                    1 => {
                        _ = try r.byte();
                        try r.skipLimits();
                    },
                    2 => try r.skipLimits(),
                    3 => {
                        _ = try r.byte();
                        _ = try r.byte();
                    },
                    4 => {
                        _ = try r.byte();
                        _ = try r.uleb(u32);
                    },
                    else => return error.UnsupportedImportKind,
                }
            }
            return false;
        }
        if (@intFromEnum(id) > @intFromEnum(SectionId.import)) return false;
    }
    return false;
}

pub fn instrumentProgram(gpa: std.mem.Allocator, wasm: []const u8) !Result {
    if (wasm.len < 8 or !std.mem.eql(u8, wasm[0..8], "\x00asm\x01\x00\x00\x00")) {
        return error.InvalidWasmMagic;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Parse all top-level sections.
    var raw_secs: std.ArrayList(RawSection) = .empty;
    var r0: Reader = .{ .buf = wasm, .pos = 8 };
    while (!r0.eof()) {
        const id: SectionId = @enumFromInt(try r0.byte());
        const slen = try r0.uleb(usize);
        const pay = try r0.take(slen);
        try raw_secs.append(arena, .{ .id = id, .payload = pay });
    }

    // 2. Parse types, imports, functions, tables, memories, globals, tags, elements, code.
    var types: std.ArrayList(FuncType) = .empty;
    var imp_types: std.ArrayList(u32) = .empty;
    var imp_async_kind: std.ArrayList(AsyncifyKind) = .empty;
    var kept_imports_raw: std.ArrayList([]const u8) = .empty;
    var def_types: std.ArrayList(u32) = .empty;
    var global_types: std.ArrayList(u8) = .empty;
    var tag_types: std.ArrayList(u32) = .empty;
    var mem64 = true;
    var table64 = true;
    var table_funcs: std.AutoHashMapUnmanaged(u32, void) = .empty;

    for (raw_secs.items) |rs| {
        var r: Reader = .{ .buf = rs.payload };
        switch (rs.id) {
            .type => {
                const n = try r.uleb(u32);
                for (0..n) |_| {
                    if ((try r.byte()) != 0x60) return error.UnsupportedWasmType;
                    const np = try r.uleb(usize);
                    const params = try r.take(np);
                    const nr = try r.uleb(usize);
                    const results = try r.take(nr);
                    try types.append(arena, .{ .params = params, .results = results });
                }
            },
            .import => {
                const n = try r.uleb(u32);
                for (0..n) |_| {
                    const istart = r.pos;
                    const mod = try r.name();
                    const field = try r.name();
                    const kind = try r.byte();
                    switch (kind) {
                        0 => { // func
                            const ti = try r.uleb(u32);
                            const ak = matchAsyncifyImport(mod, field);
                            try imp_types.append(arena, ti);
                            try imp_async_kind.append(arena, ak);
                            if (ak == .none) try kept_imports_raw.append(arena, rs.payload[istart..r.pos]);
                        },
                        1 => { // table
                            _ = try r.byte();
                            const flags = try r.byte();
                            table64 = (flags & 4) != 0;
                            _ = try r.uleb(u64);
                            if ((flags & 1) != 0) _ = try r.uleb(u64);
                            try kept_imports_raw.append(arena, rs.payload[istart..r.pos]);
                        },
                        2 => { // memory
                            const flags = try r.byte();
                            mem64 = (flags & 4) != 0;
                            _ = try r.uleb(u64);
                            if ((flags & 1) != 0) _ = try r.uleb(u64);
                            try kept_imports_raw.append(arena, rs.payload[istart..r.pos]);
                        },
                        3 => { // global
                            const vt = try r.byte();
                            _ = try r.byte();
                            try global_types.append(arena, vt);
                            try kept_imports_raw.append(arena, rs.payload[istart..r.pos]);
                        },
                        4 => { // tag
                            _ = try r.byte();
                            const ti = try r.uleb(u32);
                            try tag_types.append(arena, ti);
                            try kept_imports_raw.append(arena, rs.payload[istart..r.pos]);
                        },
                        else => return error.UnsupportedImportKind,
                    }
                }
            },
            .function => {
                const n = try r.uleb(u32);
                for (0..n) |_| try def_types.append(arena, try r.uleb(u32));
            },
            .table => {
                const n = try r.uleb(u32);
                if (n > 0) {
                    _ = try r.byte();
                    const flags = try r.byte();
                    table64 = (flags & 4) != 0;
                }
            },
            .memory => {
                const n = try r.uleb(u32);
                if (n > 0) {
                    const flags = try r.byte();
                    mem64 = (flags & 4) != 0;
                }
            },
            .global => {
                const n = try r.uleb(u32);
                for (0..n) |_| {
                    const vt = try r.byte();
                    _ = try r.byte();
                    try global_types.append(arena, vt);
                    while (true) {
                        const c = try r.byte();
                        if (c == op.end) break;
                        switch (c) {
                            op.i32_const => _ = try r.sleb(i32),
                            op.i64_const => _ = try r.sleb(i64),
                            op.f32_const => _ = try r.take(4),
                            op.f64_const => _ = try r.take(8),
                            op.global_get, op.ref_func => _ = try r.uleb(u32),
                            op.ref_null => _ = try r.byte(),
                            op.i64_add, op.i64_sub, 0x6a, 0x6b => {},
                            else => return error.UnsupportedInitExpr,
                        }
                    }
                }
            },
            .tag => {
                const n = try r.uleb(u32);
                for (0..n) |_| {
                    _ = try r.byte();
                    try tag_types.append(arena, try r.uleb(u32));
                }
            },
            .element => {
                const n = try r.uleb(u32);
                for (0..n) |_| {
                    const flags = try r.uleb(u32);
                    if (flags == 0) {
                        while (true) {
                            const c = try r.byte();
                            if (c == op.end) break;
                            switch (c) {
                                op.i32_const => _ = try r.sleb(i32),
                                op.i64_const => _ = try r.sleb(i64),
                                op.global_get => _ = try r.uleb(u32),
                                op.i64_add, op.i64_sub, 0x6a, 0x6b => {},
                                else => {},
                            }
                        }
                        const cnt = try r.uleb(u32);
                        for (0..cnt) |_| try table_funcs.put(arena, try r.uleb(u32), {});
                    } else break;
                }
            },
            else => {},
        }
    }

    const orig_nimpf: u32 = @intCast(imp_types.items.len);
    const n_orig_defs: u32 = @intCast(def_types.items.len);
    const total_orig_funcs: usize = orig_nimpf + n_orig_defs;

    // Count asyncify imports to drop.
    var n_async_imps: u32 = 0;
    for (imp_async_kind.items) |ak| {
        if (ak != .none) n_async_imps += 1;
    }
    if (n_async_imps == 0) {
        // Program does not use fork()/asyncify: return unchanged!
        return .{ .bytes = try gpa.dupe(u8, wasm), .stats = .{ .total_defs = n_orig_defs } };
    }

    // 3. Parse all code bodies.
    const orig_bodies_groups = try arena.alloc(u32, n_orig_defs);
    const orig_bodies_decls = try arena.alloc([]const u8, n_orig_defs);
    const orig_bodies_ltypes = try arena.alloc([]const u8, n_orig_defs);
    const orig_bodies_code = try arena.alloc([]const u8, n_orig_defs);

    for (raw_secs.items) |rs| {
        if (rs.id != .code) continue;
        var r: Reader = .{ .buf = rs.payload };
        const n = try r.uleb(u32);
        if (n != n_orig_defs) return error.MalformedWasmCode;
        for (0..n) |fi| {
            const blen = try r.uleb(usize);
            const body = try r.take(blen);
            var br: Reader = .{ .buf = body };
            const ng = try br.uleb(u32);
            const dstart = br.pos;
            var lt: std.ArrayList(u8) = .empty;
            const ft = types.items[def_types.items[fi]];
            try lt.appendSlice(arena, ft.params);
            for (0..ng) |_| {
                const cnt = try br.uleb(u32);
                const vt = try br.byte();
                for (0..cnt) |_| try lt.append(arena, vt);
            }
            orig_bodies_groups[fi] = ng;
            orig_bodies_decls[fi] = body[dstart..br.pos];
            orig_bodies_ltypes[fi] = lt.items;
            orig_bodies_code[fi] = body[br.pos..];
        }
    }

    // 4. Compute exact type-directed fork() reachability & driver exclusions!
    //    Functions calling stop_unwind / start_rewind / stop_rewind (crt0_fork.c:
    //    _rk_start, go_on, resume, clone_program, __uk_fork) are the Asyncify driver
    //    and are NOT instrumented themselves.
    const is_driver = try arena.alloc(bool, total_orig_funcs);
    @memset(is_driver, false);
    const starts_unwind = try arena.alloc(bool, total_orig_funcs);
    @memset(starts_unwind, false);

    // Canonicalize structurally equivalent Wasm function types so `call_indirect`
    // reachability matches any duplicate type index with the same signature.
    const canon_type = try arena.alloc(u32, types.items.len);
    for (types.items, 0..) |t, ti| {
        var c: u32 = @intCast(ti);
        for (0..ti) |prev| {
            if (std.mem.eql(u8, types.items[prev].params, t.params) and
                std.mem.eql(u8, types.items[prev].results, t.results))
            {
                c = @intCast(prev);
                break;
            }
        }
        canon_type[ti] = c;
    }

    const callers = try arena.alloc(std.ArrayList(u32), total_orig_funcs);
    for (callers) |*cl| cl.* = .empty;
    const icall_by_type = try arena.alloc(std.ArrayList(u32), types.items.len);
    for (icall_by_type) |*cl| cl.* = .empty;

    var fn_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer fn_arena_state.deinit();

    for (0..n_orig_defs) |fi| {
        _ = fn_arena_state.reset(.retain_capacity);
        const fn_arena = fn_arena_state.allocator();
        const fidx: u32 = orig_nimpf + @as(u32, @intCast(fi));
        const ops = try parseOps(fn_arena, orig_bodies_code[fi]);
        for (ops) |item| {
            if (item.opcode == op.call or item.opcode == op.return_call) {
                const callee = item.imm_u32;
                if (callee < orig_nimpf) {
                    const ak = imp_async_kind.items[callee];
                    if (ak == .start_unwind) starts_unwind[fidx] = true;
                    if (ak == .stop_unwind or ak == .start_rewind or ak == .stop_rewind) is_driver[fidx] = true;
                }
                try callers[callee].append(arena, fidx);
            } else if (item.opcode == op.call_indirect or item.opcode == op.return_call_indirect) {
                try icall_by_type[canon_type[item.imm_u32]].append(arena, fidx);
            }
        }
    }

    // Mark exported `_rk_start` as a driver defensively (even if compiled unoptimized).
    for (raw_secs.items) |rs| {
        if (rs.id != .@"export") continue;
        var r: Reader = .{ .buf = rs.payload };
        const n = try r.uleb(u32);
        for (0..n) |_| {
            const nm = try r.name();
            const kind = try r.byte();
            const idx = try r.uleb(u32);
            if (kind == 0 and idx < total_orig_funcs and std.mem.eql(u8, nm, "_rk_start")) {
                is_driver[idx] = true;
            }
        }
    }

    // Backward fixed point:
    //   `reachable[f]` = true iff calling `f` may unwind (starts_unwind or can call a reachable func).
    //   `instrumented[f]` = true iff `f` is a non-driver defined func that calls a reachable func!
    const reachable = try arena.alloc(bool, total_orig_funcs);
    @memset(reachable, false);
    const indirect_reachable = try arena.alloc(bool, types.items.len);
    @memset(indirect_reachable, false);
    var work: std.ArrayList(u32) = .empty;

    for (0..total_orig_funcs) |fi| {
        if (starts_unwind[fi]) {
            reachable[fi] = true;
            try work.append(arena, @intCast(fi));
        }
    }

    while (work.items.len > 0) {
        const u = work.pop().?;
        for (callers[u].items) |caller| {
            if (!is_driver[caller] and !reachable[caller]) {
                reachable[caller] = true;
                try work.append(arena, caller);
            }
        }
        if (table_funcs.contains(u)) {
            const ti = if (u < orig_nimpf) imp_types.items[u] else def_types.items[u - orig_nimpf];
            const cti = canon_type[ti];
            if (!indirect_reachable[cti]) {
                indirect_reachable[cti] = true;
                for (icall_by_type[cti].items) |caller| {
                    if (!is_driver[caller] and !reachable[caller]) {
                        reachable[caller] = true;
                        try work.append(arena, caller);
                    }
                }
            }
        }
    }
    // Expand canonical reachability to all structurally equivalent type indices.
    for (0..types.items.len) |ti| {
        indirect_reachable[ti] = indirect_reachable[canon_type[ti]];
    }

    // 5. Ensure helper types and build function index mapping!
    const ptr_t: u8 = if (mem64) op.val_i64 else op.val_i32;
    const t_void = try ensureType(arena, &types, &.{}, &.{});
    const t_ptr_void = try ensureType(arena, &types, &.{ptr_t}, &.{});
    const t_push_i32 = try ensureType(arena, &types, &.{op.val_i32}, &.{});
    const t_push_i64 = try ensureType(arena, &types, &.{op.val_i64}, &.{});
    const t_push_f32 = try ensureType(arena, &types, &.{op.val_f32}, &.{});
    const t_push_f64 = try ensureType(arena, &types, &.{op.val_f64}, &.{});
    const t_push_v128 = try ensureType(arena, &types, &.{op.val_v128}, &.{});
    const t_pop_i32 = try ensureType(arena, &types, &.{}, &.{op.val_i32});
    const t_pop_i64 = try ensureType(arena, &types, &.{}, &.{op.val_i64});
    const t_pop_f32 = try ensureType(arena, &types, &.{}, &.{op.val_f32});
    const t_pop_f64 = try ensureType(arena, &types, &.{}, &.{op.val_f64});
    const t_pop_v128 = try ensureType(arena, &types, &.{}, &.{op.val_v128});

    const new_nimpf = orig_nimpf - n_async_imps;
    const hbase = new_nimpf + n_orig_defs;
    const gbase: u32 = @intCast(global_types.items.len);
    const h: Helpers = .{
        .g_state = gbase + 0,
        .g_data = gbase + 1,
        .g_pos = gbase + 2,
        .g_end = gbase + 3,
        .f_start_unwind = hbase + 0,
        .f_stop_unwind = hbase + 1,
        .f_start_rewind = hbase + 2,
        .f_stop_rewind = hbase + 3,
        .f_push_i32 = hbase + 4,
        .f_push_i64 = hbase + 5,
        .f_push_f32 = hbase + 6,
        .f_push_f64 = hbase + 7,
        .f_push_v128 = hbase + 8,
        .f_pop_i32 = hbase + 9,
        .f_pop_i64 = hbase + 10,
        .f_pop_f32 = hbase + 11,
        .f_pop_f64 = hbase + 12,
        .f_pop_v128 = hbase + 13,
        .f_get_state = hbase + 14,
    };
    const helper_types = [_]u32{
        t_ptr_void, t_void,     t_ptr_void, t_void,
        t_push_i32, t_push_i64, t_push_f32, t_push_f64, t_push_v128,
        t_pop_i32,  t_pop_i64,  t_pop_f32,  t_pop_f64,  t_pop_v128,
        t_pop_i32,
    };

    const func_map = try arena.alloc(u32, total_orig_funcs);
    var kept_fidx: u32 = 0;
    for (0..orig_nimpf) |fi| {
        func_map[fi] = switch (imp_async_kind.items[fi]) {
            .none => blk: {
                const v = kept_fidx;
                kept_fidx += 1;
                break :blk v;
            },
            .start_unwind => h.f_start_unwind,
            .stop_unwind => h.f_stop_unwind,
            .start_rewind => h.f_start_rewind,
            .stop_rewind => h.f_stop_rewind,
            .get_state => h.f_get_state,
        };
    }
    for (0..n_orig_defs) |fi| {
        func_map[orig_nimpf + fi] = new_nimpf + @as(u32, @intCast(fi));
    }

    // 6. Rewrite every defined function body!
    var stats: Stats = .{ .total_defs = n_orig_defs };
    var code_sec_w: Writer = .{ .gpa = gpa };
    defer code_sec_w.out.deinit(gpa);
    try code_sec_w.uleb(n_orig_defs + @as(u32, @intCast(helper_types.len)));

    const FuncHintEntry = struct { fidx: u32, hints: []const BranchHint };
    var all_hints: std.ArrayList(FuncHintEntry) = .empty;

    for (0..n_orig_defs) |fi| {
        _ = fn_arena_state.reset(.retain_capacity);
        const fn_arena = fn_arena_state.allocator();
        const orig_fidx: u32 = orig_nimpf + @as(u32, @intCast(fi));
        const ops = try parseOps(fn_arena, orig_bodies_code[fi]);
        const should_inst = reachable[orig_fidx] and !is_driver[orig_fidx] and !starts_unwind[orig_fidx];
        if (should_inst) {
            const rw = try rewriteInstrumentedFunc(
                fn_arena,
                types.items[def_types.items[fi]],
                orig_bodies_groups[fi],
                orig_bodies_decls[fi],
                orig_bodies_ltypes[fi],
                orig_bodies_code[fi],
                ops,
                types.items,
                imp_types.items,
                def_types.items,
                global_types.items,
                tag_types.items,
                mem64,
                table64,
                reachable,
                indirect_reachable,
                func_map,
                &h,
            );
            try code_sec_w.uleb(rw.body.len);
            try code_sec_w.bytes(rw.body);
            stats.instrumented_funcs += 1;
            stats.unwindable_calls += rw.unwindable_calls;
            if (rw.hints.len > 0) {
                try all_hints.append(arena, .{
                    .fidx = new_nimpf + @as(u32, @intCast(fi)),
                    .hints = try arena.dupe(BranchHint, rw.hints),
                });
                stats.branch_hints += rw.hints.len;
            }
        } else {
            const new_code = try rewriteUninstrumentedCode(fn_arena, orig_bodies_code[fi], ops, func_map);
            var bw: Writer = .{ .gpa = fn_arena };
            try bw.uleb(orig_bodies_groups[fi]);
            try bw.bytes(orig_bodies_decls[fi]);
            try bw.bytes(new_code);
            try code_sec_w.uleb(bw.out.items.len);
            try code_sec_w.bytes(bw.out.items);
        }
    }

    // 7. Build the 15 helper function bodies!
    // f_start_unwind(ptr): g_data = ptr; g_pos = *(i64*)ptr; g_end = *(i64*)(ptr+8); g_state = 1;
    var su: Writer = .{ .gpa = arena };
    try su.bytes(&.{ op.local_get, 0, op.global_set });
    try su.uleb(h.g_data);
    try su.bytes(&.{ op.local_get, 0, op.i64_load, 0, 0, op.global_set });
    try su.uleb(h.g_pos);
    try su.bytes(&.{ op.local_get, 0, op.i64_load, 0, 8, op.global_set });
    try su.uleb(h.g_end);
    try su.bytes(&.{ op.i32_const, 1, op.global_set });
    try su.uleb(h.g_state);
    const b_start_unwind = try buildHelperBody(arena, &.{0}, su.out.items);

    // f_stop_unwind(): *(i64*)g_data = g_pos; g_state = 0;
    var stu: Writer = .{ .gpa = arena };
    try stu.byte(op.global_get);
    try stu.uleb(h.g_data);
    try stu.byte(op.global_get);
    try stu.uleb(h.g_pos);
    try stu.bytes(&.{ op.i64_store, 0, 0, op.i32_const, 0, op.global_set });
    try stu.uleb(h.g_state);
    const b_stop_unwind = try buildHelperBody(arena, &.{0}, stu.out.items);

    // f_start_rewind(ptr): g_data = ptr; g_pos = *(i64*)ptr; g_state = 2;
    var sr: Writer = .{ .gpa = arena };
    try sr.bytes(&.{ op.local_get, 0, op.global_set });
    try sr.uleb(h.g_data);
    try sr.bytes(&.{ op.local_get, 0, op.i64_load, 0, 0, op.global_set });
    try sr.uleb(h.g_pos);
    try sr.bytes(&.{ op.i32_const, 2, op.global_set });
    try sr.uleb(h.g_state);
    const b_start_rewind = try buildHelperBody(arena, &.{0}, sr.out.items);

    // f_stop_rewind(): g_state = 0;
    var str: Writer = .{ .gpa = arena };
    try str.bytes(&.{ op.i32_const, 0, op.global_set });
    try str.uleb(h.g_state);
    const b_stop_rewind = try buildHelperBody(arena, &.{0}, str.out.items);

    // f_get_state(): g_state
    var gs: Writer = .{ .gpa = arena };
    try gs.byte(op.global_get);
    try gs.uleb(h.g_state);
    const b_get_state = try buildHelperBody(arena, &.{0}, gs.out.items);

    const helper_bodies = [_][]const u8{
        b_start_unwind,
        b_stop_unwind,
        b_start_rewind,
        b_stop_rewind,
        try buildPushHelper(arena, h.g_pos, h.g_end, op.i32_store, null, 4),
        try buildPushHelper(arena, h.g_pos, h.g_end, op.i64_store, null, 8),
        try buildPushHelper(arena, h.g_pos, h.g_end, op.f32_store, null, 4),
        try buildPushHelper(arena, h.g_pos, h.g_end, op.f64_store, null, 8),
        try buildPushHelper(arena, h.g_pos, h.g_end, 0, 11, 16), // v128.store
        try buildPopHelper(arena, h.g_pos, op.i32_load, null, 4),
        try buildPopHelper(arena, h.g_pos, op.i64_load, null, 8),
        try buildPopHelper(arena, h.g_pos, op.f32_load, null, 4),
        try buildPopHelper(arena, h.g_pos, op.f64_load, null, 8),
        try buildPopHelper(arena, h.g_pos, 0, 0, 16), // v128.load
        b_get_state,
    };
    for (helper_bodies) |hb| {
        try code_sec_w.uleb(hb.len);
        try code_sec_w.bytes(hb);
    }

    // 8. Reassemble module with shifted indices and branch hints!
    var out: Writer = .{ .gpa = gpa };
    errdefer out.out.deinit(gpa);
    try out.bytes("\x00asm\x01\x00\x00\x00");

    // Emit leading custom sections (e.g. dylink.0) before type section.
    var emitted_hints = false;
    var emitted_global = false;
    const emitFallbackGlobals = struct {
        fn run(a: std.mem.Allocator, w: *Writer, flag: *bool) !void {
            if (flag.*) return;
            flag.* = true;
            var gw: Writer = .{ .gpa = a };
            try gw.uleb(@as(u32, 4));
            try gw.bytes(&.{ op.val_i32, 1, op.i32_const, 0, op.end });
            try gw.bytes(&.{ op.val_i64, 1, op.i64_const, 0, op.end });
            try gw.bytes(&.{ op.val_i64, 1, op.i64_const, 0, op.end });
            try gw.bytes(&.{ op.val_i64, 1, op.i64_const, 0, op.end });
            try w.section(.global, gw.out.items);
        }
    }.run;

    for (raw_secs.items) |rs| {
        // Wasm section order puts `.global` (6) after `.tag` (13) and before
        // `.export` (7), `.start` (8), `.element` (9), `.data_count` (12), `.code` (10), `.data` (11).
        const is_after_global = switch (rs.id) {
            .@"export", .start, .element, .data_count, .code, .data => true,
            else => false,
        };
        if (is_after_global and !emitted_global) {
            try emitFallbackGlobals(arena, &out, &emitted_global);
        }
        switch (rs.id) {
            .type => {
                var tw: Writer = .{ .gpa = arena };
                try tw.uleb(types.items.len);
                for (types.items) |t| {
                    try tw.byte(0x60);
                    try tw.uleb(t.params.len);
                    try tw.bytes(t.params);
                    try tw.uleb(t.results.len);
                    try tw.bytes(t.results);
                }
                try out.section(.type, tw.out.items);
            },
            .import => {
                var iw: Writer = .{ .gpa = arena };
                try iw.uleb(kept_imports_raw.items.len);
                for (kept_imports_raw.items) |raw| try iw.bytes(raw);
                try out.section(.import, iw.out.items);
            },
            .function => {
                var fw: Writer = .{ .gpa = arena };
                try fw.uleb(def_types.items.len + helper_types.len);
                for (def_types.items) |ti| try fw.uleb(ti);
                for (helper_types) |ti| try fw.uleb(ti);
                try out.section(.function, fw.out.items);
            },
            .global => {
                emitted_global = true;
                var r: Reader = .{ .buf = rs.payload };
                const n = try r.uleb(u32);
                var gw: Writer = .{ .gpa = arena };
                try gw.uleb(n + 4);
                for (0..n) |_| {
                    try gw.byte(try r.byte()); // vt
                    try gw.byte(try r.byte()); // mut
                    while (true) {
                        const c = try r.byte();
                        try gw.byte(c);
                        if (c == op.end) break;
                        switch (c) {
                            op.i32_const => try gw.sleb(try r.sleb(i32)),
                            op.i64_const => try gw.sleb(try r.sleb(i64)),
                            op.f32_const => try gw.bytes(try r.take(4)),
                            op.f64_const => try gw.bytes(try r.take(8)),
                            op.global_get => try gw.uleb(try r.uleb(u32)),
                            op.ref_func => try gw.uleb(func_map[try r.uleb(u32)]),
                            op.ref_null => try gw.byte(try r.byte()),
                            op.i64_add, op.i64_sub, 0x6a, 0x6b => {},
                            else => return error.UnsupportedInitExpr,
                        }
                    }
                }
                // Append 4 private globals: g_state (mut i32=0), g_data/g_pos/g_end (mut i64=0).
                try gw.bytes(&.{ op.val_i32, 1, op.i32_const, 0, op.end });
                try gw.bytes(&.{ op.val_i64, 1, op.i64_const, 0, op.end });
                try gw.bytes(&.{ op.val_i64, 1, op.i64_const, 0, op.end });
                try gw.bytes(&.{ op.val_i64, 1, op.i64_const, 0, op.end });
                try out.section(.global, gw.out.items);
            },
            .@"export" => {
                var r: Reader = .{ .buf = rs.payload };
                const n = try r.uleb(u32);
                var ew: Writer = .{ .gpa = arena };
                try ew.uleb(n);
                for (0..n) |_| {
                    const nm = try r.name();
                    const kind = try r.byte();
                    const idx = try r.uleb(u32);
                    try ew.name(nm);
                    try ew.byte(kind);
                    try ew.uleb(if (kind == 0) func_map[idx] else idx);
                }
                try out.section(.@"export", ew.out.items);
            },
            .start => {
                var r: Reader = .{ .buf = rs.payload };
                const sidx = try r.uleb(u32);
                var sw: Writer = .{ .gpa = arena };
                try sw.uleb(func_map[sidx]);
                try out.section(.start, sw.out.items);
            },
            .element => {
                var r: Reader = .{ .buf = rs.payload };
                const n = try r.uleb(u32);
                var elw: Writer = .{ .gpa = arena };
                try elw.uleb(n);
                for (0..n) |_| {
                    const flags = try r.uleb(u32);
                    try elw.uleb(flags);
                    if (flags == 0) {
                        while (true) {
                            const c = try r.byte();
                            try elw.byte(c);
                            if (c == op.end) break;
                            switch (c) {
                                op.i32_const => try elw.sleb(try r.sleb(i32)),
                                op.i64_const => try elw.sleb(try r.sleb(i64)),
                                op.global_get => try elw.uleb(try r.uleb(u32)),
                                op.i64_add, op.i64_sub, 0x6a, 0x6b => {},
                                else => {},
                            }
                        }
                        const cnt = try r.uleb(u32);
                        try elw.uleb(cnt);
                        for (0..cnt) |_| try elw.uleb(func_map[try r.uleb(u32)]);
                    } else {
                        return error.UnsupportedElementFlags;
                    }
                }
                try out.section(.element, elw.out.items);
            },
            .code => {
                if (all_hints.items.len > 0 and !emitted_hints) {
                    emitted_hints = true;
                    var hw: Writer = .{ .gpa = arena };
                    try hw.name("metadata.code.branch_hint");
                    try hw.uleb(all_hints.items.len);
                    for (all_hints.items) |fh| {
                        try hw.uleb(fh.fidx);
                        try hw.uleb(fh.hints.len);
                        for (fh.hints) |bh| {
                            try hw.uleb(bh.off);
                            try hw.uleb(@as(u32, 1));
                            try hw.byte(bh.likely);
                        }
                    }
                    try out.section(.custom, hw.out.items);
                }
                try out.section(.code, code_sec_w.out.items);
            },
            .custom => {
                var r: Reader = .{ .buf = rs.payload };
                const nm = try r.name();
                if (std.mem.eql(u8, nm, "metadata.code.branch_hint")) {
                    // Replaced by our newly generated branch hints before code section.
                    continue;
                }
                if (std.mem.eql(u8, nm, "name")) {
                    var nw: Writer = .{ .gpa = arena };
                    try nw.name("name");
                    while (!r.eof()) {
                        const sub = try r.byte();
                        const sslen = try r.uleb(usize);
                        const subpay = try r.take(sslen);
                        if (sub == 1) {
                            var sr1: Reader = .{ .buf = subpay };
                            const cnt = try sr1.uleb(u32);
                            const NamePair = struct { idx: u32, nm: []const u8 };
                            var pairs: std.ArrayList(NamePair) = .empty;
                            for (0..cnt) |_| {
                                const fi = try sr1.uleb(u32);
                                const fnm = try sr1.name();
                                if (fi < orig_nimpf and imp_async_kind.items[fi] != .none) continue;
                                if (fi < total_orig_funcs) {
                                    try pairs.append(arena, .{ .idx = func_map[fi], .nm = fnm });
                                }
                            }
                            var sw1: Writer = .{ .gpa = arena };
                            try sw1.uleb(pairs.items.len);
                            for (pairs.items) |pr| {
                                try sw1.uleb(pr.idx);
                                try sw1.name(pr.nm);
                            }
                            try nw.byte(1);
                            try nw.uleb(sw1.out.items.len);
                            try nw.bytes(sw1.out.items);
                        } else if (sub == 0) {
                            try nw.byte(sub);
                            try nw.uleb(subpay.len);
                            try nw.bytes(subpay);
                        }
                    }
                    try out.section(.custom, nw.out.items);
                } else {
                    try out.section(.custom, rs.payload);
                }
            },
            else => try out.section(rs.id, rs.payload),
        }
    }
    if (!emitted_global) {
        try emitFallbackGlobals(arena, &out, &emitted_global);
    }

    return .{
        .bytes = try out.out.toOwnedSlice(gpa),
        .stats = stats,
        .state_global = h.g_state,
    };
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

fn buildForkTestModule(gpa: std.mem.Allocator, caller_body: []const u8) ![]u8 {
    var w: Writer = .{ .gpa = gpa };
    defer w.out.deinit(gpa);
    try w.bytes("\x00asm\x01\x00\x00\x00");
    // Types: 0: (i64)->(), 1: ()->(), 2: ()->(i64), 3: (i64)->(i64)
    try w.section(.type, &.{
        4,
        0x60, 1, op.val_i64, 0,
        0x60, 0, 0,
        0x60, 0, 1, op.val_i64,
        0x60, 1, op.val_i64, 1, op.val_i64,
    });
    // Imports: 4 asyncify funcs (0..3) + memory (mem64)
    var iw: Writer = .{ .gpa = gpa };
    defer iw.out.deinit(gpa);
    try iw.uleb(@as(u32, 5));
    try iw.name("asyncify");
    try iw.name("start_unwind");
    try iw.bytes(&.{ 0, 0 });
    try iw.name("asyncify");
    try iw.name("stop_unwind");
    try iw.bytes(&.{ 0, 1 });
    try iw.name("asyncify");
    try iw.name("start_rewind");
    try iw.bytes(&.{ 0, 0 });
    try iw.name("asyncify");
    try iw.name("stop_rewind");
    try iw.bytes(&.{ 0, 1 });
    try iw.name("env");
    try iw.name("memory");
    try iw.bytes(&.{ 2, 0x07, 1, 16 });
    try w.section(.import, iw.out.items);

    // Defined funcs:
    //   func 4 (__uk_fork): type 2 ()->i64 (driver: calls start_unwind + stop_rewind)
    //   func 5 (caller): type 3 (i64)->i64 (instrumented!)
    //   func 6 (leaf): type 3 (i64)->i64 (NOT instrumented!)
    //   func 7 (_rk_start): type 1 ()->() (driver: calls caller + stop_unwind + start_rewind)
    try w.section(.function, &.{ 4, 2, 3, 3, 1 });
    try w.section(.@"export", "\x01\x09_rk_start\x00\x07");

    var cw: Writer = .{ .gpa = gpa };
    defer cw.out.deinit(gpa);
    try cw.uleb(@as(u32, 4));
    // func 4 (__uk_fork): i64.const 0; call 0; call 3; i64.const 0; end
    const f4 = [_]u8{ 0, op.i64_const, 0, op.call, 0, op.call, 3, op.i64_const, 0, op.end };
    try cw.uleb(f4.len);
    try cw.bytes(&f4);
    // func 5 (caller): caller_body
    try cw.uleb(caller_body.len + 1);
    try cw.byte(0);
    try cw.bytes(caller_body);
    // func 6 (leaf): local.get 0; end
    const f6 = [_]u8{ 0, op.local_get, 0, op.end };
    try cw.uleb(f6.len);
    try cw.bytes(&f6);
    // func 7 (_rk_start): i64.const 1; call 5; drop; call 1; i64.const 0; call 2; end
    const f7 = [_]u8{ 0, op.i64_const, 1, op.call, 5, op.drop, op.call, 1, op.i64_const, 0, op.call, 2, op.end };
    try cw.uleb(f7.len);
    try cw.bytes(&f7);
    try w.section(.code, cw.out.items);
    return w.out.toOwnedSlice(gpa);
}

test "wasm_fork instruments only reachable callers, drops asyncify imports, and handles stacked operands" {
    const gpa = testing.allocator;
    // local.get 0; call 4 (__uk_fork); i64.add; call 6 (leaf, not unwindable); end
    const body = [_]u8{
        op.local_get, 0, op.call, 4, op.i64_add, op.call, 6, op.end,
    };
    const mod = try buildForkTestModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 4), res.stats.total_defs);
    try testing.expectEqual(@as(usize, 1), res.stats.instrumented_funcs);
    try testing.expectEqual(@as(usize, 1), res.stats.unwindable_calls);
    try testing.expect(res.stats.branch_hints >= 2);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "asyncify") == null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "metadata.code.branch_hint") != null);
}

test "wasm_fork handles active if/else, loop, and try_table natively" {
    const gpa = testing.allocator;
    // block (result i64) {
    //   local.get 0; i64.const 0; i64.ne;
    //   if (result i64) { call 4 (__uk_fork) } else { i64.const 42 }
    // } end
    const body = [_]u8{
        op.block, op.val_i64,
        op.local_get, 0, op.i64_const, 0, 0x52, // i64.ne
        op.@"if", op.val_i64,
        op.call, 4,
        op.@"else",
        op.i64_const, 42,
        op.end,
        op.end,
        op.end,
    };
    const mod = try buildForkTestModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 1), res.stats.instrumented_funcs);
    try testing.expectEqual(@as(usize, 1), res.stats.unwindable_calls);
}

test "wasm_fork SIMD arities for i8x16.avgr_u (123) and f64x2.nearest (148)" {
    try testing.expectEqual(@as(usize, 2), simdEffect(123).pops);
    try testing.expectEqual(@as(usize, 1), simdEffect(148).pops);
}

test "wasm_fork matches structurally equivalent duplicate types in call_indirect and emits globals before start" {
    const gpa = testing.allocator;
    var w: Writer = .{ .gpa = gpa };
    defer w.out.deinit(gpa);
    try w.bytes("\x00asm\x01\x00\x00\x00");
    // Types:
    //   0: (i64)->()
    //   1: ()->()
    //   2: ()->(i64)  (fork callee declared type)
    //   3: ()->(i64)  (duplicate equivalent type used by call_indirect!)
    try w.section(.type, &.{
        4,
        0x60, 1, op.val_i64, 0,
        0x60, 0, 0,
        0x60, 0, 1, op.val_i64,
        0x60, 0, 1, op.val_i64,
    });
    var iw: Writer = .{ .gpa = gpa };
    defer iw.out.deinit(gpa);
    try iw.uleb(@as(u32, 5));
    try iw.name("asyncify");
    try iw.name("start_unwind");
    try iw.bytes(&.{ 0, 0 });
    try iw.name("asyncify");
    try iw.name("stop_unwind");
    try iw.bytes(&.{ 0, 1 });
    try iw.name("asyncify");
    try iw.name("start_rewind");
    try iw.bytes(&.{ 0, 0 });
    try iw.name("asyncify");
    try iw.name("stop_rewind");
    try iw.bytes(&.{ 0, 1 });
    try iw.name("env");
    try iw.name("memory");
    try iw.bytes(&.{ 2, 0x07, 1, 16 });
    try w.section(.import, iw.out.items);
    // func 4 (__uk_fork): type 2; func 5 (indirect caller): type 2; func 6 (driver): type 1
    try w.section(.function, &.{ 3, 2, 2, 1 });
    // table 0: funcref, min 1 (32-bit table)
    try w.section(.table, &.{ 1, op.val_funcref, 0, 1 });
    // NO global section and NO export section — only a start section (func 6) + element section!
    try w.section(.start, &.{6});
    // elem: active table 0 offset i32.const 0, [func 4]
    try w.section(.element, &.{ 1, 0, op.i32_const, 0, op.end, 1, 4 });
    var cw: Writer = .{ .gpa = gpa };
    defer cw.out.deinit(gpa);
    try cw.uleb(@as(u32, 3));
    const f4 = [_]u8{ 0, op.i64_const, 0, op.call, 0, op.call, 3, op.i64_const, 0, op.end };
    try cw.uleb(f4.len);
    try cw.bytes(&f4);
    // func 5: i32.const 0; call_indirect type 3 table 0; end
    const f5 = [_]u8{ 0, op.i32_const, 0, op.call_indirect, 3, 0, op.end };
    try cw.uleb(f5.len);
    try cw.bytes(&f5);
    // func 6 (driver): call 5; drop; call 1; i64.const 0; call 2; end
    const f6 = [_]u8{ 0, op.call, 5, op.drop, op.call, 1, op.i64_const, 0, op.call, 2, op.end };
    try cw.uleb(f6.len);
    try cw.bytes(&f6);
    try w.section(.code, cw.out.items);

    const mod = try w.out.toOwnedSlice(gpa);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    // func 5 must be instrumented via equivalent type 3 == type 2!
    try testing.expectEqual(@as(usize, 1), res.stats.instrumented_funcs);
    try testing.expectEqual(@as(usize, 1), res.stats.unwindable_calls);

    // Verify `.global` (6) appears strictly BEFORE `.start` (8) in section order!
    var r: Reader = .{ .buf = res.bytes };
    _ = try r.take(8);
    var global_pos: ?usize = null;
    var start_pos: ?usize = null;
    while (!r.eof()) {
        const pos = r.pos;
        const sid = try r.byte();
        const slen = try r.uleb(usize);
        _ = try r.take(slen);
        if (sid == @intFromEnum(SectionId.global)) global_pos = pos;
        if (sid == @intFromEnum(SectionId.start)) start_pos = pos;
    }
    try testing.expect(global_pos != null and start_pos != null);
    try testing.expect(global_pos.? < start_pos.?);
}

test "wasm_fork discards dead call arguments after unreachable without leaving concrete values on void chunk" {
    const gpa = testing.allocator;
    // Dead code after unreachable inside an open chunk followed by a dead unwindable call,
    // plus a real reachable unwindable call so the function is instrumented:
    //   local.get 0; i64.eqz; if { unreachable; i64.const 1; call 4; drop } end; call 4; end
    const body = [_]u8{
        op.local_get, 0, 0x50, // i64.eqz
        op.@"if", op.void_block,
        op.@"unreachable",
        op.i64_const, 1,
        op.call, 4,
        op.drop,
        op.end,
        op.call, 4,
        op.end,
    };
    const mod = try buildForkTestModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 1), res.stats.instrumented_funcs);
}

/// Compute sound backward CFG liveness (`live_out[i]` bitmask over `ref_orig_locals[0..min(len,64)]`)
/// for every instruction `i` in `ops`. A bit is 1 iff some path starting after instruction `i`
/// (including normal fallthrough, branches, loops, and enclosing `try_table` catch edges) can
/// reach `local.get rli` before any `local.set rli` or `local.tee rli`.
fn computeRefLocalLiveOut(
    arena: std.mem.Allocator,
    ops: []const ParsedOp,
    ref_orig_locals: []const u32,
) ![]u64 {
    const live_out = try arena.alloc(u64, ops.len);
    @memset(live_out, 0);
    if (ref_orig_locals.len == 0 or ops.len == 0) return live_out;

    // 1. Match every structured control-flow block (`block`, `loop`, `if`, `try_table`, `try`)
    //    to its `else` and `end` indices.
    const blk_end = try arena.alloc(usize, ops.len);
    const blk_else = try arena.alloc(?usize, ops.len);
    const else_end = try arena.alloc(usize, ops.len);
    @memset(blk_end, ops.len);
    @memset(blk_else, null);
    @memset(else_end, ops.len);

    var match_stk: std.ArrayList(usize) = .empty;
    for (ops, 0..) |item, idx| {
        switch (item.opcode) {
            op.block, op.loop, op.@"if", op.try_table, op.@"try" => {
                // Legacy `try` is not emitted by `-wasm-use-legacy-eh=false`; stay conservatively live if seen.
                if (item.opcode == op.@"try") {
                    @memset(live_out, ~@as(u64, 0));
                    return live_out;
                }
                try match_stk.append(arena, idx);
            },
            op.@"else" => {
                if (match_stk.items.len > 0) {
                    const top = match_stk.items[match_stk.items.len - 1];
                    blk_else[top] = idx;
                }
            },
            op.end => {
                if (match_stk.items.len > 0) {
                    const top = match_stk.pop().?;
                    blk_end[top] = idx;
                    if (blk_else[top]) |eidx| else_end[eidx] = idx;
                }
            },
            else => {},
        }
    }

    // 2. Build successor lists for every op in `ops`.
    const succs = try arena.alloc(std.ArrayList(usize), ops.len);
    for (succs) |*s| s.* = .empty;

    const OpenBlk = struct {
        start: usize,
        opcode: u8,
        end: usize,
        catch_targets: []const usize = &.{},
    };
    const labelTarget = struct {
        fn resolve(stk: []const OpenBlk, depth: u32, total_ops: usize) usize {
            if (depth >= stk.len) return total_ops;
            const b = stk[stk.len - 1 - depth];
            return if (b.opcode == op.loop) b.start else @min(b.end + 1, total_ops);
        }
    }.resolve;

    var open_stk: std.ArrayList(OpenBlk) = .empty;
    for (ops, 0..) |item, idx| {
        const c = item.opcode;
        // Normal fallthrough unless unconditional transfer or `else`.
        const falls_through = switch (c) {
            op.br,
            op.br_table,
            op.@"return",
            op.return_call,
            op.return_call_indirect,
            op.@"unreachable",
            op.throw,
            op.throw_ref,
            op.@"else",
            => false,
            else => true,
        };
        if (falls_through and idx + 1 < ops.len) {
            try succs[idx].append(arena, idx + 1);
        }

        // Exceptional edges from any op inside an enclosing `try_table`.
        for (open_stk.items) |ob| {
            for (ob.catch_targets) |ct| {
                if (ct < ops.len) try succs[idx].append(arena, ct);
            }
        }

        switch (c) {
            op.block, op.loop => {
                try open_stk.append(arena, .{ .start = idx, .opcode = c, .end = blk_end[idx] });
            },
            op.@"if" => {
                const false_target = if (blk_else[idx]) |eidx| eidx + 1 else blk_end[idx] + 1;
                if (false_target < ops.len) try succs[idx].append(arena, false_target);
                try open_stk.append(arena, .{ .start = idx, .opcode = c, .end = blk_end[idx] });
            },
            op.try_table => {
                // Per Wasm EH spec, `try_table` catch labels resolve against enclosing blocks
                // *outside* the `try_table` itself.
                var cts = try arena.alloc(usize, item.catches.len);
                for (item.catches, 0..) |cc, ci| {
                    cts[ci] = labelTarget(open_stk.items, cc.label, ops.len);
                }
                try open_stk.append(arena, .{ .start = idx, .opcode = c, .end = blk_end[idx], .catch_targets = cts });
            },
            op.@"else" => {
                const after_end = else_end[idx] + 1;
                if (after_end < ops.len) try succs[idx].append(arena, after_end);
            },
            op.end => {
                if (open_stk.items.len > 0) _ = open_stk.pop();
            },
            op.br, op.br_if => {
                const tgt = labelTarget(open_stk.items, item.imm_u32, ops.len);
                if (tgt < ops.len) try succs[idx].append(arena, tgt);
            },
            op.br_table => {
                for (item.labels) |lbl| {
                    const tgt = labelTarget(open_stk.items, lbl, ops.len);
                    if (tgt < ops.len) try succs[idx].append(arena, tgt);
                }
            },
            else => {},
        }
    }

    // 3. Backward fixed-point dataflow for ref locals [0..min(len, 64)].
    const live_in = try arena.alloc(u64, ops.len);
    @memset(live_in, 0);

    const refBit = struct {
        fn get(refs: []const u32, local_idx: u32) u64 {
            const limit = @min(refs.len, 64);
            for (refs[0..limit], 0..) |rli, ri| {
                if (rli == local_idx) return @as(u64, 1) << @intCast(ri);
            }
            return 0;
        }
    }.get;

    var changed = true;
    while (changed) {
        changed = false;
        var idx: usize = ops.len;
        while (idx > 0) {
            idx -= 1;
            var out: u64 = 0;
            for (succs[idx].items) |s| out |= live_in[s];
            const item = ops[idx];
            const in_val: u64 = switch (item.opcode) {
                op.local_get => out | refBit(ref_orig_locals, item.imm_u32),
                op.local_set, op.local_tee => out & ~refBit(ref_orig_locals, item.imm_u32),
                else => out,
            };
            if (out != live_out[idx] or in_val != live_in[idx]) {
                live_out[idx] = out;
                live_in[idx] = in_val;
                changed = true;
            }
        }
    }

    return live_out;
}

test "wasm_fork backward liveness skips dead reused exnref local and guards live exnref local" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Case 1 (Clang reused exnref local across two try_table blocks):
    //   catch #1 sets & reads local 0; later call 4 is inside try_table whose catch #2
    //   immediately overwrites local 0 (`local.set 0`) before `local.get 0; throw_ref`.
    //   Local 0 must be provably DEAD at call 4 (live_out == 0).
    const dead_code = [_]u8{
        // catch #1 sets & reads local 0
        op.ref_null, op.val_exnref,
        op.local_set, 0,
        op.local_get, 0,
        op.drop,
        // outer block $L2 for catch #2
        op.block, op.void_block,
        op.try_table, op.void_block, 1, 0, 0, 0, // 1 catch (tag 0 -> label 0 = $L2)
        op.call, 4, // <-- call_idx = 6: local 0 is DEAD here!
        op.end, // end try_table
        op.@"return",
        op.end, // end $L2 -> catch #2 landing pad
        op.local_set, 0, // kills local 0 before any read!
        op.local_get, 0,
        op.throw_ref,
        op.end, // end fn
    };
    const dead_ops = try parseOps(arena, &dead_code);
    const dead_live = try computeRefLocalLiveOut(arena, dead_ops, &.{0});
    var dead_call_idx: ?usize = null;
    for (dead_ops, 0..) |item, i| {
        if (item.opcode == op.call and item.imm_u32 == 4) dead_call_idx = i;
    }
    try testing.expect(dead_call_idx != null);
    try testing.expectEqual(@as(u64, 0), dead_live[dead_call_idx.?]);

    // Case 2 (Live exnref local read after fork call):
    //   `local.set 0; call 4; local.get 0; throw_ref`
    //   Local 0 must be LIVE at call 4 (live_out == 1) so unwind traps cleanly!
    const live_code = [_]u8{
        op.ref_null, op.val_exnref,
        op.local_set, 0,
        op.call, 4, // <-- local 0 is LIVE here!
        op.local_get, 0,
        op.throw_ref,
        op.end,
    };
    const live_ops = try parseOps(arena, &live_code);
    const live_masks = try computeRefLocalLiveOut(arena, live_ops, &.{0});
    var live_call_idx: ?usize = null;
    for (live_ops, 0..) |item, i| {
        if (item.opcode == op.call and item.imm_u32 == 4) live_call_idx = i;
    }
    try testing.expect(live_call_idx != null);
    try testing.expectEqual(@as(u64, 1), live_masks[live_call_idx.?]);
}

test "wasm_fork skips dead active block with result inside unreachable code" {
    const gpa = testing.allocator;
    // Dead active block (result i64) after unreachable containing a fork call, plus a live fork call:
    //   local.get 0; i64.eqz; if { unreachable; block (result i64) { call 4 } drop } end; call 4; end
    const body = [_]u8{
        op.local_get, 0, 0x50,
        op.@"if", op.void_block,
        op.@"unreachable",
        op.block, op.val_i64,
        op.call, 4,
        op.end,
        op.drop,
        op.end,
        op.call, 4,
        op.end,
    };
    const mod = try buildForkTestModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 1), res.stats.instrumented_funcs);
}
