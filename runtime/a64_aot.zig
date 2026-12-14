// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Flat-memory AOT ARM64 (AArch64) ELF64 -> Wasm64 binary lifter.
//
// Runs INSIDE the sealed `rekernel-wasm-builder` sandbox (Wasm SFI + Seatbelt/
// seccomp-bpf) before `wabt::ReadBinaryIr` + `wabt::ValidateModule` + `wasm2c`.
// Every ELF PT_LOAD segment is placed directly at its virtual address in flat
// Wasm64 linear memory, eliminating all software-MMU TLB checks: every A64
// load/store lowers to a single raw Wasm64 `i64.load*` / `i64.store*`, while
// rare/exotic instructions (AdvSIMD, crypto, exotic FP) fall back cleanly to
// the narrow bounds-checked `env.kw_a64_step(regs_va, pc)` host import.
//
// Security invariant: the emitted Wasm64 module MUST pass `wabt::ValidateModule`
// and the strict import allowlist (`env.memory`, `env.kw_uk_syscall`,
// `env.kw_a64_step`) before `wasm2c` transpilation, preserving 100% Layer 1
// Wasm SFI + Typed CFI + zero JIT and 100% Layer 3 Seatbelt / seccomp-bpf.

const std = @import("std");

pub const LiftError = error{
    InvalidElf,
    UnsupportedElf,
    DynamicElfUnsupported,
    ElfTooLarge,
    NoExecutableCode,
    OutOfMemory,
};

pub const LiftOptions = struct {
    /// Non-zero places the entire lifted ARM64 ELF + regs + stack inside a fixed
    /// COW userland arena `[base_va .. base_va + arena_size)` of a fused Linux 7.3
    /// Wasm64 unikernel (e.g. `base_va = 0x4000_0000`, `arena_size = 64 MiB`).
    base_va: u64 = 0,
    arena_size: u64 = 0,
    /// Import shared memory64 (`flags = 0x07`) to share `wasm_rt_shared_memory_t`
    /// with an SMP `CONFIG_KW_UNIKERNEL` Linux 7.3 instance.
    shared_memory: bool = false,
    /// Maximum instructions per lifted Wasm64 region function (larger keeps whole
    /// hot functions together so LLVM optimizes intra-function loops cleanly).
    max_region_insns: usize = MAX_REGION_INSNS,
    /// Maximum linear memory pages declared on the `env.memory` import.
    max_pages: u64 = WASM_MAX_PAGES,
};

// Fixed Wasm64 linear memory layout (below 0x10000) for standalone mode:
pub const REGS_VA: u64 = 0x1000; // struct kw_regs (800 bytes, 16-byte aligned)
pub const AUX_RAND_VA: u64 = 0x1400; // 16 bytes for AT_RANDOM
const PIE_LOAD_BIAS: u64 = 0x0040_0000;
const MIN_LOAD_VA: u64 = 0x0001_0000;
const MAX_ELF_SPAN: u64 = 256 * 1024 * 1024; // 256 MiB cap against sparse DoS headers
const STACK_SIZE: u64 = 4 * 1024 * 1024; // 4 MiB initial guest stack
const WASM_MAX_PAGES: u64 = 16384; // 1 GiB default max Wasm64 linear memory
const MAX_REGION_INSNS: usize = 256; // default region size
const MAX_CALL_DEPTH: i32 = 256;

// Offsets inside struct kw_regs at REGS_VA:
const OFF_X0: u64 = 0; // x[0..30] at 0..248
const OFF_SP: u64 = 248;
const OFF_PC: u64 = 256;
const OFF_NZCV: u64 = 264;
const OFF_TPIDR: u64 = 280;
const OFF_V0: u64 = 288; // v[0..31][2]u64 (16 bytes each)

// ELF64 constants
const ET_EXEC: u16 = 2;
const ET_DYN: u16 = 3;
const EM_AARCH64: u16 = 183;
const PT_LOAD: u32 = 1;
const PT_DYNAMIC: u32 = 2;
const PT_INTERP: u32 = 3;
const PT_PHDR: u32 = 6;
const PF_X: u32 = 1;
const SHT_SYMTAB: u32 = 2;
const SHT_RELA: u32 = 4;
const SHT_INIT_ARRAY: u32 = 14;
const SHT_FINI_ARRAY: u32 = 15;
const STT_FUNC: u8 = 2;
const R_AARCH64_RELATIVE: u32 = 1027;
const DT_NULL: i64 = 0;
const DT_RELA: i64 = 7;
const DT_RELASZ: i64 = 8;

// Linux aarch64 AT_* auxv keys
const AT_NULL: u64 = 0;
const AT_PHDR: u64 = 3;
const AT_PHENT: u64 = 4;
const AT_PHNUM: u64 = 5;
const AT_PAGESZ: u64 = 6;
const AT_BASE: u64 = 7;
const AT_FLAGS: u64 = 8;
const AT_ENTRY: u64 = 9;
const AT_UID: u64 = 11;
const AT_EUID: u64 = 12;
const AT_GID: u64 = 13;
const AT_EGID: u64 = 14;
const AT_HWCAP: u64 = 16;
const AT_CLKTCK: u64 = 17;
const AT_SECURE: u64 = 23;
const AT_RANDOM: u64 = 25;

// Linux aarch64 AT_HWCAP bits matching our lifter + a64_step capabilities:
// FP(1<<0) | ASIMD(1<<1) | AES(1<<3) | PMULL(1<<4) | SHA1(1<<5) | SHA2(1<<6) | CRC32(1<<7) | ATOMICS(1<<8)
const A64_HWCAP: u64 = (1 << 0) | (1 << 1) | (1 << 3) | (1 << 4) | (1 << 5) | (1 << 6) | (1 << 7) | (1 << 8);

// ---- Wasm64 binary writer helpers ----

const W = struct {
    // Value types
    const i32_t: u8 = 0x7F;
    const i64_t: u8 = 0x7E;
    const f32_t: u8 = 0x7D;
    const f64_t: u8 = 0x7C;
    const funcref_t: u8 = 0x70;
    const void_t: u8 = 0x40;

    // Control
    const unreachable_op: u8 = 0x00;
    const nop: u8 = 0x01;
    const block: u8 = 0x02;
    const loop: u8 = 0x03;
    const if_op: u8 = 0x04;
    const else_op: u8 = 0x05;
    const end: u8 = 0x0B;
    const br: u8 = 0x0C;
    const br_if: u8 = 0x0D;
    const br_table: u8 = 0x0E;
    const return_op: u8 = 0x0F;
    const call: u8 = 0x10;
    const call_indirect: u8 = 0x11;
    const drop: u8 = 0x1A;
    const select: u8 = 0x1B;

    // Variables
    const local_get: u8 = 0x20;
    const local_set: u8 = 0x21;
    const local_tee: u8 = 0x22;
    const global_get: u8 = 0x23;
    const global_set: u8 = 0x24;

    // Memory
    const i32_load: u8 = 0x28;
    const i64_load: u8 = 0x29;
    const f32_load: u8 = 0x2A;
    const f64_load: u8 = 0x2B;
    const i32_load8_s: u8 = 0x2C;
    const i32_load8_u: u8 = 0x2D;
    const i32_load16_s: u8 = 0x2E;
    const i32_load16_u: u8 = 0x2F;
    const i64_load8_s: u8 = 0x30;
    const i64_load8_u: u8 = 0x31;
    const i64_load16_s: u8 = 0x32;
    const i64_load16_u: u8 = 0x33;
    const i64_load32_s: u8 = 0x34;
    const i64_load32_u: u8 = 0x35;
    const i32_store: u8 = 0x36;
    const i64_store: u8 = 0x37;
    const f32_store: u8 = 0x38;
    const f64_store: u8 = 0x39;
    const i32_store8: u8 = 0x3A;
    const i32_store16: u8 = 0x3B;
    const i64_store8: u8 = 0x3C;
    const i64_store16: u8 = 0x3D;
    const i64_store32: u8 = 0x3E;

    // Constants
    const i32_const: u8 = 0x41;
    const i64_const: u8 = 0x42;
    const f32_const: u8 = 0x43;
    const f64_const: u8 = 0x44;

    // i32 comparisons & ops
    const i32_eqz: u8 = 0x45;
    const i32_eq: u8 = 0x46;
    const i32_ne: u8 = 0x47;
    const i32_lt_s: u8 = 0x48;
    const i32_lt_u: u8 = 0x49;
    const i32_gt_s: u8 = 0x4A;
    const i32_gt_u: u8 = 0x4B;
    const i32_le_s: u8 = 0x4C;
    const i32_le_u: u8 = 0x4D;
    const i32_ge_s: u8 = 0x4E;
    const i32_ge_u: u8 = 0x4F;

    // i64 comparisons
    const i64_eqz: u8 = 0x50;
    const i64_eq: u8 = 0x51;
    const i64_ne: u8 = 0x52;
    const i64_lt_s: u8 = 0x53;
    const i64_lt_u: u8 = 0x54;
    const i64_gt_s: u8 = 0x55;
    const i64_gt_u: u8 = 0x56;
    const i64_le_s: u8 = 0x57;
    const i64_le_u: u8 = 0x58;
    const i64_ge_s: u8 = 0x59;
    const i64_ge_u: u8 = 0x5A;

    // f32 / f64 comparisons
    const f32_eq: u8 = 0x5B;
    const f32_ne: u8 = 0x5C;
    const f32_lt: u8 = 0x5D;
    const f32_gt: u8 = 0x5E;
    const f32_le: u8 = 0x5F;
    const f32_ge: u8 = 0x60;
    const f64_eq: u8 = 0x61;
    const f64_ne: u8 = 0x62;
    const f64_lt: u8 = 0x63;
    const f64_gt: u8 = 0x64;
    const f64_le: u8 = 0x65;
    const f64_ge: u8 = 0x66;

    // i32 arithmetic
    const i32_clz: u8 = 0x67;
    const i32_add: u8 = 0x6A;
    const i32_sub: u8 = 0x6B;
    const i32_mul: u8 = 0x6C;
    const i32_div_s: u8 = 0x6D;
    const i32_div_u: u8 = 0x6E;
    const i32_and: u8 = 0x71;
    const i32_or: u8 = 0x72;
    const i32_xor: u8 = 0x73;
    const i32_shl: u8 = 0x74;
    const i32_shr_s: u8 = 0x75;
    const i32_shr_u: u8 = 0x76;
    const i32_rotr: u8 = 0x78;

    // i64 arithmetic
    const i64_clz: u8 = 0x79;
    const i64_add: u8 = 0x7C;
    const i64_sub: u8 = 0x7D;
    const i64_mul: u8 = 0x7E;
    const i64_div_s: u8 = 0x7F;
    const i64_div_u: u8 = 0x80;
    const i64_and: u8 = 0x83;
    const i64_or: u8 = 0x84;
    const i64_xor: u8 = 0x85;
    const i64_shl: u8 = 0x86;
    const i64_shr_s: u8 = 0x87;
    const i64_shr_u: u8 = 0x88;
    const i64_rotr: u8 = 0x8A;

    // f32 arithmetic
    const f32_abs: u8 = 0x8B;
    const f32_neg: u8 = 0x8C;
    const f32_sqrt: u8 = 0x91;
    const f32_add: u8 = 0x92;
    const f32_sub: u8 = 0x93;
    const f32_mul: u8 = 0x94;
    const f32_div: u8 = 0x95;

    // f64 arithmetic
    const f64_abs: u8 = 0x99;
    const f64_neg: u8 = 0x9A;
    const f64_sqrt: u8 = 0x9F;
    const f64_add: u8 = 0xA0;
    const f64_sub: u8 = 0xA1;
    const f64_mul: u8 = 0xA2;
    const f64_div: u8 = 0xA3;

    // Conversions
    const i32_wrap_i64: u8 = 0xA7;
    const i64_extend_i32_s: u8 = 0xAC;
    const i64_extend_i32_u: u8 = 0xAD;
    const f32_convert_i32_s: u8 = 0xB2;
    const f32_convert_i32_u: u8 = 0xB3;
    const f32_convert_i64_s: u8 = 0xB4;
    const f32_convert_i64_u: u8 = 0xB5;
    const f32_demote_f64: u8 = 0xB6;
    const f64_convert_i32_s: u8 = 0xB7;
    const f64_convert_i32_u: u8 = 0xB8;
    const f64_convert_i64_s: u8 = 0xB9;
    const f64_convert_i64_u: u8 = 0xBA;
    const f64_promote_f32: u8 = 0xBB;
    const i32_reinterpret_f32: u8 = 0xBC;
    const i64_reinterpret_f64: u8 = 0xBD;
    const f32_reinterpret_i32: u8 = 0xBE;
    const f64_reinterpret_i64: u8 = 0xBF;
    const i64_extend8_s: u8 = 0xC2;
    const i64_extend16_s: u8 = 0xC3;
    const i64_extend32_s: u8 = 0xC4;
};

const Buf = struct {
    a: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,

    fn init(a: std.mem.Allocator) Buf {
        return .{ .a = a };
    }

    fn byte(self: *Buf, b: u8) !void {
        try self.list.append(self.a, b);
    }

    fn bytes(self: *Buf, s: []const u8) !void {
        try self.list.appendSlice(self.a, s);
    }

    fn uleb32(self: *Buf, v_in: u32) !void {
        var v = v_in;
        while (true) {
            var b: u8 = @truncate(v & 0x7f);
            v >>= 7;
            if (v != 0) b |= 0x80;
            try self.byte(b);
            if (v == 0) break;
        }
    }

    fn uleb64(self: *Buf, v_in: u64) !void {
        var v = v_in;
        while (true) {
            var b: u8 = @truncate(v & 0x7f);
            v >>= 7;
            if (v != 0) b |= 0x80;
            try self.byte(b);
            if (v == 0) break;
        }
    }

    fn sleb32(self: *Buf, v_in: i32) !void {
        var v = v_in;
        while (true) {
            const b: u8 = @truncate(@as(u32, @bitCast(v)) & 0x7f);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            try self.byte(if (done) b else b | 0x80);
            if (done) break;
        }
    }

    fn sleb64(self: *Buf, v_in: i64) !void {
        var v = v_in;
        while (true) {
            const b: u8 = @truncate(@as(u64, @bitCast(v)) & 0x7f);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            try self.byte(if (done) b else b | 0x80);
            if (done) break;
        }
    }

    fn str(self: *Buf, s: []const u8) !void {
        try self.uleb32(@intCast(s.len));
        try self.bytes(s);
    }

    fn k32(self: *Buf, v: i32) !void {
        try self.byte(W.i32_const);
        try self.sleb32(v);
    }

    fn k64(self: *Buf, v: u64) !void {
        try self.byte(W.i64_const);
        try self.sleb64(@bitCast(v));
    }

    fn lget(self: *Buf, idx: u32) !void {
        try self.byte(W.local_get);
        try self.uleb32(idx);
    }

    fn lset(self: *Buf, idx: u32) !void {
        try self.byte(W.local_set);
        try self.uleb32(idx);
    }

    fn ltee(self: *Buf, idx: u32) !void {
        try self.byte(W.local_tee);
        try self.uleb32(idx);
    }

    fn gget(self: *Buf, idx: u32) !void {
        try self.byte(W.global_get);
        try self.uleb32(idx);
    }

    fn gset(self: *Buf, idx: u32) !void {
        try self.byte(W.global_set);
        try self.uleb32(idx);
    }

    fn memop(self: *Buf, op: u8, off: u64) !void {
        try self.byte(op);
        try self.uleb32(0); // alignment = 2^0 (safe for any unaligned A64 access)
        try self.uleb64(off);
    }

    fn callFn(self: *Buf, idx: u32) !void {
        try self.byte(W.call);
        try self.uleb32(idx);
    }

    fn brTo(self: *Buf, depth: u32) !void {
        try self.byte(W.br);
        try self.uleb32(depth);
    }

    fn brIf(self: *Buf, depth: u32) !void {
        try self.byte(W.br_if);
        try self.uleb32(depth);
    }

    fn section(self: *Buf, id: u8, body: []const u8) !void {
        try self.byte(id);
        try self.uleb32(@intCast(body.len));
        try self.bytes(body);
    }
};

// ---- Global indices in generated Wasm64 module ----
// 0..30: g_x0..g_x30 (i64)
// 31: g_sp (i64)
// 32: g_nzcv (i32)
// 33: g_tpidr (i64)
// 34: g_is_ret (i32)
// 35: g_depth (i32)
const G_SP: u32 = 31;
const G_NZCV: u32 = 32;
const G_TPIDR: u32 = 33;
const G_IS_RET: u32 = 34;
const G_DEPTH: u32 = 35;
const NUM_GLOBALS: u32 = 36;

// ---- Function indices in generated Wasm64 module ----
// Imports:
//   0: env.kw_uk_syscall (i64 x7 -> i64)
//   1: env.kw_a64_step   (i64, i64 -> i32)
// Defined helper functions:
//   2: $umulh (i64, i64 -> i64)
//   3: $smulh (i64, i64 -> i64)
//   4: $step_fallback (i64 pc -> i64 next_pc)
//   5: $dispatch_step (i64 pc -> i64 next_pc)
//   6: $dispatch_loop (i64 pc -> void)
//   7: kw_unikernel_entry (i32 argc, i64 argv, i64 envp -> i32)
//   8 .. 8+N-1: region functions $fn_0 .. $fn_{N-1} (i64 entry_pc -> i64 next_pc)
const FN_SYSCALL: u32 = 0;
const FN_A64_STEP: u32 = 1;
const FN_UMULH: u32 = 2;
const FN_SMULH: u32 = 3;
const FN_FALLBACK: u32 = 4;
const FN_DISPATCH_STEP: u32 = 5;
const FN_DISPATCH_LOOP: u32 = 6;
const FN_DO_CALL: u32 = 7;
const FN_DO_CALL_TAIL: u32 = 8;
const FN_ENTRY: u32 = 9;
const FN_SIG_CALL: u32 = 10;
const FN_REGIONS_BASE: u32 = 11;

// Type indices:
const TY_SYSCALL: u32 = 0; // (i64 x7) -> i64
const TY_A64_STEP: u32 = 1; // (i64, i64) -> i32
const TY_I64_I64_I64: u32 = 2; // (i64, i64) -> i64
const TY_REGION: u32 = 3; // (i64) -> i64
const TY_VOID_I64: u32 = 4; // (i64) -> void
const TY_ENTRY: u32 = 5; // (i32, i64, i64) -> i32
const TY_DO_CALL: u32 = 6; // (i64, i32) -> i64
const TY_SIG_CALL: u32 = 7; // (i64, i32) -> void

// ---- Parsed ELF structures ----

const LoadSeg = struct {
    vaddr: u64,
    memsz: u64,
    filesz: u64,
    offset: u64,
    flags: u32,
    data: []u8, // mutable copy of filesz bytes (for static R_AARCH64_RELATIVE patching)
};

const Region = struct {
    start: u64,
    end: u64,
    seg_idx: usize,
};

const ParsedElf = struct {
    entry_va: u64,
    load_bias: u64,
    regs_va: u64,
    aux_rand_va: u64,
    phdr_va: u64,
    phent: u16,
    phnum: u16,
    max_vaddr: u64,
    stack_top: u64,
    initial_pages: u64,
    segs: []LoadSeg,
    regions: []Region,
    branch_targets: []u64,
};

fn readU16(b: []const u8, off: usize) LiftError!u16 {
    if (off + 2 > b.len) return error.InvalidElf;
    return std.mem.readInt(u16, b[off..][0..2], .little);
}

