// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Post-link software MMU pass over a position-independent wasm64 program
// (`wasm-ld -pie`, after `wasm_pic.zig` and optional Asyncify).
//
// Each MMU-protected process runs in its own isolated 4 GiB virtual address
// space (4 KiB pages, matching Linux PAGE_SHIFT=12) backed by a host-allocated
// 8 MiB shared 32-bit WebAssembly.Memory imported as `env.pt` (memory 1):
//   - [0x000000, 0x400000): pt_read[vpn]  -> 32-bit physical page frame number (PFN = pa >> 12), 0 = fault
//   - [0x400000, 0x800000): pt_write[vpn] -> 32-bit physical page frame number (PFN = pa >> 12), 0 = fault/CoW
//   (32-bit PFNs address up to 2^32 * 4 KiB = 16 TiB of physical/FS-DAX memory.)
//
// Misses (or virtual addresses >= 4 GiB) call `env.kw_uk_mmu_fault(va, write)`
// into the Linux kernel, which runs `handle_mm_fault()` (demand paging, CoW
// copy, or SIGSEGV) and returns the 32-bit PFN.
//
// To keep overhead low (~1.2-1.4x):
//   - Every injected fault/straddle `if` is annotated unlikely (0) in the
//     `"metadata.code.branch_hint"` custom section immediately before Code,
//     so V8 TurboFan moves cold calls and spills out of hot loops.
//   - Multiple accesses to the same base local within a single-page span are
//     grouped into one translated physical base local (`PB`), hoisted across
//     pure loops and preserved across MMU-pure callees.
//   - Function pointers live in a private internal `table 0` (CFI isolation +
//     identical indices across `fork()`), with tiny exported trampolines for
//     kernel callbacks (`_rk_call_clone`, `_rk_call_sighandler`, `_rk_call_sigaction`).
//   - Section 8 (`start`) and active data segments are deferred into an
//     exported `__rk_init_data()` so `exec()` populates `.data` through the
//     MMU and `fork()` skips re-initialization completely.

const std = @import("std");

pub const mmu_section_name = "rekernel.mmu";
pub const mmu_fault_import = "kw_uk_mmu_fault";
pub const pt_memory_import = "pt";
pub const init_data_export = "__rk_init_data";
pub const call_clone_export = "_rk_call_clone";
pub const call_sighandler_export = "_rk_call_sighandler";
pub const call_sigaction_export = "_rk_call_sigaction";

const page_shift: u32 = 12;
const page_size: u32 = 1 << page_shift;
const page_mask: u32 = page_size - 1;
const pt_write_offset: u32 = 4 * 1024 * 1024; // 4 MiB = 1M u32 entries
const pt_mem_pages: u32 = 128; // 128 * 64 KiB = 8 MiB
const max_group_span: u32 = 2048;
const max_live_pbs: usize = 32;
const max_hoisted_per_loop: usize = 3;
/// Functions larger than this (or `__wasm_apply_data_relocs`) use compact helper
/// calls so huge generated functions (e.g. Rust/codex reloc tables, PostgreSQL
/// parsers/executors) stay well below V8's per-function limit and `mmu-verify.ts`'s
/// live snapshot/work budgets.
const compact_func_threshold: usize = 64 * 1024;
/// Functions with at least this many original locals also use compact helper
/// calls so large state-machine / `wasm_fork` functions avoid emitting inline
/// `PB`/epoch snapshots that multiply by deep control-flow nesting in `mmu-verify.ts`.
const compact_locals_threshold: u32 = 256;
/// Pad cold helpers past V8's default `--wasm-inlining-max-size=500` so TurboFan
/// never inlines cold fault/cross-page loops into hot functions.
const noinline_pad_nops: usize = 520;
const mem_base_sentinel: u32 = std.math.maxInt(u32) - 1;
const const_sentinel: u32 = std.math.maxInt(u32);
/// Upper bound on constant offset K from page-aligned `__memory_base` (<= 256 MiB)
/// so `(__memory_base + K + size) < 4 GiB` is guaranteed without a runtime >> 32 check.
const max_static_fast_offset: u64 = 0xE000_0000;

pub const Stats = struct {
    functions_rewritten: usize = 0,
    single_accesses: usize = 0,
    grouped_accesses: usize = 0,
    groups_created: usize = 0,
    hoisted_groups: usize = 0,
    static_fast_accesses: usize = 0,
    epoch_checks: usize = 0,
    compact_funcs: usize = 0,
    cross_page_guarded: usize = 0,
    bulk_ops: usize = 0,
    atomic_ops: usize = 0,
    branch_hints: usize = 0,
};

pub const Result = struct {
    bytes: []u8,
    stats: Stats,
};

