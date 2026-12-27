// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Reading and writing WebAssembly modules, for the passes over programs (`wasm_pic.zig`, `wasm_mmu.zig`,
//! `wasm_window.zig`).

const std = @import("std");

/// What every module starts with.
pub const header = "\x00asm\x01\x00\x00\x00";

pub const Section = enum(u8) {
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
    datacount = 12,
    tag = 13,
    _,
};

pub const ExternalKind = enum(u8) { func = 0, table = 1, memory = 2, global = 3, tag = 4, _ };

pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn atEnd(r: *const Reader) bool {
        return r.pos >= r.buf.len;
    }

    pub fn byte(r: *Reader) !u8 {
        if (r.pos >= r.buf.len) return error.TruncatedWasm;
        defer r.pos += 1;
        return r.buf[r.pos];
    }

    pub fn take(r: *Reader, n: usize) ![]const u8 {
        if (n > r.buf.len - r.pos) return error.TruncatedWasm;
        defer r.pos += n;
        return r.buf[r.pos..][0..n];
    }

    pub fn uleb(r: *Reader, comptime T: type) !T {
        var v: u64 = 0;
        var shift: u32 = 0;
        while (true) : (shift += 7) {
            const b = try r.byte();
            if (shift >= 64) return error.Leb128Overflow;
            v |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) break;
        }
        return std.math.cast(T, v) orelse error.Leb128Overflow;
    }

    pub fn sleb64(r: *Reader) !i64 {
        var v: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const b = try r.byte();
            if (shift >= 64) return error.Leb128Overflow;
            v |= @as(u64, b & 0x7f) << @intCast(shift);
            shift += 7;
            if (b & 0x80 != 0) continue;
            if (shift < 64 and b & 0x40 != 0) v |= ~@as(u64, 0) << @intCast(shift);
            return @bitCast(v);
        }
    }

    /// Skip a LEB128 number of either signedness.
    pub fn skipLeb(r: *Reader) !void {
        while (try r.byte() & 0x80 != 0) {}
    }

    pub fn name(r: *Reader) ![]const u8 {
        return r.take(try r.uleb(usize));
    }

    pub fn skipLimits(r: *Reader) !void {
        const flags = try r.byte();
        try r.skipLeb();
        if (flags & 0x01 != 0) try r.skipLeb();
    }

    pub const MemArg = struct {
        align_log2: u32,
        mem_idx: u32,
        offset: u64,
    };

    pub fn memarg(r: *Reader) !MemArg {
        const raw_align = try r.uleb(u32);
        const mem_idx: u32 = if (raw_align & 0x40 != 0) try r.uleb(u32) else 0;
        const offset = try r.uleb(u64);
        return .{ .align_log2 = raw_align & 0x3f, .mem_idx = mem_idx, .offset = offset };
    }

    pub fn skipMemarg(r: *Reader) !void {
        _ = try r.memarg();
    }
};

pub const Writer = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,

    pub fn byte(w: *Writer, b: u8) !void {
        try w.out.append(w.gpa, b);
    }

    pub fn bytes(w: *Writer, b: []const u8) !void {
        try w.out.appendSlice(w.gpa, b);
    }

    pub fn uleb(w: *Writer, value: u64) !void {
        var v = value;
        while (true) {
            const low: u8 = @intCast(v & 0x7f);
            v >>= 7;
            try w.out.append(w.gpa, if (v != 0) low | 0x80 else low);
            if (v == 0) return;
        }
    }

    pub fn sleb(w: *Writer, value: i64) !void {
        var v = value;
        while (true) {
            const low: u8 = @intCast(v & 0x7f);
            v >>= 7;
            const done = (v == 0 and low & 0x40 == 0) or (v == -1 and low & 0x40 != 0);
            try w.out.append(w.gpa, if (done) low else low | 0x80);
            if (done) return;
        }
    }

    pub fn name(w: *Writer, s: []const u8) !void {
        try w.uleb(s.len);
        try w.bytes(s);
    }

    pub fn section(w: *Writer, id: Section, payload: []const u8) !void {
        try w.byte(@backingInt(id));
        try w.uleb(payload.len);
        try w.bytes(payload);
    }

    pub fn customSection(w: *Writer, sec_name: []const u8, body: []const u8) !void {
        var payload: Writer = .{ .gpa = w.gpa };
        defer payload.out.deinit(w.gpa);
        try payload.name(sec_name);
        try payload.bytes(body);
        try w.section(.custom, payload.out.items);
    }

    pub fn memarg(w: *Writer, align_log2: u32, mem_idx: u32, offset: u64) !void {
        if (mem_idx == 0) {
            try w.uleb(align_log2);
        } else {
            try w.uleb(align_log2 | 0x40);
            try w.uleb(mem_idx);
        }
        try w.uleb(offset);
    }
};