fn readU32(b: []const u8, off: usize) LiftError!u32 {
    if (off + 4 > b.len) return error.InvalidElf;
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

fn readU64(b: []const u8, off: usize) LiftError!u64 {
    if (off + 8 > b.len) return error.InvalidElf;
    return std.mem.readInt(u64, b[off..][0..8], .little);
}

fn addU64(a: u64, b: u64) ?u64 {
    const res = @addWithOverflow(a, b);
    if (res[1] != 0) return null;
    return res[0];
}

fn alignUp64(v: u64, a: u64) u64 {
    return (v + a - 1) & ~(a - 1);
}

fn findSegForVa(segs: []const LoadSeg, va: u64, len: u64) ?usize {
    for (segs, 0..) |s, i| {
        if (va >= s.vaddr and va <= s.vaddr + s.memsz and len <= (s.vaddr + s.memsz) - va) {
            return i;
        }
    }
    return null;
}

fn readSegWord(seg: *const LoadSeg, va: u64) u32 {
    if (va < seg.vaddr) return 0;
    const rel = va - seg.vaddr;
    if (rel <= seg.data.len and seg.data.len - rel >= 4) {
        return std.mem.readInt(u32, seg.data[@intCast(rel)..][0..4], .little);
    }
    return 0;
}

fn isExecVa(segs: []const LoadSeg, va: u64) bool {
    if ((va & 3) != 0) return false;
    for (segs) |s| {
        const seg_end = s.vaddr + s.filesz;
        if ((s.flags & PF_X) != 0 and va >= s.vaddr and va <= seg_end and seg_end - va >= 4) {
            return true;
        }
    }
    return false;
}

fn parseElfAndPartition(a: std.mem.Allocator, elf: []const u8, opts: LiftOptions) LiftError!ParsedElf {
    if (elf.len < 64) return error.InvalidElf;
    if (!std.mem.eql(u8, elf[0..4], "\x7fELF")) return error.InvalidElf;
    if (elf[4] != 2 or elf[5] != 1) return error.UnsupportedElf; // 64-bit little-endian only
    const e_type = try readU16(elf, 16);
    const e_machine = try readU16(elf, 18);
    if (e_machine != EM_AARCH64) return error.UnsupportedElf;
    if (e_type != ET_EXEC and e_type != ET_DYN) return error.UnsupportedElf;

    const e_entry = try readU64(elf, 24);
    const e_phoff = try readU64(elf, 32);
    const e_shoff = try readU64(elf, 40);
    const e_phentsize = try readU16(elf, 54);
    const e_phnum = try readU16(elf, 56);
    const e_shentsize = try readU16(elf, 58);
    const e_shnum = try readU16(elf, 60);

    if (e_phnum == 0 or e_phnum > 1024 or e_phentsize < 56) return error.InvalidElf;
    const ph_total = @as(u64, e_phnum) * @as(u64, e_phentsize);
    if (e_phoff > elf.len or ph_total > elf.len - e_phoff) return error.InvalidElf;

    // First pass over PHDRs: reject PT_INTERP, compute min_vaddr, locate PT_PHDR / PT_DYNAMIC.
    var min_vaddr: u64 = std.math.maxInt(u64);
    var pt_phdr_vaddr: u64 = 0;
    var has_pt_phdr = false;
    var dyn_off: u64 = 0;
    var dyn_sz: u64 = 0;
    var load_count: usize = 0;

    for (0..e_phnum) |i| {
        const off: usize = @intCast(e_phoff + @as(u64, i) * e_phentsize);
        const p_type = try readU32(elf, off);
        if (p_type == PT_INTERP) return error.DynamicElfUnsupported;
        if (p_type == PT_LOAD) {
            const p_vaddr = try readU64(elf, off + 16);
            const p_memsz = try readU64(elf, off + 40);
            if (p_memsz > 0) {
                if (p_vaddr < min_vaddr) min_vaddr = p_vaddr;
                load_count += 1;
            }
        } else if (p_type == PT_PHDR) {
            pt_phdr_vaddr = try readU64(elf, off + 16);
            has_pt_phdr = true;
        } else if (p_type == PT_DYNAMIC) {
            dyn_off = try readU64(elf, off + 8);
            dyn_sz = try readU64(elf, off + 32);
        }
    }
    if (load_count == 0 or min_vaddr == std.math.maxInt(u64)) return error.InvalidElf;

    const regs_va: u64 = if (opts.base_va != 0) opts.base_va + 0x1000 else REGS_VA;
    const aux_rand_va: u64 = if (opts.base_va != 0) opts.base_va + 0x1400 else AUX_RAND_VA;
    const min_allowed_va: u64 = if (opts.base_va != 0) opts.base_va + MIN_LOAD_VA else MIN_LOAD_VA;
    const pie_bias: u64 = if (opts.base_va != 0) opts.base_va + MIN_LOAD_VA else PIE_LOAD_BIAS;
    const max_allowed_end: u64 = if (opts.base_va != 0) blk: {
        const arena = if (opts.arena_size >= STACK_SIZE + 2 * 1024 * 1024) opts.arena_size else 64 * 1024 * 1024;
        break :blk addU64(opts.base_va, arena - STACK_SIZE) orelse return error.ElfTooLarge;
    } else MAX_ELF_SPAN;

    const load_bias: u64 = if (e_type == ET_DYN and (opts.base_va != 0 or min_vaddr < MIN_LOAD_VA)) pie_bias else 0;
    const biased_min_vaddr = addU64(min_vaddr, load_bias) orelse return error.ElfTooLarge;
    if (biased_min_vaddr < min_allowed_va) return error.UnsupportedElf;

    var segs = try a.alloc(LoadSeg, load_count);
    var si: usize = 0;
    var max_end: u64 = 0;
    var phdr_va: u64 = if (has_pt_phdr) (addU64(pt_phdr_vaddr, load_bias) orelse return error.InvalidElf) else 0;

    for (0..e_phnum) |i| {
        const off: usize = @intCast(e_phoff + @as(u64, i) * e_phentsize);
        const p_type = try readU32(elf, off);
        if (p_type != PT_LOAD) continue;
        const p_flags = try readU32(elf, off + 4);
        const p_offset = try readU64(elf, off + 8);
        const p_vaddr_raw = try readU64(elf, off + 16);
        const p_filesz = try readU64(elf, off + 32);
        const p_memsz = try readU64(elf, off + 40);
        if (p_memsz == 0) continue;
        if (p_filesz > p_memsz) return error.InvalidElf;
        if (p_offset > elf.len or p_filesz > elf.len - p_offset) return error.InvalidElf;

        const add_va = @addWithOverflow(p_vaddr_raw, load_bias);
        if (add_va[1] != 0) return error.ElfTooLarge;
        const p_vaddr = add_va[0];
        const add_end = @addWithOverflow(p_vaddr, p_memsz);
        if (add_end[1] != 0 or add_end[0] > max_allowed_end) return error.ElfTooLarge;
        if (add_end[0] > max_end) max_end = add_end[0];

        if (!has_pt_phdr and p_offset <= e_phoff and e_phoff + ph_total <= p_offset + p_filesz) {
            phdr_va = p_vaddr + (e_phoff - p_offset);
        }

        const copy = try a.alloc(u8, @intCast(p_filesz));
        if (p_filesz > 0) {
            @memcpy(copy, elf[@intCast(p_offset)..@intCast(p_offset + p_filesz)]);
        }
        segs[si] = .{
            .vaddr = p_vaddr,
            .memsz = p_memsz,
            .filesz = p_filesz,
            .offset = p_offset,
            .flags = p_flags,
            .data = copy,
        };
        si += 1;
    }

    const entry_va = addU64(e_entry, load_bias) orelse return error.NoExecutableCode;
    if (!isExecVa(segs, entry_va)) return error.NoExecutableCode;

    // Collect function/entry seed PCs
    var seeds: std.ArrayList(u64) = .empty;
    try seeds.append(a, entry_va);

    // Apply static-PIE R_AARCH64_RELATIVE relocations (from PT_DYNAMIC if present) & harvest code pointers
    if (load_bias != 0 and dyn_sz > 0 and dyn_off <= elf.len and dyn_sz <= elf.len - dyn_off) {
        var rela_va: u64 = 0;
        var rela_sz: u64 = 0;
        var pos: u64 = 0;
        while (dyn_sz - pos >= 16) : (pos += 16) {
            const tag: i64 = @bitCast(try readU64(elf, @intCast(dyn_off + pos)));
            const val = try readU64(elf, @intCast(dyn_off + pos + 8));
            if (tag == DT_NULL) break;
            if (tag == DT_RELA) rela_va = addU64(val, load_bias) orelse 0;
            if (tag == DT_RELASZ) rela_sz = val;
        }
        if (rela_va != 0 and rela_sz > 0) {
            if (findSegForVa(segs, rela_va, rela_sz)) |rseg_idx| {
                const rseg = &segs[rseg_idx];
                const rel_base = rela_va - rseg.vaddr;
                var ro: u64 = 0;
                while (rela_sz - ro >= 24 and rel_base <= rseg.data.len and rseg.data.len - rel_base >= ro and rseg.data.len - rel_base - ro >= 24) : (ro += 24) {
                    const r_offset = std.mem.readInt(u64, rseg.data[@intCast(rel_base + ro)..][0..8], .little);
                    const r_info = std.mem.readInt(u64, rseg.data[@intCast(rel_base + ro + 8)..][0..8], .little);
                    const r_addend: i64 = @bitCast(std.mem.readInt(u64, rseg.data[@intCast(rel_base + ro + 16)..][0..8], .little));
                    if (@as(u32, @truncate(r_info)) == R_AARCH64_RELATIVE) {
                        const target_val: u64 = @bitCast(@as(i64, @bitCast(load_bias)) +% r_addend);
                        if (isExecVa(segs, target_val)) try seeds.append(a, target_val);
                        if (addU64(r_offset, load_bias)) |patch_va| {
                            if (findSegForVa(segs, patch_va, 8)) |pseg_idx| {
                                const pseg = &segs[pseg_idx];
                                const prel = patch_va - pseg.vaddr;
                                if (prel <= pseg.data.len and pseg.data.len - prel >= 8) {
                                    std.mem.writeInt(u64, pseg.data[@intCast(prel)..][0..8], target_val, .little);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Harvest function seeds from section headers (.symtab, .init_array, .fini_array, .rela.*) if present
    if (e_shoff > 0 and e_shnum > 0 and e_shnum <= 4096 and e_shentsize >= 64) {
        const sh_total = @as(u64, e_shnum) * @as(u64, e_shentsize);
        if (e_shoff <= elf.len and sh_total <= elf.len - e_shoff) {
            for (0..e_shnum) |i| {
                const off: usize = @intCast(e_shoff + @as(u64, i) * e_shentsize);
                const sh_type = try readU32(elf, off + 4);
                const sh_offset = try readU64(elf, off + 24);
                const sh_size = try readU64(elf, off + 32);
                const sh_entsize = try readU64(elf, off + 56);
                if (sh_offset > elf.len or sh_size > elf.len - sh_offset) continue;
                if (sh_type == SHT_SYMTAB and sh_entsize >= 24) {
                    var pos: u64 = 0;
                    while (sh_size - pos >= sh_entsize) : (pos += sh_entsize) {
                        const so: usize = @intCast(sh_offset + pos);
                        const st_info = elf[so + 4];
                        if ((st_info & 0x0f) == STT_FUNC) {
                            if (addU64(try readU64(elf, so + 8), load_bias)) |st_value| {
                                if (isExecVa(segs, st_value)) try seeds.append(a, st_value);
                            }
                        }
                    }
                } else if (sh_type == SHT_INIT_ARRAY or sh_type == SHT_FINI_ARRAY) {
                    var pos: u64 = 0;
                    while (sh_size - pos >= 8) : (pos += 8) {
                        if (addU64(try readU64(elf, @intCast(sh_offset + pos)), load_bias)) |ptr| {
                            if (isExecVa(segs, ptr)) try seeds.append(a, ptr);
                        }
                    }
                } else if (sh_type == SHT_RELA and sh_entsize >= 24) {
                    var pos: u64 = 0;
                    while (sh_size - pos >= sh_entsize) : (pos += sh_entsize) {
                        const ro: usize = @intCast(sh_offset + pos);
                        const r_info = try readU64(elf, ro + 8);
                        if (@as(u32, @truncate(r_info)) == R_AARCH64_RELATIVE) {
                            const r_addend: i64 = @bitCast(try readU64(elf, ro + 16));
                            const target_val: u64 = @bitCast(@as(i64, @bitCast(load_bias)) +% r_addend);
                            if (isExecVa(segs, target_val)) try seeds.append(a, target_val);
                        }
                    }
                }
            }
        }
    }

    // Scan all executable segments for BL targets (function seeds) AND all static branch targets (cross-region block starts!)
    var btargets: std.ArrayList(u64) = .empty;
    for (segs) |*seg| {
        if ((seg.flags & PF_X) == 0) continue;
        const start_va = alignUp64(seg.vaddr, 4);
        const end_va = (seg.vaddr + seg.filesz) & ~@as(u64, 3);
        var pc = start_va;
        while (pc < end_va) : (pc += 4) {
            const w = readSegWord(seg, pc);
            const top6 = w >> 26;
            if (top6 == 0x25) { // BL imm26
                const imm26: i64 = @as(i26, @bitCast(@as(u26, @truncate(w))));
                const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% (imm26 << 2));
                if (isExecVa(segs, target)) {
                    try seeds.append(a, target);
                    try btargets.append(a, target);
                }
            } else if (top6 == 0x05) { // B imm26
                const imm26: i64 = @as(i26, @bitCast(@as(u26, @truncate(w))));
                const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% (imm26 << 2));
                if (isExecVa(segs, target)) try btargets.append(a, target);
            } else if ((w & 0xff00_0010) == 0x5400_0000 or (w & 0x7e00_0000) == 0x3400_0000) { // B.cond / CBZ / CBNZ
                const imm19: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
                const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% (imm19 << 2));
                if (isExecVa(segs, target)) try btargets.append(a, target);
            } else if ((w & 0x7e00_0000) == 0x3600_0000) { // TBZ / TBNZ
                const imm14: i64 = @as(i14, @bitCast(@as(u14, @truncate(w >> 5))));
                const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% (imm14 << 2));
                if (isExecVa(segs, target)) try btargets.append(a, target);
            } else if ((w & 0x9f00_0000) == 0x1000_0000) { // ADR (jump-table base / inline-asm branch target)
                const immlo: u64 = (w >> 29) & 3;
                const immhi: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
                const imm21: i64 = (immhi << 2) | @as(i64, @intCast(immlo));
                const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% imm21);
                if (isExecVa(segs, target)) try btargets.append(a, target);
            }
        }
    }
    // Also harvest 8-byte-aligned code pointers in non-executable PT_LOAD segments (.rodata/.data vtables, function-pointer tables)
    for (segs) |*seg| {
        if ((seg.flags & PF_X) != 0) continue;
        var pos: usize = 0;
        while (pos + 8 <= seg.data.len) : (pos += 8) {
            const ptr = std.mem.readInt(u64, seg.data[pos..][0..8], .little);
            if (isExecVa(segs, ptr)) try btargets.append(a, ptr);
        }
    }
    std.mem.sort(u64, btargets.items, {}, std.sort.asc(u64));
    var unique_bt: usize = 0;
    for (btargets.items) |tv| {
        if (unique_bt == 0 or btargets.items[unique_bt - 1] != tv) {
            btargets.items[unique_bt] = tv;
            unique_bt += 1;
        }
    }
    btargets.shrinkRetainingCapacity(unique_bt);

    // Sort & deduplicate seeds
    std.mem.sort(u64, seeds.items, {}, std.sort.asc(u64));

    // Partition every executable segment into contiguous non-overlapping regions [start, end)
    var regions: std.ArrayList(Region) = .empty;
    for (segs, 0..) |*seg, sidx| {
        if ((seg.flags & PF_X) == 0) continue;
        const seg_start = alignUp64(seg.vaddr, 4);
        const seg_end = (seg.vaddr + seg.filesz) & ~@as(u64, 3);
        if (seg_start >= seg_end) continue;

        var cuts: std.ArrayList(u64) = .empty;
        try cuts.append(a, seg_start);
        for (seeds.items) |sv| {
            if (sv > seg_start and sv < seg_end) {
                if (cuts.items[cuts.items.len - 1] != sv) {
                    try cuts.append(a, sv);
                }
            }
        }
        try cuts.append(a, seg_end);

        const max_insns = @max(@as(usize, 64), opts.max_region_insns);
        for (0..cuts.items.len - 1) |ci| {
            var cur = cuts.items[ci];
            const limit = cuts.items[ci + 1];
            while (cur < limit) {
                const max_end_pc = @min(limit, cur + max_insns * 4);
                var next_end = max_end_pc;
                // Prefer splitting right after a RET/B/BR if we have to split a large chunk
                if (max_end_pc < limit) {
                    var scan = max_end_pc;
                    const min_split = cur + (max_insns / 2) * 4;
                    while (scan > min_split) {
                        scan -= 4;
                        const w = readSegWord(seg, scan);
                        if (w == 0xd65f_03c0 or (w & 0xfc00_0000) == 0x1400_0000 or (w & 0xffff_fc1f) == 0xd61f_0000) {
                            next_end = scan + 4;
                            break;
                        }
                    }
                }
                try regions.append(a, .{ .start = cur, .end = next_end, .seg_idx = sidx });
                cur = next_end;
            }
        }
    }

    if (regions.items.len == 0) return error.NoExecutableCode;

    // Sort regions by start PC (guarantees binary search works across multiple exec segments)
    std.mem.sort(Region, regions.items, {}, struct {
        fn lessThan(_: void, lhs: Region, rhs: Region) bool {
            return lhs.start < rhs.start;
        }
    }.lessThan);

    const max_vaddr = alignUp64(max_end, 65536);
    const stack_top = if (opts.base_va != 0) blk: {
        const arena = if (opts.arena_size >= STACK_SIZE + 2 * 1024 * 1024) opts.arena_size else 64 * 1024 * 1024;
        break :blk alignUp64(opts.base_va + arena, 65536);
    } else max_vaddr + STACK_SIZE;
    const initial_pages = stack_top / 65536;
    if (initial_pages > opts.max_pages) return error.ElfTooLarge;

    return .{
        .entry_va = entry_va,
        .load_bias = load_bias,
        .regs_va = regs_va,
        .aux_rand_va = aux_rand_va,
        .phdr_va = phdr_va,
        .phent = e_phentsize,
        .phnum = e_phnum,
        .max_vaddr = max_vaddr,
        .stack_top = stack_top,
        .initial_pages = initial_pages,
        .segs = segs,
        .regions = try regions.toOwnedSlice(a),
        .branch_targets = try btargets.toOwnedSlice(a),
    };
}

fn findRegionForPc(regions: []const Region, pc: u64) ?usize {
    var lo: usize = 0;
    var hi: usize = regions.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (pc < regions[mid].start) {
            hi = mid;
        } else if (pc >= regions[mid].end) {
            lo = mid + 1;
        } else {
            return mid;
        }
    }
    return null;
}

// ---- ARM64 bitmask immediate & FP immediate helpers ----

const BitMask = struct {
    wmask: u64,
    tmask: u64,
};

fn decodeBitMasks(is64: bool, n_bit: u1, imms: u6, immr: u6, immediate: bool) ?BitMask {
    const comb: u7 = (@as(u7, n_bit) << 6) | (~imms);
    if (comb == 0) return null;
    const len_u: u6 = @intCast(6 - @as(u4, @clz(comb)));
    if (len_u < 1) return null;
    if (!is64 and (n_bit != 0 or len_u > 5)) return null;
    const esize: u7 = @as(u7, 1) << @intCast(len_u);
    const levels: u6 = @intCast(esize - 1);
    if (immediate and (imms & levels) == levels) return null;
    const s: u6 = imms & levels;
    const r: u6 = immr & levels;
    const diff: u6 = (s -% r) & levels;
    const d: u6 = diff;

    const welem: u64 = if (s == 63) ~@as(u64, 0) else (@as(u64, 1) << @intCast(s + 1)) - 1;
    const telem: u64 = if (d == 63) ~@as(u64, 0) else (@as(u64, 1) << @intCast(d + 1)) - 1;

    // Rotate welem right by r within esize bits
    var rot: u64 = welem;
    if (r != 0) {
        const sh_r: u6 = r;
        const sh_l: u6 = @intCast(esize - r);
        const emask: u64 = if (esize == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(esize)) - 1;
        rot = ((welem >> sh_r) | (welem << sh_l)) & emask;
    }

    var wmask: u64 = rot;
    var tmask: u64 = telem;
    var step: u7 = esize;
    while (step < 64) : (step <<= 1) {
        wmask |= wmask << @intCast(step);
        tmask |= tmask << @intCast(step);
    }
    if (!is64) {
        wmask &= 0xffff_ffff;
        tmask &= 0xffff_ffff;
    }
    return .{ .wmask = wmask, .tmask = tmask };
}

fn decodeFpImm32(imm8: u8) u32 {
    const sign: u32 = @as(u32, (imm8 >> 7) & 1) << 31;
    const b6: u32 = (imm8 >> 6) & 1;
    const exp_hi: u32 = if (b6 == 0) 0x4000_0000 else 0x3E00_0000;
    const exp_lo: u32 = @as(u32, (imm8 >> 4) & 3) << 23;
    const frac: u32 = @as(u32, imm8 & 0xf) << 19;
    return sign | exp_hi | exp_lo | frac;
}

fn decodeFpImm64(imm8: u8) u64 {
    const sign: u64 = @as(u64, (imm8 >> 7) & 1) << 63;
    const b6: u64 = (imm8 >> 6) & 1;
    const exp_hi: u64 = if (b6 == 0) 0x4000_0000_0000_0000 else 0x3FC0_0000_0000_0000;
    const exp_lo: u64 = @as(u64, (imm8 >> 4) & 3) << 52;
    const frac: u64 = @as(u64, imm8 & 0xf) << 48;
    return sign | exp_hi | exp_lo | frac;
}

// ---- Per-region local variable allocation ----
// Locals in every region function (param 0 = $cur_pc: i64):
//   0: $cur_pc (param i64)
//   1: $blk (i32)
//   2..6: $t0, $t1, $t2, $t3, $t4 (i64 scratch)
//   7..8: $i0, $i1 (i32 scratch)
//   9..10: $f0, $f1 (f64 scratch)
//   11..12: $s0, $s1 (f32 scratch)
//   13: $nzcv (i32)
//   14..45: $x0..$x30, $sp (i64, mapped dynamically ONLY for registers used in the region!)
const L_PC: u32 = 0;
const L_BLK: u32 = 1;
const L_T0: u32 = 2;
const L_T1: u32 = 3;
const L_T2: u32 = 4;
const L_T3: u32 = 5;
const L_T4: u32 = 6;
const L_I0: u32 = 7;
const L_I1: u32 = 8;
const L_F0: u32 = 9;
const L_F1: u32 = 10;
const L_S0: u32 = 11;
const L_S1: u32 = 12;
const L_NZCV: u32 = 13;
const L_REGS_BASE: u32 = 14;

const RegionCtx = struct {
    b: *Buf,
    elf: *const ParsedElf,
    region: Region,
    reg_local: [32]u32, // 0xFFFF_FFFF if not cached in local
    used_mask: u32, // bits 0..30 = x0..x30, bit 31 = sp
    written_mask: u32,
    uses_nzcv: bool,
    writes_nzcv: bool,
    block_pcs: []const u64,
    cur_blk: usize,
    num_blks: usize,

    fn getReg(self: *RegionCtx, r: u5, is_sp: bool) !void {
        if (r == 31 and !is_sp) {
            try self.b.k64(0);
            return;
        }
        const idx: u32 = r;
        const loc = self.reg_local[idx];
        if (loc != 0xffff_ffff) {
            try self.b.lget(loc);
        } else {
            try self.b.gget(idx);
        }
    }

    fn setReg(self: *RegionCtx, r: u5, is_sp: bool) !void {
        if (r == 31 and !is_sp) {
            try self.b.byte(W.drop);
            return;
        }
        const idx: u32 = r;
        const loc = self.reg_local[idx];
        if (loc != 0xffff_ffff) {
            try self.b.lset(loc);
        } else {
            try self.b.gset(idx);
        }
    }

    fn getReg32(self: *RegionCtx, r: u5, is_sp: bool) !void {
        try self.getReg(r, is_sp);
        try self.b.byte(W.i32_wrap_i64);
    }

    fn setReg32(self: *RegionCtx, r: u5, is_sp: bool) !void {
        if (r == 31 and !is_sp) {
            try self.b.byte(W.drop);
            return;
        }
        try self.b.byte(W.i64_extend_i32_u);
        try self.setReg(r, is_sp);
    }

    fn getNzcv(self: *RegionCtx) !void {
        if (self.uses_nzcv) {
            try self.b.lget(L_NZCV);
        } else {
            try self.b.gget(G_NZCV);
        }
    }

    fn setNzcv(self: *RegionCtx) !void {
        if (self.uses_nzcv) {
            try self.b.lset(L_NZCV);
        } else {
            try self.b.gset(G_NZCV);
        }
    }

    fn loadUsedFromGlobals(self: *RegionCtx) !void {
        var r: u32 = 0;
        while (r < 32) : (r += 1) {
            if ((self.used_mask & (@as(u32, 1) << @intCast(r))) != 0) {
                try self.b.gget(r);
                try self.b.lset(self.reg_local[r]);
            }
        }
        if (self.uses_nzcv) {
            try self.b.gget(G_NZCV);
            try self.b.lset(L_NZCV);
        }
    }

    fn flushWrittenToGlobals(self: *RegionCtx) !void {
        var r: u32 = 0;
        while (r < 32) : (r += 1) {
            if ((self.written_mask & (@as(u32, 1) << @intCast(r))) != 0) {
                try self.b.lget(self.reg_local[r]);
                try self.b.gset(r);
            }
        }
        if (self.writes_nzcv and self.uses_nzcv) {
            try self.b.lget(L_NZCV);
            try self.b.gset(G_NZCV);
        }
    }

    fn findBlockIdx(self: *const RegionCtx, pc: u64) ?usize {
        var lo: usize = 0;
        var hi: usize = self.block_pcs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.block_pcs[mid] == pc) return mid;
            if (self.block_pcs[mid] < pc) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    fn emitBranchToPc(self: *RegionCtx, target_pc: u64, is_ret: bool, extra_depth: u32) !void {
        if (!is_ret and target_pc >= self.region.start and target_pc < self.region.end) {
            if (self.findBlockIdx(target_pc)) |tblk| {
                if (tblk > self.cur_blk) {
                    // Direct forward branch: breaks enclosing block $b_{tblk}
                    try self.b.brTo(@as(u32, @intCast(tblk - self.cur_blk - 1)) + extra_depth);
                } else {
                    // Backward or self branch: set $blk and jump to top of $loop
                    try self.b.k32(@intCast(tblk));
                    try self.b.lset(L_BLK);
                    try self.b.brTo(@as(u32, @intCast(self.num_blks - self.cur_blk)) + extra_depth);
                }
                return;
            }
        }
        try self.flushWrittenToGlobals();
        try self.b.k32(if (is_ret) 1 else 0);
        try self.b.gset(G_IS_RET);
        try self.b.k64(target_pc);
        try self.b.byte(W.return_op);
    }

    fn emitBranchDynamic(self: *RegionCtx, reg: u5, is_ret: bool) !void {
        try self.getReg(reg, false);
        try self.b.k64(0x00ff_ffff_ffff_ffff); // Linux aarch64 TBI0: ignore top tag byte on branch target
        try self.b.byte(W.i64_and);
        try self.b.lset(L_T0);
        try self.flushWrittenToGlobals();
        try self.b.k32(if (is_ret) 1 else 0);
        try self.b.gset(G_IS_RET);
        try self.b.lget(L_T0);
        try self.b.byte(W.return_op);
    }

    /// Emit condition test leaving i32 (0 or 1) on stack.
    fn emitCond(self: *RegionCtx, cond: u4) !void {
        switch (cond) {
            0x0 => { // EQ: Z == 1
                try self.getNzcv();
                try self.b.k32(0x4000_0000);
                try self.b.byte(W.i32_and);
                try self.b.k32(0);
                try self.b.byte(W.i32_ne);
            },
            0x1 => { // NE: Z == 0
                try self.getNzcv();
                try self.b.k32(0x4000_0000);
                try self.b.byte(W.i32_and);
                try self.b.byte(W.i32_eqz);
            },
            0x2 => { // CS/HS: C == 1
                try self.getNzcv();
                try self.b.k32(0x2000_0000);
                try self.b.byte(W.i32_and);
                try self.b.k32(0);
                try self.b.byte(W.i32_ne);
            },
            0x3 => { // CC/LO: C == 0
                try self.getNzcv();
                try self.b.k32(0x2000_0000);
                try self.b.byte(W.i32_and);
                try self.b.byte(W.i32_eqz);
            },
            0x4 => { // MI: N == 1
                try self.getNzcv();
                try self.b.k32(0);
                try self.b.byte(W.i32_lt_s);
            },
            0x5 => { // PL: N == 0
                try self.getNzcv();
                try self.b.k32(0);
                try self.b.byte(W.i32_ge_s);
            },
            0x6 => { // VS: V == 1
                try self.getNzcv();
                try self.b.k32(0x1000_0000);
                try self.b.byte(W.i32_and);
                try self.b.k32(0);
                try self.b.byte(W.i32_ne);
            },
            0x7 => { // VC: V == 0
                try self.getNzcv();
                try self.b.k32(0x1000_0000);
                try self.b.byte(W.i32_and);
                try self.b.byte(W.i32_eqz);
            },
            0x8 => { // HI: C == 1 && Z == 0
                try self.getNzcv();
                try self.b.k32(0x6000_0000);
                try self.b.byte(W.i32_and);
                try self.b.k32(0x2000_0000);
                try self.b.byte(W.i32_eq);
            },
            0x9 => { // LS: !(C == 1 && Z == 0)
                try self.getNzcv();
                try self.b.k32(0x6000_0000);
                try self.b.byte(W.i32_and);
                try self.b.k32(0x2000_0000);
                try self.b.byte(W.i32_ne);
            },
            0xA => { // GE: N == V
                try self.getNzcv();
                try self.getNzcv();
                try self.b.k32(3);
                try self.b.byte(W.i32_shl);
                try self.b.byte(W.i32_xor);
                try self.b.k32(0);
                try self.b.byte(W.i32_ge_s);
            },
            0xB => { // LT: N != V
                try self.getNzcv();
                try self.getNzcv();
                try self.b.k32(3);
                try self.b.byte(W.i32_shl);
                try self.b.byte(W.i32_xor);
                try self.b.k32(0);
                try self.b.byte(W.i32_lt_s);
            },
            0xC => { // GT: Z == 0 && N == V
                try self.getNzcv();
                try self.b.k32(0x4000_0000);
                try self.b.byte(W.i32_and);
                try self.b.byte(W.i32_eqz);
                try self.getNzcv();
                try self.getNzcv();
                try self.b.k32(3);
                try self.b.byte(W.i32_shl);
                try self.b.byte(W.i32_xor);
                try self.b.k32(0);
                try self.b.byte(W.i32_ge_s);
                try self.b.byte(W.i32_and);
            },
            0xD => { // LE: Z == 1 || N != V
                try self.getNzcv();
                try self.b.k32(0x4000_0000);
                try self.b.byte(W.i32_and);
                try self.b.k32(0);
                try self.b.byte(W.i32_ne);
                try self.getNzcv();
                try self.getNzcv();
                try self.b.k32(3);
                try self.b.byte(W.i32_shl);
                try self.b.byte(W.i32_xor);
                try self.b.k32(0);
                try self.b.byte(W.i32_lt_s);
                try self.b.byte(W.i32_or);
            },
            0xE, 0xF => try self.b.k32(1),
        }
    }

    /// Compute flags for ADDS/SUBS where L_T0 = a, L_T1 = b, L_T2 = res (32-bit or 64-bit).
    fn emitAddSubFlags(self: *RegionCtx, is64: bool, is_sub: bool) !void {
        if (is64) {
            // N: (res >>u 63) << 31
            try self.b.lget(L_T2);
            try self.b.k64(63);
            try self.b.byte(W.i64_shr_u);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.k32(31);
            try self.b.byte(W.i32_shl);
            // Z: (res == 0) << 30
            try self.b.lget(L_T2);
            try self.b.byte(W.i64_eqz);
            try self.b.k32(30);
            try self.b.byte(W.i32_shl);
            try self.b.byte(W.i32_or);
            // C: (SUB ? (a >=u b) : (res <u a)) << 29
            if (is_sub) {
                try self.b.lget(L_T0);
                try self.b.lget(L_T1);
                try self.b.byte(W.i64_ge_u);
            } else {
                try self.b.lget(L_T2);
                try self.b.lget(L_T0);
                try self.b.byte(W.i64_lt_u);
            }
            try self.b.k32(29);
            try self.b.byte(W.i32_shl);
            try self.b.byte(W.i32_or);
            // V: (((a ^ b ^ (sub?0:-1)) & (a ^ res)) >>u 63) << 28
            try self.b.lget(L_T0);
            try self.b.lget(L_T1);
            try self.b.byte(W.i64_xor);
            if (!is_sub) {
                try self.b.k64(~@as(u64, 0));
                try self.b.byte(W.i64_xor);
            }
            try self.b.lget(L_T0);
            try self.b.lget(L_T2);
            try self.b.byte(W.i64_xor);
            try self.b.byte(W.i64_and);
            try self.b.k64(63);
            try self.b.byte(W.i64_shr_u);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.k32(28);
            try self.b.byte(W.i32_shl);
            try self.b.byte(W.i32_or);
            try self.setNzcv();
        } else {
            // 32-bit in L_I0=a, L_I1=b, L_T2(low32)=res -> use L_T2 wrapped to i32
            try self.b.lget(L_T0);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.lset(L_I0);
            try self.b.lget(L_T1);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.lset(L_I1);
            // N
            try self.b.lget(L_T2);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.k32(@bitCast(@as(u32, 0x8000_0000)));
            try self.b.byte(W.i32_and);
            // Z
            try self.b.lget(L_T2);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.byte(W.i32_eqz);
            try self.b.k32(30);
            try self.b.byte(W.i32_shl);
            try self.b.byte(W.i32_or);
            // C
            if (is_sub) {
                try self.b.lget(L_I0);
                try self.b.lget(L_I1);
                try self.b.byte(W.i32_ge_u);
            } else {
                try self.b.lget(L_T2);
                try self.b.byte(W.i32_wrap_i64);
                try self.b.lget(L_I0);
                try self.b.byte(W.i32_lt_u);
            }
            try self.b.k32(29);
            try self.b.byte(W.i32_shl);
            try self.b.byte(W.i32_or);
            // V
            try self.b.lget(L_I0);
            try self.b.lget(L_I1);
            try self.b.byte(W.i32_xor);
            if (!is_sub) {
                try self.b.k32(-1);
                try self.b.byte(W.i32_xor);
            }
            try self.b.lget(L_I0);
            try self.b.lget(L_T2);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.byte(W.i32_xor);
            try self.b.byte(W.i32_and);
            try self.b.k32(31);
            try self.b.byte(W.i32_shr_u);
            try self.b.k32(28);
            try self.b.byte(W.i32_shl);
            try self.b.byte(W.i32_or);
            try self.setNzcv();
        }
    }

    fn emitLogicFlags(self: *RegionCtx, is64: bool) !void {
        // L_T2 = result
        if (is64) {
            try self.b.lget(L_T2);
            try self.b.k64(63);
            try self.b.byte(W.i64_shr_u);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.k32(31);
            try self.b.byte(W.i32_shl);
            try self.b.lget(L_T2);
            try self.b.byte(W.i64_eqz);
            try self.b.k32(30);
            try self.b.byte(W.i32_shl);
            try self.b.byte(W.i32_or);
        } else {
            try self.b.lget(L_T2);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.k32(@bitCast(@as(u32, 0x8000_0000)));
            try self.b.byte(W.i32_and);
            try self.b.lget(L_T2);
            try self.b.byte(W.i32_wrap_i64);
            try self.b.byte(W.i32_eqz);
            try self.b.k32(30);
            try self.b.byte(W.i32_shl);
            try self.b.byte(W.i32_or);
        }
        try self.setNzcv();
    }

    fn emitFallback(self: *RegionCtx, pc: u64) !void {
        try self.flushWrittenToGlobals();
        try self.b.k64(pc);
        try self.b.callFn(FN_FALLBACK);
        try self.b.byte(W.drop);
        try self.loadUsedFromGlobals();
    }

    /// Emit a direct Wasm `call $fn_target` for statically resolved BL targets
    /// (enabling LLVM cross-function inlining + LTO + PGO with zero call_indirect),
    /// or delegate indirect BLR / dynamic targets to $do_call(target_pc, -1).
    fn emitCall(self: *RegionCtx, pc: u64, direct_target: ?u64, reg_target: ?u5) !void {
        const ret_pc = pc + 4;
        if (reg_target) |rt| {
            try self.getReg(rt, false);
            try self.b.k64(0x00ff_ffff_ffff_ffff); // Linux aarch64 TBI0
            try self.b.byte(W.i64_and);
            try self.b.lset(L_T4); // save target BEFORE overwriting x30 (handles BLR x30!)
        }
        try self.b.k64(ret_pc);
        try self.setReg(30, false);
        try self.flushWrittenToGlobals();

        if (direct_target) |tpc| {
            if (findRegionForPc(self.elf.regions, tpc)) |ridx| {
                // Fast path: direct Wasm call into the target region (zero call_indirect!)
                try self.b.gget(G_DEPTH);
                try self.b.k32(MAX_CALL_DEPTH);
                try self.b.byte(W.i32_lt_s);
                try self.b.byte(W.if_op);
                try self.b.byte(W.i64_t);
                {
                    try self.b.gget(G_DEPTH);
                    try self.b.k32(1);
                    try self.b.byte(W.i32_add);
                    try self.b.gset(G_DEPTH);

                    try self.b.k64(tpc);
                    try self.b.callFn(FN_REGIONS_BASE + @as(u32, @intCast(ridx)));
                    try self.b.ltee(L_T0);

                    // Cold path: if callee exited without RET (tail call / multi-region function),
                    // finish the call in $do_call_tail.
                    try self.b.k64(0);
                    try self.b.byte(W.i64_ne);
                    try self.b.gget(G_IS_RET);
                    try self.b.byte(W.i32_eqz);
                    try self.b.byte(W.i32_and);
                    try self.b.byte(W.if_op);
                    try self.b.byte(W.void_t);
                    {
                        try self.b.lget(L_T0);
                        try self.b.callFn(FN_DO_CALL_TAIL);
                        try self.b.lset(L_T0);
                    }
                    try self.b.byte(W.end);

                    try self.b.gget(G_DEPTH);
                    try self.b.k32(1);
                    try self.b.byte(W.i32_sub);
                    try self.b.gset(G_DEPTH);

                    try self.b.lget(L_T0);
                }
                try self.b.byte(W.else_op);
                {
                    try self.b.k32(0);
                    try self.b.gset(G_IS_RET);
                    try self.b.k64(tpc);
                }
                try self.b.byte(W.end);
            } else {
                try self.b.k64(tpc);
                try self.b.k32(-1);
                try self.b.callFn(FN_DO_CALL);
            }
        } else {
            try self.b.lget(L_T4);
            try self.b.k32(-1);
            try self.b.callFn(FN_DO_CALL);
        }
        try self.b.ltee(L_T0);
        try self.b.k64(ret_pc);
        try self.b.byte(W.i64_ne);
        try self.b.byte(W.if_op);
        try self.b.byte(W.void_t);
        {
            try self.b.lget(L_T0);
            try self.b.byte(W.return_op);
        }
        try self.b.byte(W.end);
        try self.loadUsedFromGlobals();
    }

    fn emitExtendedReg(self: *RegionCtx, rm: u5, opt: u3, shift_amt: u3) !void {
        try self.getReg(rm, false);
        switch (opt) {
            0 => { // UXTB
                try self.b.k64(0xff);
                try self.b.byte(W.i64_and);
            },
            1 => { // UXTH
                try self.b.k64(0xffff);
                try self.b.byte(W.i64_and);
            },
            2 => { // UXTW
                try self.b.k64(0xffff_ffff);
                try self.b.byte(W.i64_and);
            },
            3 => {}, // UXTX
            4 => try self.b.byte(W.i64_extend8_s), // SXTB
            5 => try self.b.byte(W.i64_extend16_s), // SXTH
            6 => try self.b.byte(W.i64_extend32_s), // SXTW
            7 => {}, // SXTX
        }
        if (shift_amt != 0) {
            try self.b.k64(shift_amt);
            try self.b.byte(W.i64_shl);
        }
    }

    fn emitShiftedReg(self: *RegionCtx, is64: bool, rm: u5, stype: u2, samount: u6) !void {
        if (is64) {
            try self.getReg(rm, false);
            if (samount != 0) {
                try self.b.k64(samount);
                switch (stype) {
                    0 => try self.b.byte(W.i64_shl),
                    1 => try self.b.byte(W.i64_shr_u),
                    2 => try self.b.byte(W.i64_shr_s),
                    3 => try self.b.byte(W.i64_rotr),
                }
            }
        } else {
            try self.getReg32(rm, false);
            if (samount != 0) {
                try self.b.k32(samount);
                switch (stype) {
                    0 => try self.b.byte(W.i32_shl),
                    1 => try self.b.byte(W.i32_shr_u),
                    2 => try self.b.byte(W.i32_shr_s),
                    3 => try self.b.byte(W.i32_rotr),
                }
            }
            try self.b.byte(W.i64_extend_i32_u);
        }
    }

    fn emitFlatLoad(self: *RegionCtx, size_bytes: u8, signed: bool, is64_dst: bool) !void {
        // Expects flat virtual address (i64) on top of Wasm stack; leaves u64/i64 on stack.
        switch (size_bytes) {
            1 => {
                if (signed) {
                    try self.b.memop(W.i64_load8_s, 0);
                    if (!is64_dst) {
                        try self.b.k64(0xffff_ffff);
                        try self.b.byte(W.i64_and);
                    }
                } else {
                    try self.b.memop(W.i64_load8_u, 0);
                }
            },
            2 => {
                if (signed) {
                    try self.b.memop(W.i64_load16_s, 0);
                    if (!is64_dst) {
                        try self.b.k64(0xffff_ffff);
                        try self.b.byte(W.i64_and);
                    }
                } else {
                    try self.b.memop(W.i64_load16_u, 0);
                }
            },
            4 => {
                if (signed) {
                    try self.b.memop(W.i64_load32_s, 0);
                } else {
                    try self.b.memop(W.i64_load32_u, 0);
                }
            },
            8 => try self.b.memop(W.i64_load, 0),
            else => unreachable,
        }
    }

    fn emitFlatStore(self: *RegionCtx, size_bytes: u8) !void {
        // Expects addr (i64), val (i64) on stack.
        switch (size_bytes) {
            1 => try self.b.memop(W.i64_store8, 0),
            2 => try self.b.memop(W.i64_store16, 0),
            4 => try self.b.memop(W.i64_store32, 0),
            8 => try self.b.memop(W.i64_store, 0),
            else => unreachable,
        }
    }

    fn emitVLoad(self: *RegionCtx, rt: u5, nbytes: u8) !void {
        // Expects flat address in L_T0. Writes to V[rt] at elf.regs_va + OFF_V0 + rt*16, zeroing upper bytes!
        const voff = self.elf.regs_va + OFF_V0 + @as(u64, rt) * 16;
        switch (nbytes) {
            1 => {
                try self.b.k64(voff);
                try self.b.lget(L_T0);
                try self.b.memop(W.i64_load8_u, 0);
                try self.b.memop(W.i64_store, 0);
                try self.b.k64(voff + 8);
                try self.b.k64(0);
                try self.b.memop(W.i64_store, 0);
            },
            2 => {
                try self.b.k64(voff);
                try self.b.lget(L_T0);
                try self.b.memop(W.i64_load16_u, 0);
                try self.b.memop(W.i64_store, 0);
                try self.b.k64(voff + 8);
                try self.b.k64(0);
                try self.b.memop(W.i64_store, 0);
            },
            4 => {
                try self.b.k64(voff);
                try self.b.lget(L_T0);
                try self.b.memop(W.i64_load32_u, 0);
                try self.b.memop(W.i64_store, 0);
                try self.b.k64(voff + 8);
                try self.b.k64(0);
                try self.b.memop(W.i64_store, 0);
            },
            8 => {
                try self.b.k64(voff);
                try self.b.lget(L_T0);
                try self.b.memop(W.i64_load, 0);
                try self.b.memop(W.i64_store, 0);
                try self.b.k64(voff + 8);
                try self.b.k64(0);
                try self.b.memop(W.i64_store, 0);
            },
            16 => {
                try self.b.k64(voff);
                try self.b.lget(L_T0);
                try self.b.memop(W.i64_load, 0);
                try self.b.memop(W.i64_store, 0);
                try self.b.k64(voff + 8);
                try self.b.lget(L_T0);
                try self.b.memop(W.i64_load, 8);
                try self.b.memop(W.i64_store, 0);
            },
            else => unreachable,
        }
    }

    fn emitVStore(self: *RegionCtx, rt: u5, nbytes: u8) !void {
        // Expects flat address in L_T0. Reads V[rt] from elf.regs_va + OFF_V0 + rt*16.
        const voff = self.elf.regs_va + OFF_V0 + @as(u64, rt) * 16;
        switch (nbytes) {
            1, 2, 4, 8 => {
                try self.b.lget(L_T0);
                try self.b.k64(voff);
                try self.b.memop(W.i64_load, 0);
                try self.emitFlatStore(nbytes);
            },
            16 => {
                try self.b.lget(L_T0);
                try self.b.k64(voff);
                try self.b.memop(W.i64_load, 0);
                try self.b.memop(W.i64_store, 0);
                try self.b.lget(L_T0);
                try self.b.k64(voff + 8);
                try self.b.memop(W.i64_load, 0);
                try self.b.memop(W.i64_store, 8);
            },
            else => unreachable,
        }
    }

    /// Lower a single AArch64 instruction at `pc` into flat-memory Wasm64.
    /// Returns true if this instruction is an unconditional control-flow terminator
    /// (B / BR / RET) so following instructions in the same block are unreachable.
    fn emitInsn(self: *RegionCtx, pc: u64, w: u32) !bool {
        const op0: u4 = @truncate((w >> 25) & 0xf);

        // ---- Group 1: Data Processing — Immediate (op0 = 100x) ----
        if ((op0 & 0xe) == 0x8) {
            const op1: u3 = @truncate((w >> 23) & 0x7);
            const rd: u5 = @truncate(w & 0x1f);
            const rn: u5 = @truncate((w >> 5) & 0x1f);
            const sf: bool = (w >> 31) != 0;

            if (op1 <= 1) {
                // PC-rel addressing: ADR (sf=0) / ADRP (sf=1)
                const immlo: u64 = (w >> 29) & 3;
                const immhi: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
                const imm21: i64 = (immhi << 2) | @as(i64, @intCast(immlo));
                const val: u64 = if (sf)
                    @bitCast((@as(i64, @bitCast(pc & ~@as(u64, 4095)))) +% (imm21 << 12))
                else
                    @bitCast(@as(i64, @bitCast(pc)) +% imm21);
                try self.b.k64(val);
                try self.setReg(rd, false);
                return false;
            } else if (op1 == 2 or op1 == 3) {
                // ADD/ADDS/SUB/SUBS immediate
                const is_sub = ((w >> 30) & 1) != 0;
                const set_flags = ((w >> 29) & 1) != 0;
                const sh = (w >> 22) & 3;
                if (sh > 1) {
                    try self.emitFallback(pc);
                    return false;
                }
                const imm12: u64 = @as(u64, (w >> 10) & 0xfff) << @intCast(if (sh == 1) @as(u6, 12) else 0);
                try self.getReg(rn, true);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                try self.b.ltee(L_T0);
                try self.b.k64(imm12);
                try self.b.ltee(L_T1);
                try self.b.byte(if (is_sub) W.i64_sub else W.i64_add);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                if (set_flags) {
                    try self.b.ltee(L_T2);
                    try self.setReg(rd, false);
                    try self.emitAddSubFlags(sf, is_sub);
                } else {
                    try self.setReg(rd, true);
                }
                return false;
            } else if (op1 == 4) {
                // Logical immediate: AND/ORR/EOR/ANDS
                const opc: u2 = @truncate((w >> 29) & 3);
                const n_bit: u1 = @truncate((w >> 22) & 1);
                const immr: u6 = @truncate((w >> 16) & 0x3f);
                const imms: u6 = @truncate((w >> 10) & 0x3f);
                const bm = decodeBitMasks(sf, n_bit, imms, immr, true) orelse {
                    try self.emitFallback(pc);
                    return false;
                };
                try self.getReg(rn, false);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                try self.b.k64(bm.wmask);
                switch (opc) {
                    0, 3 => try self.b.byte(W.i64_and),
                    1 => try self.b.byte(W.i64_or),
                    2 => try self.b.byte(W.i64_xor),
                }
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                if (opc == 3) {
                    try self.b.ltee(L_T2);
                    try self.setReg(rd, false);
                    try self.emitLogicFlags(sf);
                } else {
                    try self.setReg(rd, true);
                }
                return false;
            } else if (op1 == 5) {
                // Move wide immediate: MOVN (0), MOVZ (2), MOVK (3)
                const opc: u2 = @truncate((w >> 29) & 3);
                const hw: u2 = @truncate((w >> 21) & 3);
                if (!sf and hw >= 2) {
                    try self.emitFallback(pc);
                    return false;
                }
                const imm16: u64 = (w >> 5) & 0xffff;
                const shift: u6 = @as(u6, hw) * 16;
                switch (opc) {
                    0 => { // MOVN
                        var val = ~(imm16 << shift);
                        if (!sf) val &= 0xffff_ffff;
                        try self.b.k64(val);
                        try self.setReg(rd, false);
                    },
                    2 => { // MOVZ
                        const val = imm16 << shift;
                        try self.b.k64(val);
                        try self.setReg(rd, false);
                    },
                    3 => { // MOVK
                        const clear_mask: u64 = ~(@as(u64, 0xffff) << shift);
                        const final_mask: u64 = if (sf) clear_mask else clear_mask & 0xffff_ffff;
                        try self.getReg(rd, false);
                        try self.b.k64(final_mask);
                        try self.b.byte(W.i64_and);
                        try self.b.k64(imm16 << shift);
                        try self.b.byte(W.i64_or);
                        try self.setReg(rd, false);
                    },
                    else => try self.emitFallback(pc),
                }
                return false;
            } else if (op1 == 6) {
                // Bitfield: SBFM (0), BFM (1), UBFM (2)
                const opc: u2 = @truncate((w >> 29) & 3);
                const n_bit: u1 = @truncate((w >> 22) & 1);
                const immr: u6 = @truncate((w >> 16) & 0x3f);
                const imms: u6 = @truncate((w >> 10) & 0x3f);
                if (opc == 3 or (sf and n_bit == 0) or (!sf and (n_bit != 0 or immr >= 32 or imms >= 32))) {
                    try self.emitFallback(pc);
                    return false;
                }
                const bm = decodeBitMasks(sf, n_bit, imms, immr, false) orelse {
                    try self.emitFallback(pc);
                    return false;
                };
                // ROR(src, immr) at 32 or 64 bits -> L_T0
                if (sf) {
                    try self.getReg(rn, false);
                    if (immr != 0) {
                        try self.b.k64(immr);
                        try self.b.byte(W.i64_rotr);
                    }
                    try self.b.lset(L_T0);
                } else {
                    try self.getReg32(rn, false);
                    if (immr != 0) {
                        try self.b.k32(immr);
                        try self.b.byte(W.i32_rotr);
                    }
                    try self.b.byte(W.i64_extend_i32_u);
                    try self.b.lset(L_T0);
                }
                switch (opc) {
                    2 => { // UBFM: bot = ROR(src, immr) & wmask; res = bot & tmask
                        try self.b.lget(L_T0);
                        try self.b.k64(bm.wmask & bm.tmask);
                        try self.b.byte(W.i64_and);
                        try self.setReg(rd, false);
                    },
                    1 => { // BFM: (dst & ~(wmask & tmask)) | (ROR(src, immr) & wmask & tmask)
                        try self.getReg(rd, false);
                        const active = bm.wmask & bm.tmask;
                        const keep: u64 = if (sf) ~active else (~active) & 0xffff_ffff;
                        try self.b.k64(keep);
                        try self.b.byte(W.i64_and);
                        try self.b.lget(L_T0);
                        try self.b.k64(active);
                        try self.b.byte(W.i64_and);
                        try self.b.byte(W.i64_or);
                        try self.setReg(rd, false);
                    },
                    0 => { // SBFM: replicate sign bit (bit imms of src) outside tmask!
                        // top = sign-extended bit imms of src: ((src << (63 - imms)) >>s 63) & ~tmask
                        try self.getReg(rn, false);
                        const sh: u6 = 63 - imms;
                        if (sh != 0) {
                            try self.b.k64(sh);
                            try self.b.byte(W.i64_shl);
                        }
                        try self.b.k64(63);
                        try self.b.byte(W.i64_shr_s);
                        const top_mask: u64 = if (sf) ~bm.tmask else (~bm.tmask) & 0xffff_ffff;
                        try self.b.k64(top_mask);
                        try self.b.byte(W.i64_and);
                        try self.b.lget(L_T0);
                        try self.b.k64(bm.wmask & bm.tmask);
                        try self.b.byte(W.i64_and);
                        try self.b.byte(W.i64_or);
                        try self.setReg(rd, false);
                    },
                    else => unreachable,
                }
                return false;
            } else {
                // EXTR (op1 == 7)
                const op21: u2 = @truncate((w >> 29) & 3);
                const n_bit: u1 = @truncate((w >> 22) & 1);
                const o0: u1 = @truncate((w >> 21) & 1);
                const rm: u5 = @truncate((w >> 16) & 0x1f);
                const imms: u6 = @truncate((w >> 10) & 0x3f);
                if (op21 != 0 or o0 != 0 or (sf and n_bit == 0) or (!sf and (n_bit != 0 or imms >= 32))) {
                    try self.emitFallback(pc);
                    return false;
                }
                if (imms == 0) {
                    try self.getReg(rm, false);
                    if (!sf) {
                        try self.b.k64(0xffff_ffff);
                        try self.b.byte(W.i64_and);
                    }
                    try self.setReg(rd, false);
                } else if (sf) {
                    try self.getReg(rm, false);
                    try self.b.k64(imms);
                    try self.b.byte(W.i64_shr_u);
                    try self.getReg(rn, false);
                    try self.b.k64(64 - @as(u64, imms));
                    try self.b.byte(W.i64_shl);
                    try self.b.byte(W.i64_or);
                    try self.setReg(rd, false);
                } else {
                    try self.getReg(rm, false);
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                    try self.getReg(rn, false);
                    try self.b.k64(32);
                    try self.b.byte(W.i64_shl);
                    try self.b.byte(W.i64_or);
                    try self.b.k64(imms);
                    try self.b.byte(W.i64_shr_u);
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                    try self.setReg(rd, false);
                }
                return false;
            }
        }

        // ---- Group 2: Branches, Exception Generation, System (op0 = 101x) ----
        if ((op0 & 0xe) == 0xA) {
            const top6 = w >> 26;
            if (top6 == 0x05 or top6 == 0x25) {
                // B / BL imm26
                const imm26: i64 = @as(i26, @bitCast(@as(u26, @truncate(w))));
                const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% (imm26 << 2));
                if (top6 == 0x25) {
                    try self.emitCall(pc, target, null);
                    return false;
                } else {
                    try self.emitBranchToPc(target, false, 0);
                    return true;
                }
            }
            if ((w & 0xff00_0010) == 0x5400_0000) {
                // B.cond imm19
                const cond: u4 = @truncate(w & 0xf);
                const imm19: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
                const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% (imm19 << 2));
                if (cond == 0xE or cond == 0xF) {
                    try self.emitBranchToPc(target, false, 0);
                    return true;
                }
                try self.emitCond(cond);
                try self.b.byte(W.if_op);
                try self.b.byte(W.void_t);
                try self.emitBranchToPc(target, false, 1);
                try self.b.byte(W.end);
                return false;
            }
            if ((w & 0x7e00_0000) == 0x3400_0000) {
                // CBZ / CBNZ
                const sf = (w >> 31) != 0;
                const nz = ((w >> 24) & 1) != 0;
                const rt: u5 = @truncate(w & 0x1f);
                const imm19: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
                const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% (imm19 << 2));
                if (sf) {
                    try self.getReg(rt, false);
                    try self.b.k64(0);
                    try self.b.byte(if (nz) W.i64_ne else W.i64_eq);
                } else {
                    try self.getReg32(rt, false);
                    try self.b.k32(0);
                    try self.b.byte(if (nz) W.i32_ne else W.i32_eq);
                }
                try self.b.byte(W.if_op);
                try self.b.byte(W.void_t);
                try self.emitBranchToPc(target, false, 1);
                try self.b.byte(W.end);
                return false;
            }
            if ((w & 0x7e00_0000) == 0x3600_0000) {
                // TBZ / TBNZ
                const b5: u6 = @truncate((w >> 31) & 1);
                const b40: u6 = @truncate((w >> 19) & 0x1f);
                const bit_pos: u6 = (b5 << 5) | b40;
                const nz = ((w >> 24) & 1) != 0;
                const rt: u5 = @truncate(w & 0x1f);
                const imm14: i64 = @as(i14, @bitCast(@as(u14, @truncate(w >> 5))));
                const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% (imm14 << 2));
                try self.getReg(rt, false);
                try self.b.k64(@as(u64, 1) << bit_pos);
                try self.b.byte(W.i64_and);
                try self.b.k64(0);
                try self.b.byte(if (nz) W.i64_ne else W.i64_eq);
                try self.b.byte(W.if_op);
                try self.b.byte(W.void_t);
                try self.emitBranchToPc(target, false, 1);
                try self.b.byte(W.end);
                return false;
            }
            if ((w & 0xffff_fc1f) == 0xd61f_0000) {
                // BR Xn
                const rn: u5 = @truncate((w >> 5) & 0x1f);
                try self.emitBranchDynamic(rn, false);
                return true;
            }
            if ((w & 0xffff_fc1f) == 0xd63f_0000) {
                // BLR Xn
                const rn: u5 = @truncate((w >> 5) & 0x1f);
                try self.emitCall(pc, null, rn);
                return false;
            }
            if ((w & 0xffff_fc1f) == 0xd65f_0000) {
                // RET {Xn}
                const rn: u5 = @truncate((w >> 5) & 0x1f);
                try self.emitBranchDynamic(rn, true);
                return true;
            }
            if ((w & 0xffe0_001f) == 0xd400_0001) {
                // SVC #imm -> env.kw_uk_syscall(x8, x0, x1, x2, x3, x4, x5)
                try self.flushWrittenToGlobals();
                try self.b.gget(8);
                try self.b.gget(0);
                try self.b.gget(1);
                try self.b.gget(2);
                try self.b.gget(3);
                try self.b.gget(4);
                try self.b.gget(5);
                try self.b.callFn(FN_SYSCALL);
                try self.b.gset(0);
                try self.loadUsedFromGlobals();
                return false;
            }
            // System / Hints / Barriers / MRS / MSR / DC ZVA
            if ((w & 0xffff_f01f) == 0xd503_201f or // HINT (NOP, YIELD, WFE, WFI, SEV, PAC/BTI hints)
                (w & 0xffff_f0ff) == 0xd503_30bf or // DMB
                (w & 0xffff_f0ff) == 0xd503_309f or // DSB
                (w & 0xffff_f0ff) == 0xd503_30df or // ISB
                (w & 0xffff_f0ff) == 0xd503_305f or // CLREX
                (w & 0xffff_ffe0) == 0xd50b_7520 or // IC IVAU
                (w & 0xffff_ffe0) == 0xd50b_7a20 or // DC CVAC
                (w & 0xffff_ffe0) == 0xd50b_7b20 or // DC CVAU
                (w & 0xffff_ffe0) == 0xd50b_7e20) // DC CIVAC
            {
                return false;
            }
            if ((w & 0xffff_ffe0) == 0xd50b_7420) {
                // DC ZVA, Xt -> zero 64-byte aligned cache line
                const rt: u5 = @truncate(w & 0x1f);
                try self.getReg(rt, false);
                try self.b.k64(~@as(u64, 63));
                try self.b.byte(W.i64_and);
                try self.b.k32(0);
                try self.b.k64(64);
                try self.b.byte(0xFC);
                try self.b.uleb32(11); // memory.fill
                try self.b.byte(0);
                return false;
            }
            if ((w & 0xffff_ffe0) == 0xd53b_d040) {
                // MRS Xt, TPIDR_EL0
                const rt: u5 = @truncate(w & 0x1f);
                try self.b.gget(G_TPIDR);
                try self.setReg(rt, false);
                return false;
            }
            if ((w & 0xffff_ffe0) == 0xd51b_d040) {
                // MSR TPIDR_EL0, Xt
                const rt: u5 = @truncate(w & 0x1f);
                try self.getReg(rt, false);
                try self.b.gset(G_TPIDR);
                return false;
            }
            if ((w & 0xffff_ffe0) == 0xd53b_4200) {
                // MRS Xt, NZCV
                const rt: u5 = @truncate(w & 0x1f);
                try self.getNzcv();
                try self.b.byte(W.i64_extend_i32_u);
                try self.setReg(rt, false);
                return false;
            }
            if ((w & 0xffff_ffe0) == 0xd51b_4200) {
                // MSR NZCV, Xt
                const rt: u5 = @truncate(w & 0x1f);
                try self.getReg32(rt, false);
                try self.b.k32(@bitCast(@as(u32, 0xf000_0000)));
                try self.b.byte(W.i32_and);
                try self.setNzcv();
                return false;
            }
            if ((w & 0xffff_ffe0) == 0xd53b_00e0) {
                // MRS Xt, DCZID_EL0 -> block size 64 bytes (BS=4)
                const rt: u5 = @truncate(w & 0x1f);
                try self.b.k64(4);
                try self.setReg(rt, false);
                return false;
            }
            if ((w & 0xffff_ffe0) == 0xd53b_0020) {
                // MRS Xt, CTR_EL0
                const rt: u5 = @truncate(w & 0x1f);
                try self.b.k64(0x8444_c004);
                try self.setReg(rt, false);
                return false;
            }
            try self.emitFallback(pc);
            return false;
        }

        // ---- Group 3: Loads and Stores (op0 = x1x0) ----
        if ((op0 & 0x5) == 0x4) {
            return try self.emitLoadStore(pc, w);
        }

        // ---- Group 4: Data Processing — Register (op0 = x101) ----
        if ((op0 & 0x7) == 0x5) {
            return try self.emitDpReg(pc, w);
        }

        // ---- Group 5: Scalar FP & AdvSIMD (op0 = x111) ----
        if ((op0 & 0x7) == 0x7) {
            return try self.emitFpSimd(pc, w);
        }

        try self.emitFallback(pc);
        return false;
    }

    fn emitLoadStore(self: *RegionCtx, pc: u64, w: u32) !bool {
        const op0_hi: u4 = @truncate((w >> 28) & 0xf);
        const op1: u1 = @truncate((w >> 26) & 1); // V bit (SIMD/FP)
        const op2: u2 = @truncate((w >> 23) & 3);
        const rt: u5 = @truncate(w & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);

        // 1. Load Register (literal): bits[29:27]=011, bits[25:24]=00
        if ((w & 0x3b00_0000) == 0x1800_0000) {
            const opc: u2 = @truncate((w >> 30) & 3);
            const imm19: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
            const target: u64 = @bitCast(@as(i64, @bitCast(pc)) +% (imm19 << 2));
            if (op1 == 0) {
                switch (opc) {
                    0 => { // LDR Wt
                        try self.b.k64(target);
                        try self.emitFlatLoad(4, false, false);
                        try self.setReg(rt, false);
                    },
                    1 => { // LDR Xt
                        try self.b.k64(target);
                        try self.emitFlatLoad(8, false, true);
                        try self.setReg(rt, false);
                    },
                    2 => { // LDRSW Xt
                        try self.b.k64(target);
                        try self.emitFlatLoad(4, true, true);
                        try self.setReg(rt, false);
                    },
                    3 => {}, // PRFM literal (no-op)
                }
            } else {
                const nbytes: u8 = switch (opc) {
                    0 => 4,
                    1 => 8,
                    2 => 16,
                    else => {
                        try self.emitFallback(pc);
                        return false;
                    },
                };
                try self.b.k64(target);
                try self.b.lset(L_T0);
                try self.emitVLoad(rt, nbytes);
            }
            return false;
        }

        // 2. Load/Store Pair (LDP / STP / LDNP / STNP): bits[29:27]=101
        if ((w & 0x3800_0000) == 0x2800_0000) {
            const opc: u2 = @truncate((w >> 30) & 3);
            const is_load = ((w >> 22) & 1) != 0;
            const rt2: u5 = @truncate((w >> 10) & 0x1f);
            const imm7: i64 = @as(i7, @bitCast(@as(u7, @truncate(w >> 15))));
            const is_post = op2 == 1;
            const is_pre = op2 == 3;
            const wb = is_post or is_pre;
            if (op1 == 0) {
                if (opc == 3 or (!is_load and opc == 1)) {
                    try self.emitFallback(pc);
                    return false;
                }
                const scale: u6 = if (opc == 2) 3 else 2;
                const stride: u64 = @as(u64, 1) << scale;
                const off_s: i64 = imm7 << scale;
                const off_u: u64 = @bitCast(off_s);

                try self.getReg(rn, true);
                if (!is_post and off_u != 0) {
                    try self.b.k64(off_u);
                    try self.b.byte(W.i64_add);
                }
                try self.b.lset(L_T0); // effective addr

                if (is_load) {
                    const signed = opc == 1;
                    const sz: u8 = @intCast(stride);
                    try self.b.lget(L_T0);
                    try self.emitFlatLoad(sz, signed, opc != 0);
                    try self.b.lset(L_T1);
                    try self.b.lget(L_T0);
                    try self.b.k64(stride);
                    try self.b.byte(W.i64_add);
                    try self.emitFlatLoad(sz, signed, opc != 0);
                    try self.b.lset(L_T2);
                    if (wb) {
                        try self.b.lget(L_T0);
                        if (is_post and off_u != 0) {
                            try self.b.k64(off_u);
                            try self.b.byte(W.i64_add);
                        }
                        try self.setReg(rn, true);
                    }
                    try self.b.lget(L_T1);
                    try self.setReg(rt, false);
                    try self.b.lget(L_T2);
                    try self.setReg(rt2, false);
                } else {
                    const sz: u8 = @intCast(stride);
                    try self.b.lget(L_T0);
                    try self.getReg(rt, false);
                    try self.emitFlatStore(sz);
                    try self.b.lget(L_T0);
                    try self.b.k64(stride);
                    try self.b.byte(W.i64_add);
                    try self.getReg(rt2, false);
                    try self.emitFlatStore(sz);
                    if (wb) {
                        try self.b.lget(L_T0);
                        if (is_post and off_u != 0) {
                            try self.b.k64(off_u);
                            try self.b.byte(W.i64_add);
                        }
                        try self.setReg(rn, true);
                    }
                }
                return false;
            } else {
                // FP/SIMD LDP / STP (S=4, D=8, Q=16)
                if (opc == 3) {
                    try self.emitFallback(pc);
                    return false;
                }
                const scale: u6 = @as(u6, opc) + 2;
                const stride: u64 = @as(u64, 1) << scale;
                const off_s: i64 = imm7 << scale;
                const off_u: u64 = @bitCast(off_s);
                try self.getReg(rn, true);
                if (!is_post and off_u != 0) {
                    try self.b.k64(off_u);
                    try self.b.byte(W.i64_add);
                }
                try self.b.lset(L_T0);
                try self.b.lget(L_T0);
                try self.b.lset(L_T3); // save base addr for writeback
                const sz: u8 = @intCast(stride);
                if (is_load) {
                    try self.emitVLoad(rt, sz);
                    try self.b.lget(L_T3);
                    try self.b.k64(stride);
                    try self.b.byte(W.i64_add);
                    try self.b.lset(L_T0);
                    try self.emitVLoad(rt2, sz);
                } else {
                    try self.emitVStore(rt, sz);
                    try self.b.lget(L_T3);
                    try self.b.k64(stride);
                    try self.b.byte(W.i64_add);
                    try self.b.lset(L_T0);
                    try self.emitVStore(rt2, sz);
                }
                if (wb) {
                    try self.b.lget(L_T3);
                    if (is_post and off_u != 0) {
                        try self.b.k64(off_u);
                        try self.b.byte(W.i64_add);
                    }
                    try self.setReg(rn, true);
                }
                return false;
            }
        }

        // 3. Single-register Load/Store: bits[29:27]=111
        if ((w & 0x3800_0000) == 0x3800_0000) {
            const size: u2 = @truncate((w >> 30) & 3);
            const opc: u2 = @truncate((w >> 22) & 3);
            const is_unsigned_imm = ((w >> 24) & 1) != 0;
            const bit21 = ((w >> 21) & 1) != 0;
            const mode_low: u2 = @truncate((w >> 10) & 3);

            // Check PRFM (op1=0, size=3, opc=2) -> no-op
            if (op1 == 0 and size == 3 and opc == 2) return false;

            // Compute effective address -> L_T0, optional writeback info
            var is_post = false;
            var is_pre = false;
            var wb_off: u64 = 0;

            if (is_unsigned_imm) {
                const imm12: u64 = (w >> 10) & 0xfff;
                const scale: u6 = if (op1 == 1 and size == 0 and (opc & 2) != 0) 4 else size;
                try self.getReg(rn, true);
                const scaled = imm12 << scale;
                if (scaled != 0) {
                    try self.b.k64(scaled);
                    try self.b.byte(W.i64_add);
                }
                try self.b.lset(L_T0);
            } else if (!bit21 and (mode_low == 0 or mode_low == 1 or mode_low == 3)) {
                // Unscaled (LDUR/STUR, mode=0), Post-index (mode=1), Pre-index (mode=3)
                const imm9: i64 = @as(i9, @bitCast(@as(u9, @truncate(w >> 12))));
                const off_u: u64 = @bitCast(imm9);
                is_post = mode_low == 1;
                is_pre = mode_low == 3;
                wb_off = off_u;
                try self.getReg(rn, true);
                if (!is_post and off_u != 0) {
                    try self.b.k64(off_u);
                    try self.b.byte(W.i64_add);
                }
                try self.b.lset(L_T0);
            } else if (bit21 and mode_low == 2) {
                // Register offset: [Rn, Rm, extend {#shift}]
                const rm: u5 = @truncate((w >> 16) & 0x1f);
                const opt: u3 = @truncate((w >> 13) & 7);
                const s_bit = ((w >> 12) & 1) != 0;
                const scale: u3 = if (s_bit) (if (op1 == 1 and size == 0 and (opc & 2) != 0) 4 else size) else 0;
                try self.getReg(rn, true);
                try self.emitExtendedReg(rm, opt, scale);
                try self.b.byte(W.i64_add);
                try self.b.lset(L_T0);
            } else if (bit21 and mode_low == 0 and op1 == 0) {
                // LSE Atomics! (LDADD, LDCLR, LDEOR, LDSET, LDSMAX, LDSMIN, LDUMAX, LDUMIN, SWP)
                return try self.emitLseAtomic(pc, w);
            } else {
                try self.emitFallback(pc);
                return false;
            }

            if (op1 == 0) {
                const nbytes: u8 = @as(u8, 1) << size;
                if (opc == 0) {
                    // STR
                    try self.b.lget(L_T0);
                    try self.getReg(rt, false);
                    try self.emitFlatStore(nbytes);
                    if (is_pre or is_post) {
                        try self.b.lget(L_T0);
                        if (is_post and wb_off != 0) {
                            try self.b.k64(wb_off);
                            try self.b.byte(W.i64_add);
                        }
                        try self.setReg(rn, true);
                    }
                } else {
                    // LDR / LDRS*
                    const signed = (opc & 2) != 0;
                    const is64_dst = (opc == 2) or (size == 3);
                    try self.b.lget(L_T0);
                    try self.emitFlatLoad(nbytes, signed, is64_dst);
                    try self.b.lset(L_T1);
                    if (is_pre or is_post) {
                        try self.b.lget(L_T0);
                        if (is_post and wb_off != 0) {
                            try self.b.k64(wb_off);
                            try self.b.byte(W.i64_add);
                        }
                        try self.setReg(rn, true);
                    }
                    try self.b.lget(L_T1);
                    try self.setReg(rt, false);
                }
            } else {
                const nbytes: u8 = if (size == 0 and (opc & 2) != 0) 16 else (@as(u8, 1) << size);
                const is_load = (opc & 1) != 0;
                if (is_load) {
                    try self.emitVLoad(rt, nbytes);
                } else {
                    try self.emitVStore(rt, nbytes);
                }
                if (is_pre or is_post) {
                    try self.b.lget(L_T0);
                    if (is_post and wb_off != 0) {
                        try self.b.k64(wb_off);
                        try self.b.byte(W.i64_add);
                    }
                    try self.setReg(rn, true);
                }
            }
            return false;
        }

        // 4. Load/Store Exclusive, Acquire/Release, and CAS: bits[29:24] == 001000
        if ((w & 0x3f00_0000) == 0x0800_0000) {
            return try self.emitExclusiveOrCas(pc, w);
        }

        _ = op0_hi;
        try self.emitFallback(pc);
        return false;
    }

    fn emitExclusiveOrCas(self: *RegionCtx, pc: u64, w: u32) !bool {
        const size: u2 = @truncate((w >> 30) & 3);
        const o2: u1 = @truncate((w >> 23) & 1);
        const L: u1 = @truncate((w >> 22) & 1);
        const o1: u1 = @truncate((w >> 21) & 1);
        const rs: u5 = @truncate((w >> 16) & 0x1f);
        const rt2: u5 = @truncate((w >> 10) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rt: u5 = @truncate(w & 0x1f);
        const nbytes: u8 = @as(u8, 1) << size;

        // CAS / CASA / CASL / CASAL: o2=0, o1=1, bit[15]=0 (Wait: CAS has bit[29:24]=001000, bit[23]=0, bit[21]=1 -> check exact!)
        // Exact ARM64 CAS: [31:30]=size, [29:23]=0010001, [21]=1, [14:10]=11111
        if ((w & 0x3fa0_7c00) == 0x08a0_7c00) {
            try self.getReg(rn, true);
            try self.b.ltee(L_T0);
            try self.emitFlatLoad(nbytes, false, size == 3);
            try self.b.ltee(L_T1); // old value
            try self.getReg(rs, false);
            if (size < 3) {
                const mask: u64 = (@as(u64, 1) << @intCast(nbytes * 8)) - 1;
                try self.b.k64(mask);
                try self.b.byte(W.i64_and);
            }
            try self.b.byte(W.i64_eq);
            try self.b.byte(W.if_op);
            try self.b.byte(W.void_t);
            {
                try self.b.lget(L_T0);
                try self.getReg(rt, false);
                try self.emitFlatStore(nbytes);
            }
            try self.b.byte(W.end);
            try self.b.lget(L_T1);
            try self.setReg(rs, false);
            return false;
        }

        // Ordered LDAR/STLR (o2=1, o1=0)
        if (o2 == 1 and o1 == 0) {
            if (L == 1) {
                try self.getReg(rn, true);
                try self.emitFlatLoad(nbytes, false, size == 3);
                try self.setReg(rt, false);
            } else {
                try self.getReg(rn, true);
                try self.getReg(rt, false);
                try self.emitFlatStore(nbytes);
            }
            return false;
        }

        // Single-threaded LDXR/LDAXR/STXR/STLXR (o2=0, o1=0)
        if (o2 == 0 and o1 == 0) {
            if (L == 1) {
                try self.getReg(rn, true);
                try self.emitFlatLoad(nbytes, false, size == 3);
                try self.setReg(rt, false);
            } else {
                try self.getReg(rn, true);
                try self.getReg(rt, false);
                try self.emitFlatStore(nbytes);
                try self.b.k64(0); // exclusive store succeeded!
                try self.setReg(rs, false);
            }
            return false;
        }

        // Pair LDXP/LDAXP/STXP/STLXP (o2=0, o1=1, size >= 2)
        if (o2 == 0 and o1 == 1 and size >= 2) {
            const stride: u64 = nbytes;
            try self.getReg(rn, true);
            try self.b.lset(L_T0);
            if (L == 1) {
                try self.b.lget(L_T0);
                try self.emitFlatLoad(nbytes, false, size == 3);
                try self.b.lset(L_T1);
                try self.b.lget(L_T0);
                try self.b.k64(stride);
                try self.b.byte(W.i64_add);
                try self.emitFlatLoad(nbytes, false, size == 3);
                try self.b.lset(L_T2);
                try self.b.lget(L_T1);
                try self.setReg(rt, false);
                try self.b.lget(L_T2);
                try self.setReg(rt2, false);
            } else {
                try self.b.lget(L_T0);
                try self.getReg(rt, false);
                try self.emitFlatStore(nbytes);
                try self.b.lget(L_T0);
                try self.b.k64(stride);
                try self.b.byte(W.i64_add);
                try self.getReg(rt2, false);
                try self.emitFlatStore(nbytes);
                try self.b.k64(0);
                try self.setReg(rs, false);
            }
            return false;
        }

        try self.emitFallback(pc);
        return false;
    }

    fn emitLseAtomic(self: *RegionCtx, pc: u64, w: u32) !bool {
        // LSE Atomic memory ops: [31:30]=size, [29:24]=111000, [21]=1, [15]=0, [14:12]=opc, [11:10]=00
        if (((w >> 15) & 1) != 0) {
            try self.emitFallback(pc);
            return false;
        }
        const size: u2 = @truncate((w >> 30) & 3);
        const opc: u3 = @truncate((w >> 12) & 7);
        const rs: u5 = @truncate((w >> 16) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rt: u5 = @truncate(w & 0x1f);
        const nbytes: u8 = @as(u8, 1) << size;

        // Only inline LDADD(0), LDCLR(1), LDEOR(2), LDSET(3), SWP(opc=0, bit15=1 handled below? Wait SWP has [15:10]=100000!)
        // Wait: [15:12] = 0000 LDADD, 0001 LDCLR, 0010 LDEOR, 0011 LDSET, 0100 LDSMAX, 0101 LDSMIN, 0110 LDUMAX, 0111 LDUMIN, 1000 SWP
        if (opc > 3) {
            try self.emitFallback(pc);
            return false;
        }
        try self.getReg(rn, true);
        try self.b.ltee(L_T0);
        try self.emitFlatLoad(nbytes, false, size == 3);
        try self.b.lset(L_T1); // old

        try self.b.lget(L_T0);
        try self.b.lget(L_T1);
        try self.getReg(rs, false);
        switch (opc) {
            0 => try self.b.byte(W.i64_add),
            1 => {
                try self.b.k64(~@as(u64, 0));
                try self.b.byte(W.i64_xor);
                try self.b.byte(W.i64_and);
            },
            2 => try self.b.byte(W.i64_xor),
            3 => try self.b.byte(W.i64_or),
            else => unreachable,
        }
        try self.emitFlatStore(nbytes);
        try self.b.lget(L_T1);
        try self.setReg(rt, false);
        return false;
    }

    fn emitDpReg(self: *RegionCtx, pc: u64, w: u32) !bool {
        const sf = (w >> 31) != 0;
        const rd: u5 = @truncate(w & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        const op1: u1 = @truncate((w >> 28) & 1);
        const op2: u4 = @truncate((w >> 21) & 0xf);

        if (op1 == 0 and (op2 & 0x8) == 0) {
            // Logical (shifted register): AND/BIC/ORR/ORN/EOR/EON/ANDS/BICS
            const opc: u2 = @truncate((w >> 29) & 3);
            const stype: u2 = @truncate((w >> 22) & 3);
            const invert = ((w >> 21) & 1) != 0;
            const imm6: u6 = @truncate((w >> 10) & 0x3f);
            if (!sf and imm6 >= 32) {
                try self.emitFallback(pc);
                return false;
            }
            try self.getReg(rn, false);
            if (!sf) {
                try self.b.k64(0xffff_ffff);
                try self.b.byte(W.i64_and);
            }
            try self.emitShiftedReg(sf, rm, stype, imm6);
            if (invert) {
                try self.b.k64(if (sf) ~@as(u64, 0) else 0xffff_ffff);
                try self.b.byte(W.i64_xor);
            }
            switch (opc) {
                0, 3 => try self.b.byte(W.i64_and),
                1 => try self.b.byte(W.i64_or),
                2 => try self.b.byte(W.i64_xor),
            }
            if (!sf) {
                try self.b.k64(0xffff_ffff);
                try self.b.byte(W.i64_and);
            }
            if (opc == 3) {
                try self.b.ltee(L_T2);
                try self.setReg(rd, false);
                try self.emitLogicFlags(sf);
            } else {
                try self.setReg(rd, false);
            }
            return false;
        }

        if (op1 == 0 and (op2 & 0x8) != 0) {
            // ADD/ADDS/SUB/SUBS (shifted or extended register)
            const is_sub = ((w >> 30) & 1) != 0;
            const set_flags = ((w >> 29) & 1) != 0;
            const is_ext = (op2 & 1) != 0;
            if (is_ext) {
                const opt: u3 = @truncate((w >> 13) & 7);
                const imm3: u3 = @truncate((w >> 10) & 7);
                if (imm3 > 4) {
                    try self.emitFallback(pc);
                    return false;
                }
                try self.getReg(rn, true);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                try self.b.ltee(L_T0);
                try self.emitExtendedReg(rm, opt, imm3);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                try self.b.ltee(L_T1);
                try self.b.byte(if (is_sub) W.i64_sub else W.i64_add);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                if (set_flags) {
                    try self.b.ltee(L_T2);
                    try self.setReg(rd, false);
                    try self.emitAddSubFlags(sf, is_sub);
                } else {
                    try self.setReg(rd, true);
                }
            } else {
                const stype: u2 = @truncate((w >> 22) & 3);
                const imm6: u6 = @truncate((w >> 10) & 0x3f);
                if (stype == 3 or (!sf and imm6 >= 32)) {
                    try self.emitFallback(pc);
                    return false;
                }
                try self.getReg(rn, false);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                try self.b.ltee(L_T0);
                try self.emitShiftedReg(sf, rm, stype, imm6);
                try self.b.ltee(L_T1);
                try self.b.byte(if (is_sub) W.i64_sub else W.i64_add);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                if (set_flags) {
                    try self.b.ltee(L_T2);
                    try self.setReg(rd, false);
                    try self.emitAddSubFlags(sf, is_sub);
                } else {
                    try self.setReg(rd, false);
                }
            }
            return false;
        }

        if (op1 == 1 and op2 == 0) {
            // Add/subtract with carry: ADC/ADCS/SBC/SBCS
            const is_sub = ((w >> 30) & 1) != 0;
            const set_flags = ((w >> 29) & 1) != 0;
            if (((w >> 10) & 0x3f) != 0) {
                try self.emitFallback(pc);
                return false;
            }
            // cin = (nzcv >>u 29) & 1
            try self.getNzcv();
            try self.b.k32(29);
            try self.b.byte(W.i32_shr_u);
            try self.b.k32(1);
            try self.b.byte(W.i32_and);
            try self.b.byte(W.i64_extend_i32_u);
            try self.b.lset(L_T3); // cin

            try self.getReg(rn, false);
            if (!sf) {
                try self.b.k64(0xffff_ffff);
                try self.b.byte(W.i64_and);
            }
            try self.b.lset(L_T0); // a

            try self.getReg(rm, false);
            if (is_sub) {
                try self.b.k64(~@as(u64, 0));
                try self.b.byte(W.i64_xor);
            }
            if (!sf) {
                try self.b.k64(0xffff_ffff);
                try self.b.byte(W.i64_and);
            }
            try self.b.lset(L_T1); // b (inverted if SBC)

            // s1 = a + b; res = s1 + cin
            try self.b.lget(L_T0);
            try self.b.lget(L_T1);
            try self.b.byte(W.i64_add);
            if (!sf) {
                try self.b.k64(0xffff_ffff);
                try self.b.byte(W.i64_and);
            }
            try self.b.ltee(L_T4); // s1
            try self.b.lget(L_T3);
            try self.b.byte(W.i64_add);
            if (!sf) {
                try self.b.k64(0xffff_ffff);
                try self.b.byte(W.i64_and);
            }
            try self.b.ltee(L_T2);
            try self.setReg(rd, false);

            if (set_flags) {
                if (sf) {
                    // N
                    try self.b.lget(L_T2);
                    try self.b.k64(63);
                    try self.b.byte(W.i64_shr_u);
                    try self.b.byte(W.i32_wrap_i64);
                    try self.b.k32(31);
                    try self.b.byte(W.i32_shl);
                    // Z
                    try self.b.lget(L_T2);
                    try self.b.byte(W.i64_eqz);
                    try self.b.k32(30);
                    try self.b.byte(W.i32_shl);
                    try self.b.byte(W.i32_or);
                    // C = (s1 <u a) | (res <u s1)
                    try self.b.lget(L_T4);
                    try self.b.lget(L_T0);
                    try self.b.byte(W.i64_lt_u);
                    try self.b.lget(L_T2);
                    try self.b.lget(L_T4);
                    try self.b.byte(W.i64_lt_u);
                    try self.b.byte(W.i32_or);
                    try self.b.k32(29);
                    try self.b.byte(W.i32_shl);
                    try self.b.byte(W.i32_or);
                    // V = ((~(a ^ b)) & (a ^ res)) >> 63
                    try self.b.lget(L_T0);
                    try self.b.lget(L_T1);
                    try self.b.byte(W.i64_xor);
                    try self.b.k64(~@as(u64, 0));
                    try self.b.byte(W.i64_xor);
                    try self.b.lget(L_T0);
                    try self.b.lget(L_T2);
                    try self.b.byte(W.i64_xor);
                    try self.b.byte(W.i64_and);
                    try self.b.k64(63);
                    try self.b.byte(W.i64_shr_u);
                    try self.b.byte(W.i32_wrap_i64);
                    try self.b.k32(28);
                    try self.b.byte(W.i32_shl);
                    try self.b.byte(W.i32_or);
                } else {
                    // 32-bit exact using 64-bit sum (a + b + cin): carry is bit 32!
                    try self.b.lget(L_T2);
                    try self.b.byte(W.i32_wrap_i64);
                    try self.b.k32(@bitCast(@as(u32, 0x8000_0000)));
                    try self.b.byte(W.i32_and);
                    try self.b.lget(L_T2);
                    try self.b.byte(W.i32_wrap_i64);
                    try self.b.byte(W.i32_eqz);
                    try self.b.k32(30);
                    try self.b.byte(W.i32_shl);
                    try self.b.byte(W.i32_or);
                    // C = ((a + b + cin) >> 32) & 1
                    try self.b.lget(L_T0);
                    try self.b.lget(L_T1);
                    try self.b.byte(W.i64_add);
                    try self.b.lget(L_T3);
                    try self.b.byte(W.i64_add);
                    try self.b.k64(32);
                    try self.b.byte(W.i64_shr_u);
                    try self.b.byte(W.i32_wrap_i64);
                    try self.b.k32(29);
                    try self.b.byte(W.i32_shl);
                    try self.b.byte(W.i32_or);
                    // V
                    try self.b.lget(L_T0);
                    try self.b.lget(L_T1);
                    try self.b.byte(W.i64_xor);
                    try self.b.k64(~@as(u64, 0));
                    try self.b.byte(W.i64_xor);
                    try self.b.lget(L_T0);
                    try self.b.lget(L_T2);
                    try self.b.byte(W.i64_xor);
                    try self.b.byte(W.i64_and);
                    try self.b.k64(31);
                    try self.b.byte(W.i64_shr_u);
                    try self.b.byte(W.i32_wrap_i64);
                    try self.b.k32(1);
                    try self.b.byte(W.i32_and);
                    try self.b.k32(28);
                    try self.b.byte(W.i32_shl);
                    try self.b.byte(W.i32_or);
                }
                try self.setNzcv();
            }
            return false;
        }

        if (op1 == 1 and op2 == 2) {
            // Conditional compare: CCMN (bit30=0) / CCMP (bit30=1)
            const is_sub = ((w >> 30) & 1) != 0;
            const is_imm = ((w >> 11) & 1) != 0;
            const cond: u4 = @truncate((w >> 12) & 0xf);
            const nzcv_imm: u32 = @as(u32, w & 0xf) << 28;
            try self.emitCond(cond);
            try self.b.byte(W.if_op);
            try self.b.byte(W.void_t);
            {
                try self.getReg(rn, false);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                try self.b.ltee(L_T0);
                if (is_imm) {
                    try self.b.k64(rm);
                } else {
                    try self.getReg(rm, false);
                    if (!sf) {
                        try self.b.k64(0xffff_ffff);
                        try self.b.byte(W.i64_and);
                    }
                }
                try self.b.ltee(L_T1);
                try self.b.byte(if (is_sub) W.i64_sub else W.i64_add);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                try self.b.lset(L_T2);
                try self.emitAddSubFlags(sf, is_sub);
            }
            try self.b.byte(W.else_op);
            {
                try self.b.k32(@bitCast(nzcv_imm));
                try self.setNzcv();
            }
            try self.b.byte(W.end);
            return false;
        }

        if (op1 == 1 and op2 == 4) {
            // Conditional select: CSEL / CSINC / CSINV / CSNEG
            const inv = ((w >> 30) & 1) != 0;
            const inc = ((w >> 10) & 1) != 0;
            const cond: u4 = @truncate((w >> 12) & 0xf);
            if (((w >> 29) & 1) != 0 or ((w >> 11) & 1) != 0) {
                try self.emitFallback(pc);
                return false;
            }
            try self.getReg(rn, false);
            if (!sf) {
                try self.b.k64(0xffff_ffff);
                try self.b.byte(W.i64_and);
            }
            try self.getReg(rm, false);
            if (inv) {
                try self.b.k64(~@as(u64, 0));
                try self.b.byte(W.i64_xor);
            }
            if (inc) {
                try self.b.k64(1);
                try self.b.byte(W.i64_add);
            }
            if (!sf) {
                try self.b.k64(0xffff_ffff);
                try self.b.byte(W.i64_and);
            }
            try self.emitCond(cond);
            try self.b.byte(W.select);
            try self.setReg(rd, false);
            return false;
        }

        if (op1 == 1 and op2 == 6) {
            const is_1src = ((w >> 30) & 1) != 0;
            const opcode: u6 = @truncate((w >> 10) & 0x3f);
            if (!is_1src) {
                // 2-source: UDIV(2), SDIV(3), LSLV(8), LSRV(9), ASRV(10), RORV(11)
                switch (opcode) {
                    2, 3 => { // UDIV / SDIV (ARM64: div by 0 -> 0; INT_MIN / -1 -> INT_MIN)
                        const is_signed = opcode == 3;
                        if (sf) {
                            try self.getReg(rm, false);
                            try self.b.ltee(L_T1);
                            try self.b.byte(W.i64_eqz);
                            try self.b.byte(W.if_op);
                            try self.b.byte(W.i64_t);
                            try self.b.k64(0);
                            try self.b.byte(W.else_op);
                            if (is_signed) {
                                try self.getReg(rn, false);
                                try self.b.ltee(L_T0);
                                try self.b.k64(@as(u64, 1) << 63);
                                try self.b.byte(W.i64_eq);
                                try self.b.lget(L_T1);
                                try self.b.k64(~@as(u64, 0));
                                try self.b.byte(W.i64_eq);
                                try self.b.byte(W.i32_and);
                                try self.b.byte(W.if_op);
                                try self.b.byte(W.i64_t);
                                try self.b.k64(@as(u64, 1) << 63);
                                try self.b.byte(W.else_op);
                                try self.b.lget(L_T0);
                                try self.b.lget(L_T1);
                                try self.b.byte(W.i64_div_s);
                                try self.b.byte(W.end);
                            } else {
                                try self.getReg(rn, false);
                                try self.b.lget(L_T1);
                                try self.b.byte(W.i64_div_u);
                            }
                            try self.b.byte(W.end);
                            try self.setReg(rd, false);
                        } else {
                            try self.getReg32(rm, false);
                            try self.b.ltee(L_I1);
                            try self.b.byte(W.i32_eqz);
                            try self.b.byte(W.if_op);
                            try self.b.byte(W.i32_t);
                            try self.b.k32(0);
                            try self.b.byte(W.else_op);
                            if (is_signed) {
                                try self.getReg32(rn, false);
                                try self.b.ltee(L_I0);
                                try self.b.k32(@bitCast(@as(u32, 0x8000_0000)));
                                try self.b.byte(W.i32_eq);
                                try self.b.lget(L_I1);
                                try self.b.k32(-1);
                                try self.b.byte(W.i32_eq);
                                try self.b.byte(W.i32_and);
                                try self.b.byte(W.if_op);
                                try self.b.byte(W.i32_t);
                                try self.b.k32(@bitCast(@as(u32, 0x8000_0000)));
                                try self.b.byte(W.else_op);
                                try self.b.lget(L_I0);
                                try self.b.lget(L_I1);
                                try self.b.byte(W.i32_div_s);
                                try self.b.byte(W.end);
                            } else {
                                try self.getReg32(rn, false);
                                try self.b.lget(L_I1);
                                try self.b.byte(W.i32_div_u);
                            }
                            try self.b.byte(W.end);
                            try self.setReg32(rd, false);
                        }
                        return false;
                    },
                    8, 9, 10, 11 => { // LSLV, LSRV, ASRV, RORV
                        if (sf) {
                            try self.getReg(rn, false);
                            try self.getReg(rm, false);
                            switch (opcode) {
                                8 => try self.b.byte(W.i64_shl),
                                9 => try self.b.byte(W.i64_shr_u),
                                10 => try self.b.byte(W.i64_shr_s),
                                11 => try self.b.byte(W.i64_rotr),
                                else => unreachable,
                            }
                            try self.setReg(rd, false);
                        } else {
                            try self.getReg32(rn, false);
                            try self.getReg32(rm, false);
                            switch (opcode) {
                                8 => try self.b.byte(W.i32_shl),
                                9 => try self.b.byte(W.i32_shr_u),
                                10 => try self.b.byte(W.i32_shr_s),
                                11 => try self.b.byte(W.i32_rotr),
                                else => unreachable,
                            }
                            try self.setReg32(rd, false);
                        }
                        return false;
                    },
                    else => {
                        try self.emitFallback(pc);
                        return false;
                    },
                }
            } else if (rm == 0) {
                // 1-source: RBIT(0), REV16(1), REV32/REV_W(2), REV_X(3), CLZ(4), CLS(5)
                switch (opcode) {
                    0, 1, 2, 3 => {
                        try self.getReg(rn, false);
                        try self.b.lset(L_T0);
                        if (opcode == 0) {
                            try self.emitBitSwap(L_T0, 1, 0x5555_5555_5555_5555);
                            try self.emitBitSwap(L_T0, 2, 0x3333_3333_3333_3333);
                            try self.emitBitSwap(L_T0, 4, 0x0f0f_0f0f_0f0f_0f0f);
                        }
                        try self.emitBitSwap(L_T0, 8, 0x00ff_00ff_00ff_00ff);
                        if (opcode != 1) try self.emitBitSwap(L_T0, 16, 0x0000_ffff_0000_ffff);
                        try self.b.lget(L_T0);
                        if (!sf) {
                            try self.b.k64(0xffff_ffff);
                            try self.b.byte(W.i64_and);
                        } else if (opcode == 0 or opcode == 3) {
                            try self.b.k64(32);
                            try self.b.byte(W.i64_rotr);
                        }
                        try self.setReg(rd, false);
                        return false;
                    },
                    4 => { // CLZ
                        if (sf) {
                            try self.getReg(rn, false);
                            try self.b.byte(W.i64_clz);
                            try self.setReg(rd, false);
                        } else {
                            try self.getReg32(rn, false);
                            try self.b.byte(W.i32_clz);
                            try self.setReg32(rd, false);
                        }
                        return false;
                    },
                    5 => { // CLS: clz((v ^ (v << 1)) | 1)
                        if (sf) {
                            try self.getReg(rn, false);
                            try self.b.ltee(L_T0);
                            try self.b.lget(L_T0);
                            try self.b.k64(1);
                            try self.b.byte(W.i64_shl);
                            try self.b.byte(W.i64_xor);
                            try self.b.k64(1);
                            try self.b.byte(W.i64_or);
                            try self.b.byte(W.i64_clz);
                            try self.setReg(rd, false);
                        } else {
                            try self.getReg32(rn, false);
                            try self.b.ltee(L_I0);
                            try self.b.lget(L_I0);
                            try self.b.k32(1);
                            try self.b.byte(W.i32_shl);
                            try self.b.byte(W.i32_xor);
                            try self.b.k32(1);
                            try self.b.byte(W.i32_or);
                            try self.b.byte(W.i32_clz);
                            try self.setReg32(rd, false);
                        }
                        return false;
                    },
                    else => {
                        try self.emitFallback(pc);
                        return false;
                    },
                }
            }
        }

        if (op1 == 1 and (op2 & 0x8) != 0) {
            // 3-source multiply: MADD, MSUB, SMADDL, SMSUBL, SMULH, UMADDL, UMSUBL, UMULH
            const op31: u3 = @truncate((w >> 21) & 7);
            const o0 = ((w >> 15) & 1) != 0;
            const ra: u5 = @truncate((w >> 10) & 0x1f);
            if (op31 == 0) {
                // MADD / MSUB
                try self.getReg(ra, false);
                try self.getReg(rn, false);
                try self.getReg(rm, false);
                try self.b.byte(W.i64_mul);
                try self.b.byte(if (o0) W.i64_sub else W.i64_add);
                if (!sf) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                try self.setReg(rd, false);
                return false;
            } else if (sf and (op31 == 1 or op31 == 5)) {
                // SMADDL / SMSUBL (1) or UMADDL / UMSUBL (5)
                try self.getReg(ra, false);
                try self.getReg32(rn, false);
                try self.b.byte(if (op31 == 1) W.i64_extend_i32_s else W.i64_extend_i32_u);
                try self.getReg32(rm, false);
                try self.b.byte(if (op31 == 1) W.i64_extend_i32_s else W.i64_extend_i32_u);
                try self.b.byte(W.i64_mul);
                try self.b.byte(if (o0) W.i64_sub else W.i64_add);
                try self.setReg(rd, false);
                return false;
            } else if (sf and !o0 and (op31 == 2 or op31 == 6)) {
                // SMULH (2) / UMULH (6)
                try self.getReg(rn, false);
                try self.getReg(rm, false);
                try self.b.callFn(if (op31 == 2) FN_SMULH else FN_UMULH);
                try self.setReg(rd, false);
                return false;
            }
        }

        try self.emitFallback(pc);
        return false;
    }

    fn emitBitSwap(self: *RegionCtx, loc: u32, shift: u64, mask: u64) !void {
        // loc = ((loc >> shift) & mask) | ((loc & mask) << shift)
        try self.b.lget(loc);
        try self.b.k64(shift);
        try self.b.byte(W.i64_shr_u);
        try self.b.k64(mask);
        try self.b.byte(W.i64_and);
        try self.b.lget(loc);
        try self.b.k64(mask);
        try self.b.byte(W.i64_and);
        try self.b.k64(shift);
        try self.b.byte(W.i64_shl);
        try self.b.byte(W.i64_or);
        try self.b.lset(loc);
    }

    fn emitLoadS(self: *RegionCtx, r: u5) !void {
        try self.b.k64(self.elf.regs_va + OFF_V0 + @as(u64, r) * 16);
        try self.b.memop(W.f32_load, 0);
    }

    fn emitStoreS(self: *RegionCtx, r: u5) !void {
        // Expects f32 in L_S0; writes low 32 bits and zeroes upper 96 bits of V[r]
        const voff = self.elf.regs_va + OFF_V0 + @as(u64, r) * 16;
        try self.b.k64(voff);
        try self.b.lget(L_S0);
        try self.b.byte(W.i32_reinterpret_f32);
        try self.b.byte(W.i64_extend_i32_u);
        try self.b.memop(W.i64_store, 0);
        try self.b.k64(voff + 8);
        try self.b.k64(0);
        try self.b.memop(W.i64_store, 0);
    }

    fn emitLoadD(self: *RegionCtx, r: u5) !void {
        try self.b.k64(self.elf.regs_va + OFF_V0 + @as(u64, r) * 16);
        try self.b.memop(W.f64_load, 0);
    }

    fn emitStoreD(self: *RegionCtx, r: u5) !void {
        // Expects f64 in L_F0; writes low 64 bits and zeroes upper 64 bits of V[r]
        const voff = self.elf.regs_va + OFF_V0 + @as(u64, r) * 16;
        try self.b.k64(voff);
        try self.b.lget(L_F0);
        try self.b.memop(W.f64_store, 0);
        try self.b.k64(voff + 8);
        try self.b.k64(0);
        try self.b.memop(W.i64_store, 0);
    }

    fn emitFpSimd(self: *RegionCtx, pc: u64, w: u32) !bool {
        // Inline ultra-common AdvSIMD zero-init & 128-bit bitwise ops (avoiding FN_FALLBACK 32-GPR spill!)
        // MOVI Vd.2d / Dd, #0: 0 Q 1 0111100000000 11100100000 Rd (0x2f00e400 / 0x6f00e400)
        if ((w & 0xbfff_ffe0) == 0x2f00_e400) {
            const rd: u5 = @truncate(w & 0x1f);
            const voff = self.elf.regs_va + OFF_V0 + @as(u64, rd) * 16;
            try self.b.k64(voff);
            try self.b.k64(0);
            try self.b.memop(W.i64_store, 0);
            try self.b.k64(voff + 8);
            try self.b.k64(0);
            try self.b.memop(W.i64_store, 0);
            return false;
        }
        // 128-bit AND (4e201c00), ORR/MOV (4ea01c00), EOR (6e201c00): 0 1 U 01110 size 1 Rm 000111 Rn Rd
        if ((w & 0xdf20_fc00) == 0x4e20_1c00) {
            const u_bit = ((w >> 29) & 1) != 0;
            const sz: u2 = @truncate((w >> 22) & 3);
            const op: ?u8 = if (!u_bit and sz == 0)
                W.i64_and
            else if (!u_bit and sz == 2)
                W.i64_or
            else if (u_bit and sz == 0)
                W.i64_xor
            else
                null;
            if (op) |wop| {
                const rd: u5 = @truncate(w & 0x1f);
                const rn: u5 = @truncate((w >> 5) & 0x1f);
                const rm: u5 = @truncate((w >> 16) & 0x1f);
                const vd = self.elf.regs_va + OFF_V0 + @as(u64, rd) * 16;
                const vn = self.elf.regs_va + OFF_V0 + @as(u64, rn) * 16;
                const vm = self.elf.regs_va + OFF_V0 + @as(u64, rm) * 16;
                for ([_]u64{ 0, 8 }) |lane| {
                    try self.b.k64(vd + lane);
                    try self.b.k64(vn + lane);
                    try self.b.memop(W.i64_load, 0);
                    if (wop == W.i64_or and rn == rm) {
                        // MOV Vd.16b, Vn.16b — single load+store!
                    } else {
                        try self.b.k64(vm + lane);
                        try self.b.memop(W.i64_load, 0);
                        try self.b.byte(wop);
                    }
                    try self.b.memop(W.i64_store, 0);
                }
                return false;
            }
        }
        // Scalar FP only (bit28=1, bit30=0, bit24=0); other AdvSIMD falls back cleanly to env.kw_a64_step.
        if ((w & 0x5f00_0000) != 0x1e00_0000) {
            try self.emitFallback(pc);
            return false;
        }
        const ftype: u2 = @truncate((w >> 22) & 3);
        if (ftype > 1) { // Only f32 (0) and f64 (1) inline
            try self.emitFallback(pc);
            return false;
        }
        const is_d = ftype == 1;
        const rd: u5 = @truncate(w & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rm: u5 = @truncate((w >> 16) & 0x1f);

        // 1. Conversion between FP and integer / FMOV GPR<->FP: bit24=0, bit21=1, bits[15:10]=000000
        if ((w & 0x7f20_fc00) == 0x1e20_0000) {
            const sf = (w >> 31) != 0;
            const rmode: u2 = @truncate((w >> 19) & 3);
            const opcode: u3 = @truncate((w >> 16) & 7);
            // SCVTF (rmode=0, opc=2) / UCVTF (rmode=0, opc=3)
            if (rmode == 0 and (opcode == 2 or opcode == 3)) {
                const is_u = opcode == 3;
                if (sf) {
                    try self.getReg(rn, false);
                    if (is_d) {
                        try self.b.byte(if (is_u) W.f64_convert_i64_u else W.f64_convert_i64_s);
                        try self.b.lset(L_F0);
                        try self.emitStoreD(rd);
                    } else {
                        try self.b.byte(if (is_u) W.f32_convert_i64_u else W.f32_convert_i64_s);
                        try self.b.lset(L_S0);
                        try self.emitStoreS(rd);
                    }
                } else {
                    try self.getReg32(rn, false);
                    if (is_d) {
                        try self.b.byte(if (is_u) W.f64_convert_i32_u else W.f64_convert_i32_s);
                        try self.b.lset(L_F0);
                        try self.emitStoreD(rd);
                    } else {
                        try self.b.byte(if (is_u) W.f32_convert_i32_u else W.f32_convert_i32_s);
                        try self.b.lset(L_S0);
                        try self.emitStoreS(rd);
                    }
                }
                return false;
            }
            // FCVTZS (rmode=3, opc=0) / FCVTZU (rmode=3, opc=1) using saturating 0xFC trunc_sat!
            if (rmode == 3 and (opcode == 0 or opcode == 1)) {
                const is_u = opcode == 1;
                if (is_d) try self.emitLoadD(rn) else try self.emitLoadS(rn);
                try self.b.byte(0xFC);
                const sub: u32 = if (sf)
                    (if (is_d) (if (is_u) @as(u32, 7) else 6) else (if (is_u) @as(u32, 5) else 4))
                else
                    (if (is_d) (if (is_u) @as(u32, 3) else 2) else (if (is_u) @as(u32, 1) else 0));
                try self.b.uleb32(sub);
                if (sf) {
                    try self.setReg(rd, false);
                } else {
                    try self.setReg32(rd, false);
                }
                return false;
            }
            // FMOV GPR <-> FP: rmode=0, opcode=6 (FP->GPR) or opcode=7 (GPR->FP)
            if (rmode == 0 and opcode == 6 and sf == is_d) {
                if (is_d) {
                    try self.b.k64(self.elf.regs_va + OFF_V0 + @as(u64, rn) * 16);
                    try self.b.memop(W.i64_load, 0);
                    try self.setReg(rd, false);
                } else {
                    try self.b.k64(self.elf.regs_va + OFF_V0 + @as(u64, rn) * 16);
                    try self.b.memop(W.i64_load32_u, 0);
                    try self.setReg(rd, false);
                }
                return false;
            }
            if (rmode == 0 and opcode == 7 and sf == is_d) {
                const voff = self.elf.regs_va + OFF_V0 + @as(u64, rd) * 16;
                try self.b.k64(voff);
                try self.getReg(rn, false);
                if (!is_d) {
                    try self.b.k64(0xffff_ffff);
                    try self.b.byte(W.i64_and);
                }
                try self.b.memop(W.i64_store, 0);
                try self.b.k64(voff + 8);
                try self.b.k64(0);
                try self.b.memop(W.i64_store, 0);
                return false;
            }
            try self.emitFallback(pc);
            return false;
        }

        // 2. FP 1-source: bit31=0, bit21=1, bits[14:10]=10000 (FMOV, FABS, FNEG, FSQRT, FCVT S<->D)
        if ((w & 0xff20_7c00) == 0x1e20_4000) {
            const opc: u6 = @truncate((w >> 15) & 0x3f);
            switch (opc) {
                0, 1, 2, 3 => { // FMOV, FABS, FNEG, FSQRT
                    if (is_d) {
                        try self.emitLoadD(rn);
                        switch (opc) {
                            0 => {},
                            1 => try self.b.byte(W.f64_abs),
                            2 => try self.b.byte(W.f64_neg),
                            3 => try self.b.byte(W.f64_sqrt),
                            else => unreachable,
                        }
                        try self.b.lset(L_F0);
                        try self.emitStoreD(rd);
                    } else {
                        try self.emitLoadS(rn);
                        switch (opc) {
                            0 => {},
                            1 => try self.b.byte(W.f32_abs),
                            2 => try self.b.byte(W.f32_neg),
                            3 => try self.b.byte(W.f32_sqrt),
                            else => unreachable,
                        }
                        try self.b.lset(L_S0);
                        try self.emitStoreS(rd);
                    }
                    return false;
                },
                4 => { // FCVT Sd, Dn (is_d=1 -> S)
                    if (is_d) {
                        try self.emitLoadD(rn);
                        try self.b.byte(W.f32_demote_f64);
                        try self.b.lset(L_S0);
                        try self.emitStoreS(rd);
                        return false;
                    }
                },
                5 => { // FCVT Dd, Sn (is_d=0 -> D)
                    if (!is_d) {
                        try self.emitLoadS(rn);
                        try self.b.byte(W.f64_promote_f32);
                        try self.b.lset(L_F0);
                        try self.emitStoreD(rd);
                        return false;
                    }
                },
                else => {},
            }
            try self.emitFallback(pc);
            return false;
        }

        // 3. FP Compare: FCMP / FCMPE: bit31=0, bit21=1, bits[15:10]=001000
        if ((w & 0xff20_fc07) == 0x1e20_2000) {
            const cmp_zero = ((w >> 3) & 1) != 0;
            if (is_d) {
                try self.emitLoadD(rn);
                try self.b.lset(L_F0);
                if (cmp_zero) {
                    try self.b.byte(W.f64_const);
                    try self.b.bytes(&[8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 });
                } else {
                    try self.emitLoadD(rm);
                }
                try self.b.lset(L_F1);
                // NaN check: (a != a) || (b != b) -> NZCV = 0x30000000 (C=1, V=1)
                try self.b.lget(L_F0);
                try self.b.lget(L_F0);
                try self.b.byte(W.f64_ne);
                try self.b.lget(L_F1);
                try self.b.lget(L_F1);
                try self.b.byte(W.f64_ne);
                try self.b.byte(W.i32_or);
                try self.b.byte(W.if_op);
                try self.b.byte(W.i32_t);
                try self.b.k32(0x3000_0000);
                try self.b.byte(W.else_op);
                // Ordered: N = (a < b), Z = (a == b), C = (a >= b), V = 0
                try self.b.lget(L_F0);
                try self.b.lget(L_F1);
                try self.b.byte(W.f64_lt);
                try self.b.k32(31);
                try self.b.byte(W.i32_shl);
                try self.b.lget(L_F0);
                try self.b.lget(L_F1);
                try self.b.byte(W.f64_eq);
                try self.b.k32(30);
                try self.b.byte(W.i32_shl);
                try self.b.byte(W.i32_or);
                try self.b.lget(L_F0);
                try self.b.lget(L_F1);
                try self.b.byte(W.f64_ge);
                try self.b.k32(29);
                try self.b.byte(W.i32_shl);
                try self.b.byte(W.i32_or);
                try self.b.byte(W.end);
            } else {
                try self.emitLoadS(rn);
                try self.b.lset(L_S0);
                if (cmp_zero) {
                    try self.b.byte(W.f32_const);
                    try self.b.bytes(&[4]u8{ 0, 0, 0, 0 });
                } else {
                    try self.emitLoadS(rm);
                }
                try self.b.lset(L_S1);
                try self.b.lget(L_S0);
                try self.b.lget(L_S0);
                try self.b.byte(W.f32_ne);
                try self.b.lget(L_S1);
                try self.b.lget(L_S1);
                try self.b.byte(W.f32_ne);
                try self.b.byte(W.i32_or);
                try self.b.byte(W.if_op);
                try self.b.byte(W.i32_t);
                try self.b.k32(0x3000_0000);
                try self.b.byte(W.else_op);
                try self.b.lget(L_S0);
                try self.b.lget(L_S1);
                try self.b.byte(W.f32_lt);
                try self.b.k32(31);
                try self.b.byte(W.i32_shl);
                try self.b.lget(L_S0);
                try self.b.lget(L_S1);
                try self.b.byte(W.f32_eq);
                try self.b.k32(30);
                try self.b.byte(W.i32_shl);
                try self.b.byte(W.i32_or);
                try self.b.lget(L_S0);
                try self.b.lget(L_S1);
                try self.b.byte(W.f32_ge);
                try self.b.k32(29);
                try self.b.byte(W.i32_shl);
                try self.b.byte(W.i32_or);
                try self.b.byte(W.end);
            }
            try self.setNzcv();
            return false;
        }

        // 4. FP immediate: FMOV Sd/Dd, #imm8: bit31=0, bit21=1, bits[12:5]=10000000
        if ((w & 0xff20_1fe0) == 0x1e20_1000) {
            const imm8: u8 = @truncate((w >> 13) & 0xff);
            const voff = self.elf.regs_va + OFF_V0 + @as(u64, rd) * 16;
            try self.b.k64(voff);
            if (is_d) {
                try self.b.k64(decodeFpImm64(imm8));
            } else {
                try self.b.k64(decodeFpImm32(imm8));
            }
            try self.b.memop(W.i64_store, 0);
            try self.b.k64(voff + 8);
            try self.b.k64(0);
            try self.b.memop(W.i64_store, 0);
            return false;
        }

        // 5. FP Conditional select: FCSEL: bit31=0, bit21=1, bits[11:10]=11
        if ((w & 0xff20_0c00) == 0x1e20_0c00) {
            const cond: u4 = @truncate((w >> 12) & 0xf);
            if (is_d) {
                try self.emitLoadD(rn);
                try self.emitLoadD(rm);
                try self.emitCond(cond);
                try self.b.byte(W.select);
                try self.b.lset(L_F0);
                try self.emitStoreD(rd);
            } else {
                try self.emitLoadS(rn);
                try self.emitLoadS(rm);
                try self.emitCond(cond);
                try self.b.byte(W.select);
                try self.b.lset(L_S0);
                try self.emitStoreS(rd);
            }
            return false;
        }

        // 6. FP 2-source: FMUL(0), FDIV(1), FADD(2), FSUB(3), FNMUL(8)
        if ((w & 0xff20_0c00) == 0x1e20_0800) {
            const opc: u4 = @truncate((w >> 12) & 0xf);
            if (opc <= 3 or opc == 8) {
                if (is_d) {
                    try self.emitLoadD(rn);
                    try self.emitLoadD(rm);
                    switch (opc) {
                        0 => try self.b.byte(W.f64_mul),
                        1 => try self.b.byte(W.f64_div),
                        2 => try self.b.byte(W.f64_add),
                        3 => try self.b.byte(W.f64_sub),
                        8 => {
                            try self.b.byte(W.f64_mul);
                            try self.b.byte(W.f64_neg);
                        },
                        else => unreachable,
                    }
                    try self.b.lset(L_F0);
                    try self.emitStoreD(rd);
                } else {
                    try self.emitLoadS(rn);
                    try self.emitLoadS(rm);
                    switch (opc) {
                        0 => try self.b.byte(W.f32_mul),
                        1 => try self.b.byte(W.f32_div),
                        2 => try self.b.byte(W.f32_add),
                        3 => try self.b.byte(W.f32_sub),
                        8 => {
                            try self.b.byte(W.f32_mul);
                            try self.b.byte(W.f32_neg);
                        },
                        else => unreachable,
                    }
                    try self.b.lset(L_S0);
                    try self.emitStoreS(rd);
                }
                return false;
            }
        }

        try self.emitFallback(pc);
        return false;
    }
};

// ---- Helper functions emitted into the Wasm64 module ----

fn emitUmulhBody(a: std.mem.Allocator) ![]u8 {
    // params: 0=a (i64), 1=b (i64)
    // locals: 2=a_lo, 3=a_hi, 4=b_lo, 5=b_hi, 6=p0, 7=p1, 8=p2, 9=mid
    var b = Buf.init(a);
    try b.uleb32(1); // 1 local decl group
    try b.uleb32(8);
    try b.byte(W.i64_t);

    // a_lo = a & 0xffffffff; a_hi = a >>u 32
    try b.lget(0);
    try b.k64(0xffff_ffff);
    try b.byte(W.i64_and);
    try b.lset(2);
    try b.lget(0);
    try b.k64(32);
    try b.byte(W.i64_shr_u);
    try b.lset(3);
    // b_lo = b & 0xffffffff; b_hi = b >>u 32
    try b.lget(1);
    try b.k64(0xffff_ffff);
    try b.byte(W.i64_and);
    try b.lset(4);
    try b.lget(1);
    try b.k64(32);
    try b.byte(W.i64_shr_u);
    try b.lset(5);
    // p0 = a_lo * b_lo; p1 = a_lo * b_hi; p2 = a_hi * b_lo
    try b.lget(2);
    try b.lget(4);
    try b.byte(W.i64_mul);
    try b.lset(6);
    try b.lget(2);
    try b.lget(5);
    try b.byte(W.i64_mul);
    try b.lset(7);
    try b.lget(3);
    try b.lget(4);
    try b.byte(W.i64_mul);
    try b.lset(8);
    // mid = (p0 >> 32) + (p1 & 0xffffffff) + (p2 & 0xffffffff)
    try b.lget(6);
    try b.k64(32);
    try b.byte(W.i64_shr_u);
    try b.lget(7);
    try b.k64(0xffff_ffff);
    try b.byte(W.i64_and);
    try b.byte(W.i64_add);
    try b.lget(8);
    try b.k64(0xffff_ffff);
    try b.byte(W.i64_and);
    try b.byte(W.i64_add);
    try b.lset(9);
    // return (a_hi * b_hi) + (p1 >> 32) + (p2 >> 32) + (mid >> 32)
    try b.lget(3);
    try b.lget(5);
    try b.byte(W.i64_mul);
    try b.lget(7);
    try b.k64(32);
    try b.byte(W.i64_shr_u);
    try b.byte(W.i64_add);
    try b.lget(8);
    try b.k64(32);
    try b.byte(W.i64_shr_u);
    try b.byte(W.i64_add);
    try b.lget(9);
    try b.k64(32);
    try b.byte(W.i64_shr_u);
    try b.byte(W.i64_add);
    try b.byte(W.end);
    return try b.list.toOwnedSlice(a);
}

fn emitSmulhBody(a: std.mem.Allocator) ![]u8 {
    // params: 0=a, 1=b; local: 2=u
    var b = Buf.init(a);
    try b.uleb32(1);
    try b.uleb32(1);
    try b.byte(W.i64_t);

    try b.lget(0);
    try b.lget(1);
    try b.callFn(FN_UMULH);
    try b.lset(2);
    // if (a <s 0) u -= b
    try b.lget(0);
    try b.k64(0);
    try b.byte(W.i64_lt_s);
    try b.byte(W.if_op);
    try b.byte(W.void_t);
    try b.lget(2);
    try b.lget(1);
    try b.byte(W.i64_sub);
    try b.lset(2);
    try b.byte(W.end);
    // if (b <s 0) u -= a
    try b.lget(1);
    try b.k64(0);
    try b.byte(W.i64_lt_s);
    try b.byte(W.if_op);
    try b.byte(W.void_t);
    try b.lget(2);
    try b.lget(0);
    try b.byte(W.i64_sub);
    try b.lset(2);
    try b.byte(W.end);

    try b.lget(2);
    try b.byte(W.end);
    return try b.list.toOwnedSlice(a);
}

fn emitFallbackFnBody(a: std.mem.Allocator, regs_va: u64) ![]u8 {
    // $step_fallback(pc: i64) -> next_pc: i64
    // Spills g_x0..g_x30, g_sp, pc, g_nzcv, g_tpidr to regs_va, calls env.kw_a64_step(regs_va, pc),
    // handles SVC if return == 1, reloads globals, and returns regs.pc!
    var b = Buf.init(a);
    try b.uleb32(1);
    try b.uleb32(1);
    try b.byte(W.i32_t); // local 1 = step_rc

    // Spill x[0..30]
    var r: u32 = 0;
    while (r < 31) : (r += 1) {
        try b.k64(regs_va + OFF_X0 + @as(u64, r) * 8);
        try b.gget(r);
        try b.memop(W.i64_store, 0);
    }
    try b.k64(regs_va + OFF_SP);
    try b.gget(G_SP);
    try b.memop(W.i64_store, 0);
    try b.k64(regs_va + OFF_PC);
    try b.lget(0);
    try b.memop(W.i64_store, 0);
    try b.k64(regs_va + OFF_NZCV);
    try b.gget(G_NZCV);
    try b.memop(W.i32_store, 0);
    try b.k64(regs_va + OFF_TPIDR);
    try b.gget(G_TPIDR);
    try b.memop(W.i64_store, 0);

    // Call env.kw_a64_step(regs_va, pc)
    try b.k64(regs_va);
    try b.lget(0);
    try b.callFn(FN_A64_STEP);
    try b.lset(1);

    // Reload globals from regs_va
    r = 0;
    while (r < 31) : (r += 1) {
        try b.k64(regs_va + OFF_X0 + @as(u64, r) * 8);
        try b.memop(W.i64_load, 0);
        try b.gset(r);
    }
    try b.k64(regs_va + OFF_SP);
    try b.memop(W.i64_load, 0);
    try b.gset(G_SP);
    try b.k64(regs_va + OFF_NZCV);
    try b.memop(W.i32_load, 0);
    try b.gset(G_NZCV);
    try b.k64(regs_va + OFF_TPIDR);
    try b.memop(W.i64_load, 0);
    try b.gset(G_TPIDR);

    // If step_rc == 1 (SVC), execute syscall
    try b.lget(1);
    try b.k32(1);
    try b.byte(W.i32_eq);
    try b.byte(W.if_op);
    try b.byte(W.void_t);
    {
        try b.gget(8);
        try b.gget(0);
        try b.gget(1);
        try b.gget(2);
        try b.gget(3);
        try b.gget(4);
        try b.gget(5);
        try b.callFn(FN_SYSCALL);
        try b.gset(0);
    }
    try b.byte(W.end);

    // Return updated regs.pc
    try b.k64(regs_va + OFF_PC);
    try b.memop(W.i64_load, 0);
    try b.byte(W.end);
    return try b.list.toOwnedSlice(a);
}

fn emitBinarySearchRegionIdx(b: *Buf, regions: []const Region, lo: usize, hi: usize) !void {
    if (lo >= hi) {
        try b.byte(W.unreachable_op);
        return;
    }
    if (lo + 1 == hi) {
        const reg = regions[lo];
        try b.lget(0);
        try b.k64(reg.start);
        try b.byte(W.i64_ge_u);
        try b.lget(0);
        try b.k64(reg.end);
        try b.byte(W.i64_lt_u);
        try b.byte(W.i32_and);
        try b.byte(W.if_op);
        try b.byte(W.i32_t);
        {
            try b.k32(@intCast(lo));
        }
        try b.byte(W.else_op);
        try b.byte(W.unreachable_op);
        try b.byte(W.end);
        return;
    }
    const mid = lo + (hi - lo) / 2;
    try b.lget(0);
    try b.k64(regions[mid].start);
    try b.byte(W.i64_lt_u);
    try b.byte(W.if_op);
    try b.byte(W.i32_t);
    try emitBinarySearchRegionIdx(b, regions, lo, mid);
    try b.byte(W.else_op);
    try emitBinarySearchRegionIdx(b, regions, mid, hi);
    try b.byte(W.end);
}

fn emitDispatchStepBody(a: std.mem.Allocator, regions: []const Region, cache_va: u64) ![]u8 {
    // $dispatch_step(pc: i64) -> next_pc: i64
    // When cache_va != 0, probe a 2048-entry (32 KiB) direct-mapped PC -> table_idx
    // cache at [cache_va .. cache_va + 0x8000) in O(1) before falling back to binary search.
    var b = Buf.init(a);
    if (cache_va != 0) {
        // Local 1: slot_va (i64), Local 2: ridx (i32)
        try b.uleb32(2);
        try b.uleb32(1);
        try b.byte(W.i64_t);
        try b.uleb32(1);
        try b.byte(W.i32_t);

        // slot_va = cache_va + ((pc & 0x1ffc) << 2)
        try b.k64(cache_va);
        try b.lget(0);
        try b.k64(0x1ffc);
        try b.byte(W.i64_and);
        try b.k64(2);
        try b.byte(W.i64_shl);
        try b.byte(W.i64_add);
        try b.ltee(1);
        try b.memop(W.i64_load, 0);
        try b.lget(0);
        try b.byte(W.i64_eq);
        try b.byte(W.if_op);
        try b.byte(W.void_t);
        {
            try b.lget(0);
            try b.lget(1);
            try b.memop(W.i64_load, 8);
            try b.byte(W.i32_wrap_i64);
            try b.byte(W.call_indirect);
            try b.uleb32(TY_REGION);
            try b.uleb32(0);
            try b.byte(W.return_op);
        }
        try b.byte(W.end);

        // Cold miss: binary search for region index, populate cache slot, then call_indirect.
        try emitBinarySearchRegionIdx(&b, regions, 0, regions.len);
        try b.lset(2);
        try b.lget(1);
        try b.lget(0);
        try b.memop(W.i64_store, 0);
        try b.lget(1);
        try b.lget(2);
        try b.byte(W.i64_extend_i32_u);
        try b.memop(W.i64_store, 8);
        try b.lget(0);
        try b.lget(2);
        try b.byte(W.call_indirect);
        try b.uleb32(TY_REGION);
        try b.uleb32(0);
        try b.byte(W.end);
    } else {
        // Local 1: ridx (i32)
        try b.uleb32(1);
        try b.uleb32(1);
        try b.byte(W.i32_t);
        try emitBinarySearchRegionIdx(&b, regions, 0, regions.len);
        try b.lset(1);
        try b.lget(0);
        try b.lget(1);
        try b.byte(W.call_indirect);
        try b.uleb32(TY_REGION);
        try b.uleb32(0);
        try b.byte(W.end);
    }
    return try b.list.toOwnedSlice(a);
}

fn emitDispatchLoopBody(a: std.mem.Allocator) ![]u8 {
    // $dispatch_loop(pc: i64) -> void
    var b = Buf.init(a);
    try b.uleb32(0);
    try b.byte(W.loop);
    try b.byte(W.void_t);
    {
        try b.lget(0);
        try b.k64(0);
        try b.byte(W.i64_ne);
        try b.byte(W.if_op);
        try b.byte(W.void_t);
        {
            try b.lget(0);
            try b.callFn(FN_DISPATCH_STEP);
            try b.lset(0);
            try b.brTo(1);
        }
        try b.byte(W.end);
    }
    try b.byte(W.end);
    try b.byte(W.end);
    return try b.list.toOwnedSlice(a);
}

fn emitDoCallBody(a: std.mem.Allocator) ![]u8 {
    // $do_call(target_pc: i64 [0], fn_idx: i32 [1]) -> next_pc: i64
    // local 2: tmp (i64)
    var b = Buf.init(a);
    try b.uleb32(1);
    try b.uleb32(1);
    try b.byte(W.i64_t);

    try b.gget(G_DEPTH);
    try b.k32(MAX_CALL_DEPTH);
    try b.byte(W.i32_lt_s);
    try b.byte(W.if_op);
    try b.byte(W.i64_t);
    {
        try b.gget(G_DEPTH);
        try b.k32(1);
        try b.byte(W.i32_add);
        try b.gset(G_DEPTH);

        try b.lget(1);
        try b.k32(0);
        try b.byte(W.i32_ge_s);
        try b.byte(W.if_op);
        try b.byte(W.i64_t);
        {
            try b.lget(0);
            try b.lget(1);
            try b.byte(W.call_indirect);
            try b.uleb32(TY_REGION);
            try b.uleb32(0);
        }
        try b.byte(W.else_op);
        {
            try b.lget(0);
            try b.callFn(FN_DISPATCH_STEP);
        }
        try b.byte(W.end);
        try b.lset(2);

        try b.byte(W.loop);
        try b.byte(W.void_t);
        {
            try b.lget(2);
            try b.k64(0);
            try b.byte(W.i64_ne);
            try b.gget(G_IS_RET);
            try b.byte(W.i32_eqz);
            try b.byte(W.i32_and);
            try b.byte(W.if_op);
            try b.byte(W.void_t);
            {
                try b.lget(2);
                try b.callFn(FN_DISPATCH_STEP);
                try b.lset(2);
                try b.brTo(1);
            }
            try b.byte(W.end);
        }
        try b.byte(W.end);

        try b.gget(G_DEPTH);
        try b.k32(1);
        try b.byte(W.i32_sub);
        try b.gset(G_DEPTH);

        try b.lget(2);
    }
    try b.byte(W.else_op);
    {
        try b.k32(0);
        try b.gset(G_IS_RET);
        try b.lget(0);
    }
    try b.byte(W.end);
    try b.byte(W.end);
    return try b.list.toOwnedSlice(a);
}

fn emitDoCallTailBody(a: std.mem.Allocator) ![]u8 {
    // $do_call_tail(next_pc: i64 [0]) -> final_pc: i64
    // Cold loop for direct BL callees that tail-call or span multiple regions before RET.
    var b = Buf.init(a);
    try b.uleb32(0);
    try b.byte(W.loop);
    try b.byte(W.void_t);
    {
        try b.lget(0);
        try b.k64(0);
        try b.byte(W.i64_ne);
        try b.gget(G_IS_RET);
        try b.byte(W.i32_eqz);
        try b.byte(W.i32_and);
        try b.byte(W.if_op);
        try b.byte(W.void_t);
        {
            try b.lget(0);
            try b.callFn(FN_DISPATCH_STEP);
            try b.lset(0);
            try b.brTo(1);
        }
        try b.byte(W.end);
    }
    try b.byte(W.end);
    try b.lget(0);
    try b.byte(W.end);
    return try b.list.toOwnedSlice(a);
}

fn emitSignalCallBody(a: std.mem.Allocator) ![]u8 {
    // kw_a64_signal_call(handler_pc: i64 [0], sig: i32 [1]) -> void
    // Saves all architectural globals into Wasm locals, invokes handler_pc(sig)
    // with x30=0 sentinel on a 16-byte aligned frame below g_sp, and restores globals.
    // Locals: 2..33 = saved g_x0..g_x30, g_sp (32 x i64), 34..36 = saved nzcv/is_ret/depth (3 x i32)
    var b = Buf.init(a);
    try b.uleb32(2);
    try b.uleb32(32);
    try b.byte(W.i64_t);
    try b.uleb32(3);
    try b.byte(W.i32_t);

    // Save g_x0..g_x30, g_sp
    var r: u32 = 0;
    while (r < 32) : (r += 1) {
        try b.gget(r);
        try b.lset(2 + r);
    }
    try b.gget(G_NZCV);
    try b.lset(34);
    try b.gget(G_IS_RET);
    try b.lset(35);
    try b.gget(G_DEPTH);
    try b.lset(36);

    // Set up signal frame: sp = (g_sp - 128) & ~15, x0 = sig, x30 = 0, is_ret = 0, depth = 0
    try b.gget(G_SP);
    try b.k64(128);
    try b.byte(W.i64_sub);
    try b.k64(~@as(u64, 15));
    try b.byte(W.i64_and);
    try b.gset(G_SP);

    try b.lget(1);
    try b.byte(W.i64_extend_i32_s);
    try b.gset(0);
    try b.k64(0);
    try b.gset(30);
    try b.k32(0);
    try b.gset(G_IS_RET);
    try b.k32(0);
    try b.gset(G_DEPTH);

    try b.lget(0);
    try b.callFn(FN_DISPATCH_LOOP);

    // Restore all globals
    r = 0;
    while (r < 32) : (r += 1) {
        try b.lget(2 + r);
        try b.gset(r);
    }
    try b.lget(34);
    try b.gset(G_NZCV);
    try b.lget(35);
    try b.gset(G_IS_RET);
    try b.lget(36);
    try b.gset(G_DEPTH);

    try b.byte(W.end);
    return try b.list.toOwnedSlice(a);
}

fn emitEntryFnBody(a: std.mem.Allocator, elf: *const ParsedElf) ![]u8 {
    // kw_unikernel_entry(argc: i32, argv: i64, envp: i64) -> i32
    // Builds Linux aarch64 initial stack right below elf.stack_top:
    //   [argc][argv[0..argc-1]][NULL][envp[0..envc-1]][NULL][auxv...][AT_NULL, 0]
    // Params: 0=argc (i32), 1=argv (i64), 2=envp (i64)
    // Locals: 3=envc (i64), 4=i (i64), 5=sp (i64), 6=p (i64), 7=argc64 (i64)
    var b = Buf.init(a);
    try b.uleb32(1);
    try b.uleb32(5);
    try b.byte(W.i64_t);

    // Populate aux_rand_va (16 bytes) via getrandom(278, aux_rand_va, 16, 0)
    try b.k64(278);
    try b.k64(elf.aux_rand_va);
    try b.k64(16);
    try b.k64(0);
    try b.k64(0);
    try b.k64(0);
    try b.k64(0);
    try b.callFn(FN_SYSCALL);
    try b.byte(W.drop);

    // argc64 = (u64)argc
    try b.lget(0);
    try b.byte(W.i64_extend_i32_u);
    try b.lset(7);

    // Count envc
    try b.k64(0);
    try b.lset(3);
    try b.lget(2);
    try b.k64(0);
    try b.byte(W.i64_ne);
    try b.byte(W.if_op);
    try b.byte(W.void_t);
    {
        try b.byte(W.loop);
        try b.byte(W.void_t);
        {
            try b.lget(2);
            try b.lget(3);
            try b.k64(3);
            try b.byte(W.i64_shl);
            try b.byte(W.i64_add);
            try b.memop(W.i64_load, 0);
            try b.k64(0);
            try b.byte(W.i64_ne);
            try b.byte(W.if_op);
            try b.byte(W.void_t);
            {
                try b.lget(3);
                try b.k64(1);
                try b.byte(W.i64_add);
                try b.lset(3);
                try b.brTo(1);
            }
            try b.byte(W.end);
        }
        try b.byte(W.end);
    }
    try b.byte(W.end);

    // Number of 8-byte slots: 1 (argc) + argc + 1 (NULL) + envc + 1 (NULL) + 16*2 (auxv pairs)
    const auxv_pairs: u64 = 16;
    // total_bytes = (3 + argc + envc + auxv_pairs*2) * 8, rounded up to 16 bytes
    try b.k64(elf.stack_top - 64);
    try b.lget(7);
    try b.lget(3);
    try b.byte(W.i64_add);
    try b.k64(3 + auxv_pairs * 2);
    try b.byte(W.i64_add);
    try b.k64(3);
    try b.byte(W.i64_shl);
    try b.byte(W.i64_sub);
    try b.k64(~@as(u64, 15)); // 16-byte SP alignment
    try b.byte(W.i64_and);
    try b.ltee(5); // sp
    try b.lset(6); // p

    // Write argc
    try b.lget(6);
    try b.lget(7);
    try b.memop(W.i64_store, 0);
    try b.lget(6);
    try b.k64(8);
    try b.byte(W.i64_add);
    try b.lset(6);

    // Copy argv[0..argc-1]
    try b.k64(0);
    try b.lset(4);
    try b.byte(W.loop);
    try b.byte(W.void_t);
    {
        try b.lget(4);
        try b.lget(7);
        try b.byte(W.i64_lt_u);
        try b.byte(W.if_op);
        try b.byte(W.void_t);
        {
            try b.lget(6);
            try b.lget(1);
            try b.lget(4);
            try b.k64(3);
            try b.byte(W.i64_shl);
            try b.byte(W.i64_add);
            try b.memop(W.i64_load, 0);
            try b.memop(W.i64_store, 0);
            try b.lget(6);
            try b.k64(8);
            try b.byte(W.i64_add);
            try b.lset(6);
            try b.lget(4);
            try b.k64(1);
            try b.byte(W.i64_add);
            try b.lset(4);
            try b.brTo(1);
        }
        try b.byte(W.end);
    }
    try b.byte(W.end);
    // argv NULL
    try b.lget(6);
    try b.k64(0);
    try b.memop(W.i64_store, 0);
    try b.lget(6);
    try b.k64(8);
    try b.byte(W.i64_add);
    try b.lset(6);

    // Copy envp[0..envc-1]
    try b.k64(0);
    try b.lset(4);
    try b.byte(W.loop);
    try b.byte(W.void_t);
    {
        try b.lget(4);
        try b.lget(3);
        try b.byte(W.i64_lt_u);
        try b.byte(W.if_op);
        try b.byte(W.void_t);
        {
            try b.lget(6);
            try b.lget(2);
            try b.lget(4);
            try b.k64(3);
            try b.byte(W.i64_shl);
            try b.byte(W.i64_add);
            try b.memop(W.i64_load, 0);
            try b.memop(W.i64_store, 0);
            try b.lget(6);
            try b.k64(8);
            try b.byte(W.i64_add);
            try b.lset(6);
            try b.lget(4);
            try b.k64(1);
            try b.byte(W.i64_add);
            try b.lset(4);
            try b.brTo(1);
        }
        try b.byte(W.end);
    }
    try b.byte(W.end);
    // envp NULL
    try b.lget(6);
    try b.k64(0);
    try b.memop(W.i64_store, 0);
    try b.lget(6);
    try b.k64(8);
    try b.byte(W.i64_add);
    try b.lset(6);

    // Write auxv pairs
    const auxv = [_][2]u64{
        .{ AT_PHDR, elf.phdr_va },
        .{ AT_PHENT, elf.phent },
        .{ AT_PHNUM, elf.phnum },
        .{ AT_PAGESZ, 4096 },
        .{ AT_BASE, 0 },
        .{ AT_FLAGS, 0 },
        .{ AT_ENTRY, elf.entry_va },
        .{ AT_UID, 0 },
        .{ AT_EUID, 0 },
        .{ AT_GID, 0 },
        .{ AT_EGID, 0 },
        .{ AT_HWCAP, A64_HWCAP },
        .{ AT_CLKTCK, 100 },
        .{ AT_SECURE, 0 },
        .{ AT_RANDOM, elf.aux_rand_va },
        .{ AT_NULL, 0 },
    };
    for (auxv, 0..) |kv, ai| {
        try b.lget(6);
        try b.k64(kv[0]);
        try b.memop(W.i64_store, @as(u64, ai) * 16);
        try b.lget(6);
        try b.k64(kv[1]);
        try b.memop(W.i64_store, @as(u64, ai) * 16 + 8);
    }

    // Initialize registers & enter guest at elf.entry_va
    try b.lget(5);
    try b.gset(G_SP);
    try b.k64(elf.entry_va);
    try b.callFn(FN_DISPATCH_LOOP);

    // If guest returned from entry without exit_group, return low 32 bits of x0
    try b.gget(0);
    try b.byte(W.i32_wrap_i64);
    try b.byte(W.end);
    return try b.list.toOwnedSlice(a);
}

// ---- Per-region basic block discovery & codegen ----

fn emitBlockLookup(b: *Buf, block_pcs: []const u64, lo: usize, hi: usize, fallback_idx: i32) !void {
    if (lo >= hi) {
        try b.k32(fallback_idx);
        try b.lset(L_BLK);
        return;
    }
    if (lo + 1 == hi) {
        try b.lget(L_PC);
        try b.k64(block_pcs[lo]);
        try b.byte(W.i64_eq);
        try b.byte(W.if_op);
        try b.byte(W.void_t);
        try b.k32(@intCast(lo));
        try b.lset(L_BLK);
        try b.byte(W.else_op);
        try b.k32(fallback_idx);
        try b.lset(L_BLK);
        try b.byte(W.end);
        return;
    }
    const mid = lo + (hi - lo) / 2;
    try b.lget(L_PC);
    try b.k64(block_pcs[mid]);
    try b.byte(W.i64_lt_u);
    try b.byte(W.if_op);
    try b.byte(W.void_t);
    try emitBlockLookup(b, block_pcs, lo, mid, fallback_idx);
    try b.byte(W.else_op);
    try emitBlockLookup(b, block_pcs, mid, hi, fallback_idx);
    try b.byte(W.end);
}

fn emitRegionBody(a: std.mem.Allocator, elf: *const ParsedElf, region: Region) ![]u8 {
    const seg = &elf.segs[region.seg_idx];
    const num_insns: usize = @intCast((region.end - region.start) / 4);

    // 1. Discover internal basic-block starts (including cross-region static branch targets & BL/BLR return sites!)
    var is_start = try a.alloc(bool, num_insns);
    @memset(is_start, false);
    is_start[0] = true;

    // Binary search first global branch target >= region.start
    {
        var lo: usize = 0;
        var hi: usize = elf.branch_targets.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (elf.branch_targets[mid] < region.start) lo = mid + 1 else hi = mid;
        }
        while (lo < elf.branch_targets.len and elf.branch_targets[lo] < region.end) : (lo += 1) {
            const tpc = elf.branch_targets[lo];
            if (((tpc - region.start) & 3) == 0) {
                is_start[@intCast((tpc - region.start) / 4)] = true;
            }
        }
    }

    for (0..num_insns) |i| {
        const pc = region.start + @as(u64, i) * 4;
        const w = readSegWord(seg, pc);
        const op0: u4 = @truncate((w >> 25) & 0xf);
        if ((op0 & 0xe) == 0xA) {
            const top6 = w >> 26;
            var ends_blk = false;
            if (top6 == 0x05 or top6 == 0x25 or // B / BL
                (w & 0xff00_0010) == 0x5400_0000 or // B.cond
                (w & 0x7e00_0000) == 0x3400_0000 or // CBZ / CBNZ
                (w & 0x7e00_0000) == 0x3600_0000 or // TBZ / TBNZ
                (w & 0xffff_fc1f) == 0xd61f_0000 or // BR
                (w & 0xffff_fc1f) == 0xd63f_0000 or // BLR
                (w & 0xffff_fc1f) == 0xd65f_0000) // RET
            {
                ends_blk = true;
            }
            if (ends_blk and i + 1 < num_insns) {
                is_start[i + 1] = true;
            }
        }
    }

    var block_pcs_list: std.ArrayList(u64) = .empty;
    var block_idx_list: std.ArrayList(usize) = .empty;
    for (0..num_insns) |i| {
        if (is_start[i]) {
            try block_pcs_list.append(a, region.start + @as(u64, i) * 4);
            try block_idx_list.append(a, i);
        }
    }
    const block_pcs = block_pcs_list.items;
    const num_blks = block_pcs.len;

    // 2. Accurate register usage scan by A64 instruction class (keeps Wasm locals & flush/reload minimal!)
    var used_mask: u32 = 0;
    var written_mask: u32 = 0;
    for (0..num_insns) |i| {
        const w = readSegWord(seg, region.start + @as(u64, i) * 4);
        const op0: u4 = @truncate((w >> 25) & 0xf);
        const r0: u5 = @truncate(w & 0x1f);
        const r1: u5 = @truncate((w >> 5) & 0x1f);
        const r2: u5 = @truncate((w >> 10) & 0x1f);
        const r3: u5 = @truncate((w >> 16) & 0x1f);
        if ((op0 & 0xe) == 0x8) { // DP imm
            const op1: u3 = @truncate((w >> 23) & 7);
            if (op1 <= 1 or op1 == 5) { // ADR/ADRP/MOVZ/MOVN/MOVK
                used_mask |= (@as(u32, 1) << r0);
                written_mask |= (@as(u32, 1) << r0);
            } else {
                used_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r1);
                written_mask |= (@as(u32, 1) << r0);
                if (op1 == 7) used_mask |= (@as(u32, 1) << r3); // EXTR rm
            }
        } else if ((op0 & 0xe) == 0xA) { // Branches / System
            const top6 = w >> 26;
            if (top6 == 0x25) { // BL
                used_mask |= (@as(u32, 1) << 30);
                written_mask |= (@as(u32, 1) << 30);
            } else if ((w & 0x7e00_0000) == 0x3400_0000 or (w & 0x7e00_0000) == 0x3600_0000) { // CBZ/TBZ
                used_mask |= (@as(u32, 1) << r0);
            } else if ((w & 0xffff_fc1f) == 0xd61f_0000 or (w & 0xffff_fc1f) == 0xd65f_0000) { // BR/RET
                used_mask |= (@as(u32, 1) << r1);
            } else if ((w & 0xffff_fc1f) == 0xd63f_0000) { // BLR
                used_mask |= (@as(u32, 1) << r1) | (@as(u32, 1) << 30);
                written_mask |= (@as(u32, 1) << 30);
            } else if ((w & 0xffc0_0000) == 0xd500_0000) { // MRS/MSR/DC ZVA
                used_mask |= (@as(u32, 1) << r0);
                written_mask |= (@as(u32, 1) << r0);
            }
        } else if ((op0 & 0x5) == 0x4) { // Load/Store
            const is_v = ((w >> 26) & 1) != 0;
            used_mask |= (@as(u32, 1) << r1); // Rn base (incl SP=31)
            written_mask |= (@as(u32, 1) << r1); // potential writeback
            if (!is_v) {
                used_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r2) | (@as(u32, 1) << r3);
                written_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r2) | (@as(u32, 1) << r3);
            } else if (((w >> 21) & 1) != 0) {
                used_mask |= (@as(u32, 1) << r3); // reg-offset Rm
            }
        } else if ((op0 & 0x7) == 0x5) { // DP reg
            used_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r1) | (@as(u32, 1) << r3);
            written_mask |= (@as(u32, 1) << r0);
            if (((w >> 28) & 1) != 0 and ((w >> 24) & 1) != 0) used_mask |= (@as(u32, 1) << r2); // 3-src Ra
        } else if ((op0 & 0x7) == 0x7) { // FP/SIMD: only GPR transfers touch Rd/Rn
            if ((w & 0x7f20_fc00) == 0x1e20_0000) {
                used_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r1);
                written_mask |= (@as(u32, 1) << r0);
            }
        }
    }

    var reg_local: [32]u32 = @splat(0xffff_ffff);
    var num_reg_locals: u32 = 0;
    for (0..32) |r| {
        if ((used_mask & (@as(u32, 1) << @intCast(r))) != 0) {
            reg_local[r] = L_REGS_BASE + num_reg_locals;
            num_reg_locals += 1;
        }
    }

    var b = Buf.init(a);
    // Locals declaration:
    //   1: i32 ($blk)
    //   5: i64 ($t0..$t4)
    //   2: i32 ($i0..$i1)
    //   2: f64 ($f0..$f1)
    //   2: f32 ($s0..$s1)
    //   1: i32 ($nzcv)
    //   num_reg_locals: i64 ($x...)
    const has_reg_locals: u32 = if (num_reg_locals > 0) 1 else 0;
    try b.uleb32(6 + has_reg_locals);
    try b.uleb32(1);
    try b.byte(W.i32_t);
    try b.uleb32(5);
    try b.byte(W.i64_t);
    try b.uleb32(2);
    try b.byte(W.i32_t);
    try b.uleb32(2);
    try b.byte(W.f64_t);
    try b.uleb32(2);
    try b.byte(W.f32_t);
    try b.uleb32(1);
    try b.byte(W.i32_t);
    if (num_reg_locals > 0) {
        try b.uleb32(num_reg_locals);
        try b.byte(W.i64_t);
    }

    var ctx: RegionCtx = .{
        .b = &b,
        .elf = elf,
        .region = region,
        .reg_local = reg_local,
        .used_mask = used_mask,
        .written_mask = written_mask,
        .uses_nzcv = true,
        .writes_nzcv = true,
        .block_pcs = block_pcs,
        .cur_blk = 0,
        .num_blks = num_blks,
    };

    // Prologue: load used globals into Wasm locals
    try ctx.loadUsedFromGlobals();

    // Fast path entry_pc == start_pc -> $blk = 0, else binary search block_pcs (or num_blks for mid-block fallback)
    if (num_blks == 1) {
        try b.lget(L_PC);
        try b.k64(region.start);
        try b.byte(W.i64_eq);
        try b.byte(W.if_op);
        try b.byte(W.void_t);
        try b.k32(0);
        try b.lset(L_BLK);
        try b.byte(W.else_op);
        try b.k32(1);
        try b.lset(L_BLK);
        try b.byte(W.end);
    } else {
        try b.lget(L_PC);
        try b.k64(region.start);
        try b.byte(W.i64_eq);
        try b.byte(W.if_op);
        try b.byte(W.void_t);
        try b.k32(0);
        try b.lset(L_BLK);
        try b.byte(W.else_op);
        try emitBlockLookup(&b, block_pcs, 1, num_blks, @intCast(num_blks));
        try b.byte(W.end);
    }

    // Main switch-loop:
    //   (loop $loop
    //     (block $b_fallback
    //       (block $b_{B-1} ... (block $b_0 (br_table 0..B-1 B)) <blk 0>) ... <blk B-1> <fallthrough return>
    //     )
    //     <mid-block fallback via FN_FALLBACK>
    //   )
    try b.byte(W.loop);
    try b.byte(W.void_t);
    try b.byte(W.block); // $b_fallback
    try b.byte(W.void_t);
    for (0..num_blks) |_| {
        try b.byte(W.block);
        try b.byte(W.void_t);
    }

    // br_table dispatch
    try b.lget(L_BLK);
    try b.byte(W.br_table);
    try b.uleb32(@intCast(num_blks));
    for (0..num_blks) |bi| {
        try b.uleb32(@intCast(bi));
    }
    try b.uleb32(@intCast(num_blks)); // default -> $b_fallback

    // Emit each basic block
    for (0..num_blks) |bi| {
        try b.byte(W.end); // close $b_{bi} -> body of block bi starts!
        ctx.cur_blk = bi;
        const idx_start = block_idx_list.items[bi];
        const idx_end = if (bi + 1 < num_blks) block_idx_list.items[bi + 1] else num_insns;
        var ii = idx_start;
        while (ii < idx_end) : (ii += 1) {
            const pc = region.start + @as(u64, ii) * 4;
            const w = readSegWord(seg, pc);
            const terminated = try ctx.emitInsn(pc, w);
            if (terminated) break;
        }
    }

    // Fallthrough past end of region -> return region.end (g_is_ret = 0)
    try ctx.flushWrittenToGlobals();
    try b.k32(0);
    try b.gset(G_IS_RET);
    try b.k64(region.end);
    try b.byte(W.return_op);

    // Close $b_fallback -> mid-block single-step fallback!
    try b.byte(W.end);
    try ctx.flushWrittenToGlobals();
    try b.lget(L_PC);
    try b.callFn(FN_FALLBACK);
    try b.lset(L_PC);
    try ctx.loadUsedFromGlobals();
    // If new $cur_pc left this region, return it to trampoline
    try b.lget(L_PC);
    try b.k64(region.start);
    try b.byte(W.i64_lt_u);
    try b.lget(L_PC);
    try b.k64(region.end);
    try b.byte(W.i64_ge_u);
    try b.byte(W.i32_or);
    try b.byte(W.if_op);
    try b.byte(W.void_t);
    {
        try b.k32(0);
        try b.gset(G_IS_RET);
        try b.lget(L_PC);
        try b.byte(W.return_op);
    }
    try b.byte(W.end);
    // Otherwise map $cur_pc to $blk and jump back to top of $loop!
    try emitBlockLookup(&b, block_pcs, 0, num_blks, @intCast(num_blks));
    try b.brTo(0);

    try b.byte(W.end); // end $loop
    try b.byte(W.unreachable_op);
    try b.byte(W.end); // end function
    return try b.list.toOwnedSlice(a);
}