const Section = enum(u8) {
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

const ExternalKind = enum(u8) { func = 0, table = 1, memory = 2, global = 3, tag = 4, _ };

const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn atEnd(r: *const Reader) bool {
        return r.pos >= r.buf.len;
    }

    fn byte(r: *Reader) !u8 {
        if (r.pos >= r.buf.len) return error.TruncatedWasm;
        defer r.pos += 1;
        return r.buf[r.pos];
    }

    fn take(r: *Reader, n: usize) ![]const u8 {
        if (n > r.buf.len - r.pos) return error.TruncatedWasm;
        defer r.pos += n;
        return r.buf[r.pos..][0..n];
    }

    fn uleb(r: *Reader, comptime T: type) !T {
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

    fn sleb64(r: *Reader) !i64 {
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

    fn skipLeb(r: *Reader) !void {
        while (try r.byte() & 0x80 != 0) {}
    }

    fn name(r: *Reader) ![]const u8 {
        return r.take(try r.uleb(usize));
    }

    fn skipLimits(r: *Reader) !void {
        const flags = try r.byte();
        try r.skipLeb();
        if (flags & 0x01 != 0) try r.skipLeb();
    }

    const MemArg = struct {
        align_log2: u32,
        mem_idx: u32,
        offset: u64,
    };

    fn memarg(r: *Reader) !MemArg {
        const raw_align = try r.uleb(u32);
        const mem_idx: u32 = if (raw_align & 0x40 != 0) try r.uleb(u32) else 0;
        const offset = try r.uleb(u64);
        return .{ .align_log2 = raw_align & 0x3f, .mem_idx = mem_idx, .offset = offset };
    }
};

const Writer = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,

    fn byte(w: *Writer, b: u8) !void {
        try w.out.append(w.gpa, b);
    }

    fn bytes(w: *Writer, b: []const u8) !void {
        try w.out.appendSlice(w.gpa, b);
    }

    fn uleb(w: *Writer, value: u64) !void {
        var v = value;
        while (true) {
            const low: u8 = @intCast(v & 0x7f);
            v >>= 7;
            try w.out.append(w.gpa, if (v != 0) low | 0x80 else low);
            if (v == 0) return;
        }
    }

    fn sleb(w: *Writer, value: i64) !void {
        var v = value;
        while (true) {
            const low: u8 = @intCast(v & 0x7f);
            v >>= 7;
            const done = (v == 0 and low & 0x40 == 0) or (v == -1 and low & 0x40 != 0);
            try w.out.append(w.gpa, if (done) low else low | 0x80);
            if (done) return;
        }
    }

    fn name(w: *Writer, s: []const u8) !void {
        try w.uleb(s.len);
        try w.bytes(s);
    }

    fn section(w: *Writer, id: Section, payload: []const u8) !void {
        try w.byte(@backingInt(id));
        try w.uleb(payload.len);
        try w.bytes(payload);
    }

    fn customSection(w: *Writer, sec_name: []const u8, body: []const u8) !void {
        var payload: Writer = .{ .gpa = w.gpa };
        defer payload.out.deinit(w.gpa);
        try payload.name(sec_name);
        try payload.bytes(body);
        try w.section(.custom, payload.out.items);
    }

    fn memarg(w: *Writer, align_log2: u32, mem_idx: u32, offset: u64) !void {
        if (mem_idx == 0) {
            try w.uleb(align_log2);
        } else {
            try w.uleb(align_log2 | 0x40);
            try w.uleb(mem_idx);
        }
        try w.uleb(offset);
    }
};

const op = struct {
    const @"unreachable" = 0x00;
    const nop = 0x01;
    const block = 0x02;
    const loop = 0x03;
    const @"if" = 0x04;
    const @"else" = 0x05;
    const end = 0x0b;
    const br = 0x0c;
    const br_if = 0x0d;
    const @"return" = 0x0f;
    const call = 0x10;
    const call_indirect = 0x11;
    const return_call = 0x12;
    const return_call_indirect = 0x13;
    const drop = 0x1a;
    const select = 0x1b;
    const local_get = 0x20;
    const local_set = 0x21;
    const local_tee = 0x22;
    const global_get = 0x23;
    const global_set = 0x24;
    const i32_load = 0x28;
    const i64_load = 0x29;
    const i32_load8_u = 0x2d;
    const i32_load16_u = 0x2f;
    const i32_store = 0x36;
    const i64_store = 0x37;
    const i32_store8 = 0x3a;
    const i32_store16 = 0x3b;
    const i32_const = 0x41;
    const i64_const = 0x42;
    const i32_eqz = 0x45;
    const i32_eq = 0x46;
    const i32_ne = 0x47;
    const i32_lt_u = 0x49;
    const i32_gt_u = 0x4b;
    const i32_le_u = 0x4d;
    const i32_ge_u = 0x4f;
    const i64_eqz = 0x50;
    const i64_ne = 0x52;
    const i64_lt_u = 0x54;
    const i64_gt_u = 0x56;
    const i64_le_u = 0x58;
    const i64_ge_u = 0x5a;
    const i32_add = 0x6a;
    const i32_sub = 0x6b;
    const i32_mul = 0x6c;
    const i32_and = 0x71;
    const i32_or = 0x72;
    const i32_shl = 0x74;
    const i32_shr_u = 0x76;
    const i64_add = 0x7c;
    const i64_sub = 0x7d;
    const i64_and = 0x83;
    const i64_or = 0x84;
    const i64_shl = 0x86;
    const i64_shr_u = 0x88;
    const i32_wrap_i64 = 0xa7;
    const i64_extend_i32_u = 0xad;
    const f32_reinterpret_i32 = 0xbe;
    const f64_reinterpret_i64 = 0xbf;
    const i32_reinterpret_f32 = 0xbc;
    const i64_reinterpret_f64 = 0xbd;
    const i32_extend8_s = 0xc0;
    const i32_extend16_s = 0xc1;
    const i64_extend8_s = 0xc2;
    const i64_extend16_s = 0xc3;
    const i64_extend32_s = 0xc4;
    const ref_func = 0xd2;
    const void_block = 0x40;
    const val_i32 = 0x7f;
    const val_i64 = 0x7e;
    const val_f32 = 0x7d;
    const val_f64 = 0x7c;
    const val_v128 = 0x7b;
    const funcref = 0x70;
};

const FuncType = struct {
    params: []const u8,
    results: []const u8,
};

const DylinkInfo = struct {
    mem_size: u64 = 0,
    mem_align: u64 = 1,
    table_size: u64 = 0,
    table_align: u64 = 1,
};

fn parseDylink(payload: []const u8) !DylinkInfo {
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

const RawSection = struct {
    id: Section,
    payload: []const u8,
    custom_name: ?[]const u8 = null,
    custom_body: []const u8 = &.{},
};

const ActiveDataSeg = struct {
    seg_idx: u32,
    offset_expr: []const u8, // expr bytes without trailing 0x0b
    data_len: u32,
};

const HINT_LIKELY_BIT: u32 = 1 << 31;

const BranchHintEntry = struct {
    func_idx: u32,
    offsets: []const u32, // low 31 bits = byte offset in body; bit 31 = likely (1) vs unlikely (0)
};

const ParsedOp = struct {
    start: usize,
    end: usize,
    opcode: u8,
    subop: u32 = 0,
    imm_u64: u64 = 0,
    imm_u32: u32 = 0,
    imm_s64: i64 = 0,
    mem: Reader.MemArg = .{ .align_log2 = 0, .mem_idx = 0, .offset = 0 },
    lane: u8 = 0,
};

fn parseOps(arena: std.mem.Allocator, code: []const u8) ![]ParsedOp {
    var list: std.ArrayList(ParsedOp) = .empty;
    var r: Reader = .{ .buf = code };
    while (!r.atEnd()) {
        const start = r.pos;
        const c = try r.byte();
        var item: ParsedOp = .{ .start = start, .end = 0, .opcode = c };
        switch (c) {
            0x02, 0x03, 0x04, 0x06 => item.imm_s64 = try r.sleb64(),
            0x07, 0x08, 0x09, 0x0c, 0x0d, 0x18, 0x10, 0x12, 0xd2, 0x20...0x26, 0x3f, 0x40 => {
                item.imm_u32 = try r.uleb(u32);
            },
            0x00, 0x01, 0x05, 0x0a, 0x0b, 0x0f, 0x19, 0x1a, 0x1b, 0xd1 => {},
            0x0e => {
                const n = try r.uleb(usize);
                for (0..n + 1) |_| try r.skipLeb();
            },
            0x11, 0x13 => {
                item.imm_u32 = try r.uleb(u32);
                try r.skipLeb();
            },
            0x1c => {
                const n = try r.uleb(usize);
                for (0..n) |_| try r.skipLeb();
            },
            0x1f => {
                try r.skipLeb();
                const n = try r.uleb(usize);
                for (0..n) |_| {
                    const kind = try r.byte();
                    if (kind > 3) return error.UnknownWasmInstruction;
                    if (kind < 2) try r.skipLeb();
                    try r.skipLeb();
                }
            },
            0x28...0x3e => item.mem = try r.memarg(),
            0x41 => item.imm_s64 = try r.sleb64(),
            0x42 => item.imm_s64 = try r.sleb64(),
            0xd0 => try r.skipLeb(),
            0x43 => _ = try r.take(4),
            0x44 => _ = try r.take(8),
            0x45...0xc4 => {},
            0xfc => {
                const k = try r.uleb(u32);
                item.subop = k;
                switch (k) {
                    0...7 => {},
                    8 => { // memory.init seg_idx mem_idx
                        item.imm_u32 = try r.uleb(u32);
                        item.imm_u64 = try r.uleb(u32);
                    },
                    10 => { // memory.copy dst_mem src_mem
                        item.imm_u32 = try r.uleb(u32);
                        item.imm_u64 = try r.uleb(u32);
                    },
                    11 => { // memory.fill mem_idx
                        item.imm_u32 = try r.uleb(u32);
                    },
                    9, 13, 15, 16, 17 => try r.skipLeb(),
                    12, 14 => {
                        try r.skipLeb();
                        try r.skipLeb();
                    },
                    else => return error.UnknownWasmInstruction,
                }
            },
            0xfd => {
                const k = try r.uleb(u32);
                item.subop = k;
                switch (k) {
                    0...11, 92, 93 => item.mem = try r.memarg(),
                    12, 13 => _ = try r.take(16),
                    21...34 => item.lane = try r.byte(),
                    84...91 => {
                        item.mem = try r.memarg();
                        item.lane = try r.byte();
                    },
                    else => {},
                }
            },
            0xfe => {
                const k = try r.uleb(u32);
                item.subop = k;
                switch (k) {
                    0x03 => _ = try r.byte(),
                    0x00...0x02, 0x10...0x4e => item.mem = try r.memarg(),
                    else => return error.UnknownWasmInstruction,
                }
            },
            else => return error.UnknownWasmInstruction,
        }
        item.end = r.pos;
        try list.append(arena, item);
    }
    return list.toOwnedSlice(arena);
}

fn scalarAccessSize(opcode: u8) u32 {
    return switch (opcode) {
        0x2c, 0x2d, 0x30, 0x31, 0x3a, 0x3c => 1,
        0x2e, 0x2f, 0x32, 0x33, 0x3b, 0x3d => 2,
        0x28, 0x2a, 0x34, 0x35, 0x36, 0x38, 0x3e => 4,
        0x29, 0x2b, 0x37, 0x39 => 8,
        else => 0,
    };
}

fn natAlignLog2(size: u32) u32 {
    return switch (size) {
        1 => 0,
        2 => 1,
        4 => 2,
        8 => 3,
        16 => 4,
        else => 0,
    };
}

fn simdAccessSize(subop: u32) u32 {
    return switch (subop) {
        0, 11 => 16,
        1...6, 10, 93 => 8,
        7 => 1,
        8 => 2,
        9, 92 => 4,
        84, 88 => 1,
        85, 89 => 2,
        86, 90 => 4,
        87, 91 => 8,
        else => 0,
    };
}

fn isSimdMemOp(subop: u32) bool {
    return subop <= 11 or (subop >= 84 and subop <= 93);
}

fn isSimdStore(subop: u32) bool {
    return subop == 11 or (subop >= 88 and subop <= 91);
}

fn storeValTypeIndex(opcode: u8) usize {
    return switch (opcode) {
        0x36, 0x3a, 0x3b => 0, // i32
        0x37, 0x3c, 0x3d, 0x3e => 1, // i64
        0x38 => 2, // f32
        0x39 => 3, // f64
        else => 4, // v128
    };
}

fn isAtomicStoreOrRmw(subop: u32) bool {
    return subop >= 0x17;
}

fn atomicValIsI64(subop: u32) bool {
    if (subop == 0x02) return true; // wait64
    if (subop >= 0x17 and subop <= 0x1d) {
        return subop == 0x18 or subop == 0x1b or subop == 0x1c or subop == 0x1d;
    }
    if (subop >= 0x1e and subop <= 0x47) {
        const rem = (subop - 0x1e) % 7;
        return rem == 1 or rem == 4 or rem == 5 or rem == 6;
    }
    if (subop >= 0x48 and subop <= 0x4e) {
        const rem = subop - 0x48;
        return rem == 1 or rem == 4 or rem == 5 or rem == 6;
    }
    return false;
}

const Helpers = struct {
    f_fault: u32,
    f_fault_wrap: u32,
    f_init_data: u32,
    f_call_clone: u32,
    f_call_sighandler: u32,
    f_call_sigaction: u32,
    f_memcpy: u32,
    f_memset: u32,
    f_load8_u: u32,
    f_load16_u: u32,
    f_load32: u32,
    f_load64: u32,
    f_load128: u32,
    f_store8: u32,
    f_store16: u32,
    f_store32: u32,
    f_store64: u32,
    f_store128: u32,
    f_xlate_r: u32,
    f_xlate_w: u32,
    // Tiny (~42-76 byte), branch-hinted, TurboFan-inlinable fast-path helpers for compact mode
    // (no `emitNoInlinePad` — hot functions tier up and inline these while keeping cold slow
    // helpers out-of-line, and offset helpers eliminate per-site `emitVaAddOffset` hi-mask bloat).
    f_load8_u_fast: u32,
    f_load16_u_fast: u32,
    f_load32_fast: u32,
    f_load64_fast: u32,
    f_store8_fast: u32,
    f_store16_fast: u32,
    f_store32_fast: u32,
    f_store64_fast: u32,
    f_load8_u_off_fast: u32,
    f_load16_u_off_fast: u32,
    f_load32_off_fast: u32,
    f_load64_off_fast: u32,
    f_store8_off_fast: u32,
    f_store16_off_fast: u32,
    f_store32_off_fast: u32,
    f_store64_off_fast: u32,
    g_mmu_epoch: u32,
    g_memory_base: ?u32,
    t_clone: u32,
    t_sighandler: u32,
    t_sigaction: u32,
};

fn emitIfUnlikely(code: *Writer, hints: *std.ArrayList(u32), decls_len: usize, block_type: u8) !void {
    try hints.append(code.gpa, @intCast(decls_len + code.out.items.len));
    try code.bytes(&.{ op.@"if", block_type });
}

/// Emit `g_mmu_epoch += 1` (100% stack-neutral). Called after any kernel entry
/// (faults, preempts, syscalls) so callers can soundly prove no TLB invalidation
/// occurred across a callee with a single `i64.ne` comparison.
fn emitEpochBump(code: *Writer, g_mmu_epoch: u32) !void {
    try code.byte(op.global_get);
    try code.uleb(g_mmu_epoch);
    try code.bytes(&.{ op.i64_const, 1, op.i64_add, op.global_set });
    try code.uleb(g_mmu_epoch);
}

/// Emit zeroing of a list of cached i64 locals (PB bases and TLB bounds).
/// Optional `skip_local` avoids clearing a local that is about to be refilled.
fn emitInvalidateLocals(code: *Writer, locals: []const u32, skip_local: ?u32) !void {
    for (locals) |loc| {
        if (skip_local != null and loc == skip_local.?) continue;
        try code.bytes(&.{ op.i64_const, 0, op.local_set });
        try code.uleb(loc);
    }
}

/// Emit a dead `if (0) { 520 nops }` pad so V8 TurboFan's wire-size heuristic
/// (`--wasm-inlining-max-size=500`) never inlines cold fault/cross-page helpers
/// into hot callers. Stack-neutral and folded away at compile time.
fn emitNoInlinePad(code: *Writer) !void {
    try code.bytes(&.{ op.i32_const, 0, op.@"if", op.void_block });
    var nops: [noinline_pad_nops]u8 = @splat(op.nop);
    try code.bytes(&nops);
    try code.byte(op.end);
}

/// Emit `va` (in local `loc_a`) -> physical address (i64) on stack, for a
/// guaranteed single-page access (size == 1 or naturally aligned or inside a
/// verified page).
fn emitTranslateSinglePage(
    code: *Writer,
    hints: *std.ArrayList(u32),
    decls_len: usize,
    f_fault_wrap: u32,
    loc_a: u32,
    loc_p: u32,
    write: bool,
    inval_locals: []const u32,
) !void {
    // p = pt[(i32.wrap_i64(A) >> 12) << 2]
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.bytes(&.{ op.i32_wrap_i64, op.i32_const });
    try code.sleb(page_shift);
    try code.bytes(&.{ op.i32_shr_u, op.i32_const, 2, op.i32_shl, op.i32_load });
    try code.memarg(2, 1, if (write) pt_write_offset else 0);
    try code.byte(op.local_tee);
    try code.uleb(loc_p);
    // fault if unlikely((p == 0) | (i32.wrap_i64(A >> 32) != 0))
    try code.byte(op.i32_eqz);
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.bytes(&.{ op.i64_const, 32, op.i64_shr_u, op.i32_wrap_i64, op.i32_or });
    try emitIfUnlikely(code, hints, decls_len, op.void_block);
    try emitInvalidateLocals(code, inval_locals, null);
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.bytes(&.{ op.i32_const, @intFromBool(write), op.call });
    try code.uleb(f_fault_wrap);
    try code.byte(op.local_set);
    try code.uleb(loc_p);
    try code.byte(op.end);
    // pa = (i64.extend_i32_u(pfn) << 12) | i64.extend_i32_u(i32.wrap_i64(A) & 0xfff)
    try code.byte(op.local_get);
    try code.uleb(loc_p);
    try code.bytes(&.{ op.i64_extend_i32_u, op.i64_const });
    try code.sleb(page_shift);
    try code.byte(op.i64_shl);
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.bytes(&.{ op.i32_wrap_i64, op.i32_const });
    try code.sleb(page_mask);
    try code.bytes(&.{ op.i32_and, op.i64_extend_i32_u, op.i64_or });
}

/// Emit checked virtual address calculation for an unsigned Wasm memarg `offset`:
/// pops base `va` (i64), adds `offset` (forcing high bits nonzero if either `va`
/// or `offset` is >= 4 GiB so wraparound cannot land in < 4 GiB), stores into `loc_a`.
fn emitVaAddOffset(code: *Writer, loc_a: u32, offset: u64) !void {
    if (offset == 0) {
        try code.byte(op.local_set);
        try code.uleb(loc_a);
        return;
    }
    if (offset >= 0x1_0000_0000) {
        // Unsigned memarg >= 4 GiB is always out of the 4 GiB virtual address space;
        // force bit 32 on so (loc_a >> 32) != 0 traps in kw_uk_mmu_fault().
        try code.byte(op.i64_const);
        try code.sleb(@bitCast(@as(u64, 0x1_0000_0000)));
        try code.bytes(&.{ op.i64_or, op.local_set });
        try code.uleb(loc_a);
        return;
    }
    // Both offset < 4 GiB and base checked:
    // If loc_a < 4 GiB, (loc_a + offset) cannot wrap 64-bit; if >= 4 GiB, bit 32 is set.
    // If loc_a >= 4 GiB, hi_mask != 0 so ((loc_a + offset) | hi_mask) keeps high bits != 0.
    try code.byte(op.local_tee);
    try code.uleb(loc_a);
    try code.byte(op.i64_const);
    try code.sleb(@bitCast(offset));
    try code.byte(op.i64_add);
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.byte(op.i64_const);
    try code.sleb(@bitCast(@as(u64, 0xFFFF_FFFF_0000_0000)));
    try code.bytes(&.{ op.i64_and, op.i64_or, op.local_set });
    try code.uleb(loc_a);
}

/// Emit helper-based scalar load from virtual address in `loc_a` (handles aligned
/// misses, cross-page accesses, and >= 4 GiB faults). Leaves loaded value on stack.
fn emitCrossPageScalarLoad(code: *Writer, h: *const Helpers, opcode: u8, loc_a: u32) !void {
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    switch (opcode) {
        0x2c => { // i32.load8_s
            try code.byte(op.call);
            try code.uleb(h.f_load8_u);
            try code.byte(op.i32_extend8_s);
        },
        0x2d => { // i32.load8_u
            try code.byte(op.call);
            try code.uleb(h.f_load8_u);
        },
        0x30 => { // i64.load8_s
            try code.byte(op.call);
            try code.uleb(h.f_load8_u);
            try code.bytes(&.{ op.i64_extend_i32_u, op.i64_extend8_s });
        },
        0x31 => { // i64.load8_u
            try code.byte(op.call);
            try code.uleb(h.f_load8_u);
            try code.byte(op.i64_extend_i32_u);
        },
        0x2e => { // i32.load16_s
            try code.byte(op.call);
            try code.uleb(h.f_load16_u);
            try code.byte(op.i32_extend16_s);
        },
        0x2f => { // i32.load16_u
            try code.byte(op.call);
            try code.uleb(h.f_load16_u);
        },
        0x32 => { // i64.load16_s
            try code.byte(op.call);
            try code.uleb(h.f_load16_u);
            try code.bytes(&.{ op.i64_extend_i32_u, op.i64_extend16_s });
        },
        0x33 => { // i64.load16_u
            try code.byte(op.call);
            try code.uleb(h.f_load16_u);
            try code.byte(op.i64_extend_i32_u);
        },
        0x28 => { // i32.load
            try code.byte(op.call);
            try code.uleb(h.f_load32);
        },
        0x2a => { // f32.load
            try code.byte(op.call);
            try code.uleb(h.f_load32);
            try code.byte(op.f32_reinterpret_i32);
        },
        0x34 => { // i64.load32_s
            try code.byte(op.call);
            try code.uleb(h.f_load32);
            try code.bytes(&.{ op.i64_extend_i32_u, op.i64_extend32_s });
        },
        0x35 => { // i64.load32_u
            try code.byte(op.call);
            try code.uleb(h.f_load32);
            try code.byte(op.i64_extend_i32_u);
        },
        0x29 => { // i64.load
            try code.byte(op.call);
            try code.uleb(h.f_load64);
        },
        0x2b => { // f64.load
            try code.byte(op.call);
            try code.uleb(h.f_load64);
            try code.byte(op.f64_reinterpret_i64);
        },
        else => return error.UnknownWasmInstruction,
    }
}

/// Emit helper-based scalar store of value in `loc_val` to virtual address in `loc_a`.
fn emitCrossPageScalarStore(code: *Writer, h: *const Helpers, opcode: u8, loc_a: u32, loc_val: u32) !void {
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.byte(op.local_get);
    try code.uleb(loc_val);
    switch (opcode) {
        0x3a => { // i32.store8
            try code.byte(op.call);
            try code.uleb(h.f_store8);
        },
        0x3c => { // i64.store8
            try code.bytes(&.{ op.i32_wrap_i64, op.call });
            try code.uleb(h.f_store8);
        },
        0x3b => { // i32.store16
            try code.byte(op.call);
            try code.uleb(h.f_store16);
        },
        0x3d => { // i64.store16
            try code.bytes(&.{ op.i32_wrap_i64, op.call });
            try code.uleb(h.f_store16);
        },
        0x36 => { // i32.store
            try code.byte(op.call);
            try code.uleb(h.f_store32);
        },
        0x38 => { // f32.store
            try code.bytes(&.{ op.i32_reinterpret_f32, op.call });
            try code.uleb(h.f_store32);
        },
        0x3e => { // i64.store32
            try code.bytes(&.{ op.i32_wrap_i64, op.call });
            try code.uleb(h.f_store32);
        },
        0x37 => { // i64.store
            try code.byte(op.call);
            try code.uleb(h.f_store64);
        },
        0x39 => { // f64.store
            try code.bytes(&.{ op.i64_reinterpret_f64, op.call });
            try code.uleb(h.f_store64);
        },
        else => return error.UnknownWasmInstruction,
    }
}

/// Emit cross-page SIMD load (subop 0..10, 92, 93) from `loc_a`. Leaves v128 on stack.
fn emitCrossPageSimdLoad(code: *Writer, h: *const Helpers, subop: u32, loc_a: u32) !void {
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    switch (subop) {
        0 => { // v128.load
            try code.byte(op.call);
            try code.uleb(h.f_load128);
        },
        1...6 => { // v128.load8x8_s/u, 16x4_s/u, 32x2_s/u: load 64 bits -> i64x2.splat -> widen_low
            try code.byte(op.call);
            try code.uleb(h.f_load64);
            // Put 64-bit value in low 64 bits of v128 via i64x2.splat (0xfd 18)
            try code.byte(0xfd);
            try code.uleb(18);
            // Widen low half:
            // 1: 8x8_s -> i16x8.extend_low_i8x16_s (0xfd 135)
            // 2: 8x8_u -> i16x8.extend_low_i8x16_u (0xfd 137)
            // 3: 16x4_s -> i32x4.extend_low_i16x8_s (0xfd 167)
            // 4: 16x4_u -> i32x4.extend_low_i16x8_u (0xfd 169)
            // 5: 32x2_s -> i64x2.extend_low_i32x4_s (0xfd 199)
            // 6: 32x2_u -> i64x2.extend_low_i32x4_u (0xfd 201)
            const widen: u32 = switch (subop) {
                1 => 135,
                2 => 137,
                3 => 167,
                4 => 169,
                5 => 199,
                6 => 201,
                else => unreachable,
            };
            try code.byte(0xfd);
            try code.uleb(widen);
        },
        8 => { // v128.load16_splat
            try code.byte(op.call);
            try code.uleb(h.f_load16_u);
            try code.byte(0xfd);
            try code.uleb(16); // i16x8.splat
        },
        9 => { // v128.load32_splat
            try code.byte(op.call);
            try code.uleb(h.f_load32);
            try code.byte(0xfd);
            try code.uleb(17); // i32x4.splat
        },
        10 => { // v128.load64_splat
            try code.byte(op.call);
            try code.uleb(h.f_load64);
            try code.byte(0xfd);
            try code.uleb(18); // i64x2.splat
        },
        92 => { // v128.load32_zero
            try code.byte(op.call);
            try code.uleb(h.f_load32);
            // v128.const 0; i32x4.replace_lane 0 (wait: order is (v128, i32)!)
            // Use i32 -> i64_u -> replace_lane on zero vec: we need v128 on stack first, so use shift or local?
            // Simpler: i32 -> i64.extend_i32_u -> i64x2.splat -> shuffle [0..7, 16..23] with zero!
            try code.byte(op.i64_extend_i32_u);
            try code.byte(0xfd);
            try code.uleb(18); // i64x2.splat
            try code.bytes(&.{ 0xfd, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }); // v128.const 0
            try code.bytes(&.{ 0xfd, 13, 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 }); // i8x16.shuffle
        },
        93 => { // v128.load64_zero
            try code.byte(op.call);
            try code.uleb(h.f_load64);
            try code.byte(0xfd);
            try code.uleb(18); // i64x2.splat
            try code.bytes(&.{ 0xfd, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            try code.bytes(&.{ 0xfd, 13, 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
        },
        else => return error.UnknownWasmInstruction,
    }
}

fn scalarLoadResultType(opcode: u8) u8 {
    return switch (opcode) {
        0x28, 0x2c, 0x2d, 0x2e, 0x2f => op.val_i32,
        0x29, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => op.val_i64,
        0x2a => op.val_f32,
        0x2b => op.val_f64,
        else => op.val_i32,
    };
}

/// Emit a complete single scalar load/store using a single combined fast-path
/// branch (combining `pfn == 0`, `va >= 4 GiB`, and cross-page checks into one
/// `if (unlikely)` with a compact non-inlineable cold helper call).
/// When `static_page_off` is non-null, `va = __memory_base + K` is statically
/// proven `< 4 GiB` and single-page at offset `K & 0xfff`, eliding both the
/// upper-32-bit check and the cross-page check!
fn emitSingleScalarOp(
    code: *Writer,
    hints: *std.ArrayList(u32),
    decls_len: usize,
    h: *const Helpers,
    item: ParsedOp,
    loc_a: u32,
    loc_base: u32,
    loc_p: u32,
    loc_va32: u32,
    loc_off: u32,
    val_locs: [5]u32,
    inval_locals: []const u32,
    static_page_off: ?u32,
    compact: bool,
    stats: *Stats,
) !void {
    const is_store = item.opcode >= 0x36;
    const size = scalarAccessSize(item.opcode);
    const loc_val = if (is_store) val_locs[storeValTypeIndex(item.opcode)] else 0;

    // Compact mode (for giant functions like __wasm_apply_data_relocs and huge >24 MiB modules
    // like self-hosted zig/lld): emit a zero-spill 3-byte call (offset == 0) or 5-byte call
    // (`i32.const off; call *_off_fast` for `0 < offset < 4 GiB`) to tiny (~42-76 byte),
    // branch-hinted, TurboFan-inlinable fast-path helpers.
    if (compact) {
        if (item.mem.offset < 0x1_0000_0000) {
            const has_off = item.mem.offset != 0;
            const off_i32: i32 = @bitCast(@as(u32, @intCast(item.mem.offset)));
            if (!is_store) {
                if (has_off) {
                    try code.byte(op.i32_const);
                    try code.sleb(off_i32);
                }
                const fn_idx = switch (item.opcode) {
                    0x2c, 0x2d, 0x30, 0x31 => if (has_off) h.f_load8_u_off_fast else h.f_load8_u_fast,
                    0x2e, 0x2f, 0x32, 0x33 => if (has_off) h.f_load16_u_off_fast else h.f_load16_u_fast,
                    0x28, 0x2a, 0x34, 0x35 => if (has_off) h.f_load32_off_fast else h.f_load32_fast,
                    0x29, 0x2b => if (has_off) h.f_load64_off_fast else h.f_load64_fast,
                    else => return error.UnknownWasmInstruction,
                };
                try code.byte(op.call);
                try code.uleb(fn_idx);
                switch (item.opcode) {
                    0x2c => try code.byte(op.i32_extend8_s),
                    0x2e => try code.byte(op.i32_extend16_s),
                    0x30 => try code.bytes(&.{ op.i64_extend_i32_u, op.i64_extend8_s }),
                    0x31, 0x33, 0x35 => try code.byte(op.i64_extend_i32_u),
                    0x32 => try code.bytes(&.{ op.i64_extend_i32_u, op.i64_extend16_s }),
                    0x34 => try code.bytes(&.{ op.i64_extend_i32_u, op.i64_extend32_s }),
                    0x2a => try code.byte(op.f32_reinterpret_i32),
                    0x2b => try code.byte(op.f64_reinterpret_i64),
                    0x28, 0x29, 0x2d, 0x2f => {},
                    else => unreachable,
                }
                return;
            } else {
                switch (item.opcode) {
                    0x3c, 0x3d, 0x3e => try code.byte(op.i32_wrap_i64),
                    0x38 => try code.byte(op.i32_reinterpret_f32),
                    0x39 => try code.byte(op.i64_reinterpret_f64),
                    0x36, 0x37, 0x3a, 0x3b => {},
                    else => return error.UnknownWasmInstruction,
                }
                if (has_off) {
                    try code.byte(op.i32_const);
                    try code.sleb(off_i32);
                }
                const fn_idx = switch (item.opcode) {
                    0x3a, 0x3c => if (has_off) h.f_store8_off_fast else h.f_store8_fast,
                    0x3b, 0x3d => if (has_off) h.f_store16_off_fast else h.f_store16_fast,
                    0x36, 0x38, 0x3e => if (has_off) h.f_store32_off_fast else h.f_store32_fast,
                    0x37, 0x39 => if (has_off) h.f_store64_off_fast else h.f_store64_fast,
                    else => unreachable,
                };
                try code.byte(op.call);
                try code.uleb(fn_idx);
                return;
            }
        }
        if (is_store) {
            try code.byte(op.local_set);
            try code.uleb(loc_val);
        }
        try emitVaAddOffset(code, loc_a, item.mem.offset);
        if (is_store) {
            try emitCrossPageScalarStore(code, h, item.opcode, loc_a, loc_val);
        } else {
            try emitCrossPageScalarLoad(code, h, item.opcode, loc_a);
        }
        return;
    }

    if (is_store) {
        try code.byte(op.local_set);
        try code.uleb(loc_val);
    }

    const blk_type: u8 = if (is_store) op.void_block else scalarLoadResultType(item.opcode);

    // Sound static fast-path: `va = __memory_base + K` with `0 <= K < 3.5 GiB`,
    // page-aligned `__memory_base <= 256 MiB`, and `(K & 0xfff) + size <= 4096`.
    // Provably `< 4 GiB` and single-page: elides `va >> 32`, `va & 0xfff`, and cross-page checks!
    if (static_page_off) |page_off| {
        stats.static_fast_accesses += 1;
        if (item.mem.offset != 0) {
            try code.byte(op.i64_const);
            try code.sleb(@bitCast(item.mem.offset));
            try code.byte(op.i64_add);
        }
        try code.byte(op.local_tee);
        try code.uleb(loc_a);
        try code.bytes(&.{ op.i32_wrap_i64, op.i32_const });
        try code.sleb(page_shift);
        try code.bytes(&.{ op.i32_shr_u, op.i32_const, 2, op.i32_shl, op.i32_load });
        try code.memarg(2, 1, if (is_store) pt_write_offset else 0);
        try code.byte(op.local_tee);
        try code.uleb(loc_p);
        try code.byte(op.i32_eqz);
        try emitIfUnlikely(code, hints, decls_len, blk_type);
        try emitInvalidateLocals(code, inval_locals, null);
        if (is_store) {
            try emitCrossPageScalarStore(code, h, item.opcode, loc_a, loc_val);
        } else {
            try emitCrossPageScalarLoad(code, h, item.opcode, loc_a);
        }
        try code.byte(op.@"else");
        try code.byte(op.local_get);
        try code.uleb(loc_p);
        try code.bytes(&.{ op.i64_extend_i32_u, op.i64_const });
        try code.sleb(page_shift);
        try code.byte(op.i64_shl);
        if (is_store) {
            try code.byte(op.local_get);
            try code.uleb(loc_val);
        }
        try code.byte(item.opcode);
        try code.memarg(item.mem.align_log2, 0, page_off);
        try code.byte(op.end);
        return;
    }

    const fast_off = item.mem.offset > 0 and item.mem.offset < 0x1_0000_0000;
    if (fast_off) {
        // Hot-path wrap-safe add: save base in loc_base, loc_a = base + offset,
        // and check ((base | loc_a) >> 32) == 0 (no 10-byte hi_mask on hot path!).
        try code.byte(op.local_tee);
        try code.uleb(loc_base);
        try code.byte(op.i64_const);
        try code.sleb(@bitCast(item.mem.offset));
        try code.bytes(&.{ op.i64_add, op.local_set });
        try code.uleb(loc_a);
    } else {
        try emitVaAddOffset(code, loc_a, item.mem.offset);
    }

    // Non-atomic Wasm alignment is only a hint; any multi-byte access may cross a 4 KiB page.
    const need_cross = size > 1;
    if (need_cross) stats.cross_page_guarded += 1;

    // Single combined branch:
    //   va32 = i32.wrap_i64(A)
    //   p = pt[(va32 >> 12) << 2]
    //   off = va32 & 0xfff
    //   bad = (p == 0) | i32.wrap_i64(((fast_off ? (base | A) : A)) >> 32) | (if need_cross: off > 4096 - size)
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.byte(op.i32_wrap_i64);
    try code.byte(op.local_tee);
    try code.uleb(loc_va32);
    try code.byte(op.i32_const);
    try code.sleb(page_shift);
    try code.bytes(&.{ op.i32_shr_u, op.i32_const, 2, op.i32_shl, op.i32_load });
    try code.memarg(2, 1, if (is_store) pt_write_offset else 0);
    try code.byte(op.local_tee);
    try code.uleb(loc_p);
    try code.byte(op.i32_eqz);
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    if (fast_off) {
        try code.byte(op.local_get);
        try code.uleb(loc_base);
        try code.byte(op.i64_or);
    }
    try code.bytes(&.{ op.i64_const, 32, op.i64_shr_u, op.i32_wrap_i64, op.i32_or });
    if (need_cross) {
        try code.byte(op.local_get);
        try code.uleb(loc_va32);
        try code.byte(op.i32_const);
        try code.sleb(page_mask);
        try code.byte(op.i32_and);
        try code.byte(op.local_tee);
        try code.uleb(loc_off);
        // (off + (size - 1)) >> 12 != 0  <=>  off + size > 4096 (avoids cmp+setal+movzxb!)
        try code.byte(op.i32_const);
        try code.sleb(size - 1);
        try code.bytes(&.{ op.i32_add, op.i32_const });
        try code.sleb(page_shift);
        try code.bytes(&.{ op.i32_shr_u, op.i32_or });
    }
    try emitIfUnlikely(code, hints, decls_len, blk_type);
    try emitInvalidateLocals(code, inval_locals, null);
    if (fast_off) {
        // Preserve high bits of base if (base + offset) wrapped 64-bit into < 4 GiB.
        try code.byte(op.local_get);
        try code.uleb(loc_a);
        try code.byte(op.local_get);
        try code.uleb(loc_base);
        try code.byte(op.i64_const);
        try code.sleb(@bitCast(@as(u64, 0xFFFF_FFFF_0000_0000)));
        try code.bytes(&.{ op.i64_and, op.i64_or, op.local_set });
        try code.uleb(loc_a);
    }
    if (is_store) {
        try emitCrossPageScalarStore(code, h, item.opcode, loc_a, loc_val);
    } else {
        try emitCrossPageScalarLoad(code, h, item.opcode, loc_a);
    }
    try code.byte(op.@"else");
    try code.byte(op.local_get);
    try code.uleb(loc_p);
    try code.bytes(&.{ op.i64_extend_i32_u, op.i64_const });
    try code.sleb(page_shift);
    try code.byte(op.i64_shl);
    if (need_cross) {
        try code.byte(op.local_get);
        try code.uleb(loc_off);
    } else {
        try code.byte(op.local_get);
        try code.uleb(loc_va32);
        try code.byte(op.i32_const);
        try code.sleb(page_mask);
        try code.byte(op.i32_and);
    }
    try code.bytes(&.{ op.i64_extend_i32_u, op.i64_or });
    if (is_store) {
        try code.byte(op.local_get);
        try code.uleb(loc_val);
    }
    try code.byte(item.opcode);
    try code.memarg(item.mem.align_log2, 0, 0);
    try code.byte(op.end);
}

/// Emit a complete single SIMD load/store (0xfd 0..11, 84..93) with single combined branch.
fn emitSingleSimdOp(
    code: *Writer,
    hints: *std.ArrayList(u32),
    decls_len: usize,
    h: *const Helpers,
    item: ParsedOp,
    loc_a: u32,
    loc_p: u32,
    loc_va32: u32,
    loc_off: u32,
    loc_v128: u32,
    inval_locals: []const u32,
    stats: *Stats,
) !void {
    const k = item.subop;
    const is_store = isSimdStore(k);
    const is_lane = k >= 84 and k <= 91;
    const size = simdAccessSize(k);
    const need_cross = size > 1;
    if (need_cross) stats.cross_page_guarded += 1;

    if (is_store or is_lane) {
        try code.byte(op.local_set);
        try code.uleb(loc_v128);
    }
    try emitVaAddOffset(code, loc_a, item.mem.offset);

    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.byte(op.i32_wrap_i64);
    try code.byte(op.local_tee);
    try code.uleb(loc_va32);
    try code.byte(op.i32_const);
    try code.sleb(page_shift);
    try code.bytes(&.{ op.i32_shr_u, op.i32_const, 2, op.i32_shl, op.i32_load });
    try code.memarg(2, 1, if (is_store) pt_write_offset else 0);
    try code.byte(op.local_tee);
    try code.uleb(loc_p);
    try code.byte(op.i32_eqz);
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.bytes(&.{ op.i64_const, 32, op.i64_shr_u, op.i32_wrap_i64, op.i32_or });
    if (need_cross) {
        try code.byte(op.local_get);
        try code.uleb(loc_va32);
        try code.byte(op.i32_const);
        try code.sleb(page_mask);
        try code.byte(op.i32_and);
        try code.byte(op.local_tee);
        try code.uleb(loc_off);
        // (off + (size - 1)) >> 12 != 0  <=>  off + size > 4096 (avoids cmp+setal+movzxb!)
        try code.byte(op.i32_const);
        try code.sleb(size - 1);
        try code.bytes(&.{ op.i32_add, op.i32_const });
        try code.sleb(page_shift);
        try code.bytes(&.{ op.i32_shr_u, op.i32_or });
    }
    const blk_type: u8 = if (is_store) op.void_block else op.val_v128;
    try emitIfUnlikely(code, hints, decls_len, blk_type);
    try emitInvalidateLocals(code, inval_locals, null);
    if (!need_cross) {
        // size == 1 (v128.load8_splat, load8_lane, store8_lane): call xlate helper then op
        try code.byte(op.local_get);
        try code.uleb(loc_a);
        try code.byte(op.call);
        try code.uleb(if (is_store) h.f_xlate_w else h.f_xlate_r);
        if (is_store or is_lane) {
            try code.byte(op.local_get);
            try code.uleb(loc_v128);
        }
        try code.byte(0xfd);
        try code.uleb(k);
        try code.memarg(item.mem.align_log2, 0, 0);
        if (is_lane) try code.byte(item.lane);
    } else if (k == 11) { // v128.store
        try code.byte(op.local_get);
        try code.uleb(loc_a);
        try code.byte(op.local_get);
        try code.uleb(loc_v128);
        try code.byte(op.call);
        try code.uleb(h.f_store128);
    } else if (k >= 84 and k <= 87) { // v128.load{16,32,64}_lane
        try code.byte(op.local_get);
        try code.uleb(loc_v128);
        try code.byte(op.local_get);
        try code.uleb(loc_a);
        switch (k) {
            85 => {
                try code.byte(op.call);
                try code.uleb(h.f_load16_u);
                try code.byte(0xfd);
                try code.uleb(26); // i16x8.replace_lane
            },
            86 => {
                try code.byte(op.call);
                try code.uleb(h.f_load32);
                try code.byte(0xfd);
                try code.uleb(28); // i32x4.replace_lane
            },
            87 => {
                try code.byte(op.call);
                try code.uleb(h.f_load64);
                try code.byte(0xfd);
                try code.uleb(30); // i64x2.replace_lane
            },
            else => unreachable,
        }
        try code.byte(item.lane);
    } else if (k >= 88 and k <= 91) { // v128.store{16,32,64}_lane
        try code.byte(op.local_get);
        try code.uleb(loc_a);
        try code.byte(op.local_get);
        try code.uleb(loc_v128);
        switch (k) {
            89 => {
                try code.byte(0xfd);
                try code.uleb(25); // i16x8.extract_lane_u
                try code.byte(item.lane);
                try code.byte(op.call);
                try code.uleb(h.f_store16);
            },
            90 => {
                try code.byte(0xfd);
                try code.uleb(27); // i32x4.extract_lane
                try code.byte(item.lane);
                try code.byte(op.call);
                try code.uleb(h.f_store32);
            },
            91 => {
                try code.byte(0xfd);
                try code.uleb(29); // i64x2.extract_lane
                try code.byte(item.lane);
                try code.byte(op.call);
                try code.uleb(h.f_store64);
            },
            else => unreachable,
        }
    } else {
        try emitCrossPageSimdLoad(code, h, k, loc_a);
    }
    try code.byte(op.@"else");
    try code.byte(op.local_get);
    try code.uleb(loc_p);
    try code.bytes(&.{ op.i64_extend_i32_u, op.i64_const });
    try code.sleb(page_shift);
    try code.byte(op.i64_shl);
    if (need_cross) {
        try code.byte(op.local_get);
        try code.uleb(loc_off);
    } else {
        try code.byte(op.local_get);
        try code.uleb(loc_va32);
        try code.byte(op.i32_const);
        try code.sleb(page_mask);
        try code.byte(op.i32_and);
    }
    try code.bytes(&.{ op.i64_extend_i32_u, op.i64_or });
    if (is_store or is_lane) {
        try code.byte(op.local_get);
        try code.uleb(loc_v128);
    }
    try code.byte(0xfd);
    try code.uleb(k);
    try code.memarg(item.mem.align_log2, 0, 0);
    if (is_lane) try code.byte(item.lane);
    try code.byte(op.end);
}

// ---------------------------------------------------------------------------
// Group analysis (affine base tracking, static/stack fast paths, and
// preempt-safe loop hoisting)
// ---------------------------------------------------------------------------

const BaseExpr = struct {
    local: u32,
    offset: i64,
    ok: bool = true,
    from_sp: bool = false,
};

const Group = struct {
    base_local: u32,
    write: bool,
    lo: i64,
    hi: i64,
    count: u32 = 1,
    hoisted: bool = false,
    pb_local: u32 = 0,
    last_use_idx: usize = 0,
    last_site_idx: usize = 0,
};

const SiteKind = enum {
    single,
    group_first,
    group_next,
};

const SitePlan = struct {
    kind: SiteKind,
    group_idx: u32 = 0,
    offset: i64 = 0,
    static_page_off: ?u32 = null,
};

fn isBinarySimple(c: u8) bool {
    return (c >= 0x46 and c <= 0x4f) or (c >= 0x51 and c <= 0x66) or
        (c >= 0x6a and c <= 0x78) or (c >= 0x7c and c <= 0x8a) or
        (c >= 0x92 and c <= 0x98) or (c >= 0xa0 and c <= 0xa6);
}

fn isUnarySimple(c: u8) bool {
    return c == 0x45 or c == 0x50 or (c >= 0x67 and c <= 0x69) or
        (c >= 0x79 and c <= 0x7b) or (c >= 0x8b and c <= 0x91) or
        (c >= 0x99 and c <= 0x9f) or (c >= 0xa7 and c <= 0xc4) or
        c == 0xd1;
}

fn isGroupableOp(item: ParsedOp) bool {
    if (item.opcode >= 0x28 and item.opcode <= 0x3e) return true;
    if (item.opcode == 0xfd and (item.subop == 0 or item.subop == 11)) return true;
    return false;
}

fn opIsWrite(item: ParsedOp) bool {
    if (item.opcode >= 0x36 and item.opcode <= 0x3e) return true;
    if (item.opcode == 0xfd and item.subop == 11) return true;
    return false;
}

/// True if `item` may write to guest linear memory.
fn opMayWriteMemory(item: ParsedOp) bool {
    if (item.opcode >= 0x36 and item.opcode <= 0x3e) return true;
    if (item.opcode == 0xfd and isSimdStore(item.subop)) return true;
    if (item.opcode == 0xfc and (item.subop == 8 or item.subop == 10 or item.subop == 11)) return true;
    if (item.opcode == 0xfe and isAtomicStoreOrRmw(item.subop)) return true;
    return false;
}

fn opSize(item: ParsedOp) u32 {
    if (item.opcode >= 0x28 and item.opcode <= 0x3e) return scalarAccessSize(item.opcode);
    if (item.opcode == 0xfd) return simdAccessSize(item.subop);
    return 0;
}

/// Live cached translation handles (group indices) at a program point.
const LiveCaches = struct {
    group_idxs: []const u32 = &.{},
};

const FuncPlan = struct {
    sites: []?SitePlan,
    groups: []Group,
    before_loop_groups: std.AutoHashMapUnmanaged(usize, std.ArrayList(u32)) = .empty,
    /// `if` indices belonging to `wasm_pic`'s 1-in-4096 `kw_uk_preempt` poll (hint unlikely).
    poll_ifs: []bool,
    /// Live caches to zero on cold fault (at memory op) or right after `kw_uk_preempt` / impure call / catch / try_table exit.
    inval_at: []LiveCaches,
    /// Live caches to conditionally zero via `$g_mmu_epoch != $saved_epoch` right after a direct/indirect call.
    epoch_check_after: []LiveCaches,
    has_epoch_checks: bool = false,
};

fn collectLiveCaches(
    arena: std.mem.Allocator,
    avail: anytype,
    fstk_snaps: anytype,
) !LiveCaches {
    var g_list: std.ArrayList(u32) = .empty;
    var g_seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var ait = avail.valueIterator();
    while (ait.next()) |gp| {
        const gop = try g_seen.getOrPut(arena, gp.*);
        if (!gop.found_existing) try g_list.append(arena, gp.*);
    }
    for (fstk_snaps) |*fr| {
        if (fr.kill_all) continue;
        var sit = fr.snap.iterator();
        while (sit.next()) |e| {
            if (fr.dead_locals.contains(e.key_ptr.local)) continue;
            const gop = try g_seen.getOrPut(arena, e.value_ptr.*);
            if (!gop.found_existing) try g_list.append(arena, e.value_ptr.*);
        }
    }
    return .{
        .group_idxs = try g_list.toOwnedSlice(arena),
    };
}

fn planFunction(
    arena: std.mem.Allocator,
    ops: []const ParsedOp,
    orig_code: []const u8,
    imp_types: []const u32,
    def_types: []const u32,
    all_types: []const FuncType,
    leaf_no_kernel_defs: []const bool,
    f_preempt: ?u32,
    g_memory_base: ?u32,
    g_stack_pointer: ?u32,
    nparams: u32,
) !FuncPlan {
    const n_ops = ops.len;
    const exprs = try arena.alloc(?BaseExpr, n_ops);
    @memset(exprs, null);
    const poll_ifs = try arena.alloc(bool, n_ops);
    @memset(poll_ifs, false);

    // 1. Abstract-interpret value stack to find (base_local + const_offset),
    //    static (__memory_base + const_offset), and dedicated stack-frame locals.
    //    A local is only eligible for stack-frame RW auto-upgrade if it is NOT a
    //    function parameter AND every assignment to it in the function is SP-derived
    //    (so LLVM local reuse for read-only/CoW pointers never triggers a spurious write fault).
    var sp_locals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var non_sp_locals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var sp_has_write: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var vstk: std.ArrayList(?BaseExpr) = .empty;
    for (ops, 0..) |item, idx| {
        const c = item.opcode;
        switch (c) {
            0x20 => try vstk.append(arena, .{
                .local = item.imm_u32,
                .offset = 0,
                .from_sp = false,
            }), // local.get
            0x21 => { // local.set
                const popped = if (vstk.items.len > 0) vstk.pop().? else null;
                if (popped != null and popped.?.from_sp and item.imm_u32 >= nparams and !non_sp_locals.contains(item.imm_u32)) {
                    try sp_locals.put(arena, item.imm_u32, {});
                } else {
                    _ = sp_locals.remove(item.imm_u32);
                    try non_sp_locals.put(arena, item.imm_u32, {});
                }
                for (vstk.items) |*slot| {
                    if (slot.*) |*be| {
                        if (be.local == item.imm_u32) be.ok = false;
                    }
                }
            },
            0x22 => { // local.tee
                if (vstk.items.len > 0) {
                    const popped = vstk.pop().?;
                    var is_sp = false;
                    if (popped != null and popped.?.from_sp and item.imm_u32 >= nparams and !non_sp_locals.contains(item.imm_u32)) {
                        try sp_locals.put(arena, item.imm_u32, {});
                        is_sp = true;
                    } else {
                        _ = sp_locals.remove(item.imm_u32);
                        try non_sp_locals.put(arena, item.imm_u32, {});
                    }
                    for (vstk.items) |*slot| {
                        if (slot.*) |*be| {
                            if (be.local == item.imm_u32) be.ok = false;
                        }
                    }
                    try vstk.append(arena, .{ .local = item.imm_u32, .offset = 0, .ok = true, .from_sp = is_sp });
                } else {
                    _ = sp_locals.remove(item.imm_u32);
                    try non_sp_locals.put(arena, item.imm_u32, {});
                }
            },
            0x23 => { // global.get
                if (g_memory_base != null and item.imm_u32 == g_memory_base.?) {
                    try vstk.append(arena, .{ .local = mem_base_sentinel, .offset = 0, .ok = true });
                } else if (g_stack_pointer != null and item.imm_u32 == g_stack_pointer.?) {
                    try vstk.append(arena, .{ .local = const_sentinel, .offset = 0, .ok = false, .from_sp = true });
                } else {
                    try vstk.append(arena, null);
                }
            },
            0x42 => try vstk.append(arena, .{ .local = const_sentinel, .offset = item.imm_s64 }), // i64.const
            0x7c, 0x7d => { // i64.add / i64.sub
                if (vstk.items.len >= 2) {
                    const b_expr = vstk.pop().?;
                    const a_expr = vstk.pop().?;
                    var res: ?BaseExpr = null;
                    if (a_expr != null and b_expr != null) {
                        const ae = a_expr.?;
                        const be = b_expr.?;
                        if (ae.local == mem_base_sentinel) {
                            // Match mmu-verify.ts: only `mem_base_plus + non_neg_const < max_static_fast_offset`
                            // (with `__memory_base` on the left and non-negative constant on the right).
                            if (c == 0x7c and be.local == const_sentinel and be.offset >= 0) {
                                const sum = @addWithOverflow(ae.offset, be.offset);
                                if (sum[1] == 0 and sum[0] >= 0 and @as(u64, @intCast(sum[0])) < max_static_fast_offset) {
                                    res = .{ .local = mem_base_sentinel, .offset = sum[0], .ok = ae.ok, .from_sp = ae.from_sp };
                                }
                            }
                        } else if (be.local == mem_base_sentinel) {
                            // `const + __memory_base` is not tracked as `mem_base_plus` by mmu-verify.ts.
                            res = null;
                        } else if (ae.local != const_sentinel and be.local == const_sentinel) {
                            const sum = if (c == 0x7c) @addWithOverflow(ae.offset, be.offset) else @subWithOverflow(ae.offset, be.offset);
                            if (sum[1] == 0) res = .{ .local = ae.local, .offset = sum[0], .ok = ae.ok, .from_sp = ae.from_sp };
                        } else if (c == 0x7c and ae.local == const_sentinel and be.local != const_sentinel) {
                            const sum = @addWithOverflow(ae.offset, be.offset);
                            if (sum[1] == 0) res = .{ .local = be.local, .offset = sum[0], .ok = be.ok, .from_sp = be.from_sp };
                        } else if (ae.from_sp and be.local == const_sentinel) {
                            res = .{ .local = const_sentinel, .offset = 0, .ok = false, .from_sp = true };
                        }
                    }
                    try vstk.append(arena, res);
                } else vstk.clearRetainingCapacity();
            },
            0x28...0x35 => { // scalar load
                const top = if (vstk.items.len > 0) vstk.pop().? else null;
                if (top) |be| {
                    if (be.local != const_sentinel and be.ok and (be.offset >= 0 or item.mem.offset == 0)) {
                        if (item.mem.offset <= @as(u64, std.math.maxInt(i64))) {
                            const sum = @addWithOverflow(be.offset, @as(i64, @intCast(item.mem.offset)));
                            if (sum[1] == 0) exprs[idx] = .{ .local = be.local, .offset = sum[0], .ok = true };
                        }
                    }
                }
                try vstk.append(arena, null);
            },
            0x36...0x3e => { // scalar store: stack is [addr, val]
                if (vstk.items.len >= 2) {
                    _ = vstk.pop();
                    const addr_e = vstk.pop().?;
                    if (addr_e) |be| {
                        if (be.local != const_sentinel) {
                            if (sp_locals.contains(be.local)) try sp_has_write.put(arena, be.local, {});
                            if (be.ok and (be.offset >= 0 or item.mem.offset == 0)) {
                                if (item.mem.offset <= @as(u64, std.math.maxInt(i64))) {
                                    const sum = @addWithOverflow(be.offset, @as(i64, @intCast(item.mem.offset)));
                                    if (sum[1] == 0) exprs[idx] = .{ .local = be.local, .offset = sum[0], .ok = true };
                                }
                            }
                        }
                    }
                } else vstk.clearRetainingCapacity();
            },
            0xfd => {
                if (item.subop == 0) { // v128.load
                    const top = if (vstk.items.len > 0) vstk.pop().? else null;
                    if (top) |be| {
                        if (be.local != const_sentinel and be.ok and (be.offset >= 0 or item.mem.offset == 0)) {
                            if (item.mem.offset <= @as(u64, std.math.maxInt(i64))) {
                                const sum = @addWithOverflow(be.offset, @as(i64, @intCast(item.mem.offset)));
                                if (sum[1] == 0) exprs[idx] = .{ .local = be.local, .offset = sum[0], .ok = true };
                            }
                        }
                    }
                    try vstk.append(arena, null);
                } else if (item.subop == 11) { // v128.store
                    if (vstk.items.len >= 2) {
                        _ = vstk.pop();
                        const addr_e = vstk.pop().?;
                        if (addr_e) |be| {
                            if (be.local != const_sentinel) {
                                if (sp_locals.contains(be.local)) try sp_has_write.put(arena, be.local, {});
                                if (be.ok and (be.offset >= 0 or item.mem.offset == 0)) {
                                    if (item.mem.offset <= @as(u64, std.math.maxInt(i64))) {
                                        const sum = @addWithOverflow(be.offset, @as(i64, @intCast(item.mem.offset)));
                                        if (sum[1] == 0) exprs[idx] = .{ .local = be.local, .offset = sum[0], .ok = true };
                                    }
                                }
                            }
                        }
                    } else vstk.clearRetainingCapacity();
                } else {
                    vstk.clearRetainingCapacity();
                }
            },
            0x41, 0x43, 0x44, 0xd0, 0xd2, 0x3f => try vstk.append(arena, null),
            0x1a, 0x24 => {
                if (vstk.items.len > 0) _ = vstk.pop();
            },
            0x1b, 0x1c => {
                if (vstk.items.len >= 3) {
                    _ = vstk.pop();
                    _ = vstk.pop();
                    _ = vstk.pop();
                    try vstk.append(arena, null);
                } else vstk.clearRetainingCapacity();
            },
            0x10 => {
                const fidx = item.imm_u32;
                const tidx = if (fidx < imp_types.len) imp_types[fidx] else def_types[fidx - imp_types.len];
                const ft = all_types[tidx];
                if (vstk.items.len >= ft.params.len) {
                    vstk.items.len -= ft.params.len;
                    for (0..ft.results.len) |_| try vstk.append(arena, null);
                } else vstk.clearRetainingCapacity();
            },
            0x11 => {
                const ft = all_types[item.imm_u32];
                if (vstk.items.len >= ft.params.len + 1) {
                    vstk.items.len -= ft.params.len + 1;
                    for (0..ft.results.len) |_| try vstk.append(arena, null);
                } else vstk.clearRetainingCapacity();
            },
            else => {
                if (isBinarySimple(c)) {
                    if (vstk.items.len >= 2) {
                        _ = vstk.pop();
                        _ = vstk.pop();
                        try vstk.append(arena, null);
                    } else vstk.clearRetainingCapacity();
                } else if (isUnarySimple(c)) {
                    if (vstk.items.len >= 1) {
                        vstk.items[vstk.items.len - 1] = null;
                    }
                } else if (c != 0x01) {
                    vstk.clearRetainingCapacity();
                }
            },
        }
    }

    // Detect wasm_pic's 1-in-4096 poll `if`: `if void; call f_preempt; [drop]; end`
    if (f_preempt) |fp| {
        for (ops, 0..) |item, idx| {
            if (item.opcode != op.@"if") continue;
            if (idx + 2 < n_ops and ops[idx + 1].opcode == op.call and ops[idx + 1].imm_u32 == fp) {
                if (ops[idx + 2].opcode == op.end) {
                    poll_ifs[idx] = true;
                } else if (idx + 3 < n_ops and ops[idx + 2].opcode == op.drop and ops[idx + 3].opcode == op.end) {
                    poll_ifs[idx] = true;
                }
            }
        }
    }

    // 2. Summarize each loop's sets, hard-impure calls, and invariant base spans.
    const LoopKey = struct { local: u32, write: bool };
    const Span = struct { lo: i64, hi: i64, count: u32 = 1 };
    const LoopInfo = struct {
        end_idx: usize = 0,
        has_hard_impure: bool = false,
        sets: std.AutoHashMapUnmanaged(u32, void) = .empty,
        acc: std.AutoHashMapUnmanaged(LoopKey, Span) = .empty,
    };
    var loop_map: std.AutoHashMapUnmanaged(usize, LoopInfo) = .empty;
    var active_loops: std.ArrayList(usize) = .empty;
    var blk_loop_idx: std.ArrayList(?usize) = .empty;
    const outermost_loop_end = try arena.alloc(usize, n_ops);
    @memset(outermost_loop_end, 0);

    // First mini-pass: record sets, hard-impure calls, and try_table-to-loop targets.
    for (ops, 0..) |item, idx| {
        const c = item.opcode;
        if (c == 0x02 or c == 0x03 or c == 0x04 or c == 0x06 or c == 0x1f) {
            if (c == 0x1f) {
                var tr: Reader = .{ .buf = orig_code[item.start + 1 .. item.end] };
                try tr.skipLeb(); // blocktype
                const nc = try tr.uleb(usize);
                for (0..nc) |_| {
                    const kind = try tr.byte();
                    if (kind < 2) try tr.skipLeb(); // tagidx
                    const depth = try tr.uleb(usize);
                    if (depth < blk_loop_idx.items.len) {
                        if (blk_loop_idx.items[blk_loop_idx.items.len - 1 - depth]) |target_lidx| {
                            loop_map.getPtr(target_lidx).?.has_hard_impure = true;
                        }
                    }
                }
            }
            try blk_loop_idx.append(arena, if (c == 0x03) idx else null);
            if (c == 0x03) {
                try loop_map.put(arena, idx, .{});
                try active_loops.append(arena, idx);
            }
        } else if (c == 0x0b or c == 0x18) {
            if (blk_loop_idx.items.len > 0) {
                if (blk_loop_idx.pop().?) |lidx| {
                    loop_map.getPtr(lidx).?.end_idx = idx;
                    _ = active_loops.pop();
                }
            }
        } else if (c == 0x21 or c == 0x22) {
            for (active_loops.items) |lidx| {
                try loop_map.getPtr(lidx).?.sets.put(arena, item.imm_u32, {});
            }
        } else if (c == 0x10 or c == 0x12) {
            // Non-preempt imported calls (syscalls!) mark loop hard-impure.
            const is_preempt = f_preempt != null and item.imm_u32 == f_preempt.?;
            if (item.imm_u32 < imp_types.len and !is_preempt) {
                for (active_loops.items) |lidx| loop_map.getPtr(lidx).?.has_hard_impure = true;
            }
        }
    }

    // Second mini-pass: populate invariant `acc` spans and `outermost_loop_end` per loop.
    active_loops.clearRetainingCapacity();
    blk_loop_idx.clearRetainingCapacity();
    for (ops, 0..) |item, idx| {
        const c = item.opcode;
        if (active_loops.items.len > 0) {
            outermost_loop_end[idx] = loop_map.get(active_loops.items[0]).?.end_idx;
        }
        if (c == 0x02 or c == 0x03 or c == 0x04 or c == 0x06 or c == 0x1f) {
            try blk_loop_idx.append(arena, if (c == 0x03) idx else null);
            if (c == 0x03) try active_loops.append(arena, idx);
        } else if (c == 0x0b or c == 0x18) {
            if (blk_loop_idx.items.len > 0) {
                if (blk_loop_idx.pop().? != null) _ = active_loops.pop();
            }
        } else if (isGroupableOp(item)) {
            const w = opIsWrite(item);
            const sz: u32 = opSize(item);
            if (exprs[idx]) |be| {
                const end_ov = @addWithOverflow(be.offset, @as(i64, @intCast(sz)));
                if (end_ov[1] == 0) {
                    const end_off = end_ov[0];
                    for (active_loops.items) |lidx| {
                        const li = loop_map.getPtr(lidx).?;
                        if (!li.sets.contains(be.local)) {
                            const gop = try li.acc.getOrPut(arena, .{ .local = be.local, .write = w });
                            if (!gop.found_existing) {
                                gop.value_ptr.* = .{ .lo = be.offset, .hi = end_off, .count = 1 };
                            } else {
                                gop.value_ptr.lo = @min(gop.value_ptr.lo, be.offset);
                                gop.value_ptr.hi = @max(gop.value_ptr.hi, end_off);
                                gop.value_ptr.count += 1;
                            }
                        }
                    }
                }
            }
        }
    }

    // 3. Forward flow-sensitive grouping, loop hoisting, and exact live-cache / epoch-check tracking.
    const sites = try arena.alloc(?SitePlan, n_ops);
    @memset(sites, null);
    const inval_at = try arena.alloc(LiveCaches, n_ops);
    @memset(inval_at, .{});
    const epoch_check_after = try arena.alloc(LiveCaches, n_ops);
    @memset(epoch_check_after, .{});

    var groups: std.ArrayList(Group) = .empty;
    var before_loop_groups: std.AutoHashMapUnmanaged(usize, std.ArrayList(u32)) = .empty;
    var has_epoch_checks = false;

    const AvailKey = struct { local: u32, write: bool };
    const Frame = struct {
        snap: std.AutoHashMapUnmanaged(AvailKey, u32) = .empty,
        dead_locals: std.AutoHashMapUnmanaged(u32, void) = .empty,
        kill_all: bool = false,
        is_catch_target: bool = false,
    };
    var avail: std.AutoHashMapUnmanaged(AvailKey, u32) = .empty;
    var fstk: std.ArrayList(Frame) = .empty;

    for (ops, 0..) |item, idx| {
        const c = item.opcode;
        if (isGroupableOp(item)) {
            const w = opIsWrite(item);
            const sz: u32 = opSize(item);
            inval_at[idx] = try collectLiveCaches(arena, &avail, fstk.items);

            // Check if statically provable `__memory_base + K` single-page offset
            var static_off: ?u32 = null;
            if (exprs[idx]) |be| {
                if (be.local == mem_base_sentinel and be.offset >= 0 and
                    @as(u64, @intCast(be.offset)) < max_static_fast_offset and
                    ((@as(u64, @intCast(be.offset)) & page_mask) + sz) <= page_size)
                {
                    static_off = @intCast(@as(u64, @intCast(be.offset)) & page_mask);
                }
            }

            if (exprs[idx]) |be| {
                const end_ov = @addWithOverflow(be.offset, @as(i64, @intCast(sz)));
                if (end_ov[1] != 0) {
                    sites[idx] = .{ .kind = .single, .static_page_off = static_off };
                } else {
                    const end_off = end_ov[0];
                    // Dedicated stack-frame locals (never reassigned to non-SP values) that are written
                    // auto-upgrade to RW so a single PB_sp serves both loads and stores without splitting groups.
                    const eff_w = w or (sp_locals.contains(be.local) and !non_sp_locals.contains(be.local) and sp_has_write.contains(be.local));
                    const existing_idx: ?u32 = avail.get(.{ .local = be.local, .write = w }) orelse
                        (if (!w) avail.get(.{ .local = be.local, .write = true }) else null);
                    var joined = false;
                    if (existing_idx) |gidx| {
                        const g = &groups.items[gidx];
                        const nlo = @min(g.lo, be.offset);
                        const nhi = @max(g.hi, end_off);
                        const span_ov = @subWithOverflow(nhi, nlo);
                        const fits = span_ov[1] == 0 and span_ov[0] > 0 and span_ov[0] <= max_group_span and (!g.hoisted or (be.offset >= g.lo and end_off <= g.hi));
                        if (fits) {
                            if (!g.hoisted) {
                                g.lo = nlo;
                                g.hi = nhi;
                            }
                            g.count += 1;
                            g.last_use_idx = @max(g.last_use_idx, @max(idx, outermost_loop_end[idx]));
                            g.last_site_idx = idx;
                            sites[idx] = .{ .kind = .group_next, .group_idx = gidx, .offset = be.offset, .static_page_off = static_off };
                            joined = true;
                        }
                    }
                    if (!joined) {
                        if (avail.count() < max_live_pbs) {
                            const gidx: u32 = @intCast(groups.items.len);
                            try groups.append(arena, .{
                                .base_local = be.local,
                                .write = eff_w,
                                .lo = be.offset,
                                .hi = end_off,
                                .count = 1,
                                .hoisted = false,
                                .last_use_idx = @max(idx, outermost_loop_end[idx]),
                            });
                            try avail.put(arena, .{ .local = be.local, .write = eff_w }, gidx);
                            sites[idx] = .{ .kind = .group_first, .group_idx = gidx, .offset = be.offset, .static_page_off = static_off };
                        } else {
                            sites[idx] = .{ .kind = .single, .static_page_off = static_off };
                        }
                    }
                }
            } else {
                sites[idx] = .{ .kind = .single };
            }
        } else if ((c == 0xfd and isSimdMemOp(item.subop)) or
            (c == 0xfc and (item.subop == 8 or item.subop == 10 or item.subop == 11)) or
            (c == 0xfe and item.subop != 0x03))
        {
            // Non-groupable SIMD / bulk / atomic ops may fault into the kernel -> record live caches!
            inval_at[idx] = try collectLiveCaches(arena, &avail, fstk.items);
        } else if (c == 0x21 or c == 0x22) {
            _ = avail.remove(.{ .local = item.imm_u32, .write = false });
            _ = avail.remove(.{ .local = item.imm_u32, .write = true });
            for (fstk.items) |*fr| try fr.dead_locals.put(arena, item.imm_u32, {});
        } else if (c == 0x10 or c == 0x11 or c == 0x12 or c == 0x13) {
            const is_direct = c == 0x10 or c == 0x12;
            const is_preempt = is_direct and f_preempt != null and item.imm_u32 == f_preempt.?;
            const is_leaf_no_kernel = is_direct and item.imm_u32 >= imp_types.len and leaf_no_kernel_defs[item.imm_u32 - imp_types.len];
            if (is_leaf_no_kernel) {
                // Pure arithmetic/local leaf: cannot enter kernel or change pt. Keep all caches!
            } else if (is_preempt) {
                // kw_uk_preempt runs 1-in-4096 inside `if (unlikely)`: invalidate live caches right after!
                inval_at[idx] = try collectLiveCaches(arena, &avail, fstk.items);
            } else if (is_direct and item.imm_u32 < imp_types.len) {
                // Non-preempt imported syscall: unconditionally invalidates all caches.
                inval_at[idx] = try collectLiveCaches(arena, &avail, fstk.items);
                avail.clearRetainingCapacity();
                for (fstk.items) |*fr| fr.kill_all = true;
            } else if (c == 0x10 or c == 0x11) {
                // Defined direct call or call_indirect: preserve live caches across call with 1 epoch check!
                const live = try collectLiveCaches(arena, &avail, fstk.items);
                if (live.group_idxs.len > 0) {
                    epoch_check_after[idx] = live;
                    has_epoch_checks = true;
                }
            }
        } else if (c == 0x02 or c == 0x03 or c == 0x04 or c == 0x06 or c == 0x1f) {
            // If try_table (0x1f), parse its catch target depths and mark those enclosing frames as catch targets
            // so exceptions (siglongjmp / C++ throw) invalidate cached translations on target block exit!
            if (c == 0x1f) {
                var tr: Reader = .{ .buf = orig_code[item.start + 1 .. item.end] };
                try tr.skipLeb(); // blocktype
                const nc = try tr.uleb(usize);
                for (0..nc) |_| {
                    const kind = try tr.byte();
                    if (kind < 2) try tr.skipLeb(); // tagidx
                    const depth = try tr.uleb(usize);
                    if (depth < fstk.items.len) {
                        const target_fr = &fstk.items[fstk.items.len - 1 - depth];
                        target_fr.kill_all = true;
                        target_fr.is_catch_target = true;
                    }
                }
            }
            if (c == 0x03) {
                const li = loop_map.get(idx).?;
                if (li.has_hard_impure) {
                    avail.clearRetainingCapacity();
                    for (fstk.items) |*fr| fr.kill_all = true;
                } else {
                    // Kill any local modified inside the loop.
                    var sit = li.sets.keyIterator();
                    while (sit.next()) |loc_ptr| {
                        _ = avail.remove(.{ .local = loc_ptr.*, .write = false });
                        _ = avail.remove(.{ .local = loc_ptr.*, .write = true });
                        for (fstk.items) |*fr| try fr.dead_locals.put(arena, loc_ptr.*, {});
                    }
                    // Hoist up to `max_hoisted_per_loop` hottest invariant base pointers
                    // (prioritized by access count so we don't blow x86-64 register pressure!).
                    const HoistCand = struct { key: LoopKey, span: Span };
                    var hcands: std.ArrayList(HoistCand) = .empty;
                    var ait = li.acc.iterator();
                    while (ait.next()) |entry| {
                        try hcands.append(arena, .{ .key = entry.key_ptr.*, .span = entry.value_ptr.* });
                    }
                    std.mem.sort(HoistCand, hcands.items, {}, struct {
                        fn lt(_: void, a: HoistCand, b: HoistCand) bool {
                            if (a.span.count != b.span.count) return a.span.count > b.span.count;
                            if (a.key.local != b.key.local) return a.key.local < b.key.local;
                            return @intFromBool(a.key.write) > @intFromBool(b.key.write);
                        }
                    }.lt);
                    var hoisted_here: usize = 0;
                    for (hcands.items) |hc| {
                        if (hoisted_here >= max_hoisted_per_loop or avail.count() >= max_live_pbs) break;
                        const lk = hc.key;
                        const sp = hc.span;
                        if (li.sets.contains(lk.local)) continue;
                        if (sp.lo < 0 or sp.hi <= sp.lo or (sp.hi - sp.lo) > max_group_span) continue;
                        if (avail.contains(.{ .local = lk.local, .write = lk.write })) continue;
                        if (!lk.write and avail.contains(.{ .local = lk.local, .write = true })) continue;
                        var lo = sp.lo;
                        var hi = sp.hi;
                        var w = lk.write;
                        if (!w) {
                            if (li.acc.get(.{ .local = lk.local, .write = true })) |wsp| {
                                const mlo = @min(lo, wsp.lo);
                                const mhi = @max(hi, wsp.hi);
                                if (mlo >= 0 and mhi > mlo and (mhi - mlo) <= max_group_span) {
                                    lo = mlo;
                                    hi = mhi;
                                    w = true;
                                }
                            }
                        }
                        if (avail.contains(.{ .local = lk.local, .write = w })) continue;
                        const gidx: u32 = @intCast(groups.items.len);
                        try groups.append(arena, .{
                            .base_local = lk.local,
                            .write = w,
                            .lo = lo,
                            .hi = hi,
                            .count = 2, // force PB allocation
                            .hoisted = true,
                            .last_use_idx = li.end_idx,
                        });
                        try avail.put(arena, .{ .local = lk.local, .write = w }, gidx);
                        const bl = try before_loop_groups.getOrPut(arena, idx);
                        if (!bl.found_existing) bl.value_ptr.* = .empty;
                        try bl.value_ptr.append(arena, gidx);
                        hoisted_here += 1;
                    }
                }
            }
            var fr: Frame = .{};
            fr.snap = try avail.clone(arena);
            try fstk.append(arena, fr);
        } else if (c == 0x05) { // else
            if (fstk.items.len > 0) {
                avail.clearRetainingCapacity();
                avail = try fstk.items[fstk.items.len - 1].snap.clone(arena);
            }
        } else if (c == 0x07 or c == 0x19) { // catch / catch_all
            inval_at[idx] = try collectLiveCaches(arena, &avail, fstk.items);
            avail.clearRetainingCapacity();
        } else if (c == 0x0b or c == 0x18) { // end / delegate
            if (fstk.items.len > 0) {
                const fr = fstk.pop().?;
                avail.clearRetainingCapacity();
                if (fr.is_catch_target) {
                    inval_at[idx] = try collectLiveCaches(arena, &avail, fstk.items);
                }
                if (!fr.kill_all) {
                    var it = fr.snap.iterator();
                    while (it.next()) |e| {
                        if (!fr.dead_locals.contains(e.key_ptr.local)) {
                            try avail.put(arena, e.key_ptr.*, e.value_ptr.*);
                        }
                    }
                }
            }
        }
    }

    // Demote single-use groups back to `.single`!
    for (sites) |*maybe_s| {
        if (maybe_s.*) |*s| {
            if (s.kind == .group_first and groups.items[s.group_idx].count < 2) {
                s.kind = .single;
            }
        }
    }

    return .{
        .sites = sites,
        .groups = groups.items,
        .before_loop_groups = before_loop_groups,
        .poll_ifs = poll_ifs,
        .inval_at = inval_at,
        .epoch_check_after = epoch_check_after,
        .has_epoch_checks = has_epoch_checks,
    };
}

/// Emit speculative, non-faulting group initialization: sets `g.pb_local` (i64)
/// to `(i64(pfn) << 12) | (va32 & 0xfff)` if the entire `[base + lo, base + hi)`
/// span is already mapped in `pt` within a single 4 KiB page and `< 4 GiB`, or
/// `0` otherwise (never faults speculatively on unexecuted paths or cold pages).
fn emitGroupInit(
    code: *Writer,
    h: *const Helpers,
    g: Group,
    loc_a: u32,
    loc_p: u32,
    loc_va32: u32,
    loc_off: u32,
) !void {
    const span: u32 = @intCast(g.hi - g.lo);
    const static_same_page = g.base_local == mem_base_sentinel and
        g.lo >= 0 and g.hi > g.lo and
        @as(u64, @intCast(g.hi)) <= max_static_fast_offset and
        ((@as(u64, @intCast(g.lo)) & page_mask) + span) <= page_size;

    if (static_same_page) {
        // Sound static group fast-path: __memory_base is page-aligned <= 256 MiB,
        // so [__memory_base + g.lo, __memory_base + g.hi) is provably < 4 GiB and single-page!
        const page_off: u32 = @intCast(@as(u64, @intCast(g.lo)) & page_mask);
        try code.byte(op.global_get);
        try code.uleb(h.g_memory_base.?);
        if (g.lo != 0) {
            try code.byte(op.i64_const);
            try code.sleb(g.lo);
            try code.byte(op.i64_add);
        }
        try code.bytes(&.{ op.i32_wrap_i64, op.i32_const });
        try code.sleb(page_shift);
        try code.bytes(&.{ op.i32_shr_u, op.i32_const, 2, op.i32_shl, op.i32_load });
        try code.memarg(2, 1, if (g.write) pt_write_offset else 0);
        try code.byte(op.local_set);
        try code.uleb(loc_p);

        // pb = select(0i64, (u64(p) << 12) | page_off, p == 0)
        try code.bytes(&.{ op.i64_const, 0 });
        try code.byte(op.local_get);
        try code.uleb(loc_p);
        try code.bytes(&.{ op.i64_extend_i32_u, op.i64_const });
        try code.sleb(page_shift);
        try code.byte(op.i64_shl);
        if (page_off != 0) {
            try code.byte(op.i64_const);
            try code.sleb(page_off);
            try code.byte(op.i64_or);
        }
        try code.byte(op.local_get);
        try code.uleb(loc_p);
        try code.bytes(&.{ op.i32_eqz, op.select, op.local_set });
        try code.uleb(g.pb_local);
        return;
    }

    if (g.base_local == mem_base_sentinel) {
        try code.byte(op.global_get);
        try code.uleb(h.g_memory_base.?);
    } else {
        try code.byte(op.local_get);
        try code.uleb(g.base_local);
    }
    if (g.lo > 0) {
        try emitVaAddOffset(code, loc_a, @intCast(g.lo));
    } else if (g.lo < 0) {
        try code.byte(op.i64_const);
        try code.sleb(g.lo);
        try code.bytes(&.{ op.i64_add, op.local_set });
        try code.uleb(loc_a);
    } else {
        try code.byte(op.local_set);
        try code.uleb(loc_a);
    }

    // va32 = i32.wrap_i64(A); pfn = pt[(va32 >> 12) << 2]
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.byte(op.i32_wrap_i64);
    try code.byte(op.local_tee);
    try code.uleb(loc_va32);
    try code.byte(op.i32_const);
    try code.sleb(page_shift);
    try code.bytes(&.{ op.i32_shr_u, op.i32_const, 2, op.i32_shl, op.i32_load });
    try code.memarg(2, 1, if (g.write) pt_write_offset else 0);
    try code.byte(op.local_set);
    try code.uleb(loc_p);

    // off = va32 & 0xfff
    try code.byte(op.local_get);
    try code.uleb(loc_va32);
    try code.byte(op.i32_const);
    try code.sleb(page_mask);
    try code.bytes(&.{ op.i32_and, op.local_set });
    try code.uleb(loc_off);

    // pb = select(0i64, (u64(pfn) << 12) | u64(off), (pfn == 0) | (va >> 32) | ((off + span - 1) >> 12))
    try code.bytes(&.{ op.i64_const, 0 });
    try code.byte(op.local_get);
    try code.uleb(loc_p);
    try code.bytes(&.{ op.i64_extend_i32_u, op.i64_const });
    try code.sleb(page_shift);
    try code.byte(op.i64_shl);
    try code.byte(op.local_get);
    try code.uleb(loc_off);
    try code.bytes(&.{ op.i64_extend_i32_u, op.i64_or });

    try code.byte(op.local_get);
    try code.uleb(loc_p);
    try code.byte(op.i32_eqz);
    try code.byte(op.local_get);
    try code.uleb(loc_a);
    try code.bytes(&.{ op.i64_const, 32, op.i64_shr_u, op.i32_wrap_i64, op.i32_or });
    if (span > 1) {
        try code.byte(op.local_get);
        try code.uleb(loc_off);
        try code.byte(op.i32_const);
        try code.sleb(span - 1);
        try code.bytes(&.{ op.i32_add, op.i32_const });
        try code.sleb(page_shift);
        try code.bytes(&.{ op.i32_shr_u, op.i32_or });
    }
    try code.bytes(&.{ op.select, op.local_set });
    try code.uleb(g.pb_local);
}

/// Emit a grouped scalar or SIMD load/store using `g.pb_local`.
/// On `PB == 0` (cold page, post-preempt invalidation, or page straddle):
/// invalidates other live caches, performs compact helper fallback, and refills
/// `g.pb_local` if `refill_pb` is true so subsequent iterations run at full speed.
fn emitGroupedOp(
    code: *Writer,
    hints: *std.ArrayList(u32),
    decls_len: usize,
    h: *const Helpers,
    item: ParsedOp,
    g: Group,
    site_offset: i64,
    loc_a: u32,
    loc_p: u32,
    loc_va32: u32,
    loc_off: u32,
    val_locs: [5]u32,
    inval_locals: []const u32,
    refill_pb: bool,
    stats: *Stats,
) !void {
    const is_simd = item.opcode == 0xfd;
    const is_store = if (is_simd) item.subop == 11 else item.opcode >= 0x36;
    const loc_val = if (is_store) val_locs[if (is_simd) 4 else storeValTypeIndex(item.opcode)] else 0;
    const delta: u32 = @intCast(site_offset - g.lo);

    if (is_store) {
        try code.byte(op.local_set);
        try code.uleb(loc_val);
    }
    try code.byte(op.local_set);
    try code.uleb(loc_a);

    const blk_type: u8 = if (is_store)
        op.void_block
    else if (is_simd)
        op.val_v128
    else
        scalarLoadResultType(item.opcode);

    // if unlikely(PB == 0) { cold fallback + invalidate other live caches } else { PB + delta }
    try code.byte(op.local_get);
    try code.uleb(g.pb_local);
    try code.byte(op.i64_eqz);
    try emitIfUnlikely(code, hints, decls_len, blk_type);
    // Skip g.pb_local itself (already 0 here!) so TurboFan preserves SSA invariance & CSE of PB != 0.
    try emitInvalidateLocals(code, inval_locals, g.pb_local);
    const size = if (is_simd) simdAccessSize(item.subop) else scalarAccessSize(item.opcode);
    if (size > 1) stats.cross_page_guarded += 1;
    if (item.mem.offset != 0) {
        try code.byte(op.local_get);
        try code.uleb(loc_a);
        try emitVaAddOffset(code, loc_a, item.mem.offset);
    }
    if (is_simd) {
        if (is_store) {
            try code.byte(op.local_get);
            try code.uleb(loc_a);
            try code.byte(op.local_get);
            try code.uleb(loc_val);
            try code.byte(op.call);
            try code.uleb(h.f_store128);
        } else {
            try emitCrossPageSimdLoad(code, h, item.subop, loc_a);
        }
    } else if (is_store) {
        try emitCrossPageScalarStore(code, h, item.opcode, loc_a, loc_val);
    } else {
        try emitCrossPageScalarLoad(code, h, item.opcode, loc_a);
    }
    if (refill_pb) {
        // Stack-neutral speculative refill: re-warms PB after cold page fault or kw_uk_preempt!
        try emitGroupInit(code, h, g, loc_a, loc_p, loc_va32, loc_off);
    }
    try code.byte(op.@"else");
    try code.byte(op.local_get);
    try code.uleb(g.pb_local);
    if (is_store) {
        try code.byte(op.local_get);
        try code.uleb(loc_val);
    }
    if (is_simd) {
        try code.byte(0xfd);
        try code.uleb(item.subop);
        try code.memarg(item.mem.align_log2, 0, delta);
    } else {
        try code.byte(item.opcode);
        try code.memarg(item.mem.align_log2, 0, delta);
    }
    try code.byte(op.end);
}

/// Emit MMU-translated `memory.init seg_idx` inline (page-chunked loop).
/// Stack on entry: [dst: i64, src_off: i32, len: i32] -> [].
fn emitMemoryInit(
    code: *Writer,
    hints: *std.ArrayList(u32),
    decls_len: usize,
    h: *const Helpers,
    seg_idx: u32,
    loc_dst: u32,
    loc_p: u32,
    loc_src: u32,
    loc_len: u32,
    loc_chunk: u32,
    inval_locals: []const u32,
) !void {
    try code.byte(op.local_set);
    try code.uleb(loc_len);
    try code.byte(op.local_set);
    try code.uleb(loc_src);
    try code.byte(op.local_set);
    try code.uleb(loc_dst);

    // block $done { loop $lp {
    //   br_if $done (loc_len == 0)
    //   chunk = min(loc_len, 4096 - (dst & 0xfff))
    //   pa = translate_write(dst)
    //   memory.init seg_idx 0 (pa, src, chunk)
    //   dst += chunk; src += chunk; len -= chunk;
    //   br $lp
    // }}
    try code.bytes(&.{ op.block, op.void_block, op.loop, op.void_block });
    try code.byte(op.local_get);
    try code.uleb(loc_len);
    try code.bytes(&.{ op.i32_eqz, op.br_if, 1 });
    // avail = 4096 - (i32.wrap_i64(dst) & 0xfff)
    try code.byte(op.i32_const);
    try code.sleb(page_size);
    try code.byte(op.local_get);
    try code.uleb(loc_dst);
    try code.bytes(&.{ op.i32_wrap_i64, op.i32_const });
    try code.sleb(page_mask);
    try code.bytes(&.{ op.i32_and, op.i32_sub, op.local_tee });
    try code.uleb(loc_chunk);
    // if (len < chunk) chunk = len
    try code.byte(op.local_get);
    try code.uleb(loc_len);
    try code.byte(op.i32_gt_u);
    try code.bytes(&.{ op.@"if", op.void_block, op.local_get });
    try code.uleb(loc_len);
    try code.byte(op.local_set);
    try code.uleb(loc_chunk);
    try code.byte(op.end);

    try emitTranslateSinglePage(code, hints, decls_len, h.f_fault_wrap, loc_dst, loc_p, true, inval_locals);
    try code.byte(op.local_get);
    try code.uleb(loc_src);
    try code.byte(op.local_get);
    try code.uleb(loc_chunk);
    try code.bytes(&.{ 0xfc, 8 });
    try code.uleb(seg_idx);
    try code.byte(0); // mem 0

    // Advance dst, src, len
    try code.byte(op.local_get);
    try code.uleb(loc_dst);
    try code.byte(op.local_get);
    try code.uleb(loc_chunk);
    try code.bytes(&.{ op.i64_extend_i32_u, op.i64_add, op.local_set });
    try code.uleb(loc_dst);

    try code.byte(op.local_get);
    try code.uleb(loc_src);
    try code.byte(op.local_get);
    try code.uleb(loc_chunk);
    try code.bytes(&.{ op.i32_add, op.local_set });
    try code.uleb(loc_src);

    try code.byte(op.local_get);
    try code.uleb(loc_len);
    try code.byte(op.local_get);
    try code.uleb(loc_chunk);
    try code.bytes(&.{ op.i32_sub, op.local_set });
    try code.uleb(loc_len);

    try code.bytes(&.{ op.br, 0, op.end, op.end });
}

/// Emit MMU-translated atomic op (0xfe). Atomics are naturally aligned per spec.
fn emitAtomicOp(
    code: *Writer,
    hints: *std.ArrayList(u32),
    decls_len: usize,
    h: *const Helpers,
    item: ParsedOp,
    loc_a: u32,
    loc_p: u32,
    loc_i32a: u32,
    loc_i32b: u32,
    loc_i64a: u32,
    loc_i64b: u32,
    inval_locals: []const u32,
) !void {
    const k = item.subop;
    if (k == 0x03) { // atomic.fence
        try code.bytes(&.{ 0xfe, 0x03, 0x00 });
        return;
    }
    const is_write = isAtomicStoreOrRmw(k);
    if (k == 0x00) { // memory.atomic.notify(addr: i64, count: i32) -> i32
        try code.byte(op.local_set);
        try code.uleb(loc_i32a);
        try emitVaAddOffset(code, loc_a, item.mem.offset);
        try emitTranslateSinglePage(code, hints, decls_len, h.f_fault_wrap, loc_a, loc_p, false, inval_locals);
        try code.byte(op.local_get);
        try code.uleb(loc_i32a);
    } else if (k == 0x01) { // wait32(addr: i64, expected: i32, timeout: i64) -> i32
        try code.byte(op.local_set);
        try code.uleb(loc_i64a);
        try code.byte(op.local_set);
        try code.uleb(loc_i32a);
        try emitVaAddOffset(code, loc_a, item.mem.offset);
        try emitTranslateSinglePage(code, hints, decls_len, h.f_fault_wrap, loc_a, loc_p, false, inval_locals);
        try code.byte(op.local_get);
        try code.uleb(loc_i32a);
        try code.byte(op.local_get);
        try code.uleb(loc_i64a);
    } else if (k == 0x02) { // wait64(addr: i64, expected: i64, timeout: i64) -> i32
        try code.byte(op.local_set);
        try code.uleb(loc_i64b);
        try code.byte(op.local_set);
        try code.uleb(loc_i64a);
        try emitVaAddOffset(code, loc_a, item.mem.offset);
        try emitTranslateSinglePage(code, hints, decls_len, h.f_fault_wrap, loc_a, loc_p, false, inval_locals);
        try code.byte(op.local_get);
        try code.uleb(loc_i64a);
        try code.byte(op.local_get);
        try code.uleb(loc_i64b);
    } else if (k >= 0x10 and k <= 0x16) { // atomic loads (addr: i64) -> val
        try emitVaAddOffset(code, loc_a, item.mem.offset);
        try emitTranslateSinglePage(code, hints, decls_len, h.f_fault_wrap, loc_a, loc_p, false, inval_locals);
    } else if (k >= 0x17 and k <= 0x47) { // atomic store / RMW (addr: i64, val)
        if (atomicValIsI64(k)) {
            try code.byte(op.local_set);
            try code.uleb(loc_i64a);
            try emitVaAddOffset(code, loc_a, item.mem.offset);
            try emitTranslateSinglePage(code, hints, decls_len, h.f_fault_wrap, loc_a, loc_p, is_write, inval_locals);
            try code.byte(op.local_get);
            try code.uleb(loc_i64a);
        } else {
            try code.byte(op.local_set);
            try code.uleb(loc_i32a);
            try emitVaAddOffset(code, loc_a, item.mem.offset);
            try emitTranslateSinglePage(code, hints, decls_len, h.f_fault_wrap, loc_a, loc_p, is_write, inval_locals);
            try code.byte(op.local_get);
            try code.uleb(loc_i32a);
        }
    } else if (k >= 0x48 and k <= 0x4e) { // cmpxchg (addr: i64, expected, replacement)
        if (atomicValIsI64(k)) {
            try code.byte(op.local_set);
            try code.uleb(loc_i64b);
            try code.byte(op.local_set);
            try code.uleb(loc_i64a);
            try emitVaAddOffset(code, loc_a, item.mem.offset);
            try emitTranslateSinglePage(code, hints, decls_len, h.f_fault_wrap, loc_a, loc_p, true, inval_locals);
            try code.byte(op.local_get);
            try code.uleb(loc_i64a);
            try code.byte(op.local_get);
            try code.uleb(loc_i64b);
        } else {
            try code.byte(op.local_set);
            try code.uleb(loc_i32b);
            try code.byte(op.local_set);
            try code.uleb(loc_i32a);
            try emitVaAddOffset(code, loc_a, item.mem.offset);
            try emitTranslateSinglePage(code, hints, decls_len, h.f_fault_wrap, loc_a, loc_p, true, inval_locals);
            try code.byte(op.local_get);
            try code.uleb(loc_i32a);
            try code.byte(op.local_get);
            try code.uleb(loc_i32b);
        }
    } else {
        return error.UnknownWasmInstruction;
    }
    try code.byte(0xfe);
    try code.uleb(k);
    try code.memarg(item.mem.align_log2, 0, 0);
}

// ---------------------------------------------------------------------------
// Built-in MMU helper function bodies
// ---------------------------------------------------------------------------

fn buildHelperBody(gpa: std.mem.Allocator, decls: []const u8, instrs: []const u8) ![]u8 {
    var w: Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.bytes(decls);
    try w.bytes(instrs);
    try w.byte(op.end);
    return w.out.toOwnedSlice(gpa);
}

fn buildInitDataHelper(
    arena: std.mem.Allocator,
    h: *const Helpers,
    orig_start_shifted: ?u32,
    apply_relocs_shifted: ?u32,
    active_segs: []const ActiveDataSeg,
    hints_out: *std.ArrayList(u32),
) ![]u8 {
    // locals: 0: i64 dst, 1: i32 p, 2: i32 src, 3: i32 len, 4: i32 chunk
    const decls: []const u8 = if (active_segs.len > 0) &.{ 2, 1, op.val_i64, 4, op.val_i32 } else &.{0};
    var code: Writer = .{ .gpa = arena };
    // Per Wasm instantiation semantics, initialize active data segments and drop
    // them BEFORE invoking the original start function (e.g. __wasm_apply_global_relocs),
    // and then invoke __wasm_apply_data_relocs (which reads GOT globals set by start).
    for (active_segs) |seg| {
        try code.bytes(seg.offset_expr); // pushes i64 dst
        try code.bytes(&.{ op.i32_const, 0 }); // src_off = 0
        try code.byte(op.i32_const);
        try code.sleb(seg.data_len);
        try emitMemoryInit(&code, hints_out, decls.len, h, seg.seg_idx, 0, 1, 2, 3, 4, &.{});
        // Drop converted active segment after initialization to match active-segment lifetime.
        try code.bytes(&.{ 0xfc, 9 });
        try code.uleb(seg.seg_idx);
    }
    if (orig_start_shifted) |sf| {
        try code.byte(op.call);
        try code.uleb(sf);
    }
    if (apply_relocs_shifted) |rf| {
        try code.byte(op.call);
        try code.uleb(rf);
    }
    return buildHelperBody(arena, decls, code.out.items);
}

fn buildFaultWrapHelper(arena: std.mem.Allocator, f_fault: u32, g_mmu_epoch: u32) ![]u8 {
    // params: 0: va (i64), 1: is_write (i32) -> (pfn: i32)
    // Calls env.kw_uk_mmu_fault, bumps g_mmu_epoch, and returns pfn.
    const decls = [_]u8{0};
    var c: Writer = .{ .gpa = arena };
    try c.bytes(&.{ op.local_get, 0, op.local_get, 1, op.call });
    try c.uleb(f_fault);
    try emitEpochBump(&c, g_mmu_epoch);
    try emitNoInlinePad(&c);
    return buildHelperBody(arena, &decls, c.out.items);
}

fn buildXlateHelper(arena: std.mem.Allocator, f_fault_wrap: u32, is_write: bool) ![]u8 {
    // params: 0: va (i64) -> (pa: i64)
    // locals: 1: p (i32)
    const decls = [_]u8{ 1, 1, op.val_i32 };
    var c: Writer = .{ .gpa = arena };
    var dummy_hints: std.ArrayList(u32) = .empty;
    try emitTranslateSinglePage(&c, &dummy_hints, decls.len, f_fault_wrap, 0, 1, is_write, &.{});
    try emitNoInlinePad(&c);
    return buildHelperBody(arena, &decls, c.out.items);
}

fn buildLoad8Helper(arena: std.mem.Allocator, f_fault_wrap: u32) ![]u8 {
    // params: 0: va (i64) -> (i32)
    // locals: 1: p (i32)
    const decls = [_]u8{ 1, 1, op.val_i32 };
    var c: Writer = .{ .gpa = arena };
    var dummy_hints: std.ArrayList(u32) = .empty;
    try emitTranslateSinglePage(&c, &dummy_hints, decls.len, f_fault_wrap, 0, 1, false, &.{});
    try c.byte(op.i32_load8_u);
    try c.memarg(0, 0, 0);
    try emitNoInlinePad(&c);
    return buildHelperBody(arena, &decls, c.out.items);
}

fn buildStore8Helper(arena: std.mem.Allocator, f_fault_wrap: u32) ![]u8 {
    // params: 0: va (i64), 1: val (i32)
    // locals: 2: p (i32)
    const decls = [_]u8{ 1, 1, op.val_i32 };
    var c: Writer = .{ .gpa = arena };
    var dummy_hints: std.ArrayList(u32) = .empty;
    try emitTranslateSinglePage(&c, &dummy_hints, decls.len, f_fault_wrap, 0, 2, true, &.{});
    try c.bytes(&.{ op.local_get, 1, op.i32_store8 });
    try c.memarg(0, 0, 0);
    try emitNoInlinePad(&c);
    return buildHelperBody(arena, &decls, c.out.items);
}

fn buildLoadBytesHelper(arena: std.mem.Allocator, f_fault_wrap: u32, nbytes: u32, ret_i64: bool) ![]u8 {
    // params: 0: va (i64)
    // locals: 1: a (i64), 2: p (i32), 3: i (i32), 4: acc (i64 if ret_i64 else i32)
    const decls = [_]u8{ 3, 1, op.val_i64, 2, op.val_i32, 1, if (ret_i64) op.val_i64 else op.val_i32 };
    var c: Writer = .{ .gpa = arena };
    var dummy_hints: std.ArrayList(u32) = .empty;

    // Single-page fast path (handles demand-page misses and compact-mode callers in 1 load):
    // if ((va >> 32) == 0 && (i32.wrap_i64(va) & 0xfff) <= 4096 - nbytes)
    try c.bytes(&.{ op.local_get, 0, op.i64_const, 32, op.i64_shr_u, op.i64_eqz });
    try c.bytes(&.{ op.local_get, 0, op.i32_wrap_i64, op.i32_const });
    try c.sleb(page_mask);
    try c.bytes(&.{ op.i32_and, op.i32_const });
    try c.sleb(page_size - nbytes);
    try c.bytes(&.{ op.i32_le_u, op.i32_and, op.@"if", op.void_block });
    try emitTranslateSinglePage(&c, &dummy_hints, decls.len, f_fault_wrap, 0, 2, false, &.{});
    const load_op: u8 = switch (nbytes) {
        2 => op.i32_load16_u,
        4 => op.i32_load,
        8 => op.i64_load,
        else => unreachable,
    };
    try c.byte(load_op);
    try c.memarg(0, 0, 0);
    try c.bytes(&.{ op.@"return", op.end });

    // Cross-page / >= 4 GiB fallback: byte-by-byte loop
    try c.bytes(&.{ op.block, op.void_block, op.loop, op.void_block });
    try c.bytes(&.{ op.local_get, 3, op.i32_const });
    try c.sleb(nbytes);
    try c.bytes(&.{ op.i32_ge_u, op.br_if, 1 });

    try c.bytes(&.{ op.local_get, 0, op.local_get, 3, op.i64_extend_i32_u, op.i64_add, op.local_set, 1 });
    try emitTranslateSinglePage(&c, &dummy_hints, decls.len, f_fault_wrap, 1, 2, false, &.{});
    try c.byte(op.i32_load8_u);
    try c.memarg(0, 0, 0);
    if (ret_i64) {
        try c.bytes(&.{ op.i64_extend_i32_u, op.local_get, 3, op.i32_const, 3, op.i32_shl, op.i64_extend_i32_u, op.i64_shl });
        try c.bytes(&.{ op.local_get, 4, op.i64_or, op.local_set, 4 });
    } else {
        try c.bytes(&.{ op.local_get, 3, op.i32_const, 3, op.i32_shl, op.i32_shl });
        try c.bytes(&.{ op.local_get, 4, op.i32_or, op.local_set, 4 });
    }
    try c.bytes(&.{ op.local_get, 3, op.i32_const, 1, op.i32_add, op.local_set, 3, op.br, 0, op.end, op.end });
    try emitNoInlinePad(&c);
    try c.bytes(&.{ op.local_get, 4 });
    return buildHelperBody(arena, &decls, c.out.items);
}

fn buildLoad128Helper(arena: std.mem.Allocator, f_load64: u32) ![]u8 {
    // params: 0: va (i64) -> v128
    const decls = [_]u8{0};
    var c: Writer = .{ .gpa = arena };
    try c.bytes(&.{ 0xfd, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }); // v128.const 0
    try c.bytes(&.{ op.local_get, 0, op.call });
    try c.uleb(f_load64);
    try c.bytes(&.{ 0xfd, 30, 0 }); // i64x2.replace_lane 0
    try c.bytes(&.{ op.local_get, 0, op.i64_const, 8, op.i64_add, op.call });
    try c.uleb(f_load64);
    try c.bytes(&.{ 0xfd, 30, 1 }); // i64x2.replace_lane 1
    try emitNoInlinePad(&c);
    return buildHelperBody(arena, &decls, c.out.items);
}

fn buildStoreBytesHelper(arena: std.mem.Allocator, f_fault_wrap: u32, nbytes: u32, val_i64: bool) ![]u8 {
    // params: 0: va (i64), 1: val (i64 or i32)
    // locals: 2: a (i64), 3: p (i32), 4: i (i32)
    const decls = [_]u8{ 2, 1, op.val_i64, 2, op.val_i32 };
    var c: Writer = .{ .gpa = arena };
    var dummy_hints: std.ArrayList(u32) = .empty;

    // Single-page fast path (handles CoW/demand-page misses and compact-mode callers in 1 store):
    try c.bytes(&.{ op.local_get, 0, op.i64_const, 32, op.i64_shr_u, op.i64_eqz });
    try c.bytes(&.{ op.local_get, 0, op.i32_wrap_i64, op.i32_const });
    try c.sleb(page_mask);
    try c.bytes(&.{ op.i32_and, op.i32_const });
    try c.sleb(page_size - nbytes);
    try c.bytes(&.{ op.i32_le_u, op.i32_and, op.@"if", op.void_block });
    try emitTranslateSinglePage(&c, &dummy_hints, decls.len, f_fault_wrap, 0, 3, true, &.{});
    try c.bytes(&.{ op.local_get, 1 });
    const store_op: u8 = switch (nbytes) {
        2 => op.i32_store16,
        4 => op.i32_store,
        8 => op.i64_store,
        else => unreachable,
    };
    try c.byte(store_op);
    try c.memarg(0, 0, 0);
    try c.bytes(&.{ op.@"return", op.end });

    // Cross-page / >= 4 GiB fallback: byte-by-byte loop
    try c.bytes(&.{ op.block, op.void_block, op.loop, op.void_block });
    try c.bytes(&.{ op.local_get, 4, op.i32_const });
    try c.sleb(nbytes);
    try c.bytes(&.{ op.i32_ge_u, op.br_if, 1 });

    try c.bytes(&.{ op.local_get, 0, op.local_get, 4, op.i64_extend_i32_u, op.i64_add, op.local_set, 2 });
    try emitTranslateSinglePage(&c, &dummy_hints, decls.len, f_fault_wrap, 2, 3, true, &.{});
    if (val_i64) {
        try c.bytes(&.{ op.local_get, 1, op.local_get, 4, op.i32_const, 3, op.i32_shl, op.i64_extend_i32_u, op.i64_shr_u, op.i32_wrap_i64 });
    } else {
        try c.bytes(&.{ op.local_get, 1, op.local_get, 4, op.i32_const, 3, op.i32_shl, op.i32_shr_u });
    }
    try c.byte(op.i32_store8);
    try c.memarg(0, 0, 0);
    try c.bytes(&.{ op.local_get, 4, op.i32_const, 1, op.i32_add, op.local_set, 4, op.br, 0, op.end, op.end });
    try emitNoInlinePad(&c);
    return buildHelperBody(arena, &decls, c.out.items);
}

fn buildStore128Helper(arena: std.mem.Allocator, f_store64: u32) ![]u8 {
    // params: 0: va (i64), 1: val (v128)
    const decls = [_]u8{0};
    var c: Writer = .{ .gpa = arena };
    try c.bytes(&.{ op.local_get, 0, op.local_get, 1, 0xfd, 29, 0, op.call }); // i64x2.extract_lane 0
    try c.uleb(f_store64);
    try c.bytes(&.{ op.local_get, 0, op.i64_const, 8, op.i64_add, op.local_get, 1, 0xfd, 29, 1, op.call });
    try c.uleb(f_store64);
    try emitNoInlinePad(&c);
    return buildHelperBody(arena, &decls, c.out.items);
}

/// Build a tiny (~42-76 byte), branch-hinted, TurboFan-inlinable fast-path helper
/// for compact mode scalar loads/stores. On the rare miss (unmapped/CoW page,
/// `va >= 4 GiB`, wraparound, or cross-page straddle), delegates to the padded
/// cold `slow_helper` so TurboFan inlines the fast path into hot loops while
/// keeping cold fault/cross-page loops strictly out-of-line.
fn buildCompactFastScalarHelper(
    arena: std.mem.Allocator,
    slow_helper: u32,
    nbytes: u32,
    is_store: bool,
    has_off: bool,
    hints_out: *std.ArrayList(u32),
) ![]u8 {
    // Param layouts:
    //   !is_store, !has_off: (0: va:i64) -> val              | locals: 1:va32, 2:p [, 3:pgoff]
    //    is_store, !has_off: (0: va:i64, 1: val) -> ()       | locals: 2:va32, 3:p [, 4:pgoff]
    //   !is_store,  has_off: (0: base:i64, 1: off:i32) -> val| locals: 2:a:i64, 3:va32, 4:p [, 5:pgoff]
    //    is_store,  has_off: (0: base:i64, 1: val, 2: off:i32)->() | locals: 3:a:i64, 4:va32, 5:p [, 6:pgoff]
    const n_i32_locs: u8 = if (nbytes > 1) 3 else 2;
    const decls_no_off = [_]u8{ 1, n_i32_locs, op.val_i32 };
    const decls_with_off = [_]u8{ 2, 1, op.val_i64, n_i32_locs, op.val_i32 };
    const decls: []const u8 = if (has_off) &decls_with_off else &decls_no_off;

    const first_loc: u32 = (if (is_store) @as(u32, 2) else @as(u32, 1)) + (if (has_off) @as(u32, 1) else @as(u32, 0));
    const loc_off_param: u32 = if (is_store) 2 else 1;
    const loc_a: u32 = if (has_off) first_loc else 0;
    const loc_va32: u32 = first_loc + (if (has_off) @as(u32, 1) else @as(u32, 0));
    const loc_p: u32 = loc_va32 + 1;
    const loc_pgoff: u32 = loc_va32 + 2;

    var c: Writer = .{ .gpa = arena };
    if (has_off) {
        try c.byte(op.local_get);
        try c.uleb(0); // base
        try c.byte(op.local_get);
        try c.uleb(loc_off_param);
        try c.bytes(&.{ op.i64_extend_i32_u, op.i64_add, op.local_tee });
        try c.uleb(loc_a);
    } else {
        try c.bytes(&.{ op.local_get, 0 });
    }

    // p = pt[(va32 >> 12) << 2]
    try c.byte(op.i32_wrap_i64);
    try c.byte(op.local_tee);
    try c.uleb(loc_va32);
    try c.byte(op.i32_const);
    try c.sleb(page_shift);
    try c.bytes(&.{ op.i32_shr_u, op.i32_const, 2, op.i32_shl, op.i32_load });
    try c.memarg(2, 1, if (is_store) pt_write_offset else 0);
    try c.byte(op.local_tee);
    try c.uleb(loc_p);
    try c.byte(op.i32_eqz);

    // bad |= (loc_a >> 32)
    try c.byte(op.local_get);
    try c.uleb(loc_a);
    try c.bytes(&.{ op.i64_const, 32, op.i64_shr_u, op.i32_wrap_i64, op.i32_or });

    // Wraparound guard when adding unsigned 32-bit offset: bad |= (base >> 32)
    if (has_off) {
        try c.bytes(&.{ op.local_get, 0, op.i64_const, 32, op.i64_shr_u, op.i32_wrap_i64, op.i32_or });
    }

    // Cross-page guard when nbytes > 1: bad |= ((pgoff + (nbytes - 1)) >> 12)
    if (nbytes > 1) {
        try c.byte(op.local_get);
        try c.uleb(loc_va32);
        try c.byte(op.i32_const);
        try c.sleb(page_mask);
        try c.byte(op.i32_and);
        try c.byte(op.local_tee);
        try c.uleb(loc_pgoff);
        try c.byte(op.i32_const);
        try c.sleb(nbytes - 1);
        try c.bytes(&.{ op.i32_add, op.i32_const });
        try c.sleb(page_shift);
        try c.bytes(&.{ op.i32_shr_u, op.i32_or });
    }

    const blk_type: u8 = if (is_store) op.void_block else if (nbytes == 8) op.val_i64 else op.val_i32;
    try emitIfUnlikely(&c, hints_out, decls.len, blk_type);

    // Cold path: call padded slow helper (preserve base high bits if base >= 4 GiB wrapped a)
    try c.byte(op.local_get);
    try c.uleb(loc_a);
    if (has_off) {
        try c.bytes(&.{ op.local_get, 0, op.i64_const });
        try c.sleb(@bitCast(@as(u64, 0xFFFF_FFFF_0000_0000)));
        try c.bytes(&.{ op.i64_and, op.i64_or });
    }
    if (is_store) {
        try c.bytes(&.{ op.local_get, 1 });
    }
    try c.byte(op.call);
    try c.uleb(slow_helper);

    // Hot path: direct single-page physical access
    try c.byte(op.@"else");
    try c.byte(op.local_get);
    try c.uleb(loc_p);
    try c.bytes(&.{ op.i64_extend_i32_u, op.i64_const });
    try c.sleb(page_shift);
    try c.byte(op.i64_shl);
    if (nbytes > 1) {
        try c.byte(op.local_get);
        try c.uleb(loc_pgoff);
    } else {
        try c.byte(op.local_get);
        try c.uleb(loc_va32);
        try c.byte(op.i32_const);
        try c.sleb(page_mask);
        try c.byte(op.i32_and);
    }
    try c.bytes(&.{ op.i64_extend_i32_u, op.i64_or });
    if (is_store) {
        try c.bytes(&.{ op.local_get, 1 });
    }
    const mem_op: u8 = if (is_store) switch (nbytes) {
        1 => op.i32_store8,
        2 => op.i32_store16,
        4 => op.i32_store,
        8 => op.i64_store,
        else => unreachable,
    } else switch (nbytes) {
        1 => op.i32_load8_u,
        2 => op.i32_load16_u,
        4 => op.i32_load,
        8 => op.i64_load,
        else => unreachable,
    };
    try c.byte(mem_op);
    try c.memarg(0, 0, 0);
    try c.byte(op.end);
    return buildHelperBody(arena, decls, c.out.items);
}

fn buildMemsetHelper(arena: std.mem.Allocator, f_fault_wrap: u32) ![]u8 {
    // params: 0: dst (i64), 1: val (i32), 2: len (i64)
    // locals: 3: p (i32), 4: chunk (i64)
    const decls = [_]u8{ 2, 1, op.val_i32, 1, op.val_i64 };
    var c: Writer = .{ .gpa = arena };
    var dummy_hints: std.ArrayList(u32) = .empty;
    try c.bytes(&.{ op.block, op.void_block, op.loop, op.void_block });
    try c.bytes(&.{ op.local_get, 2, op.i64_eqz, op.br_if, 1 });
    // chunk = min(len, 4096 - (dst & 0xfff))
    try c.byte(op.i64_const);
    try c.sleb(page_size);
    try c.bytes(&.{ op.local_get, 0, op.i64_const });
    try c.sleb(page_mask);
    try c.bytes(&.{ op.i64_and, op.i64_sub, op.local_tee, 4 });
    try c.bytes(&.{ op.local_get, 2, op.i64_gt_u, op.@"if", op.void_block, op.local_get, 2, op.local_set, 4, op.end });
    try emitTranslateSinglePage(&c, &dummy_hints, decls.len, f_fault_wrap, 0, 3, true, &.{});
    try c.bytes(&.{ op.local_get, 1, op.local_get, 4, 0xfc, 11, 0 }); // memory.fill 0
    try c.bytes(&.{ op.local_get, 0, op.local_get, 4, op.i64_add, op.local_set, 0 });
    try c.bytes(&.{ op.local_get, 2, op.local_get, 4, op.i64_sub, op.local_set, 2, op.br, 0, op.end, op.end });
    return buildHelperBody(arena, &decls, c.out.items);
}

fn emitPtCheckOrFaultRetry(c: *Writer, f_fault_wrap: u32, loc_va: u32, loc_p: u32, write: bool) !void {
    // p = pt[(i32.wrap_i64(va) >> 12) << 2]
    try c.byte(op.local_get);
    try c.uleb(loc_va);
    try c.bytes(&.{ op.i32_wrap_i64, op.i32_const });
    try c.sleb(page_shift);
    try c.bytes(&.{ op.i32_shr_u, op.i32_const, 2, op.i32_shl, op.i32_load });
    try c.memarg(2, 1, if (write) pt_write_offset else 0);
    try c.byte(op.local_tee);
    try c.uleb(loc_p);
    try c.byte(op.i32_eqz);
    try c.byte(op.local_get);
    try c.uleb(loc_va);
    try c.bytes(&.{ op.i64_const, 32, op.i64_shr_u, op.i32_wrap_i64, op.i32_or, op.@"if", op.void_block });
    try c.byte(op.local_get);
    try c.uleb(loc_va);
    try c.bytes(&.{ op.i32_const, @intFromBool(write), op.call });
    try c.uleb(f_fault_wrap);
    try c.bytes(&.{ op.drop, op.br, 1, op.end }); // br 1 = retry enclosing loop (depth 0 is `if`)
}

fn emitPaFromPfn(c: *Writer, loc_va: u32, loc_p: u32) !void {
    try c.byte(op.local_get);
    try c.uleb(loc_p);
    try c.bytes(&.{ op.i64_extend_i32_u, op.i64_const });
    try c.sleb(page_shift);
    try c.byte(op.i64_shl);
    try c.byte(op.local_get);
    try c.uleb(loc_va);
    try c.bytes(&.{ op.i32_wrap_i64, op.i32_const });
    try c.sleb(page_mask);
    try c.bytes(&.{ op.i32_and, op.i64_extend_i32_u, op.i64_or });
}

fn buildMemcpyHelper(arena: std.mem.Allocator, f_fault_wrap: u32) ![]u8 {
    // params: 0: dst (i64), 1: src (i64), 2: len (i64)
    // locals: 3: p_dst (i32), 4: p_src (i32), 5: chunk (i64), 6: tmp_src (i64), 7: tmp_dst (i64)
    // Wasm memory.copy has memmove (overlap-safe) semantics!
    // Both dst and src PT entries are verified with ZERO intervening faults before memory.copy:
    // if either faults, we invoke f_fault_wrap and retry the loop so neither PA can go stale.
    const decls = [_]u8{ 2, 2, op.val_i32, 3, op.val_i64 };
    var c: Writer = .{ .gpa = arena };

    // Early out if len == 0
    try c.bytes(&.{ op.local_get, 2, op.i64_eqz, op.@"if", op.void_block, op.@"return", op.end });

    // Reject >= 4 GiB dst/src/len up front so (dst + len) / (src + len) can never wrap 64-bit.
    try c.bytes(&.{ op.local_get, 0, op.local_get, 1, op.i64_or, op.local_get, 2, op.i64_or });
    try c.bytes(&.{ op.i64_const, 32, op.i64_shr_u, op.i64_eqz, op.i32_eqz, op.@"if", op.void_block });
    try c.byte(op.i64_const);
    try c.sleb(@bitCast(@as(u64, 0x1_0000_0000)));
    try c.bytes(&.{ op.i32_const, 1, op.call });
    try c.uleb(f_fault_wrap);
    try c.bytes(&.{ op.drop, 0x00, op.end }); // unreachable if fault somehow returned

    // if (dst > src && dst - src < len) { backward copy } else { forward copy }
    try c.bytes(&.{ op.local_get, 0, op.local_get, 1, op.i64_gt_u, op.@"if", op.void_block });
    try c.bytes(&.{ op.local_get, 0, op.local_get, 1, op.i64_sub, op.local_get, 2, op.i64_lt_u, op.@"if", op.void_block });
    try c.bytes(&.{ op.local_get, 0, op.local_get, 2, op.i64_add, op.local_set, 0 });
    try c.bytes(&.{ op.local_get, 1, op.local_get, 2, op.i64_add, op.local_set, 1 });
    try c.bytes(&.{ op.block, op.void_block, op.loop, op.void_block });
    try c.bytes(&.{ op.local_get, 2, op.i64_eqz, op.br_if, 1 });
    // chunk = ((dst - 1) & 0xfff) + 1
    try c.bytes(&.{ op.local_get, 0, op.i64_const, 1, op.i64_sub, op.i64_const });
    try c.sleb(page_mask);
    try c.bytes(&.{ op.i64_and, op.i64_const, 1, op.i64_add, op.local_set, 5 });
    // tmp = ((src - 1) & 0xfff) + 1; if (tmp < chunk) chunk = tmp
    try c.bytes(&.{ op.local_get, 1, op.i64_const, 1, op.i64_sub, op.i64_const });
    try c.sleb(page_mask);
    try c.bytes(&.{ op.i64_and, op.i64_const, 1, op.i64_add, op.local_tee, 6 });
    try c.bytes(&.{ op.local_get, 5, op.i64_lt_u, op.@"if", op.void_block, op.local_get, 6, op.local_set, 5, op.end });
    // if (len < chunk) chunk = len
    try c.bytes(&.{ op.local_get, 2, op.local_get, 5, op.i64_lt_u, op.@"if", op.void_block, op.local_get, 2, op.local_set, 5, op.end });
    // Compute candidate tmp_dst = dst - chunk, tmp_src = src - chunk before faulting
    try c.bytes(&.{ op.local_get, 0, op.local_get, 5, op.i64_sub, op.local_set, 7 });
    try c.bytes(&.{ op.local_get, 1, op.local_get, 5, op.i64_sub, op.local_set, 6 });
    try emitPtCheckOrFaultRetry(&c, f_fault_wrap, 7, 3, true);
    try emitPtCheckOrFaultRetry(&c, f_fault_wrap, 6, 4, false);
    try emitPaFromPfn(&c, 7, 3);
    try emitPaFromPfn(&c, 6, 4);
    try c.bytes(&.{ op.local_get, 5, 0xfc, 10, 0, 0 });
    try c.bytes(&.{ op.local_get, 7, op.local_set, 0 });
    try c.bytes(&.{ op.local_get, 6, op.local_set, 1 });
    try c.bytes(&.{ op.local_get, 2, op.local_get, 5, op.i64_sub, op.local_set, 2, op.br, 0, op.end, op.end, op.@"return", op.end, op.end });

    // Forward loop:
    try c.bytes(&.{ op.block, op.void_block, op.loop, op.void_block });
    try c.bytes(&.{ op.local_get, 2, op.i64_eqz, op.br_if, 1 });
    // chunk = 4096 - (dst & 0xfff)
    try c.byte(op.i64_const);
    try c.sleb(page_size);
    try c.bytes(&.{ op.local_get, 0, op.i64_const });
    try c.sleb(page_mask);
    try c.bytes(&.{ op.i64_and, op.i64_sub, op.local_set, 5 });
    // tmp = 4096 - (src & 0xfff); if (tmp < chunk) chunk = tmp
    try c.byte(op.i64_const);
    try c.sleb(page_size);
    try c.bytes(&.{ op.local_get, 1, op.i64_const });
    try c.sleb(page_mask);
    try c.bytes(&.{ op.i64_and, op.i64_sub, op.local_tee, 6 });
    try c.bytes(&.{ op.local_get, 5, op.i64_lt_u, op.@"if", op.void_block, op.local_get, 6, op.local_set, 5, op.end });
    // if (len < chunk) chunk = len
    try c.bytes(&.{ op.local_get, 2, op.local_get, 5, op.i64_lt_u, op.@"if", op.void_block, op.local_get, 2, op.local_set, 5, op.end });
    try emitPtCheckOrFaultRetry(&c, f_fault_wrap, 0, 3, true);
    try emitPtCheckOrFaultRetry(&c, f_fault_wrap, 1, 4, false);
    try emitPaFromPfn(&c, 0, 3);
    try emitPaFromPfn(&c, 1, 4);
    try c.bytes(&.{ op.local_get, 5, 0xfc, 10, 0, 0 });
    try c.bytes(&.{ op.local_get, 0, op.local_get, 5, op.i64_add, op.local_set, 0 });
    try c.bytes(&.{ op.local_get, 1, op.local_get, 5, op.i64_add, op.local_set, 1 });
    try c.bytes(&.{ op.local_get, 2, op.local_get, 5, op.i64_sub, op.local_set, 2, op.br, 0, op.end, op.end });
    return buildHelperBody(arena, &decls, c.out.items);
}

// ---------------------------------------------------------------------------
// Section rewriters (elem, global, name, data)
// ---------------------------------------------------------------------------

fn shiftFuncIdx(idx: u32, orig_nimpf: u32) u32 {
    return if (idx >= orig_nimpf) idx + 1 else idx;
}

fn rewriteConstExprShiftFuncs(r: *Reader, out: *Writer, orig_nimpf: u32) !void {
    while (true) {
        const start = r.pos;
        const c = try r.byte();
        if (c == op.end) {
            try out.byte(op.end);
            return;
        }
        if (c == op.ref_func) {
            const fi = try r.uleb(u32);
            try out.byte(op.ref_func);
            try out.uleb(shiftFuncIdx(fi, orig_nimpf));
            continue;
        }
        switch (c) {
            0x23, 0x41, 0x42, 0xd0 => try r.skipLeb(),
            0x43 => _ = try r.take(4),
            0x44 => _ = try r.take(8),
            0x6a, 0x6b, 0x6c, 0x7c, 0x7d, 0x7e => {},
            0xfd => {
                const k = try r.uleb(u32);
                if (k == 12) _ = try r.take(16);
            },
            else => return error.UnsupportedWasmConstExpr,
        }
        try out.bytes(r.buf[start..r.pos]);
    }
}

fn rewriteGlobalSection(arena: std.mem.Allocator, payload: []const u8, orig_nimpf: u32) ![]u8 {
    var r: Reader = .{ .buf = payload };
    var w: Writer = .{ .gpa = arena };
    const n = try r.uleb(u32);
    try w.uleb(n + 1); // +1 for internal mutable i64 $g_mmu_epoch
    for (0..n) |_| {
        try w.byte(try r.byte()); // valtype
        try w.byte(try r.byte()); // mutability
        try rewriteConstExprShiftFuncs(&r, &w, orig_nimpf);
    }
    // Append mutable i64 $g_mmu_epoch = 0
    try w.bytes(&.{ op.val_i64, 0x01, op.i64_const, 0x00, op.end });
    return w.out.toOwnedSlice(arena);
}

fn rewriteElemSection(arena: std.mem.Allocator, payload: []const u8, orig_nimpf: u32) ![]u8 {
    var r: Reader = .{ .buf = payload };
    var w: Writer = .{ .gpa = arena };
    const count = try r.uleb(u32);
    try w.uleb(count);
    for (0..count) |_| {
        const flags = try r.uleb(u32);
        try w.uleb(flags);
        if (flags & 1 == 0) {
            // Active segment
            if (flags & 2 != 0) try w.uleb(try r.uleb(u32)); // tableidx
            try rewriteConstExprShiftFuncs(&r, &w, orig_nimpf); // offset expr
        }
        if (flags & 3 != 0) {
            // elemkind or reftype
            try w.byte(try r.byte());
        }
        const n = try r.uleb(u32);
        try w.uleb(n);
        if (flags & 4 == 0) {
            // vector of funcidx
            for (0..n) |_| {
                try w.uleb(shiftFuncIdx(try r.uleb(u32), orig_nimpf));
            }
        } else {
            // vector of expr
            for (0..n) |_| {
                try rewriteConstExprShiftFuncs(&r, &w, orig_nimpf);
            }
        }
    }
    return w.out.toOwnedSlice(arena);
}

fn rewriteNameSection(arena: std.mem.Allocator, body: []const u8, orig_nimpf: u32) ![]u8 {
    var r: Reader = .{ .buf = body };
    var w: Writer = .{ .gpa = arena };
    while (!r.atEnd()) {
        const sub_id = try r.byte();
        const sub_len = try r.uleb(usize);
        const sub_data = try r.take(sub_len);
        if (sub_id == 1) { // function names
            var sr: Reader = .{ .buf = sub_data };
            var sw: Writer = .{ .gpa = arena };
            const n = try sr.uleb(u32);
            try sw.uleb(n);
            for (0..n) |_| {
                const idx = try sr.uleb(u32);
                const nm = try sr.name();
                try sw.uleb(shiftFuncIdx(idx, orig_nimpf));
                try sw.name(nm);
            }
            try w.byte(sub_id);
            try w.uleb(sw.out.items.len);
            try w.bytes(sw.out.items);
        } else if (sub_id == 2) { // local names: drop since we append locals
            continue;
        } else {
            try w.byte(sub_id);
            try w.uleb(sub_data.len);
            try w.bytes(sub_data);
        }
    }
    return w.out.toOwnedSlice(arena);
}

fn rewriteDataSection(
    arena: std.mem.Allocator,
    payload: []const u8,
    orig_nimpf: u32,
    active_segs: *std.ArrayList(ActiveDataSeg),
) !struct { bytes: []u8, seg_count: u32 } {
    var r: Reader = .{ .buf = payload };
    var w: Writer = .{ .gpa = arena };
    const count = try r.uleb(u32);
    try w.uleb(count);
    for (0..count) |i| {
        const mode = try r.uleb(u32);
        if (mode == 0 or mode == 2) {
            if (mode == 2) _ = try r.uleb(u32); // memidx
            var expr_w: Writer = .{ .gpa = arena };
            try rewriteConstExprShiftFuncs(&r, &expr_w, orig_nimpf);
            // Strip trailing 0x0b
            const expr_no_end = expr_w.out.items[0 .. expr_w.out.items.len - 1];
            const data_len = try r.uleb(u32);
            const data = try r.take(data_len);
            try active_segs.append(arena, .{
                .seg_idx = @intCast(i),
                .offset_expr = expr_no_end,
                .data_len = data_len,
            });
            // Emit as passive (mode = 1)
            try w.uleb(1);
            try w.uleb(data_len);
            try w.bytes(data);
        } else if (mode == 1) {
            const data_len = try r.uleb(u32);
            const data = try r.take(data_len);
            try w.uleb(1);
            try w.uleb(data_len);
            try w.bytes(data);
        } else {
            return error.UnsupportedWasmDataSegment;
        }
    }
    return .{ .bytes = try w.out.toOwnedSlice(arena), .seg_count = count };
}

fn buildBranchHintSection(arena: std.mem.Allocator, entries: []const BranchHintEntry) ![]u8 {
    var w: Writer = .{ .gpa = arena };
    try w.uleb(entries.len);
    for (entries) |e| {
        try w.uleb(e.func_idx);
        try w.uleb(e.offsets.len);
        for (e.offsets) |packed_off| {
            try w.uleb(packed_off & ~HINT_LIKELY_BIT);
            try w.byte(1); // 1 byte hint value
            try w.byte(if ((packed_off & HINT_LIKELY_BIT) != 0) 1 else 0);
        }
    }
    return w.out.toOwnedSlice(arena);
}

fn parseIncomingBranchHints(
    arena: std.mem.Allocator,
    body: []const u8,
    orig_nimpf: u32,
    n_orig_defs: usize,
) ![][]u32 {
    const out = try arena.alloc([]u32, n_orig_defs);
    @memset(out, &.{});
    var r: Reader = .{ .buf = body };
    const nfuncs = try r.uleb(u32);
    for (0..nfuncs) |_| {
        const fidx = try r.uleb(u32);
        const nh = try r.uleb(u32);
        var list: std.ArrayList(u32) = .empty;
        for (0..nh) |_| {
            const off = try r.uleb(u32);
            const hlen = try r.uleb(usize);
            const hbytes = try r.take(hlen);
            if (hlen == 1 and fidx >= orig_nimpf and fidx - orig_nimpf < n_orig_defs) {
                const packed_v: u32 = off | (if (hbytes[0] != 0) HINT_LIKELY_BIT else 0);
                try list.append(arena, packed_v);
            }
        }
        if (fidx >= orig_nimpf and fidx - orig_nimpf < n_orig_defs) {
            out[fidx - orig_nimpf] = try list.toOwnedSlice(arena);
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// Main entry point
// ---------------------------------------------------------------------------

/// Rewrite a linked PIC wasm64 program (after `wasm_pic` and optional Asyncify)
/// to run inside an isolated 4 GiB software-MMU virtual address space.
/// The caller owns `Result.bytes`.
pub fn instrumentProgram(gpa: std.mem.Allocator, wasm: []const u8) !Result {
    if (wasm.len < 8 or !std.mem.eql(u8, wasm[0..8], "\x00asm\x01\x00\x00\x00"))
        return error.InvalidWasmMagic;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Parse all top-level sections.
    var raw_secs: std.ArrayList(RawSection) = .empty;
    var sr: Reader = .{ .buf = wasm, .pos = 8 };
    while (!sr.atEnd()) {
        const id: Section = @fromBackingInt(@intCast(try sr.byte()));
        const payload = try sr.take(try sr.uleb(usize));
        var rs: RawSection = .{ .id = id, .payload = payload };
        if (id == .custom) {
            var cr: Reader = .{ .buf = payload };
            rs.custom_name = try cr.name();
            rs.custom_body = payload[cr.pos..];
        }
        try raw_secs.append(arena, rs);
    }

    // 2. Inspect dylink.0, types, imports, function types, globals, exports, start.
    var dylink: DylinkInfo = .{};
    var has_dylink = false;
    var types: std.ArrayList(FuncType) = .empty;
    var imp_func_types: std.ArrayList(u32) = .empty;
    var def_func_types: std.ArrayList(u32) = .empty;
    var orig_start: ?u32 = null;
    var apply_relocs_orig: ?u32 = null;
    var f_preempt: ?u32 = null;
    var g_memory_base: ?u32 = null;
    var g_stack_pointer: ?u32 = null;
    var orig_nimp_globals: u32 = 0;
    var orig_ndef_globals: u32 = 0;
    var has_table_import = false;
    var table_import_flags: u8 = 0x05; // default table64 with max
    var orig_data_count: ?u32 = null;

    for (raw_secs.items) |rs| {
        var r: Reader = .{ .buf = rs.payload };
        switch (rs.id) {
            .custom => {
                if (rs.custom_name) |cn| {
                    if (std.mem.eql(u8, cn, "dylink.0")) {
                        dylink = try parseDylink(rs.custom_body);
                        has_dylink = true;
                    }
                }
            },
            .type => {
                const n = try r.uleb(u32);
                for (0..n) |_| {
                    if (try r.byte() != 0x60) return error.UnsupportedWasmType;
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
                    const mod = try r.name();
                    const field = try r.name();
                    const kind: ExternalKind = @fromBackingInt(@intCast(try r.byte()));
                    switch (kind) {
                        .func => {
                            const fidx: u32 = @intCast(imp_func_types.items.len);
                            try imp_func_types.append(arena, try r.uleb(u32));
                            if (std.mem.eql(u8, mod, "env") and std.mem.eql(u8, field, "kw_uk_preempt")) {
                                f_preempt = fidx;
                            }
                        },
                        .table => {
                            _ = try r.byte(); // reftype
                            const lflags = try r.byte();
                            try r.skipLeb();
                            if (lflags & 1 != 0) try r.skipLeb();
                            if (std.mem.eql(u8, mod, "env") and std.mem.eql(u8, field, "__indirect_function_table")) {
                                has_table_import = true;
                                table_import_flags = (lflags & 0x04) | 0x01; // preserve table64 bit + has_max
                            }
                        },
                        .memory => try r.skipLimits(),
                        .global => {
                            const gidx = orig_nimp_globals;
                            orig_nimp_globals += 1;
                            const gval = try r.byte();
                            const gmut = try r.byte();
                            if (std.mem.eql(u8, mod, "env") and gval == op.val_i64) {
                                if (gmut == 0 and std.mem.eql(u8, field, "__memory_base")) {
                                    g_memory_base = gidx;
                                } else if (std.mem.eql(u8, field, "__stack_pointer")) {
                                    g_stack_pointer = gidx;
                                }
                            }
                        },
                        .tag => {
                            _ = try r.byte();
                            try r.skipLeb();
                        },
                        _ => return error.UnsupportedWasmImport,
                    }
                }
            },
            .function => {
                const n = try r.uleb(u32);
                for (0..n) |_| try def_func_types.append(arena, try r.uleb(u32));
            },
            .global => {
                orig_ndef_globals = try r.uleb(u32);
            },
            .@"export" => {
                const n = try r.uleb(u32);
                for (0..n) |_| {
                    const nm = try r.name();
                    const kind: ExternalKind = @fromBackingInt(@intCast(try r.byte()));
                    const idx = try r.uleb(u32);
                    if (kind == .func and std.mem.eql(u8, nm, "__wasm_apply_data_relocs")) {
                        apply_relocs_orig = idx;
                    }
                }
            },
            .start => orig_start = try r.uleb(u32),
            .datacount => orig_data_count = try r.uleb(u32),
            else => {},
        }
    }

    const orig_nimpf: u32 = @intCast(imp_func_types.items.len);
    const n_orig_defs: u32 = @intCast(def_func_types.items.len);
    const g_mmu_epoch: u32 = orig_nimp_globals + orig_ndef_globals;

    // 3. Ensure helper function types exist.
    const ensureType = struct {
        fn f(a: std.mem.Allocator, list: *std.ArrayList(FuncType), p: []const u8, res: []const u8) !u32 {
            for (list.items, 0..) |ft, i| {
                if (std.mem.eql(u8, ft.params, p) and std.mem.eql(u8, ft.results, res)) return @intCast(i);
            }
            const idx: u32 = @intCast(list.items.len);
            try list.append(a, .{ .params = p, .results = res });
            return idx;
        }
    }.f;

    const t_fault = try ensureType(arena, &types, &.{ op.val_i64, op.val_i32 }, &.{op.val_i32});
    const t_void = try ensureType(arena, &types, &.{}, &.{});
    const t_clone = try ensureType(arena, &types, &.{op.val_i64}, &.{op.val_i32});
    const t_call_clone = try ensureType(arena, &types, &.{ op.val_i64, op.val_i64 }, &.{op.val_i32});
    const t_sighandler = try ensureType(arena, &types, &.{op.val_i32}, &.{});
    const t_call_sighandler = try ensureType(arena, &types, &.{ op.val_i64, op.val_i32 }, &.{});
    const t_sigaction = try ensureType(arena, &types, &.{ op.val_i32, op.val_i64, op.val_i64 }, &.{});
    const t_call_sigaction = try ensureType(arena, &types, &.{ op.val_i64, op.val_i32, op.val_i64, op.val_i64 }, &.{});
    const t_memcpy = try ensureType(arena, &types, &.{ op.val_i64, op.val_i64, op.val_i64 }, &.{});
    const t_memset = try ensureType(arena, &types, &.{ op.val_i64, op.val_i32, op.val_i64 }, &.{});
    const t_load_i32 = try ensureType(arena, &types, &.{op.val_i64}, &.{op.val_i32});
    const t_load_i64 = try ensureType(arena, &types, &.{op.val_i64}, &.{op.val_i64});
    const t_load_v128 = try ensureType(arena, &types, &.{op.val_i64}, &.{op.val_v128});
    const t_store_i32 = try ensureType(arena, &types, &.{ op.val_i64, op.val_i32 }, &.{});
    const t_store_i64 = try ensureType(arena, &types, &.{ op.val_i64, op.val_i64 }, &.{});
    const t_store_v128 = try ensureType(arena, &types, &.{ op.val_i64, op.val_v128 }, &.{});
    const t_load_off_i32 = try ensureType(arena, &types, &.{ op.val_i64, op.val_i32 }, &.{op.val_i32});
    const t_load_off_i64 = try ensureType(arena, &types, &.{ op.val_i64, op.val_i32 }, &.{op.val_i64});
    const t_store_off_i32 = try ensureType(arena, &types, &.{ op.val_i64, op.val_i32, op.val_i32 }, &.{});
    const t_store_off_i64 = try ensureType(arena, &types, &.{ op.val_i64, op.val_i64, op.val_i32 }, &.{});

    // Helper function indices (after all orig imports + 1 new fault import + all orig defs).
    const new_nimpf = orig_nimpf + 1;
    const hbase = new_nimpf + n_orig_defs;
    const h: Helpers = .{
        .f_fault = orig_nimpf,
        .f_fault_wrap = hbase + 0,
        .f_init_data = hbase + 1,
        .f_call_clone = hbase + 2,
        .f_call_sighandler = hbase + 3,
        .f_call_sigaction = hbase + 4,
        .f_memcpy = hbase + 5,
        .f_memset = hbase + 6,
        .f_load8_u = hbase + 7,
        .f_load16_u = hbase + 8,
        .f_load32 = hbase + 9,
        .f_load64 = hbase + 10,
        .f_load128 = hbase + 11,
        .f_store8 = hbase + 12,
        .f_store16 = hbase + 13,
        .f_store32 = hbase + 14,
        .f_store64 = hbase + 15,
        .f_store128 = hbase + 16,
        .f_xlate_r = hbase + 17,
        .f_xlate_w = hbase + 18,
        .f_load8_u_fast = hbase + 19,
        .f_load16_u_fast = hbase + 20,
        .f_load32_fast = hbase + 21,
        .f_load64_fast = hbase + 22,
        .f_store8_fast = hbase + 23,
        .f_store16_fast = hbase + 24,
        .f_store32_fast = hbase + 25,
        .f_store64_fast = hbase + 26,
        .f_load8_u_off_fast = hbase + 27,
        .f_load16_u_off_fast = hbase + 28,
        .f_load32_off_fast = hbase + 29,
        .f_load64_off_fast = hbase + 30,
        .f_store8_off_fast = hbase + 31,
        .f_store16_off_fast = hbase + 32,
        .f_store32_off_fast = hbase + 33,
        .f_store64_off_fast = hbase + 34,
        .g_mmu_epoch = g_mmu_epoch,
        .g_memory_base = g_memory_base,
        .t_clone = t_clone,
        .t_sighandler = t_sighandler,
        .t_sigaction = t_sigaction,
    };
    const helper_types = [_]u32{
        t_fault,          t_void,          t_call_clone,    t_call_sighandler,
        t_call_sigaction, t_memcpy,        t_memset,        t_load_i32,
        t_load_i32,       t_load_i32,      t_load_i64,      t_load_v128,
        t_store_i32,      t_store_i32,     t_store_i32,     t_store_i64,
        t_store_v128,     t_load_i64,      t_load_i64,
        // Fast-path compact helpers (zero-offset, then +i32 offset)
        t_load_i32,       t_load_i32,      t_load_i32,      t_load_i64,
        t_store_i32,      t_store_i32,     t_store_i32,     t_store_i64,
        t_load_off_i32,   t_load_off_i32,  t_load_off_i32,  t_load_off_i64,
        t_store_off_i32,  t_store_off_i32, t_store_off_i32, t_store_off_i64,
    };

    // 4. Parse original code bodies & compute leaf-no-kernel fixed point.
    var orig_bodies_decls = try arena.alloc([]const u8, n_orig_defs);
    var orig_bodies_decls_full_len = try arena.alloc(usize, n_orig_defs);
    var orig_bodies_groups = try arena.alloc(u32, n_orig_defs);
    var orig_bodies_nlocals = try arena.alloc(u32, n_orig_defs);
    var orig_bodies_code = try arena.alloc([]const u8, n_orig_defs);
    var found_code = false;
    var in_hints: [][]u32 = try arena.alloc([]u32, n_orig_defs);
    @memset(in_hints, &.{});

    for (raw_secs.items) |rs| {
        if (rs.id == .custom) {
            if (rs.custom_name) |cn| {
                if (std.mem.eql(u8, cn, "metadata.code.branch_hint")) {
                    in_hints = parseIncomingBranchHints(arena, rs.custom_body, orig_nimpf, n_orig_defs) catch in_hints;
                }
            }
            continue;
        }
        if (rs.id != .code) continue;
        found_code = true;
        var r: Reader = .{ .buf = rs.payload };
        const n = try r.uleb(u32);
        if (n != n_orig_defs) return error.MalformedWasmCode;
        for (0..n) |fi| {
            const blen = try r.uleb(usize);
            const body = try r.take(blen);
            var br: Reader = .{ .buf = body };
            const ngroups = try br.uleb(u32);
            const dstart = br.pos;
            var nloc: u32 = 0;
            for (0..ngroups) |_| {
                nloc += try br.uleb(u32);
                _ = try br.byte();
            }
            orig_bodies_groups[fi] = ngroups;
            orig_bodies_decls[fi] = body[dstart..br.pos];
            orig_bodies_decls_full_len[fi] = br.pos;
            orig_bodies_nlocals[fi] = nloc;
            orig_bodies_code[fi] = body[br.pos..];
        }
    }
    if (!found_code and n_orig_defs > 0) return error.MalformedWasmCode;

    // Call-graph fixed point: `leaf_no_kernel_defs[fi]` is true iff function `fi`
    // (and everything it can call) performs NO memory ops, NO imported calls, and
    // NO indirect calls — hence cannot fault, preempt, or mutate `env.pt`.
    const leaf_no_kernel_defs = try arena.alloc(bool, n_orig_defs);
    var callees = try arena.alloc(std.ArrayList(u32), n_orig_defs);
    var fn_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer fn_arena_state.deinit();
    for (0..n_orig_defs) |fi| {
        _ = fn_arena_state.reset(.retain_capacity);
        const fn_arena = fn_arena_state.allocator();
        leaf_no_kernel_defs[fi] = true;
        callees[fi] = .empty;
        const scan_ops = try parseOps(fn_arena, orig_bodies_code[fi]);
        for (scan_ops) |item| {
            const c = item.opcode;
            if ((c >= 0x28 and c <= 0x3e) or
                (c == 0xfc and (item.subop == 8 or item.subop == 10 or item.subop == 11)) or
                (c == 0xfd and isSimdMemOp(item.subop)) or
                (c == 0xfe and item.subop != 0x03))
            {
                leaf_no_kernel_defs[fi] = false;
            } else if (c == op.call_indirect or c == op.return_call_indirect) {
                leaf_no_kernel_defs[fi] = false;
            } else if (c == op.call or c == op.return_call) {
                if (item.imm_u32 < orig_nimpf) {
                    leaf_no_kernel_defs[fi] = false;
                } else {
                    try callees[fi].append(arena, item.imm_u32 - orig_nimpf);
                }
            }
        }
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (0..n_orig_defs) |fi| {
            if (!leaf_no_kernel_defs[fi]) continue;
            for (callees[fi].items) |callee_def| {
                if (!leaf_no_kernel_defs[callee_def]) {
                    leaf_no_kernel_defs[fi] = false;
                    changed = true;
                    break;
                }
            }
        }
    }

    // 5. Rewrite data section early so we know active_segs before building __rk_init_data!
    var active_segs: std.ArrayList(ActiveDataSeg) = .empty;
    var rewritten_data_sec: ?[]u8 = null;
    var data_seg_count: u32 = orig_data_count orelse 0;
    for (raw_secs.items) |rs| {
        if (rs.id == .data) {
            const res = try rewriteDataSection(arena, rs.payload, orig_nimpf, &active_segs);
            rewritten_data_sec = res.bytes;
            data_seg_count = res.seg_count;
        }
    }

    // 6. Rewrite every original function body and collect branch hints!
    var total_orig_code_bytes: usize = 0;
    for (orig_bodies_code) |bc| total_orig_code_bytes += bc.len;
    // Huge compiler/linker binaries (> 24 MiB of input code, e.g. self-hosted lld/zig)
    // use compact out-of-line MMU helpers across the module so the output stays compact
    // (well below V8/unkernel module cache budgets).
    const module_compact = total_orig_code_bytes > 24 * 1024 * 1024;

    var stats: Stats = .{};
    var code_sec_w: Writer = .{ .gpa = gpa };
    defer code_sec_w.out.deinit(gpa);
    try code_sec_w.uleb(n_orig_defs + helper_types.len);
    var all_hints: std.ArrayList(BranchHintEntry) = .empty;
    var resolved_inval: std.ArrayList(u32) = .empty;
    defer resolved_inval.deinit(gpa);

    const resolveLive = struct {
        fn f(a: std.mem.Allocator, out_list: *std.ArrayList(u32), cur_idx: usize, lc: LiveCaches, groups: []const Group) ![]const u32 {
            out_list.clearRetainingCapacity();
            for (lc.group_idxs) |gidx| {
                const g = groups[gidx];
                if (g.pb_local != 0 and g.last_use_idx > cur_idx) try out_list.append(a, g.pb_local);
            }
            return out_list.items;
        }
    }.f;

    for (0..n_orig_defs) |fi| {
        _ = fn_arena_state.reset(.retain_capacity);
        const fn_arena = fn_arena_state.allocator();
        const orig_code = orig_bodies_code[fi];
        const ops = try parseOps(fn_arena, orig_code);
        const nparams: u32 = @intCast(types.items[def_func_types.items[fi]].params.len);
        const is_apply_relocs = apply_relocs_orig != null and (orig_nimpf + @as(u32, @intCast(fi))) == apply_relocs_orig.?;
        const compact = module_compact or is_apply_relocs or orig_code.len >= compact_func_threshold or orig_bodies_nlocals[fi] >= compact_locals_threshold;

        // Check if this function has ANY memory op at all.
        var has_mem_op = false;
        for (ops) |item| {
            if ((item.opcode >= 0x28 and item.opcode <= 0x3e) or
                (item.opcode == 0xfc and (item.subop == 8 or item.subop == 10 or item.subop == 11)) or
                (item.opcode == 0xfd and isSimdMemOp(item.subop)) or
                (item.opcode == 0xfe and item.subop != 0x03))
            {
                has_mem_op = true;
                break;
            }
        }
        if (compact and has_mem_op) stats.compact_funcs += 1;

        var plan: FuncPlan = if (has_mem_op and !compact)
            try planFunction(fn_arena, ops, orig_code, imp_func_types.items, def_func_types.items, types.items, leaf_no_kernel_defs, f_preempt, g_memory_base, g_stack_pointer, nparams)
        else .{
            .sites = &.{},
            .groups = &.{},
            .poll_ifs = &.{},
            .inval_at = &.{},
            .epoch_check_after = &.{},
        };

        // Allocate fixed temps + PB locals + optional saved_epoch local.
        const temp_base = nparams + orig_bodies_nlocals[fi];
        // Fixed temps (10 locals):
        //   +0: A (i64), +1: I64A (i64), +2: I64B (i64)
        //   +3: P (i32), +4: I32A (i32), +5: I32B / va32 (i32), +6: I32C / off (i32)
        //   +7: F32T (f32), +8: F64T (f64), +9: V128T (v128)
        const loc_a = temp_base + 0;
        const loc_i64a = temp_base + 1;
        const loc_i64b = temp_base + 2;
        const loc_p = temp_base + 3;
        const loc_i32a = temp_base + 4;
        const loc_i32b = temp_base + 5;
        const loc_i32c = temp_base + 6;
        const loc_f32 = temp_base + 7;
        const loc_f64 = temp_base + 8;
        const loc_v128 = temp_base + 9;
        const val_locs = [5]u32{ loc_i32a, loc_i64a, loc_f32, loc_f64, loc_v128 };

        var extra_i64: u32 = 0;
        for (plan.groups) |*g| {
            if (g.count >= 2) {
                g.pb_local = temp_base + 10 + extra_i64;
                extra_i64 += 1;
                stats.groups_created += 1;
                if (g.hoisted) stats.hoisted_groups += 1;
            }
        }
        // Only allocate saved_epoch if at least one call actually has live allocated caches used after the call!
        var any_real_epoch_check = false;
        if (plan.has_epoch_checks) {
            for (plan.epoch_check_after, 0..) |ec, ec_idx| {
                const locs = try resolveLive(gpa, &resolved_inval, ec_idx, ec, plan.groups);
                if (locs.len > 0) {
                    any_real_epoch_check = true;
                    break;
                }
            }
        }
        const loc_saved_epoch: u32 = if (any_real_epoch_check) blk: {
            const loc = temp_base + 10 + extra_i64;
            extra_i64 += 1;
            break :blk loc;
        } else 0;

        var decls_w: Writer = .{ .gpa = fn_arena };
        if (has_mem_op) {
            const extra_groups: u32 = if (extra_i64 > 0) 6 else 5;
            try decls_w.uleb(orig_bodies_groups[fi] + extra_groups);
            try decls_w.bytes(orig_bodies_decls[fi]);
            try decls_w.bytes(&.{ 3, op.val_i64, 4, op.val_i32, 1, op.val_f32, 1, op.val_f64, 1, op.val_v128 });
            if (extra_i64 > 0) {
                try decls_w.uleb(extra_i64);
                try decls_w.byte(op.val_i64);
            }
            stats.functions_rewritten += 1;
        } else {
            try decls_w.uleb(orig_bodies_groups[fi]);
            try decls_w.bytes(orig_bodies_decls[fi]);
        }
        const decls_len = decls_w.out.items.len;

        var fcode: Writer = .{ .gpa = fn_arena };
        var fhints: std.ArrayList(u32) = .empty;
        const fi_in_hints = in_hints[fi];
        var in_hi: usize = 0;
        const orig_dlen = orig_bodies_decls_full_len[fi];

        if (any_real_epoch_check) {
            try fcode.byte(op.global_get);
            try fcode.uleb(h.g_mmu_epoch);
            try fcode.byte(op.local_set);
            try fcode.uleb(loc_saved_epoch);
        }

        for (ops, 0..) |item, idx| {
            // Emit hoisted loop group inits right before `loop`.
            if (plan.before_loop_groups.get(idx)) |glist| {
                for (glist.items) |gidx| {
                    if (plan.groups[gidx].pb_local != 0) {
                        try emitGroupInit(&fcode, &h, plan.groups[gidx], loc_a, loc_p, loc_i32b, loc_i32c);
                    }
                }
            }

            // Forward incoming branch hints (e.g. from wasm_fork) at exact rewritten offset!
            var emitted_hint_here = false;
            if (in_hi < fi_in_hints.len) {
                const orig_off: u32 = @intCast(orig_dlen + item.start);
                while (in_hi < fi_in_hints.len and (fi_in_hints[in_hi] & ~HINT_LIKELY_BIT) < orig_off) : (in_hi += 1) {}
                if (in_hi < fi_in_hints.len and (fi_in_hints[in_hi] & ~HINT_LIKELY_BIT) == orig_off) {
                    const out_off: u32 = @intCast(decls_len + fcode.out.items.len);
                    try fhints.append(fn_arena, out_off | (fi_in_hints[in_hi] & HINT_LIKELY_BIT));
                    emitted_hint_here = true;
                    in_hi += 1;
                }
            }
            // Annotate wasm_pic's 1-in-4096 preempt poll `if` as unlikely (0) if not already hinted.
            if (!emitted_hint_here and plan.poll_ifs.len > idx and plan.poll_ifs[idx]) {
                try fhints.append(fn_arena, @intCast(decls_len + fcode.out.items.len));
            }

            const c = item.opcode;
            const live_here: []const u32 = if (plan.inval_at.len > idx)
                try resolveLive(gpa, &resolved_inval, idx, plan.inval_at[idx], plan.groups)
            else
                &.{};

            if (c == op.call or c == op.return_call or c == op.ref_func) {
                const is_imp_call = (c == op.call or c == op.return_call) and item.imm_u32 < orig_nimpf;
                const is_preempt_call = is_imp_call and f_preempt != null and item.imm_u32 == f_preempt.?;
                if (c == op.return_call and is_imp_call) {
                    try emitEpochBump(&fcode, h.g_mmu_epoch);
                }
                try fcode.byte(c);
                try fcode.uleb(shiftFuncIdx(item.imm_u32, orig_nimpf));
                if (c == op.call and is_imp_call) {
                    try emitEpochBump(&fcode, h.g_mmu_epoch);
                    if (is_preempt_call and plan.inval_at.len > idx) {
                        // Inside 1-in-4096 poll cold branch: re-warm hoisted PBs from fresh env.pt
                        // and zero non-hoisted live PBs!
                        const lc = plan.inval_at[idx];
                        for (lc.group_idxs) |gidx| {
                            const g = plan.groups[gidx];
                            if (g.pb_local == 0 or g.last_use_idx <= idx) continue;
                            if (g.hoisted) {
                                try emitGroupInit(&fcode, &h, g, loc_a, loc_p, loc_i32b, loc_i32c);
                            } else {
                                try fcode.bytes(&.{ op.i64_const, 0, op.local_set });
                                try fcode.uleb(g.pb_local);
                            }
                        }
                    } else if (live_here.len > 0) {
                        try emitInvalidateLocals(&fcode, live_here, null);
                    }
                } else if (c == op.call and plan.epoch_check_after.len > idx) {
                    const ec_locs = try resolveLive(gpa, &resolved_inval, idx, plan.epoch_check_after[idx], plan.groups);
                    if (ec_locs.len > 0) {
                        stats.epoch_checks += 1;
                        try fcode.byte(op.global_get);
                        try fcode.uleb(h.g_mmu_epoch);
                        try fcode.byte(op.local_get);
                        try fcode.uleb(loc_saved_epoch);
                        try fcode.byte(op.i64_ne);
                        try emitIfUnlikely(&fcode, &fhints, decls_len, op.void_block);
                        // Re-warm hoisted PBs from fresh env.pt (instead of leaving them 0 for the rest of the loop!)
                        // and zero non-hoisted live PBs.
                        for (plan.epoch_check_after[idx].group_idxs) |gidx| {
                            const g = plan.groups[gidx];
                            if (g.pb_local == 0 or g.last_use_idx <= idx) continue;
                            if (g.hoisted) {
                                try emitGroupInit(&fcode, &h, g, loc_a, loc_p, loc_i32b, loc_i32c);
                            } else {
                                try fcode.bytes(&.{ op.i64_const, 0, op.local_set });
                                try fcode.uleb(g.pb_local);
                            }
                        }
                        try fcode.byte(op.global_get);
                        try fcode.uleb(h.g_mmu_epoch);
                        try fcode.byte(op.local_set);
                        try fcode.uleb(loc_saved_epoch);
                        try fcode.byte(op.end);
                    }
                }
            } else if (c == op.call_indirect) {
                try fcode.bytes(orig_code[item.start..item.end]);
                if (plan.epoch_check_after.len > idx) {
                    const ec_locs = try resolveLive(gpa, &resolved_inval, idx, plan.epoch_check_after[idx], plan.groups);
                    if (ec_locs.len > 0) {
                        stats.epoch_checks += 1;
                        try fcode.byte(op.global_get);
                        try fcode.uleb(h.g_mmu_epoch);
                        try fcode.byte(op.local_get);
                        try fcode.uleb(loc_saved_epoch);
                        try fcode.byte(op.i64_ne);
                        try emitIfUnlikely(&fcode, &fhints, decls_len, op.void_block);
                        for (plan.epoch_check_after[idx].group_idxs) |gidx| {
                            const g = plan.groups[gidx];
                            if (g.pb_local == 0 or g.last_use_idx <= idx) continue;
                            if (g.hoisted) {
                                try emitGroupInit(&fcode, &h, g, loc_a, loc_p, loc_i32b, loc_i32c);
                            } else {
                                try fcode.bytes(&.{ op.i64_const, 0, op.local_set });
                                try fcode.uleb(g.pb_local);
                            }
                        }
                        try fcode.byte(op.global_get);
                        try fcode.uleb(h.g_mmu_epoch);
                        try fcode.byte(op.local_set);
                        try fcode.uleb(loc_saved_epoch);
                        try fcode.byte(op.end);
                    }
                }
            } else if (plan.sites.len > idx and plan.sites[idx] != null) {
                const sp = plan.sites[idx].?;
                switch (sp.kind) {
                    .single => {
                        stats.single_accesses += 1;
                        if (c == 0xfd) {
                            try emitSingleSimdOp(&fcode, &fhints, decls_len, &h, item, loc_a, loc_p, loc_i32b, loc_i32c, loc_v128, live_here, &stats);
                        } else {
                            try emitSingleScalarOp(&fcode, &fhints, decls_len, &h, item, loc_a, loc_i64b, loc_p, loc_i32b, loc_i32c, val_locs, live_here, sp.static_page_off, false, &stats);
                        }
                    },
                    .group_first => {
                        stats.grouped_accesses += 1;
                        const g = plan.groups[sp.group_idx];
                        try emitGroupInit(&fcode, &h, g, loc_a, loc_p, loc_i32b, loc_i32c);
                        try emitGroupedOp(&fcode, &fhints, decls_len, &h, item, g, sp.offset, loc_a, loc_p, loc_i32b, loc_i32c, val_locs, live_here, false, &stats);
                    },
                    .group_next => {
                        stats.grouped_accesses += 1;
                        const g = plan.groups[sp.group_idx];
                        const refill = g.hoisted and idx == g.last_site_idx;
                        try emitGroupedOp(&fcode, &fhints, decls_len, &h, item, g, sp.offset, loc_a, loc_p, loc_i32b, loc_i32c, val_locs, live_here, refill, &stats);
                    },
                }
            } else if (c >= 0x28 and c <= 0x3e) {
                // Compact mode scalar loads/stores (plan.sites is empty).
                stats.single_accesses += 1;
                try emitSingleScalarOp(&fcode, &fhints, decls_len, &h, item, loc_a, loc_i64b, loc_p, loc_i32b, loc_i32c, val_locs, &.{}, null, compact, &stats);
            } else if (c == 0xfd and isSimdMemOp(item.subop)) {
                stats.single_accesses += 1;
                try emitSingleSimdOp(&fcode, &fhints, decls_len, &h, item, loc_a, loc_p, loc_i32b, loc_i32c, loc_v128, live_here, &stats);
            } else if (c == 0xfc and item.subop == 10) { // memory.copy
                stats.bulk_ops += 1;
                try fcode.byte(op.call);
                try fcode.uleb(h.f_memcpy);
                if (live_here.len > 0) try emitInvalidateLocals(&fcode, live_here, null);
            } else if (c == 0xfc and item.subop == 11) { // memory.fill
                stats.bulk_ops += 1;
                try fcode.byte(op.call);
                try fcode.uleb(h.f_memset);
                if (live_here.len > 0) try emitInvalidateLocals(&fcode, live_here, null);
            } else if (c == 0xfc and item.subop == 8) { // memory.init
                stats.bulk_ops += 1;
                try emitMemoryInit(&fcode, &fhints, decls_len, &h, item.imm_u32, loc_a, loc_p, loc_i32a, loc_i32b, loc_i32c, live_here);
            } else if (c == 0xfe) { // atomics
                stats.atomic_ops += 1;
                try emitAtomicOp(&fcode, &fhints, decls_len, &h, item, loc_a, loc_p, loc_i32a, loc_i32b, loc_i64a, loc_i64b, live_here);
            } else {
                try fcode.bytes(orig_code[item.start..item.end]);
                if ((c == 0x07 or c == 0x19 or c == 0x0b or c == 0x18) and live_here.len > 0) {
                    try emitInvalidateLocals(&fcode, live_here, null);
                }
            }
        }

        const total_len = decls_w.out.items.len + fcode.out.items.len;
        try code_sec_w.uleb(total_len);
        try code_sec_w.bytes(decls_w.out.items);
        try code_sec_w.bytes(fcode.out.items);

        if (fhints.items.len > 0) {
            stats.branch_hints += fhints.items.len;
            try all_hints.append(arena, .{
                .func_idx = new_nimpf + @as(u32, @intCast(fi)),
                .offsets = try arena.dupe(u32, fhints.items),
            });
        }
    }

    // 7. Append helper function bodies!
    var init_hints: std.ArrayList(u32) = .empty;
    const orig_start_shifted = if (orig_start) |sf| shiftFuncIdx(sf, orig_nimpf) else null;
    const apply_relocs_shifted = if (apply_relocs_orig) |rf| shiftFuncIdx(rf, orig_nimpf) else null;
    const b_init_data = try buildInitDataHelper(arena, &h, orig_start_shifted, apply_relocs_shifted, active_segs.items, &init_hints);
    if (init_hints.items.len > 0) {
        stats.branch_hints += init_hints.items.len;
        try all_hints.append(arena, .{ .func_idx = h.f_init_data, .offsets = try init_hints.toOwnedSlice(arena) });
    }

    // _rk_call_clone(fn_idx: i64, arg: i64) -> i32
    var cw1: Writer = .{ .gpa = arena };
    try cw1.bytes(&.{ op.local_get, 1, op.local_get, 0, op.call_indirect });
    try cw1.uleb(h.t_clone);
    try cw1.byte(0);
    const b_call_clone = try buildHelperBody(arena, &.{0}, cw1.out.items);

    // _rk_call_sighandler(fn_idx: i64, sig: i32) -> ()
    var cw2: Writer = .{ .gpa = arena };
    try cw2.bytes(&.{ op.local_get, 1, op.local_get, 0, op.call_indirect });
    try cw2.uleb(h.t_sighandler);
    try cw2.byte(0);
    const b_call_sighandler = try buildHelperBody(arena, &.{0}, cw2.out.items);

    // _rk_call_sigaction(fn_idx: i64, sig: i32, info: i64, uc: i64) -> ()
    var cw3: Writer = .{ .gpa = arena };
    try cw3.bytes(&.{ op.local_get, 1, op.local_get, 2, op.local_get, 3, op.local_get, 0, op.call_indirect });
    try cw3.uleb(h.t_sigaction);
    try cw3.byte(0);
    const b_call_sigaction = try buildHelperBody(arena, &.{0}, cw3.out.items);

    const fast_specs = [_]struct {
        func_idx: u32,
        slow_idx: u32,
        nbytes: u32,
        is_store: bool,
        has_off: bool,
    }{
        .{ .func_idx = h.f_load8_u_fast, .slow_idx = h.f_load8_u, .nbytes = 1, .is_store = false, .has_off = false },
        .{ .func_idx = h.f_load16_u_fast, .slow_idx = h.f_load16_u, .nbytes = 2, .is_store = false, .has_off = false },
        .{ .func_idx = h.f_load32_fast, .slow_idx = h.f_load32, .nbytes = 4, .is_store = false, .has_off = false },
        .{ .func_idx = h.f_load64_fast, .slow_idx = h.f_load64, .nbytes = 8, .is_store = false, .has_off = false },
        .{ .func_idx = h.f_store8_fast, .slow_idx = h.f_store8, .nbytes = 1, .is_store = true, .has_off = false },
        .{ .func_idx = h.f_store16_fast, .slow_idx = h.f_store16, .nbytes = 2, .is_store = true, .has_off = false },
        .{ .func_idx = h.f_store32_fast, .slow_idx = h.f_store32, .nbytes = 4, .is_store = true, .has_off = false },
        .{ .func_idx = h.f_store64_fast, .slow_idx = h.f_store64, .nbytes = 8, .is_store = true, .has_off = false },
        .{ .func_idx = h.f_load8_u_off_fast, .slow_idx = h.f_load8_u, .nbytes = 1, .is_store = false, .has_off = true },
        .{ .func_idx = h.f_load16_u_off_fast, .slow_idx = h.f_load16_u, .nbytes = 2, .is_store = false, .has_off = true },
        .{ .func_idx = h.f_load32_off_fast, .slow_idx = h.f_load32, .nbytes = 4, .is_store = false, .has_off = true },
        .{ .func_idx = h.f_load64_off_fast, .slow_idx = h.f_load64, .nbytes = 8, .is_store = false, .has_off = true },
        .{ .func_idx = h.f_store8_off_fast, .slow_idx = h.f_store8, .nbytes = 1, .is_store = true, .has_off = true },
        .{ .func_idx = h.f_store16_off_fast, .slow_idx = h.f_store16, .nbytes = 2, .is_store = true, .has_off = true },
        .{ .func_idx = h.f_store32_off_fast, .slow_idx = h.f_store32, .nbytes = 4, .is_store = true, .has_off = true },
        .{ .func_idx = h.f_store64_off_fast, .slow_idx = h.f_store64, .nbytes = 8, .is_store = true, .has_off = true },
    };
    var fast_bodies: [fast_specs.len][]const u8 = undefined;
    for (fast_specs, 0..) |fs, i| {
        var fh: std.ArrayList(u32) = .empty;
        fast_bodies[i] = try buildCompactFastScalarHelper(arena, fs.slow_idx, fs.nbytes, fs.is_store, fs.has_off, &fh);
        if (fh.items.len > 0) {
            stats.branch_hints += fh.items.len;
            try all_hints.append(arena, .{ .func_idx = fs.func_idx, .offsets = try fh.toOwnedSlice(arena) });
        }
    }

    const helper_bodies = [_][]const u8{
        try buildFaultWrapHelper(arena, h.f_fault, h.g_mmu_epoch),
        b_init_data,
        b_call_clone,
        b_call_sighandler,
        b_call_sigaction,
        try buildMemcpyHelper(arena, h.f_fault_wrap),
        try buildMemsetHelper(arena, h.f_fault_wrap),
        try buildLoad8Helper(arena, h.f_fault_wrap),
        try buildLoadBytesHelper(arena, h.f_fault_wrap, 2, false),
        try buildLoadBytesHelper(arena, h.f_fault_wrap, 4, false),
        try buildLoadBytesHelper(arena, h.f_fault_wrap, 8, true),
        try buildLoad128Helper(arena, h.f_load64),
        try buildStore8Helper(arena, h.f_fault_wrap),
        try buildStoreBytesHelper(arena, h.f_fault_wrap, 2, false),
        try buildStoreBytesHelper(arena, h.f_fault_wrap, 4, false),
        try buildStoreBytesHelper(arena, h.f_fault_wrap, 8, true),
        try buildStore128Helper(arena, h.f_store64),
        try buildXlateHelper(arena, h.f_fault_wrap, false),
        try buildXlateHelper(arena, h.f_fault_wrap, true),
    };
    for (helper_bodies) |hb| {
        try code_sec_w.uleb(hb.len);
        try code_sec_w.bytes(hb);
    }
    for (fast_bodies) |fb| {
        try code_sec_w.uleb(fb.len);
        try code_sec_w.bytes(fb);
    }

    // 8. Assemble output module in valid Wasm section order!
    var out: Writer = .{ .gpa = gpa };
    errdefer out.out.deinit(gpa);
    try out.bytes("\x00asm\x01\x00\x00\x00");

    // Emit dylink.0 first (if present), followed immediately by "rekernel.mmu" custom section.
    var emitted_mmu_marker = false;
    var emitted_table = false;
    var emitted_global = false;
    var emitted_datacount = false;

    const emitPrivateTable = struct {
        fn f(a: std.mem.Allocator, o: *Writer, dl: DylinkInfo, tflags: u8, existing_payload: ?[]const u8) !void {
            var tw: Writer = .{ .gpa = a };
            const tbase: u64 = @max(dl.table_align, 1);
            const tsize: u64 = tbase + dl.table_size;
            if (existing_payload) |ep| {
                var tr: Reader = .{ .buf = ep };
                const old_n = try tr.uleb(u32);
                try tw.uleb(old_n + 1);
                try tw.bytes(&.{ op.funcref, tflags });
                try tw.uleb(tsize);
                try tw.uleb(tsize);
                try tw.bytes(ep[tr.pos..]);
            } else {
                try tw.uleb(1);
                try tw.bytes(&.{ op.funcref, tflags });
                try tw.uleb(tsize);
                try tw.uleb(tsize);
            }
            try o.section(.table, tw.out.items);
        }
    }.f;

    for (raw_secs.items) |rs| {
        // Insert private table section right after function section (before memory/tag/global/export) if module had no Section 4.
        if (has_table_import and !emitted_table and rs.id != .custom and @backingInt(rs.id) > @backingInt(Section.table)) {
            try emitPrivateTable(arena, &out, dylink, table_import_flags, null);
            emitted_table = true;
        }
        // Insert Section 6 (Global) with $g_mmu_epoch AFTER Section 13 (Tag) if module had no Section 6.
        if (!emitted_global and rs.id != .custom and rs.id != .tag and @backingInt(rs.id) > @backingInt(Section.global)) {
            try out.section(.global, &.{ 1, op.val_i64, 0x01, op.i64_const, 0x00, op.end });
            emitted_global = true;
        }
        // Insert datacount before code if active segments were converted and module lacked Section 12.
        if (!emitted_datacount and rs.id == .code and (orig_data_count != null or active_segs.items.len > 0)) {
            var dcw: Writer = .{ .gpa = arena };
            try dcw.uleb(data_seg_count);
            try out.section(.datacount, dcw.out.items);
            emitted_datacount = true;
        }
        // Insert metadata.code.branch_hint IMMEDIATELY before Section 10 (code)!
        if (rs.id == .code and all_hints.items.len > 0) {
            const bh = try buildBranchHintSection(arena, all_hints.items);
            try out.customSection("metadata.code.branch_hint", bh);
        }

        switch (rs.id) {
            .custom => {
                if (rs.custom_name) |cn| {
                    if (std.mem.eql(u8, cn, "metadata.code.branch_hint")) continue;
                    if (std.mem.eql(u8, cn, "name")) {
                        const nb = try rewriteNameSection(arena, rs.custom_body, orig_nimpf);
                        try out.customSection("name", nb);
                        continue;
                    }
                    try out.section(.custom, rs.payload);
                    if (!emitted_mmu_marker and std.mem.eql(u8, cn, "dylink.0")) {
                        try out.customSection(mmu_section_name, &.{2});
                        emitted_mmu_marker = true;
                    }
                } else {
                    try out.section(.custom, rs.payload);
                }
            },
            .type => {
                if (!emitted_mmu_marker and !has_dylink) {
                    try out.customSection(mmu_section_name, &.{2});
                    emitted_mmu_marker = true;
                }
                var tw: Writer = .{ .gpa = arena };
                try tw.uleb(types.items.len);
                for (types.items) |ft| {
                    try tw.byte(0x60);
                    try tw.uleb(ft.params.len);
                    try tw.bytes(ft.params);
                    try tw.uleb(ft.results.len);
                    try tw.bytes(ft.results);
                }
                try out.section(.type, tw.out.items);
            },
            .import => {
                var r: Reader = .{ .buf = rs.payload };
                var iw: Writer = .{ .gpa = arena };
                var kept: Writer = .{ .gpa = arena };
                const n = try r.uleb(u32);
                var kept_count: u32 = 0;
                for (0..n) |_| {
                    const start = r.pos;
                    const mod = try r.name();
                    const field = try r.name();
                    const kind: ExternalKind = @fromBackingInt(@intCast(try r.byte()));
                    switch (kind) {
                        .func => try r.skipLeb(),
                        .table => {
                            try r.skipLeb();
                            try r.skipLimits();
                        },
                        .memory => try r.skipLimits(),
                        .global => {
                            try r.skipLeb();
                            _ = try r.byte();
                        },
                        .tag => {
                            _ = try r.byte();
                            try r.skipLeb();
                        },
                        _ => return error.UnsupportedWasmImport,
                    }
                    if (kind == .table and std.mem.eql(u8, mod, "env") and std.mem.eql(u8, field, "__indirect_function_table")) {
                        continue;
                    }
                    try kept.bytes(rs.payload[start..r.pos]);
                    kept_count += 1;
                }
                // Append env.pt (memory 1: 8 MiB shared memory32) and env.kw_uk_mmu_fault (func).
                try kept.name("env");
                try kept.name(pt_memory_import);
                try kept.bytes(&.{ @backingInt(ExternalKind.memory), 0x03 }); // shared + has_max (32-bit)
                try kept.uleb(pt_mem_pages);
                try kept.uleb(pt_mem_pages);
                kept_count += 1;

                try kept.name("env");
                try kept.name(mmu_fault_import);
                try kept.byte(@backingInt(ExternalKind.func));
                try kept.uleb(t_fault);
                kept_count += 1;

                try iw.uleb(kept_count);
                try iw.bytes(kept.out.items);
                try out.section(.import, iw.out.items);
            },
            .function => {
                var fw: Writer = .{ .gpa = arena };
                try fw.uleb(n_orig_defs + helper_types.len);
                for (def_func_types.items) |ti| try fw.uleb(ti);
                for (helper_types) |ti| try fw.uleb(ti);
                try out.section(.function, fw.out.items);
            },
            .table => {
                if (has_table_import) {
                    try emitPrivateTable(arena, &out, dylink, table_import_flags, rs.payload);
                    emitted_table = true;
                } else {
                    try out.section(.table, rs.payload);
                }
            },
            .global => {
                const gb = try rewriteGlobalSection(arena, rs.payload, orig_nimpf);
                try out.section(.global, gb);
                emitted_global = true;
            },
            .@"export" => {
                var r: Reader = .{ .buf = rs.payload };
                var ew: Writer = .{ .gpa = arena };
                var entries: Writer = .{ .gpa = arena };
                const n = try r.uleb(u32);
                var count: u32 = 0;
                for (0..n) |_| {
                    const nm = try r.name();
                    const kind: ExternalKind = @fromBackingInt(@intCast(try r.byte()));
                    const idx = try r.uleb(u32);
                    // Drop __wasm_apply_data_relocs export: __rk_init_data calls it!
                    if (kind == .func and std.mem.eql(u8, nm, "__wasm_apply_data_relocs")) continue;
                    try entries.name(nm);
                    try entries.byte(@backingInt(kind));
                    try entries.uleb(if (kind == .func) shiftFuncIdx(idx, orig_nimpf) else idx);
                    count += 1;
                }
                const extra_exports = [_]struct { name: []const u8, idx: u32 }{
                    .{ .name = init_data_export, .idx = h.f_init_data },
                    .{ .name = call_clone_export, .idx = h.f_call_clone },
                    .{ .name = call_sighandler_export, .idx = h.f_call_sighandler },
                    .{ .name = call_sigaction_export, .idx = h.f_call_sigaction },
                };
                for (extra_exports) |ex| {
                    try entries.name(ex.name);
                    try entries.byte(@backingInt(ExternalKind.func));
                    try entries.uleb(ex.idx);
                    count += 1;
                }
                try ew.uleb(count);
                try ew.bytes(entries.out.items);
                try out.section(.@"export", ew.out.items);
            },
            .start => {
                // Removed: deferred into __rk_init_data!
            },
            .element => {
                const eb = try rewriteElemSection(arena, rs.payload, orig_nimpf);
                try out.section(.element, eb);
            },
            .datacount => {
                // Emitted right before code section above.
            },
            .code => {
                try out.section(.code, code_sec_w.out.items);
            },
            .data => {
                try out.section(.data, rewritten_data_sec.?);
            },
            else => try out.section(rs.id, rs.payload),
        }
    }

    return .{ .bytes = try out.out.toOwnedSlice(gpa), .stats = stats };
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn buildMinimalPicModule(gpa: std.mem.Allocator, body: []const u8) ![]u8 {
    var w: Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.bytes("\x00asm\x01\x00\x00\x00");
    // dylink.0: mem_size=64, mem_align=16(4), table_size=2, table_align=1(0)
    try w.customSection("dylink.0", &.{ 1, 4, 64, 4, 2, 0 });
    // type 0: (i64) -> (i32), type 1: () -> ()
    try w.section(.type, "\x02\x60\x01\x7e\x01\x7f\x60\x00\x00");
    // imports: env.memory (mem64 shared), env.__indirect_function_table (table64), env.__memory_base, env.__table_base, env.kw_uk_preempt
    var imp: Writer = .{ .gpa = gpa };
    defer imp.out.deinit(gpa);
    try imp.uleb(5);
    try imp.name("env");
    try imp.name("memory");
    try imp.bytes(&.{ 2, 0x07, 1, 16 }); // shared + has_max + mem64
    try imp.name("env");
    try imp.name("__indirect_function_table");
    try imp.bytes(&.{ 1, 0x70, 0x04, 0 }); // table64
    try imp.name("env");
    try imp.name("__memory_base");
    try imp.bytes(&.{ 3, 0x7e, 0 });
    try imp.name("env");
    try imp.name("__table_base");
    try imp.bytes(&.{ 3, 0x7e, 0 });
    try imp.name("env");
    try imp.name("kw_uk_preempt");
    try imp.bytes(&.{ 0, 1 });
    try w.section(.import, imp.out.items);

    // 1 defined func (idx 1): type 0
    try w.section(.function, "\x01\x00");
    // export _rk_start = func 1
    try w.section(.@"export", "\x01\x09_rk_start\x00\x01");
    // elem: active table 0 at global.get 1 (__table_base), func [1]
    try w.section(.element, "\x01\x00\x23\x01\x0b\x01\x01");
    // code: 1 body
    var cw: Writer = .{ .gpa = gpa };
    defer cw.out.deinit(gpa);
    try cw.uleb(1);
    try cw.uleb(body.len + 1);
    try cw.byte(0); // 0 local decls
    try cw.bytes(body);
    try w.section(.code, cw.out.items);
    // data: 1 active segment at global.get 0 (__memory_base) with 4 bytes
    try w.section(.data, "\x01\x00\x23\x00\x0b\x04ABCD");
    return w.out.toOwnedSlice(gpa);
}

test "instrumentProgram adds pt memory, fault import, private table, branch hints, and translates loads" {
    const gpa = testing.allocator;
    // local.get 0; i32.load align=2 offset=0; local.get 0; i32.load align=2 offset=4; i32.add; end
    const body = [_]u8{
        op.local_get, 0, op.i32_load, 2, 0,
        op.local_get, 0, op.i32_load, 2, 4,
        op.i32_add,   op.end,
    };
    const mod = try buildMinimalPicModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 1), res.stats.functions_rewritten);
    try testing.expectEqual(@as(usize, 1), res.stats.groups_created);
    try testing.expectEqual(@as(usize, 2), res.stats.grouped_accesses);
    try testing.expect(res.stats.branch_hints > 0);
    try testing.expect(std.mem.indexOf(u8, res.bytes, mmu_section_name) != null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, mmu_fault_import) != null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, init_data_export) != null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, call_clone_export) != null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "metadata.code.branch_hint") != null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "__indirect_function_table") == null);
}

test "instrumentProgram handles unaligned loads, bulk memory, and atomics" {
    const gpa = testing.allocator;
    // Unaligned i64.load (align=0), memory.fill, atomic i32.load, return 0
    const body = [_]u8{
        op.local_get, 0, op.i64_load, 0, 0, op.drop,
        op.local_get, 0, op.i32_const, 0, op.i64_const, 8, 0xfc, 11, 0,
        op.local_get, 0, 0xfe, 0x10, 2, 0,
        op.end,
    };
    const mod = try buildMinimalPicModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 1), res.stats.cross_page_guarded);
    try testing.expectEqual(@as(usize, 1), res.stats.bulk_ops);
    try testing.expectEqual(@as(usize, 1), res.stats.atomic_ops);
}

test "planFunction resets base offset after self-updating local.tee" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // local.get 0; i64.const -200 (0xb8 0x7e); i64.add; local.tee 0;
    // i64.load align=3 offset=112; drop;
    // local.get 0; i32.load8_u align=0 offset=50; end
    const body = [_]u8{
        op.local_get, 0, op.i64_const, 0xb8, 0x7e, op.i64_add, op.local_tee, 0,
        op.i64_load,  3, 112,          op.drop,
        op.local_get, 0, op.i32_load8_u, 0, 50,
        op.end,
    };
    const ops = try parseOps(arena, &body);
    const plan = try planFunction(arena, ops, &body, &.{}, &.{}, &.{}, &.{}, null, null, null, 1);
    try testing.expectEqual(@as(usize, 1), plan.groups.len);
    try testing.expectEqual(@as(u32, 0), plan.groups[0].base_local);
    try testing.expectEqual(@as(i64, 50), plan.groups[0].lo);
    try testing.expectEqual(@as(i64, 120), plan.groups[0].hi);
    try testing.expectEqual(@as(u32, 2), plan.groups[0].count);
}