pub const op = struct {
    pub const @"unreachable" = 0x00;
    pub const nop = 0x01;
    pub const block = 0x02;
    pub const loop = 0x03;
    pub const @"if" = 0x04;
    pub const @"else" = 0x05;
    pub const @"try" = 0x06;
    pub const @"catch" = 0x07;
    pub const throw = 0x08;
    pub const rethrow = 0x09;
    pub const throw_ref = 0x0a;
    pub const end = 0x0b;
    pub const br = 0x0c;
    pub const br_if = 0x0d;
    pub const br_table = 0x0e;
    pub const @"return" = 0x0f;
    pub const call = 0x10;
    pub const call_indirect = 0x11;
    pub const return_call = 0x12;
    pub const return_call_indirect = 0x13;
    pub const delegate = 0x18;
    pub const catch_all = 0x19;
    pub const drop = 0x1a;
    pub const select = 0x1b;
    pub const select_t = 0x1c;
    pub const try_table = 0x1f;
    pub const local_get = 0x20;
    pub const local_set = 0x21;
    pub const local_tee = 0x22;
    pub const global_get = 0x23;
    pub const global_set = 0x24;
    pub const table_get = 0x25;
    pub const table_set = 0x26;
    pub const i32_load = 0x28;
    pub const i64_load = 0x29;
    pub const f32_load = 0x2a;
    pub const f64_load = 0x2b;
    pub const i32_load8_u = 0x2d;
    pub const i32_load16_u = 0x2f;
    pub const i32_store = 0x36;
    pub const i64_store = 0x37;
    pub const f32_store = 0x38;
    pub const f64_store = 0x39;
    pub const i32_store8 = 0x3a;
    pub const i32_store16 = 0x3b;
    pub const memory_size = 0x3f;
    pub const memory_grow = 0x40;
    pub const i32_const = 0x41;
    pub const i64_const = 0x42;
    pub const f32_const = 0x43;
    pub const f64_const = 0x44;
    pub const i32_eqz = 0x45;
    pub const i32_eq = 0x46;
    pub const i32_ne = 0x47;
    pub const i32_lt_u = 0x49;
    pub const i32_gt_u = 0x4b;
    pub const i32_le_u = 0x4d;
    pub const i32_ge_u = 0x4f;
    pub const i64_eqz = 0x50;
    pub const i64_ne = 0x52;
    pub const i64_lt_u = 0x54;
    pub const i64_gt_u = 0x56;
    pub const i64_le_u = 0x58;
    pub const i64_ge_u = 0x5a;
    pub const i32_add = 0x6a;
    pub const i32_sub = 0x6b;
    pub const i32_mul = 0x6c;
    pub const i32_and = 0x71;
    pub const i32_or = 0x72;
    pub const i32_shl = 0x74;
    pub const i32_shr_u = 0x76;
    pub const i64_add = 0x7c;
    pub const i64_sub = 0x7d;
    pub const i64_and = 0x83;
    pub const i64_or = 0x84;
    pub const i64_shl = 0x86;
    pub const i64_shr_u = 0x88;
    pub const i32_wrap_i64 = 0xa7;
    pub const i64_extend_i32_u = 0xad;
    pub const i32_reinterpret_f32 = 0xbc;
    pub const i64_reinterpret_f64 = 0xbd;
    pub const f32_reinterpret_i32 = 0xbe;
    pub const f64_reinterpret_i64 = 0xbf;
    pub const i32_extend8_s = 0xc0;
    pub const i32_extend16_s = 0xc1;
    pub const i64_extend8_s = 0xc2;
    pub const i64_extend16_s = 0xc3;
    pub const i64_extend32_s = 0xc4;
    pub const ref_null = 0xd0;
    pub const ref_is_null = 0xd1;
    pub const ref_func = 0xd2;

    // Types
    pub const val_i32 = 0x7f;
    pub const val_i64 = 0x7e;
    pub const val_f32 = 0x7d;
    pub const val_f64 = 0x7c;
    pub const val_v128 = 0x7b;
    pub const funcref = 0x70;
    pub const externref = 0x6f;
    pub const exnref = 0x69;
    pub const void_block = 0x40;
};