// ---- Top-level Wasm64 module assembler ----

pub fn liftElfToWasm64(gpa: std.mem.Allocator, elf_bytes: []const u8) LiftError![]u8 {
    return liftElfToWasm64WithOpts(gpa, elf_bytes, .{});
}

pub fn liftElfToWasm64WithOpts(gpa: std.mem.Allocator, elf_bytes: []const u8, opts: LiftOptions) LiftError![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const elf = try parseElfAndPartition(a, elf_bytes, opts);
    const num_regions: u32 = @intCast(elf.regions.len);

    var out = Buf.init(a);
    try out.bytes("\x00asm\x01\x00\x00\x00");

    // 1. Type Section
    {
        var s = Buf.init(a);
        try s.uleb32(8);
        // TY_SYSCALL (0): (i64 x7) -> i64
        try s.byte(0x60);
        try s.uleb32(7);
        for (0..7) |_| try s.byte(W.i64_t);
        try s.uleb32(1);
        try s.byte(W.i64_t);
        // TY_A64_STEP (1): (i64, i64) -> i32
        try s.byte(0x60);
        try s.uleb32(2);
        try s.byte(W.i64_t);
        try s.byte(W.i64_t);
        try s.uleb32(1);
        try s.byte(W.i32_t);
        // TY_I64_I64_I64 (2): (i64, i64) -> i64
        try s.byte(0x60);
        try s.uleb32(2);
        try s.byte(W.i64_t);
        try s.byte(W.i64_t);
        try s.uleb32(1);
        try s.byte(W.i64_t);
        // TY_REGION (3): (i64) -> i64
        try s.byte(0x60);
        try s.uleb32(1);
        try s.byte(W.i64_t);
        try s.uleb32(1);
        try s.byte(W.i64_t);
        // TY_VOID_I64 (4): (i64) -> void
        try s.byte(0x60);
        try s.uleb32(1);
        try s.byte(W.i64_t);
        try s.uleb32(0);
        // TY_ENTRY (5): (i32, i64, i64) -> i32
        try s.byte(0x60);
        try s.uleb32(3);
        try s.byte(W.i32_t);
        try s.byte(W.i64_t);
        try s.byte(W.i64_t);
        try s.uleb32(1);
        try s.byte(W.i32_t);
        // TY_DO_CALL (6): (i64, i32) -> i64
        try s.byte(0x60);
        try s.uleb32(2);
        try s.byte(W.i64_t);
        try s.byte(W.i32_t);
        try s.uleb32(1);
        try s.byte(W.i64_t);
        // TY_SIG_CALL (7): (i64, i32) -> void
        try s.byte(0x60);
        try s.uleb32(2);
        try s.byte(W.i64_t);
        try s.byte(W.i32_t);
        try s.uleb32(0);

        try out.section(1, s.list.items);
    }

    // 2. Import Section: env.memory (memory64 [shared]), env.kw_uk_syscall, env.kw_a64_step
    {
        var s = Buf.init(a);
        try s.uleb32(3);
        // env.memory
        try s.str("env");
        try s.str("memory");
        try s.byte(0x02); // memory
        try s.byte(if (opts.shared_memory) 0x07 else 0x05); // memory64 (0x04) | shared (0x02)? | has_max (0x01)
        try s.uleb64(elf.initial_pages);
        try s.uleb64(opts.max_pages);
        // env.kw_uk_syscall (func 0)
        try s.str("env");
        try s.str("kw_uk_syscall");
        try s.byte(0x00);
        try s.uleb32(TY_SYSCALL);
        // env.kw_a64_step (func 1)
        try s.str("env");
        try s.str("kw_a64_step");
        try s.byte(0x00);
        try s.uleb32(TY_A64_STEP);

        try out.section(2, s.list.items);
    }

    // 3. Function Section
    {
        var s = Buf.init(a);
        try s.uleb32(9 + num_regions);
        try s.uleb32(TY_I64_I64_I64); // 2: $umulh
        try s.uleb32(TY_I64_I64_I64); // 3: $smulh
        try s.uleb32(TY_REGION); // 4: $step_fallback
        try s.uleb32(TY_REGION); // 5: $dispatch_step
        try s.uleb32(TY_VOID_I64); // 6: $dispatch_loop
        try s.uleb32(TY_DO_CALL); // 7: $do_call
        try s.uleb32(TY_REGION); // 8: $do_call_tail
        try s.uleb32(TY_ENTRY); // 9: kw_unikernel_entry
        try s.uleb32(TY_SIG_CALL); // 10: kw_a64_signal_call
        for (0..num_regions) |_| try s.uleb32(TY_REGION);
        try out.section(3, s.list.items);
    }

    // 4. Table Section (funcref table of size num_regions for $dispatch_step call_indirect)
    {
        var s = Buf.init(a);
        try s.uleb32(1);
        try s.byte(W.funcref_t);
        try s.byte(0x01); // has_max
        try s.uleb32(num_regions);
        try s.uleb32(num_regions);
        try out.section(4, s.list.items);
    }

    // 6. Global Section (NUM_GLOBALS mutable globals)
    {
        var s = Buf.init(a);
        try s.uleb32(NUM_GLOBALS);
        for (0..32) |_| { // g_x0..g_x30, g_sp (i64)
            try s.byte(W.i64_t);
            try s.byte(0x01); // mut
            try s.k64(0);
            try s.byte(W.end);
        }
        // g_nzcv (i32)
        try s.byte(W.i32_t);
        try s.byte(0x01);
        try s.k32(0);
        try s.byte(W.end);
        // g_tpidr (i64)
        try s.byte(W.i64_t);
        try s.byte(0x01);
        try s.k64(0);
        try s.byte(W.end);
        // g_is_ret (i32)
        try s.byte(W.i32_t);
        try s.byte(0x01);
        try s.k32(0);
        try s.byte(W.end);
        // g_depth (i32)
        try s.byte(W.i32_t);
        try s.byte(0x01);
        try s.k32(0);
        try s.byte(W.end);
        try out.section(6, s.list.items);
    }

    // 7. Export Section: kw_unikernel_entry, kw_a64_signal_call
    {
        var s = Buf.init(a);
        try s.uleb32(2);
        try s.str("kw_unikernel_entry");
        try s.byte(0x00);
        try s.uleb32(FN_ENTRY);
        try s.str("kw_a64_signal_call");
        try s.byte(0x00);
        try s.uleb32(FN_SIG_CALL);
        try out.section(7, s.list.items);
    }

    // 9. Element Section (populate funcref table 0 with $fn_0..$fn_{N-1})
    {
        var s = Buf.init(a);
        try s.uleb32(1);
        try s.byte(0x00); // active, table 0
        try s.k32(0);
        try s.byte(W.end);
        try s.uleb32(num_regions);
        for (0..num_regions) |ri| {
            try s.uleb32(FN_REGIONS_BASE + @as(u32, @intCast(ri)));
        }
        try out.section(9, s.list.items);
    }

    // 10. Code Section
    {
        var s = Buf.init(a);
        try s.uleb32(9 + num_regions);

        const dispatch_cache_va: u64 = if (opts.base_va != 0) opts.base_va + 0x8000 else 0;
        const helpers = [_][]const u8{
            try emitUmulhBody(a),
            try emitSmulhBody(a),
            try emitFallbackFnBody(a, elf.regs_va),
            try emitDispatchStepBody(a, elf.regions, dispatch_cache_va),
            try emitDispatchLoopBody(a),
            try emitDoCallBody(a),
            try emitDoCallTailBody(a),
            try emitEntryFnBody(a, &elf),
            try emitSignalCallBody(a),
        };
        for (helpers) |body| {
            try s.uleb32(@intCast(body.len));
            try s.bytes(body);
        }

        for (elf.regions) |region| {
            const body = try emitRegionBody(a, &elf, region);
            try s.uleb32(@intCast(body.len));
            try s.bytes(body);
        }

        try out.section(10, s.list.items);
    }

    // 11. Data Section (active segments placing ELF PT_LOAD bytes directly at p_vaddr)
    {
        var non_empty: u32 = 0;
        for (elf.segs) |seg| {
            if (seg.data.len > 0) non_empty += 1;
        }
        var s = Buf.init(a);
        try s.uleb32(non_empty);
        for (elf.segs) |seg| {
            if (seg.data.len == 0) continue;
            try s.byte(0x00); // active, memory 0
            try s.k64(seg.vaddr); // memory64 offset expr MUST be i64.const!
            try s.byte(W.end);
            try s.uleb32(@intCast(seg.data.len));
            try s.bytes(seg.data);
        }
        try out.section(11, s.list.items);
    }

    return try gpa.dupe(u8, out.list.items);
}