test "planFunction invalidates live read groups on cold write fault (CoW safety)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Load from local 0 (+0), store to local 1 (+0), then load again from local 0 (+0).
    // Fast-path stores (pt_write[vpn] != 0) cannot CoW-relocate pages, while cold write faults
    // MUST record the live read group in `inval_at[store_idx]` so it is zeroed on fault!
    const body = [_]u8{
        op.local_get, 0, op.i32_load, 2, 0, op.drop,
        op.local_get, 1, op.i32_const, 42, op.i32_store, 2, 0,
        op.local_get, 0, op.i32_load, 2, 0,
        op.end,
    };
    const ops = try parseOps(arena, &body);
    const plan = try planFunction(arena, ops, &body, &.{}, &.{}, &.{}, &.{}, null, null, null, 2);
    // Find the store op index and verify the read group (group 0) is recorded for cold invalidation.
    var store_idx: ?usize = null;
    for (ops, 0..) |item, i| {
        if (item.opcode == op.i32_store) store_idx = i;
    }
    try testing.expect(store_idx != null);
    try testing.expect(plan.inval_at[store_idx.?].group_idxs.len >= 1);
    try testing.expectEqual(@as(u32, 0), plan.inval_at[store_idx.?].group_idxs[0]);
}

test "instrumentProgram guards naturally-aligned single multi-byte loads against page crossing" {
    const gpa = testing.allocator;
    // Single i32.load with align=2 (natural alignment hint, NOT a guarantee in Wasm!).
    const body = [_]u8{
        op.local_get, 0, op.i32_load, 2, 0, op.end,
    };
    const mod = try buildMinimalPicModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 1), res.stats.cross_page_guarded);
}