/// Skip the immediates of the instruction whose first byte was `opcode`.
pub fn skipImmediates(r: *Reader, opcode: u8) !void {
    switch (opcode) {
        // block, loop, if, try: a block type
        0x02, 0x03, 0x04, 0x06 => try r.skipLeb(),
        // catch, throw, rethrow, br, br_if, delegate; call, return_call; ref.func; locals, globals, table.get/set; memory.size/grow
        0x07, 0x08, 0x09, 0x0c, 0x0d, 0x18, 0x10, 0x12, 0xd2, 0x20...0x26, 0x3f, 0x40 => try r.skipLeb(),
        // unreachable, nop, else, throw_ref, end, return, catch_all, drop, select; ref.is_null
        0x00, 0x01, 0x05, 0x0a, 0x0b, 0x0f, 0x19, 0x1a, 0x1b, 0xd1 => {},
        // br_table
        0x0e => for (0..try r.uleb(usize) + 1) |_| try r.skipLeb(),
        // call_indirect, return_call_indirect
        0x11, 0x13 => {
            try r.skipLeb();
            try r.skipLeb();
        },
        // select t*
        0x1c => for (0..try r.uleb(usize)) |_| try r.skipLeb(),
        // try_table: a block type and its catch clauses
        0x1f => {
            try r.skipLeb();
            for (0..try r.uleb(usize)) |_| {
                const kind = try r.byte();
                if (kind > 3) return error.UnknownWasmInstruction;
                if (kind < 2) try r.skipLeb();
                try r.skipLeb();
            }
        },
        // loads and stores
        0x28...0x3e => try r.skipMemarg(),
        // i32.const, i64.const, ref.null
        0x41, 0x42, 0xd0 => try r.skipLeb(),
        0x43 => _ = try r.take(4),
        0x44 => _ = try r.take(8),
        // comparisons, arithmetic, conversions, sign extension
        0x45...0xc4 => {},
        // saturating truncation, bulk memory, tables
        0xfc => switch (try r.uleb(u32)) {
            0...7 => {},
            9, 11, 13, 15, 16, 17 => try r.skipLeb(),
            8, 10, 12, 14 => {
                try r.skipLeb();
                try r.skipLeb();
            },
            else => return error.UnknownWasmInstruction,
        },
        // SIMD
        0xfd => switch (try r.uleb(u32)) {
            0...11, 92, 93 => try r.skipMemarg(),
            12, 13 => _ = try r.take(16),
            21...34 => _ = try r.byte(),
            84...91 => {
                try r.skipMemarg();
                _ = try r.byte();
            },
            else => {},
        },
        // atomics
        0xfe => switch (try r.uleb(u32)) {
            0x03 => _ = try r.byte(),
            0x00...0x02, 0x10...0x4e => try r.skipMemarg(),
            else => return error.UnknownWasmInstruction,
        },
        else => return error.UnknownWasmInstruction,
    }
}

/// How much memory and table a program needs, from its first section, "dylink.0".
pub const DylinkInfo = struct {
    mem_size: u64 = 0,
    mem_align: u64 = 1,
    table_size: u64 = 0,
    table_align: u64 = 1,
};

/// `payload` begins after the name of the section.
pub fn parseDylink(payload: []const u8) !DylinkInfo {
    var r: Reader = .{ .buf = payload };
    var info: DylinkInfo = .{};
    while (!r.atEnd()) {
        const sub_type = try r.uleb(u32);
        const sub_size = try r.uleb(usize);
        const sub_end = r.pos + sub_size;
        if (sub_end > payload.len) return error.TruncatedWasm;
        if (sub_type == 1) { // WASM_DYLINK_MEM_INFO
            info.mem_size = try r.uleb(u64);
            const ma = try r.uleb(u6);
            info.mem_align = @as(u64, 1) << ma;
            info.table_size = try r.uleb(u64);
            const ta = try r.uleb(u6);
            info.table_align = @as(u64, 1) << ta;
        }
        r.pos = sub_end;
    }
    return info;
}