// ---- C ABI export for runtime/wasm2c_builder_app.cc (runs inside sealed wasm64 builder!) ----

extern fn malloc(size: usize) callconv(.c) ?[*]u8;
extern fn free(ptr: ?*anyopaque) callconv(.c) void;

const RawCAlloc = struct {
    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const align_bytes = alignment.toByteUnits();
        const extra = @max(align_bytes, @sizeOf(usize));
        const raw = malloc(len + extra) orelse return null;
        const raw_addr = @intFromPtr(raw);
        const aligned = (raw_addr + @sizeOf(usize) + align_bytes - 1) & ~(align_bytes - 1);
        const header: *usize = @ptrFromInt(aligned - @sizeOf(usize));
        header.* = raw_addr;
        return @ptrFromInt(aligned);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn freeFn(_: *anyopaque, buf: []u8, _: std.mem.Alignment, _: usize) void {
        if (buf.len == 0) return;
        const header: *usize = @ptrFromInt(@intFromPtr(buf.ptr) - @sizeOf(usize));
        free(@ptrFromInt(header.*));
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = freeFn,
    };

    fn allocator() std.mem.Allocator {
        return .{ .ptr = undefined, .vtable = &vtable };
    }
};

pub export fn rk_a64_elf_to_wasm64(
    elf_ptr: ?[*]const u8,
    elf_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int {
    out_ptr.* = null;
    out_len.* = 0;
    const ptr = elf_ptr orelse return -22; // -EINVAL
    if (elf_len < 64) return -8; // -ENOEXEC

    const gpa = RawCAlloc.allocator();
    const lifted = liftElfToWasm64(gpa, ptr[0..elf_len]) catch |err| switch (err) {
        error.OutOfMemory => return -12, // -ENOMEM
        error.ElfTooLarge => return -12,
        else => return -8, // -ENOEXEC
    };
    // Hand ownership over via raw C malloc buffer so caller can free via rk_a64_free_buf
    const buf = malloc(lifted.len) orelse {
        gpa.free(lifted);
        return -12;
    };
    @memcpy(buf[0..lifted.len], lifted);
    gpa.free(lifted);
    out_ptr.* = buf;
    out_len.* = lifted.len;
    return 0;
}

pub export fn rk_a64_free_buf(ptr: ?*anyopaque) callconv(.c) void {
    if (ptr != null) free(ptr);
}