test "planFunction does not fold negative base offset with non-zero memarg offset" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // (local.get 0 - 16) with memarg offset 16 must NOT fold to offset 0 (would hide 64-bit overflow trap).
    const body = [_]u8{
        op.local_get, 0, op.i64_const, 16, op.i64_sub, op.i32_load, 2, 16, op.drop,
        op.local_get, 0, op.i64_const, 16, op.i64_sub, op.i32_load, 2, 20,
        op.end,
    };
    const ops = try parseOps(arena, &body);
    const plan = try planFunction(arena, ops, &body, &.{}, &.{}, &.{}, &.{}, null, null, null, 1);
    try testing.expectEqual(@as(usize, 0), plan.groups.len);
}

test "instrumentProgram emits rekernel.mmu v2 PFN marker and i64 grouped PB locals" {
    const gpa = testing.allocator;
    const body = [_]u8{
        op.local_get, 0, op.i32_load, 2, 0,
        op.local_get, 0, op.i32_load, 2, 4,
        op.i32_add,   op.end,
    };
    const mod = try buildMinimalPicModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    // Custom section "rekernel.mmu" must carry ABI version 2 (PFN-encoded 32-bit PT).
    const marker_pos = std.mem.indexOf(u8, res.bytes, mmu_section_name) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u8, 2), res.bytes[marker_pos + mmu_section_name.len]);
    // Extract the first defined function body (the grouped user function) from the Code section
    // so we verify emitGroupInit itself emitted the PFN shift, i64 PB local, and i64.eqz guard.
    var r: Reader = .{ .buf = res.bytes, .pos = 8 };
    var first_body: ?[]const u8 = null;
    while (!r.atEnd()) {
        const sec_id = try r.byte();
        const sec_len = try r.uleb(u32);
        const sec_end = r.pos + sec_len;
        if (sec_id == 10) {
            const count = try r.uleb(u32);
            try testing.expect(count >= 1);
            const body_len = try r.uleb(u32);
            first_body = try r.take(body_len);
            break;
        }
        r.pos = sec_end;
    }
    const grouped_fn = first_body orelse return error.TestUnexpectedResult;
    // Must emit PFN shift sequence: i64.extend_i32_u; i64.const 12; i64.shl
    const pfn_shift_seq = [_]u8{ op.i64_extend_i32_u, op.i64_const, 12, op.i64_shl };
    try testing.expect(std.mem.indexOf(u8, grouped_fn, &pfn_shift_seq) != null);
    // Must emit i64 PB local declaration (1 x val_i64 after the 5 fixed temp groups) and i64.eqz guard.
    const pb_decl_seq = [_]u8{ 3, op.val_i64, 4, op.val_i32, 1, op.val_f32, 1, op.val_f64, 1, op.val_v128, 1, op.val_i64 };
    try testing.expect(std.mem.indexOf(u8, grouped_fn, &pb_decl_seq) != null);
    try testing.expect(std.mem.indexOfScalar(u8, grouped_fn, op.i64_eqz) != null);
}

test "planFunction does not wrap or crash on extreme i64 offsets" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // local.get 0; i32.load 0; drop; local.get 0; i64.const maxInt(i64); i64.add; i32.load 0; end
    var w: Writer = .{ .gpa = arena };
    try w.bytes(&.{ op.local_get, 0, op.i32_load, 2, 0, op.drop, op.local_get, 0, op.i64_const });
    try w.sleb(std.math.maxInt(i64));
    try w.bytes(&.{ op.i64_add, op.i32_load, 2, 0, op.end });
    const ops = try parseOps(arena, w.out.items);
    const plan = try planFunction(arena, ops, w.out.items, &.{}, &.{}, &.{}, &.{}, null, null, null, 1);
    for (plan.groups) |g| {
        try testing.expect(g.count < 2);
    }
}

test "planFunction only upgrades dedicated non-reused stack-frame locals to RW" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Param 0: read-only pointer. Local 1: initially SP-derived, then reused for param 0.
    // Because local 1 is reassigned from a non-SP value, its loads must NOT auto-upgrade to RW.
    const reused_body = [_]u8{
        op.global_get, 1, op.i64_const, 16, op.i64_sub, op.local_tee, 1,
        op.i32_const,  7, op.i32_store, 2,  0,
        op.local_get,  0, op.local_set, 1, // reuse local 1 for param 0 (RO pointer)
        op.local_get,  1, op.i32_load,  2,  0, op.drop,
        op.local_get,  1, op.i32_load,  2,  4, op.drop,
        op.end,
    };
    const ops1 = try parseOps(arena, &reused_body);
    const plan1 = try planFunction(arena, ops1, &reused_body, &.{}, &.{}, &.{}, &.{}, null, null, 1, 1);
    // Group 0 is the single store before local.set 1; Group 1 is the two loads after reuse,
    // which must stay read-only (`write == false`).
    try testing.expectEqual(@as(usize, 2), plan1.groups.len);
    try testing.expectEqual(@as(u32, 2), plan1.groups[1].count);
    try testing.expect(!plan1.groups[1].write);

    // Local 1 dedicated exclusively to SP (never reassigned to non-SP) with a read + write:
    // auto-upgrades to a single RW group.
    const dedicated_body = [_]u8{
        op.global_get, 1, op.i64_const, 16, op.i64_sub, op.local_set, 1,
        op.local_get,  1, op.i32_load,  2,  0, op.drop,
        op.local_get,  1, op.i32_const, 7,  op.i32_store, 2, 4,
        op.end,
    };
    const ops2 = try parseOps(arena, &dedicated_body);
    const plan2 = try planFunction(arena, ops2, &dedicated_body, &.{}, &.{}, &.{}, &.{}, null, null, 1, 1);
    try testing.expectEqual(@as(usize, 1), plan2.groups.len);
    try testing.expect(plan2.groups[0].write);
}

test "instrumentProgram hoists invariant loops across kw_uk_preempt" {
    const gpa = testing.allocator;
    // Loop with kw_uk_preempt poll `if` and invariant static base (`__memory_base`).
    const body = [_]u8{
        op.loop,      op.void_block,
        op.i32_const, 0,             op.@"if",        op.void_block, op.call, 0, op.end,
        op.global_get, 0,            op.i32_load,     2,             16,      op.drop,
        op.local_get,  0,            op.i64_const,    4,             op.i64_add, op.local_tee, 0,
        op.i32_load,   2,            0,               op.drop,
        op.br,         0,
        op.end,
        op.i32_const,  0,
        op.end,
    };
    const mod = try buildMinimalPicModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 1), res.stats.hoisted_groups);
}

test "instrumentProgram uses static fast path for single __memory_base + K access" {
    const gpa = testing.allocator;
    // Single static load: global.get 0 (__memory_base); i32.load align=2 offset=16; end
    const body = [_]u8{
        op.global_get, 0, op.i32_load, 2, 16, op.end,
    };
    const mod = try buildMinimalPicModule(gpa, &body);
    defer gpa.free(mod);

    const res = try instrumentProgram(gpa, mod);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 1), res.stats.static_fast_accesses);
    // Static single-page access elides cross-page guard completely!
    try testing.expectEqual(@as(usize, 0), res.stats.cross_page_guarded);
}

test "instrumentProgram skips static fast path for const + __memory_base and __memory_base - const" {
    const gpa = testing.allocator;
    // Commuted add: `i64.const 16; global.get 0 (__memory_base); i64.add; i32.load 0`
    // Must NOT use static_page_off because mmu-verify.ts only tracks `mem_base_plus + const`.
    const commuted_body = [_]u8{
        op.i64_const, 16, op.global_get, 0, op.i64_add, op.i32_load, 2, 0, op.end,
    };
    const mod1 = try buildMinimalPicModule(gpa, &commuted_body);
    defer gpa.free(mod1);
    const res1 = try instrumentProgram(gpa, mod1);
    defer gpa.free(res1.bytes);
    try testing.expectEqual(@as(usize, 0), res1.stats.static_fast_accesses);
    try testing.expectEqual(@as(usize, 1), res1.stats.cross_page_guarded);

    // Subtraction: `global.get 0 (__memory_base); i64.const 16; i64.sub; i32.load 0`
    const sub_body = [_]u8{
        op.global_get, 0, op.i64_const, 16, op.i64_sub, op.i32_load, 2, 0, op.end,
    };
    const mod2 = try buildMinimalPicModule(gpa, &sub_body);
    defer gpa.free(mod2);
    const res2 = try instrumentProgram(gpa, mod2);
    defer gpa.free(res2.bytes);
    try testing.expectEqual(@as(usize, 0), res2.stats.static_fast_accesses);
    try testing.expectEqual(@as(usize, 1), res2.stats.cross_page_guarded);
}

test "instrumentProgram emits compact offset fast helpers without hi-mask bloat" {
    const gpa = testing.allocator;
    // Build a function with >= compact_locals_threshold locals doing offset loads and stores
    // so it uses compact mode with `f_load*_off_fast` / `f_store*_off_fast`.
    var body: Writer = .{ .gpa = gpa };
    defer body.out.deinit(gpa);
    try body.bytes(&.{
        op.local_get, 0, op.i32_load,  2, 16,
        op.local_get, 0, op.i32_const, 42, op.i32_store, 2, 24,
        op.end,
    });
    // Build a minimal PIC module with 260 extra locals on function 0.
    var mod: Writer = .{ .gpa = gpa };
    defer mod.out.deinit(gpa);
    try mod.bytes("\x00asm\x01\x00\x00\x00");
    // Type section: (i64) -> (i32)
    try mod.section(.type, &.{ 1, 0x60, 1, op.val_i64, 1, op.val_i32 });
    // Import section: env.memory (memory64) + env.__memory_base (i64 immut)
    var imp: Writer = .{ .gpa = gpa };
    defer imp.out.deinit(gpa);
    try imp.uleb(2);
    try imp.bytes(&.{ 3, 'e', 'n', 'v', 6, 'm', 'e', 'm', 'o', 'r', 'y', 2, 0x04, 1 });
    try imp.bytes(&.{ 3, 'e', 'n', 'v', 13, '_', '_', 'm', 'e', 'm', 'o', 'r', 'y', '_', 'b', 'a', 's', 'e', 3, op.val_i64, 0 });
    try mod.section(.import, imp.out.items);
    // Function section: 1 func of type 0
    try mod.section(.function, &.{ 1, 0 });
    // Code section: 1 body with 260 i32 locals
    var fb: Writer = .{ .gpa = gpa };
    defer fb.out.deinit(gpa);
    try fb.uleb(1); // 1 local group
    try fb.uleb(260);
    try fb.byte(op.val_i32);
    try fb.bytes(body.out.items);
    var cs: Writer = .{ .gpa = gpa };
    defer cs.out.deinit(gpa);
    try cs.uleb(1);
    try cs.uleb(fb.out.items.len);
    try cs.bytes(fb.out.items);
    try mod.section(.code, cs.out.items);

    const res = try instrumentProgram(gpa, mod.out.items);
    defer gpa.free(res.bytes);

    try testing.expectEqual(@as(usize, 1), res.stats.compact_funcs);
    // Extract rewritten function 0 body and verify it has NO 0xFFFF_FFFF_0000_0000 hi_mask!
    var r: Reader = .{ .buf = res.bytes, .pos = 8 };
    var fn0: ?[]const u8 = null;
    while (!r.atEnd()) {
        const sid = try r.byte();
        const slen = try r.uleb(usize);
        const send = r.pos + slen;
        if (sid == 10) {
            _ = try r.uleb(u32);
            const blen = try r.uleb(usize);
            fn0 = try r.take(blen);
            break;
        }
        r.pos = send;
    }
    const fn0_bytes = fn0 orelse return error.TestUnexpectedResult;
    const hi_mask_seq = [_]u8{ op.i64_const, 0x80, 0x80, 0x80, 0x80, 0x70 };
    try testing.expect(std.mem.indexOf(u8, fn0_bytes, &hi_mask_seq) == null);
    // All 16 fast-path helpers contribute 1 branch hint each (plus any in fn0).
    try testing.expect(res.stats.branch_hints >= 16);
}
