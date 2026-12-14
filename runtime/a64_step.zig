// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Pure-Zig 0.17.1 flat-memory A64 fallback instruction executor for `rekernel`
// AOT-lifted ARM64 ELFs (`env.kw_a64_step(regs_ptr, pc)`).
//
// Invoked ONLY for rare instructions not lowered inline by `runtime/a64_aot.zig`
// (AdvSIMD vectors, FP rounding/FMA/minmax, LSE max/min/swp, CRC32, crypto,
// system counters, or mid-block indirect-branch entry). Runs inside the dynamic
// child's Seatbelt / seccomp-bpf sandbox with strict bounds checking against
// `dyn_glue_mem_data()[0..dyn_glue_mem_size())`.

const std = @import("std");
const c = std.c;

extern "c" fn dyn_glue_mem_data() ?[*]u8;
extern "c" fn dyn_glue_mem_size() u64;
extern "c" fn wasm_rt_trap(code: c_int) noreturn;

const WASM_RT_TRAP_OOB: c_int = 1;
const WASM_RT_TRAP_UNREACHABLE: c_int = 5;

inline fn trap(code: c_int) noreturn {
    if (@import("builtin").is_test) @panic("a64_step trap");
    wasm_rt_trap(code);
}

pub const A64Regs = extern struct {
    x: [31]u64,
    sp: u64,
    pc: u64,
    nzcv: u32,
    fpcr: u32,
    fpsr: u32,
    _pad: u32,
    tpidr_el0: u64,
    v: [32][2]u64 align(16),
};

const Mem = struct {
    base: [*]u8,
    size: u64,

    fn ptr(self: Mem, va: u64, len: u64) [*]u8 {
        if (va > self.size or len > self.size - va) trap(WASM_RT_TRAP_OOB);
        return self.base + @as(usize, @intCast(va));
    }

    fn readInt(self: Mem, comptime T: type, va: u64) T {
        const p = self.ptr(va, @sizeOf(T));
        return std.mem.readInt(T, p[0..@sizeOf(T)], .little);
    }

    fn writeInt(self: Mem, comptime T: type, va: u64, val: T) void {
        const p = self.ptr(va, @sizeOf(T));
        std.mem.writeInt(T, p[0..@sizeOf(T)], val, .little);
    }
};

fn getX(r: *const A64Regs, reg: u5, is_sp: bool) u64 {
    if (reg == 31) return if (is_sp) r.sp else 0;
    return r.x[reg];
}

fn setX(r: *A64Regs, reg: u5, val: u64, is_sp: bool) void {
    if (reg == 31) {
        if (is_sp) r.sp = val;
        return;
    }
    r.x[reg] = val;
}

fn getVBytes(r: *const A64Regs, reg: u5) [16]u8 {
    return @bitCast(r.v[reg]);
}

fn setVBytes(r: *A64Regs, reg: u5, b: [16]u8) void {
    r.v[reg] = @bitCast(b);
}

fn getV128(r: *const A64Regs, reg: u5) u128 {
    return @as(u128, r.v[reg][0]) | (@as(u128, r.v[reg][1]) << 64);
}

fn setV128(r: *A64Regs, reg: u5, val: u128) void {
    r.v[reg][0] = @truncate(val);
    r.v[reg][1] = @truncate(val >> 64);
}

fn getElemU(r: *const A64Regs, reg: u5, size: u2, idx: usize) u64 {
    const b = getVBytes(r, reg);
    return switch (size) {
        0 => b[idx],
        1 => std.mem.readInt(u16, b[idx * 2 ..][0..2], .little),
        2 => std.mem.readInt(u32, b[idx * 4 ..][0..4], .little),
        3 => std.mem.readInt(u64, b[idx * 8 ..][0..8], .little),
    };
}

fn setElemU(b: *[16]u8, size: u2, idx: usize, val: u64) void {
    switch (size) {
        0 => b[idx] = @truncate(val),
        1 => std.mem.writeInt(u16, b[idx * 2 ..][0..2], @truncate(val), .little),
        2 => std.mem.writeInt(u32, b[idx * 4 ..][0..4], @truncate(val), .little),
        3 => std.mem.writeInt(u64, b[idx * 8 ..][0..8], val, .little),
    }
}

fn signExtend(val: u64, size: u2) i64 {
    return switch (size) {
        0 => @as(i8, @bitCast(@as(u8, @truncate(val)))),
        1 => @as(i16, @bitCast(@as(u16, @truncate(val)))),
        2 => @as(i32, @bitCast(@as(u32, @truncate(val)))),
        3 => @bitCast(val),
    };
}

fn evalCond(nzcv: u32, cond: u4) bool {
    const n = (nzcv >> 31) & 1 != 0;
    const z = (nzcv >> 30) & 1 != 0;
    const cf = (nzcv >> 29) & 1 != 0;
    const v = (nzcv >> 28) & 1 != 0;
    const base = switch (cond >> 1) {
        0 => z,
        1 => cf,
        2 => n,
        3 => v,
        4 => cf and !z,
        5 => n == v,
        6 => !z and (n == v),
        7 => true,
        else => unreachable,
    };
    return if ((cond & 1) != 0 and cond < 0xE) !base else base;
}

fn fpCmpFlags(comptime T: type, a: T, b: T) u32 {
    if (std.math.isNan(a) or std.math.isNan(b)) return 0x3000_0000;
    if (a < b) return 0x8000_0000;
    if (a == b) return 0x6000_0000;
    return 0x2000_0000;
}

fn roundFp(comptime T: type, x: T, mode: u3) T {
    if (std.math.isNan(x) or std.math.isInf(x) or x == 0) return x;
    return switch (mode) {
        0, 6 => blk: { // N (tie to even), X
            const f = @floor(x);
            const diff = x - f;
            if (diff > 0.5) break :blk f + 1.0;
            if (diff < 0.5) break :blk f;
            // Exactly half: round to even
            const half = f * 0.5;
            break :blk if (@floor(half) == half) f else f + 1.0;
        },
        1 => @ceil(x), // P (+inf)
        2 => @floor(x), // M (-inf)
        3 => @trunc(x), // Z (toward 0)
        4 => @round(x), // A (tie away from 0)
        7 => @round(x), // I (current FPCR mode; default round-to-nearest)
        else => x,
    };
}

fn fpToIntSat(comptime FT: type, comptime IT: type, x: FT) IT {
    if (std.math.isNan(x)) return 0;
    const min_v: FT = @floatFromInt(std.math.minInt(IT));
    const max_v: FT = @floatFromInt(std.math.maxInt(IT));
    if (x <= min_v) return std.math.minInt(IT);
    if (x >= max_v) return std.math.maxInt(IT);
    return @intFromFloat(x);
}

fn crc32Step(acc_in: u32, data: u64, nbytes: usize, poly: u32) u32 {
    var acc = acc_in;
    var d = data;
    for (0..nbytes) |_| {
        acc ^= @as(u32, @truncate(d & 0xff));
        d >>= 8;
        for (0..8) |_| {
            if ((acc & 1) != 0) {
                acc = (acc >> 1) ^ poly;
            } else {
                acc >>= 1;
            }
        }
    }
    return acc;
}

fn execAdvSimdModImm(r: *A64Regs, w: u32) bool {
    const q = ((w >> 30) & 1) != 0;
    const op = ((w >> 29) & 1) != 0;
    const cmode: u4 = @truncate((w >> 12) & 0xf);
    const rd: u5 = @truncate(w & 0x1f);
    const abc: u8 = @truncate(((w >> 16) & 7) << 5);
    const defgh: u8 = @truncate((w >> 5) & 0x1f);
    const imm8: u8 = abc | defgh;
    const lanes_bytes: usize = if (q) 16 else 8;
    var val64: u64 = 0;

    if ((cmode & 0x9) == 0x0) { // MOVI/MVNI 32-bit shifted
        const sh: u5 = @as(u5, @intCast((cmode >> 1) & 3)) * 8;
        var v32: u32 = @as(u32, imm8) << sh;
        if (op) v32 = ~v32;
        val64 = @as(u64, v32) | (@as(u64, v32) << 32);
        var dst: [16]u8 = @splat(0);
        std.mem.writeInt(u64, dst[0..8], val64, .little);
        if (q) std.mem.writeInt(u64, dst[8..16], val64, .little);
        setVBytes(r, rd, dst);
        return true;
    }
    if ((cmode & 0x9) == 0x1 and (cmode & 0x8) == 0) { // ORR/BIC 32-bit shifted
        const sh: u5 = @as(u5, @intCast((cmode >> 1) & 3)) * 8;
        const v32: u32 = @as(u32, imm8) << sh;
        val64 = @as(u64, v32) | (@as(u64, v32) << 32);
        var dst = getVBytes(r, rd);
        var lo = std.mem.readInt(u64, dst[0..8], .little);
        var hi = std.mem.readInt(u64, dst[8..16], .little);
        if (op) {
            lo &= ~val64;
            hi = if (q) hi & ~val64 else 0;
        } else {
            lo |= val64;
            hi = if (q) hi | val64 else 0;
        }
        std.mem.writeInt(u64, dst[0..8], lo, .little);
        std.mem.writeInt(u64, dst[8..16], hi, .little);
        setVBytes(r, rd, dst);
        return true;
    }
    if (cmode == 0x8 or cmode == 0xA) { // MOVI/MVNI 16-bit
        const sh: u4 = if (cmode == 0xA) 8 else 0;
        var v16: u16 = @as(u16, imm8) << sh;
        if (op) v16 = ~v16;
        var dst: [16]u8 = @splat(0);
        var i: usize = 0;
        while (i < lanes_bytes) : (i += 2) {
            std.mem.writeInt(u16, dst[i..][0..2], v16, .little);
        }
        setVBytes(r, rd, dst);
        return true;
    }
    if (cmode == 0x9 or cmode == 0xB) { // ORR/BIC 16-bit
        const sh: u4 = if (cmode == 0xB) 8 else 0;
        const v16: u16 = @as(u16, imm8) << sh;
        var dst = getVBytes(r, rd);
        var i: usize = 0;
        while (i < lanes_bytes) : (i += 2) {
            var cur = std.mem.readInt(u16, dst[i..][0..2], .little);
            cur = if (op) cur & ~v16 else cur | v16;
            std.mem.writeInt(u16, dst[i..][0..2], cur, .little);
        }
        if (!q) @memset(dst[8..16], 0);
        setVBytes(r, rd, dst);
        return true;
    }
    if (cmode == 0xC or cmode == 0xD) { // MOVI/MVNI 32-bit shifting ones (MSL)
        const sh: u5 = if (cmode == 0xD) 16 else 8;
        const ones: u32 = (@as(u32, 1) << sh) - 1;
        var v32: u32 = (@as(u32, imm8) << sh) | ones;
        if (op) v32 = ~v32;
        val64 = @as(u64, v32) | (@as(u64, v32) << 32);
        var dst: [16]u8 = @splat(0);
        std.mem.writeInt(u64, dst[0..8], val64, .little);
        if (q) std.mem.writeInt(u64, dst[8..16], val64, .little);
        setVBytes(r, rd, dst);
        return true;
    }
    if (cmode == 0xE and !op) { // MOVI 8-bit replicated
        var dst: [16]u8 = @splat(0);
        @memset(dst[0..lanes_bytes], imm8);
        setVBytes(r, rd, dst);
        return true;
    }
    if (cmode == 0xE and op) { // MOVI 64-bit byte-mask (each bit of imm8 -> 0x00 or 0xFF)
        var v64: u64 = 0;
        for (0..8) |bi| {
            if (((imm8 >> @intCast(bi)) & 1) != 0) {
                v64 |= @as(u64, 0xff) << @intCast(bi * 8);
            }
        }
        var dst: [16]u8 = @splat(0);
        std.mem.writeInt(u64, dst[0..8], v64, .little);
        if (q) std.mem.writeInt(u64, dst[8..16], v64, .little);
        setVBytes(r, rd, dst);
        return true;
    }
    if (cmode == 0xF) { // FMOV vector immediate (f32 if !op, f64 if op & q)
        var dst: [16]u8 = @splat(0);
        if (!op) {
            const sign: u32 = @as(u32, (imm8 >> 7) & 1) << 31;
            const b6: u32 = (imm8 >> 6) & 1;
            const exp_hi: u32 = if (b6 == 0) 0x4000_0000 else 0x3E00_0000;
            const v32 = sign | exp_hi | (@as(u32, (imm8 >> 4) & 3) << 23) | (@as(u32, imm8 & 0xf) << 19);
            var i: usize = 0;
            while (i < lanes_bytes) : (i += 4) std.mem.writeInt(u32, dst[i..][0..4], v32, .little);
            setVBytes(r, rd, dst);
            return true;
        } else if (q) {
            const sign: u64 = @as(u64, (imm8 >> 7) & 1) << 63;
            const b6: u64 = (imm8 >> 6) & 1;
            const exp_hi: u64 = if (b6 == 0) 0x4000_0000_0000_0000 else 0x3FC0_0000_0000_0000;
            const v64 = sign | exp_hi | (@as(u64, (imm8 >> 4) & 3) << 52) | (@as(u64, imm8 & 0xf) << 48);
            std.mem.writeInt(u64, dst[0..8], v64, .little);
            std.mem.writeInt(u64, dst[8..16], v64, .little);
            setVBytes(r, rd, dst);
            return true;
        }
    }
    return false;
}

fn execAdvSimdLdSt(r: *A64Regs, mem: Mem, w: u32) bool {
    const q = ((w >> 30) & 1) != 0;
    const is_load = ((w >> 22) & 1) != 0;
    const rn: u5 = @truncate((w >> 5) & 0x1f);
    const rt: u5 = @truncate(w & 0x1f);
    const rm: u5 = @truncate((w >> 16) & 0x1f);
    const is_post = ((w >> 23) & 1) != 0;
    const is_single = ((w >> 24) & 1) != 0; // bit24=0 -> multiple structures, bit24=1 -> single structure / LD1R

    if (!is_single) {
        // LD1/ST1..LD4/ST4 multiple structures
        const opcode: u4 = @truncate((w >> 12) & 0xf);
        const size: u2 = @truncate((w >> 10) & 3);
        const esize: usize = @as(usize, 1) << size;
        const datasize: usize = if (q) 16 else 8;
        const elems = datasize / esize;
        const info: struct { regs: usize, rpt: usize, selem: usize } = switch (opcode) {
            0x0 => .{ .regs = 4, .rpt = 1, .selem = 4 }, // LD4/ST4
            0x2 => .{ .regs = 4, .rpt = 4, .selem = 1 }, // LD1/ST1 (4 regs)
            0x4 => .{ .regs = 3, .rpt = 1, .selem = 3 }, // LD3/ST3
            0x6 => .{ .regs = 3, .rpt = 3, .selem = 1 }, // LD1/ST1 (3 regs)
            0x7 => .{ .regs = 1, .rpt = 1, .selem = 1 }, // LD1/ST1 (1 reg)
            0x8 => .{ .regs = 2, .rpt = 1, .selem = 2 }, // LD2/ST2
            0xA => .{ .regs = 2, .rpt = 2, .selem = 1 }, // LD1/ST1 (2 regs)
            else => return false,
        };
        var addr = getX(r, rn, true);
        const base_addr = addr;
        for (0..info.rpt) |ri| {
            var bufs: [4][16]u8 = @splat(@splat(0));
            if (!is_load) {
                for (0..info.selem) |si| {
                    bufs[si] = getVBytes(r, @truncate((@as(usize, rt) + ri + si) & 31));
                }
            }
            for (0..elems) |ei| {
                for (0..info.selem) |si| {
                    const p = mem.ptr(addr, esize);
                    if (is_load) {
                        @memcpy(bufs[si][ei * esize ..][0..esize], p[0..esize]);
                    } else {
                        @memcpy(p[0..esize], bufs[si][ei * esize ..][0..esize]);
                    }
                    addr += esize;
                }
            }
            if (is_load) {
                for (0..info.selem) |si| {
                    setVBytes(r, @truncate((@as(usize, rt) + ri + si) & 31), bufs[si]);
                }
            }
        }
        if (is_post) {
            const delta: u64 = if (rm == 31) addr - base_addr else getX(r, rm, false);
            setX(r, rn, base_addr +% delta, true);
        }
        return true;
    } else {
        // Single-structure LD1/ST1..LD4/ST4 and LD1R..LD4R
        const R: u1 = @truncate((w >> 21) & 1);
        const opcode: u3 = @truncate((w >> 13) & 7);
        const S: u1 = @truncate((w >> 12) & 1);
        const size: u2 = @truncate((w >> 10) & 3);
        const selem: usize = ((@as(usize, opcode & 1) << 1) | @as(usize, R)) + 1;
        const scale_op = opcode >> 1;
        var addr = getX(r, rn, true);
        const base_addr = addr;

        if (scale_op == 3) {
            // LD1R..LD4R (replicate)
            if (!is_load) return false;
            const esize: usize = @as(usize, 1) << size;
            const datasize: usize = if (q) 16 else 8;
            for (0..selem) |si| {
                var dst: [16]u8 = @splat(0);
                const p = mem.ptr(addr, esize);
                var off: usize = 0;
                while (off < datasize) : (off += esize) {
                    @memcpy(dst[off..][0..esize], p[0..esize]);
                }
                setVBytes(r, @truncate((@as(usize, rt) + si) & 31), dst);
                addr += esize;
            }
            if (is_post) {
                const delta: u64 = if (rm == 31) @as(u64, selem * esize) else getX(r, rm, false);
                setX(r, rn, base_addr +% delta, true);
            }
            return true;
        }
        // Single element at index
        const scale: u2 = switch (scale_op) {
            0 => 0,
            1 => if ((size & 1) == 0) 1 else return false,
            2 => if (size == 0) 2 else if (size == 1 and S == 0) 3 else return false,
            else => return false,
        };
        const esize: usize = @as(usize, 1) << scale;
        const idx: usize = switch (scale) {
            0 => (@as(usize, @intFromBool(q)) << 3) | (@as(usize, S) << 2) | size,
            1 => (@as(usize, @intFromBool(q)) << 2) | (@as(usize, S) << 1) | (size >> 1),
            2 => (@as(usize, @intFromBool(q)) << 1) | S,
            3 => @intFromBool(q),
        };
        for (0..selem) |si| {
            const reg: u5 = @truncate((@as(usize, rt) + si) & 31);
            var buf = getVBytes(r, reg);
            const p = mem.ptr(addr, esize);
            if (is_load) {
                @memcpy(buf[idx * esize ..][0..esize], p[0..esize]);
                setVBytes(r, reg, buf);
            } else {
                @memcpy(p[0..esize], buf[idx * esize ..][0..esize]);
            }
            addr += esize;
        }
        if (is_post) {
            const delta: u64 = if (rm == 31) @as(u64, selem * esize) else getX(r, rm, false);
            setX(r, rn, base_addr +% delta, true);
        }
        return true;
    }
}

fn execAdvSimd(r: *A64Regs, w: u32) bool {
    const q = ((w >> 30) & 1) != 0;
    const u_bit = ((w >> 29) & 1) != 0;
    const rd: u5 = @truncate(w & 0x1f);
    const rn: u5 = @truncate((w >> 5) & 0x1f);
    const rm: u5 = @truncate((w >> 16) & 0x1f);
    const datasize: usize = if (q) 16 else 8;

    // Scalar ADDP Dd, Vn.2D: 01011110 11 110001 101110 Rn Rd (0x5ef1b800)
    if ((w & 0xffff_fc00) == 0x5ef1_b800) {
        r.v[rd][0] = r.v[rn][0] +% r.v[rn][1];
        r.v[rd][1] = 0;
        return true;
    }

    // Scalar SCVTF / UCVTF (Sd, Sn / Dd, Dn): 01 U 11110 0 sz 100001110110 Rn Rd
    if ((w & 0xdfbf_fc00) == 0x5e21_d800) {
        const sz = ((w >> 22) & 1) != 0;
        if (!sz) {
            const raw: u32 = @truncate(r.v[rn][0]);
            const f: f32 = if (u_bit) @floatFromInt(raw) else @floatFromInt(@as(i32, @bitCast(raw)));
            r.v[rd][0] = @as(u32, @bitCast(f));
        } else {
            const raw: u64 = r.v[rn][0];
            const d: f64 = if (u_bit) @floatFromInt(raw) else @floatFromInt(@as(i64, @bitCast(raw)));
            r.v[rd][0] = @bitCast(d);
        }
        r.v[rd][1] = 0;
        return true;
    }

    // Scalar FCVTZS / FCVTZU (Sd, Sn / Dd, Dn): 01 U 11110 1 sz 100001101110 Rn Rd
    if ((w & 0xdfbf_fc00) == 0x5ea1_b800) {
        const sz = ((w >> 22) & 1) != 0;
        if (!sz) {
            const f: f32 = @bitCast(@as(u32, @truncate(r.v[rn][0])));
            const iv: u32 = if (u_bit) blk: {
                if (std.math.isNan(f) or f <= 0.0) break :blk 0;
                if (f >= 4294967296.0) break :blk std.math.maxInt(u32);
                break :blk @intFromFloat(@trunc(f));
            } else blk: {
                if (std.math.isNan(f)) break :blk 0;
                if (f >= 2147483648.0) break :blk @bitCast(@as(i32, std.math.maxInt(i32)));
                if (f <= -2147483648.0) break :blk @bitCast(@as(i32, std.math.minInt(i32)));
                break :blk @bitCast(@as(i32, @intFromFloat(@trunc(f))));
            };
            r.v[rd][0] = iv;
        } else {
            const d: f64 = @bitCast(r.v[rn][0]);
            const iv: u64 = if (u_bit) blk: {
                if (std.math.isNan(d) or d <= 0.0) break :blk 0;
                if (d >= 18446744073709551616.0) break :blk std.math.maxInt(u64);
                break :blk @intFromFloat(@trunc(d));
            } else blk: {
                if (std.math.isNan(d)) break :blk 0;
                if (d >= 9223372036854775808.0) break :blk @bitCast(@as(i64, std.math.maxInt(i64)));
                if (d <= -9223372036854775808.0) break :blk @bitCast(@as(i64, std.math.minInt(i64)));
                break :blk @bitCast(@as(i64, @intFromFloat(@trunc(d))));
            };
            r.v[rd][0] = iv;
        }
        r.v[rd][1] = 0;
        return true;
    }

    // Scalar FABD (Sd, Sn, Sm / Dd, Dn, Dm): 01111110 1 sz 1 Rm 110101 Rn Rd
    if ((w & 0xffa0_fc00) == 0x7ea0_d400) {
        const sz = ((w >> 22) & 1) != 0;
        if (!sz) {
            const a: f32 = @bitCast(@as(u32, @truncate(r.v[rn][0])));
            const b: f32 = @bitCast(@as(u32, @truncate(r.v[rm][0])));
            r.v[rd][0] = @as(u32, @bitCast(@abs(a - b)));
        } else {
            const a: f64 = @bitCast(r.v[rn][0]);
            const b: f64 = @bitCast(r.v[rm][0]);
            r.v[rd][0] = @bitCast(@abs(a - b));
        }
        r.v[rd][1] = 0;
        return true;
    }

    // Scalar FADDP (Sd, Vn.2S / Dd, Vn.2D): 01111110 0 sz 110000110110 Rn Rd
    if ((w & 0xffbf_fc00) == 0x7e30_d800) {
        const sz = ((w >> 22) & 1) != 0;
        if (!sz) {
            const a: f32 = @bitCast(@as(u32, @truncate(r.v[rn][0])));
            const b: f32 = @bitCast(@as(u32, @truncate(r.v[rn][0] >> 32)));
            r.v[rd][0] = @as(u32, @bitCast(a + b));
        } else {
            const a: f64 = @bitCast(r.v[rn][0]);
            const b: f64 = @bitCast(r.v[rn][1]);
            r.v[rd][0] = @bitCast(a + b);
        }
        r.v[rd][1] = 0;
        return true;
    }

    // Scalar CMGT / CMGE / CMHI / CMHS (Dd, Dn, Dm): 01 U 11110 11 1 Rm 0011 eq 1 Rn Rd
    if ((w & 0xdfe0_f400) == 0x5ee0_3400) {
        const is_ge = ((w >> 11) & 1) != 0;
        const a = r.v[rn][0];
        const b = r.v[rm][0];
        const cond: bool = if (u_bit)
            (if (is_ge) a >= b else a > b)
        else
            (if (is_ge) @as(i64, @bitCast(a)) >= @as(i64, @bitCast(b)) else @as(i64, @bitCast(a)) > @as(i64, @bitCast(b)));
        r.v[rd][0] = if (cond) ~@as(u64, 0) else 0;
        r.v[rd][1] = 0;
        return true;
    }

    // Scalar CMEQ (Dd, Dn, Dm): 01111110 11 1 Rm 100011 Rn Rd
    if ((w & 0xffe0_fc00) == 0x7ee0_8c00) {
        r.v[rd][0] = if (r.v[rn][0] == r.v[rm][0]) ~@as(u64, 0) else 0;
        r.v[rd][1] = 0;
        return true;
    }

    // 1. Modified immediate (MOVI/MVNI/ORR/BIC/FMOV)
    if ((w & 0x9ff8_0400) == 0x0f00_0400) {
        return execAdvSimdModImm(r, w);
    }

    // 2. Copy (DUP element/general, INS general/element, UMOV, SMOV)
    if ((w & 0x9fe0_8400) == 0x0e00_0400) {
        const imm5: u5 = @truncate((w >> 16) & 0x1f);
        const imm4: u4 = @truncate((w >> 11) & 0xf);
        if (imm5 == 0) return false;
        const size: u2 = @intCast(@ctz(imm5));
        const esize: usize = @as(usize, 1) << size;
        const idx: usize = @as(usize, imm5) >> (@as(u3, size) + 1);
        const op = ((w >> 29) & 1) != 0;
        if (op) {
            // INS (element): Vd[dst_idx] = Vn[src_idx]
            const src_idx: usize = @as(usize, imm4) >> size;
            var dst = getVBytes(r, rd);
            const val = getElemU(r, rn, size, src_idx);
            setElemU(&dst, size, idx, val);
            setVBytes(r, rd, dst);
            return true;
        }
        switch (imm4) {
            0x0 => { // DUP (element)
                const val = getElemU(r, rn, size, idx);
                var dst: [16]u8 = @splat(0);
                for (0..datasize / esize) |i| setElemU(&dst, size, i, val);
                setVBytes(r, rd, dst);
                return true;
            },
            0x1 => { // DUP (general)
                const val = getX(r, rn, false);
                var dst: [16]u8 = @splat(0);
                for (0..datasize / esize) |i| setElemU(&dst, size, i, val);
                setVBytes(r, rd, dst);
                return true;
            },
            0x3 => { // INS (general)
                var dst = getVBytes(r, rd);
                setElemU(&dst, size, idx, getX(r, rn, false));
                setVBytes(r, rd, dst);
                return true;
            },
            0x5 => { // SMOV
                const raw = getElemU(r, rn, size, idx);
                var sv: u64 = @bitCast(signExtend(raw, size));
                if (!q) sv &= 0xffff_ffff;
                setX(r, rd, sv, false);
                return true;
            },
            0x7 => { // UMOV
                const raw = getElemU(r, rn, size, idx);
                setX(r, rd, raw, false);
                return true;
            },
            else => return false,
        }
    }

    // Scalar DUP (element): 01011110000 imm5 000001 Rn Rd
    if ((w & 0xffe0_fc00) == 0x5e00_0400) {
        const imm5: u5 = @truncate((w >> 16) & 0x1f);
        if (imm5 == 0) return false;
        const size: u2 = @intCast(@ctz(imm5));
        const idx: usize = @as(usize, imm5) >> (@as(u3, size) + 1);
        const val = getElemU(r, rn, size, idx);
        var dst: [16]u8 = @splat(0);
        setElemU(&dst, size, 0, val);
        setVBytes(r, rd, dst);
        return true;
    }

    // 3. EXT: 0 Q 101110000 Rm 0 imm4 0 Rn Rd
    if ((w & 0xbf20_8400) == 0x2e00_0000) {
        const imm4: usize = @intCast((w >> 11) & 0xf);
        const pos = if (q) imm4 else imm4 & 7;
        const a = getVBytes(r, rn);
        const b = getVBytes(r, rm);
        var cat: [32]u8 = undefined;
        @memcpy(cat[0..datasize], a[0..datasize]);
        @memcpy(cat[datasize .. datasize * 2], b[0..datasize]);
        var dst: [16]u8 = @splat(0);
        @memcpy(dst[0..datasize], cat[pos .. pos + datasize]);
        setVBytes(r, rd, dst);
        return true;
    }

    // 4. Permute (UZP1, TRN1, ZIP1, UZP2, TRN2, ZIP2): 0 Q 001110 size 0 Rm 0 opc 10 Rn Rd
    if ((w & 0xbf20_8c00) == 0x0e00_0800) {
        const size: u2 = @truncate((w >> 22) & 3);
        const opc: u3 = @truncate((w >> 12) & 7);
        const esize: usize = @as(usize, 1) << size;
        const elems = datasize / esize;
        const half = elems / 2;
        var dst: [16]u8 = @splat(0);
        switch (opc) {
            1 => { // UZP1
                for (0..half) |i| {
                    setElemU(&dst, size, i, getElemU(r, rn, size, i * 2));
                    setElemU(&dst, size, half + i, getElemU(r, rm, size, i * 2));
                }
            },
            5 => { // UZP2
                for (0..half) |i| {
                    setElemU(&dst, size, i, getElemU(r, rn, size, i * 2 + 1));
                    setElemU(&dst, size, half + i, getElemU(r, rm, size, i * 2 + 1));
                }
            },
            2 => { // TRN1
                for (0..half) |i| {
                    setElemU(&dst, size, i * 2, getElemU(r, rn, size, i * 2));
                    setElemU(&dst, size, i * 2 + 1, getElemU(r, rm, size, i * 2));
                }
            },
            6 => { // TRN2
                for (0..half) |i| {
                    setElemU(&dst, size, i * 2, getElemU(r, rn, size, i * 2 + 1));
                    setElemU(&dst, size, i * 2 + 1, getElemU(r, rm, size, i * 2 + 1));
                }
            },
            3 => { // ZIP1
                for (0..half) |i| {
                    setElemU(&dst, size, i * 2, getElemU(r, rn, size, i));
                    setElemU(&dst, size, i * 2 + 1, getElemU(r, rm, size, i));
                }
            },
            7 => { // ZIP2
                for (0..half) |i| {
                    setElemU(&dst, size, i * 2, getElemU(r, rn, size, half + i));
                    setElemU(&dst, size, i * 2 + 1, getElemU(r, rm, size, half + i));
                }
            },
            else => return false,
        }
        setVBytes(r, rd, dst);
        return true;
    }

    // 5. TBL / TBX: 0 Q 001110000 Rm 0 len op 00 Rn Rd
    if ((w & 0xbf20_8c00) == 0x0e00_0000) {
        const len_regs: usize = @as(usize, (w >> 13) & 3) + 1;
        const is_tbx = ((w >> 12) & 1) != 0;
        var tbl: [64]u8 = undefined;
        for (0..len_regs) |ti| {
            const vb = getVBytes(r, @truncate((@as(usize, rn) + ti) & 31));
            @memcpy(tbl[ti * 16 ..][0..16], &vb);
        }
        const idxs = getVBytes(r, rm);
        var dst: [16]u8 = if (is_tbx) getVBytes(r, rd) else @splat(0);
        if (!q) @memset(dst[8..16], 0);
        for (0..datasize) |i| {
            const k = idxs[i];
            if (k < len_regs * 16) {
                dst[i] = tbl[k];
            } else if (!is_tbx) {
                dst[i] = 0;
            }
        }
        setVBytes(r, rd, dst);
        return true;
    }

    // 6. AdvSIMD Across Lanes: 0 Q U 01110 size 11000 opcode 10 Rn Rd
    if ((w & 0x9f3e_0c00) == 0x0e30_0800) {
        const size: u2 = @truncate((w >> 22) & 3);
        const opc: u5 = @truncate((w >> 12) & 0x1f);
        const esize: usize = @as(usize, 1) << size;
        const elems = datasize / esize;
        var dst: [16]u8 = @splat(0);
        switch (opc) {
            0x0A => { // SMAXV / UMAXV
                if (u_bit) {
                    var best: u64 = 0;
                    for (0..elems) |i| best = @max(best, getElemU(r, rn, size, i));
                    setElemU(&dst, size, 0, best);
                } else {
                    var best: i64 = std.math.minInt(i64);
                    for (0..elems) |i| best = @max(best, signExtend(getElemU(r, rn, size, i), size));
                    setElemU(&dst, size, 0, @bitCast(best));
                }
                setVBytes(r, rd, dst);
                return true;
            },
            0x1A => { // SMINV / UMINV
                if (u_bit) {
                    var best: u64 = std.math.maxInt(u64);
                    for (0..elems) |i| best = @min(best, getElemU(r, rn, size, i));
                    setElemU(&dst, size, 0, best);
                } else {
                    var best: i64 = std.math.maxInt(i64);
                    for (0..elems) |i| best = @min(best, signExtend(getElemU(r, rn, size, i), size));
                    setElemU(&dst, size, 0, @bitCast(best));
                }
                setVBytes(r, rd, dst);
                return true;
            },
            0x1B => { // ADDV
                var acc: u64 = 0;
                for (0..elems) |i| acc +%= getElemU(r, rn, size, i);
                setElemU(&dst, size, 0, acc);
                setVBytes(r, rd, dst);
                return true;
            },
            0x03 => { // SADDLV / UADDLV
                var acc: u64 = 0;
                for (0..elems) |i| {
                    const v = getElemU(r, rn, size, i);
                    acc +%= if (u_bit) v else @as(u64, @bitCast(signExtend(v, size)));
                }
                setElemU(&dst, size + 1, 0, acc);
                setVBytes(r, rd, dst);
                return true;
            },
            else => {},
        }
    }

    // 7. AdvSIMD 3-same: 0 Q U 01110 size 1 Rm opcode 1 Rn Rd
    if ((w & 0x9f20_0400) == 0x0e20_0400) {
        const size: u2 = @truncate((w >> 22) & 3);
        const opc: u5 = @truncate((w >> 11) & 0x1f);

        // Bitwise logical ops (opc == 0x03)
        if (opc == 0x03) {
            const a = getV128(r, rn);
            const b = getV128(r, rm);
            const c_cur = getV128(r, rd);
            var res: u128 = switch ((@as(u3, @intFromBool(u_bit)) << 2) | size) {
                0 => a & b, // AND
                1 => a & ~b, // BIC
                2 => a | b, // ORR (also MOV Vd, Vn!)
                3 => a | ~b, // ORN
                4 => a ^ b, // EOR
                5 => (a & c_cur) | (b & ~c_cur), // BSL
                6 => (a & b) | (c_cur & ~b), // BIT
                7 => (c_cur & b) | (a & ~b), // BIF
            };
            if (!q) res &= 0xffff_ffff_ffff_ffff;
            setV128(r, rd, res);
            return true;
        }

        const esize: usize = @as(usize, 1) << size;
        const elems = datasize / esize;
        var dst: [16]u8 = @splat(0);

        // Vector FP 3-same (opc = 0x19..0x1F, size[0]=0 -> f32, size[0]=1 -> f64)
        if (opc >= 0x18) {
            const is_d = (size & 1) != 0;
            const sz_bit = (size >> 1) & 1;
            const fsz: u2 = if (is_d) 3 else 2;
            const felems = datasize / (@as(usize, 1) << fsz);
            if (is_d and !q) return false;
            var handled = true;
            for (0..felems) |i| {
                if (is_d) {
                    const fa: f64 = @bitCast(getElemU(r, rn, 3, i));
                    const fb: f64 = @bitCast(getElemU(r, rm, 3, i));
                    const fc: f64 = @bitCast(getElemU(r, rd, 3, i));
                    var out_u: u64 = 0;
                    if (!u_bit and sz_bit == 0 and opc == 0x1A) out_u = @bitCast(fa + fb) // FADD
                    else if (!u_bit and sz_bit == 1 and opc == 0x1A) out_u = @bitCast(fa - fb) // FSUB
                    else if (u_bit and sz_bit == 0 and opc == 0x1B) out_u = @bitCast(fa * fb) // FMUL
                    else if (u_bit and sz_bit == 0 and opc == 0x1F) out_u = @bitCast(fa / fb) // FDIV
                    else if (!u_bit and sz_bit == 0 and opc == 0x19) out_u = @bitCast(fc + fa * fb) // FMLA
                    else if (!u_bit and sz_bit == 1 and opc == 0x19) out_u = @bitCast(fc - fa * fb) // FMLS
                    else if (!u_bit and sz_bit == 0 and opc == 0x1C) out_u = if (fa == fb) ~@as(u64, 0) else 0 // FCMEQ
                    else if (u_bit and sz_bit == 0 and opc == 0x1C) out_u = if (fa >= fb) ~@as(u64, 0) else 0 // FCMGE
                    else if (u_bit and sz_bit == 1 and opc == 0x1C) out_u = if (fa > fb) ~@as(u64, 0) else 0 // FCMGT
                    else if (!u_bit and sz_bit == 0 and opc == 0x1E) out_u = @bitCast(@max(fa, fb)) // FMAX
                    else if (!u_bit and sz_bit == 1 and opc == 0x1E) out_u = @bitCast(@min(fa, fb)) // FMIN
                    else {
                        handled = false;
                        break;
                    }
                    setElemU(&dst, 3, i, out_u);
                } else {
                    const fa: f32 = @bitCast(@as(u32, @truncate(getElemU(r, rn, 2, i))));
                    const fb: f32 = @bitCast(@as(u32, @truncate(getElemU(r, rm, 2, i))));
                    const fc: f32 = @bitCast(@as(u32, @truncate(getElemU(r, rd, 2, i))));
                    var out_u: u32 = 0;
                    if (!u_bit and sz_bit == 0 and opc == 0x1A) out_u = @bitCast(fa + fb)
                    else if (!u_bit and sz_bit == 1 and opc == 0x1A) out_u = @bitCast(fa - fb)
                    else if (u_bit and sz_bit == 0 and opc == 0x1B) out_u = @bitCast(fa * fb)
                    else if (u_bit and sz_bit == 0 and opc == 0x1F) out_u = @bitCast(fa / fb)
                    else if (!u_bit and sz_bit == 0 and opc == 0x19) out_u = @bitCast(fc + fa * fb)
                    else if (!u_bit and sz_bit == 1 and opc == 0x19) out_u = @bitCast(fc - fa * fb)
                    else if (!u_bit and sz_bit == 0 and opc == 0x1C) out_u = if (fa == fb) ~@as(u32, 0) else 0
                    else if (u_bit and sz_bit == 0 and opc == 0x1C) out_u = if (fa >= fb) ~@as(u32, 0) else 0
                    else if (u_bit and sz_bit == 1 and opc == 0x1C) out_u = if (fa > fb) ~@as(u32, 0) else 0
                    else if (!u_bit and sz_bit == 0 and opc == 0x1E) out_u = @bitCast(@max(fa, fb))
                    else if (!u_bit and sz_bit == 1 and opc == 0x1E) out_u = @bitCast(@min(fa, fb))
                    else {
                        handled = false;
                        break;
                    }
                    setElemU(&dst, 2, i, out_u);
                }
            }
            if (handled) {
                setVBytes(r, rd, dst);
                return true;
            }
        }

        // Integer 3-same
        var handled = true;
        for (0..elems) |i| {
            const a = getElemU(r, rn, size, i);
            const b = getElemU(r, rm, size, i);
            const sa = signExtend(a, size);
            const sb = signExtend(b, size);
            const out_v: u64 = switch (opc) {
                0x10 => if (!u_bit) a +% b else a -% b, // ADD / SUB
                0x11 => if (!u_bit) (if ((a & b) != 0) ~@as(u64, 0) else 0) else (if (a == b) ~@as(u64, 0) else 0), // CMTST / CMEQ
                0x06 => if (!u_bit) (if (sa > sb) ~@as(u64, 0) else 0) else (if (a > b) ~@as(u64, 0) else 0), // CMGT / CMHI
                0x07 => if (!u_bit) (if (sa >= sb) ~@as(u64, 0) else 0) else (if (a >= b) ~@as(u64, 0) else 0), // CMGE / CMHS
                0x0C => if (!u_bit) @bitCast(@max(sa, sb)) else @max(a, b), // SMAX / UMAX
                0x0D => if (!u_bit) @bitCast(@min(sa, sb)) else @min(a, b), // SMIN / UMIN
                0x13 => if (!u_bit) a *% b else blk: { // MUL (!u) / PMUL (u)
                    handled = false;
                    break :blk 0;
                },
                0x12 => blk: { // MLA (!u) / MLS (u)
                    const acc = getElemU(r, rd, size, i);
                    break :blk if (!u_bit) acc +% (a *% b) else acc -% (a *% b);
                },
                0x08 => blk: { // SSHL / USHL
                    const sh: i8 = @bitCast(@as(u8, @truncate(b)));
                    const bits: i32 = @as(i32, @intCast(esize * 8));
                    if (sh >= bits or sh <= -bits) {
                        break :blk if (!u_bit and sh <= -bits and sa < 0) ~@as(u64, 0) else 0;
                    } else if (sh >= 0) {
                        break :blk a << @intCast(@as(u32, @intCast(sh)));
                    } else {
                        const rsh: u6 = @intCast(@as(u32, @intCast(-sh)));
                        break :blk if (!u_bit) @as(u64, @bitCast(sa >> rsh)) else a >> rsh;
                    }
                },
                0x17 => blk: { // ADDP
                    const src_r = if (i < elems / 2) rn else rm;
                    const base = if (i < elems / 2) i * 2 else (i - elems / 2) * 2;
                    break :blk getElemU(r, src_r, size, base) +% getElemU(r, src_r, size, base + 1);
                },
                0x14 => blk: { // SMAXP / UMAXP
                    const src_r = if (i < elems / 2) rn else rm;
                    const base = if (i < elems / 2) i * 2 else (i - elems / 2) * 2;
                    const v0 = getElemU(r, src_r, size, base);
                    const v1 = getElemU(r, src_r, size, base + 1);
                    break :blk if (!u_bit) @bitCast(@max(signExtend(v0, size), signExtend(v1, size))) else @max(v0, v1);
                },
                0x15 => blk: { // SMINP / UMINP
                    const src_r = if (i < elems / 2) rn else rm;
                    const base = if (i < elems / 2) i * 2 else (i - elems / 2) * 2;
                    const v0 = getElemU(r, src_r, size, base);
                    const v1 = getElemU(r, src_r, size, base + 1);
                    break :blk if (!u_bit) @bitCast(@min(signExtend(v0, size), signExtend(v1, size))) else @min(v0, v1);
                },
                else => blk: {
                    handled = false;
                    break :blk 0;
                },
            };
            if (!handled) break;
            setElemU(&dst, size, i, out_v);
        }
        if (handled) {
            setVBytes(r, rd, dst);
            return true;
        }
    }

    // 8. AdvSIMD 2-reg misc: 0 Q U 01110 size 10000 opcode 10 Rn Rd
    if ((w & 0x9f3e_0c00) == 0x0e20_0800) {
        const size: u2 = @truncate((w >> 22) & 3);
        const opc: u5 = @truncate((w >> 12) & 0x1f);
        const esize: usize = @as(usize, 1) << size;
        const elems = datasize / esize;
        var dst: [16]u8 = @splat(0);

        if (opc == 0x05 and u_bit and size == 0) { // NOT / MVN
            var res = ~getV128(r, rn);
            if (!q) res &= 0xffff_ffff_ffff_ffff;
            setV128(r, rd, res);
            return true;
        }
        if (opc == 0x05 and !u_bit and size == 0) { // CNT (popcount per byte)
            const src = getVBytes(r, rn);
            for (0..datasize) |i| dst[i] = @popCount(src[i]);
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x05 and u_bit and size == 1) { // RBIT
            const src = getVBytes(r, rn);
            for (0..datasize) |i| dst[i] = @bitReverse(src[i]);
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x00 and !u_bit) { // REV64
            for (0..datasize / 8) |blk_i| {
                const per = 8 / esize;
                for (0..per) |ei| {
                    setElemU(&dst, size, blk_i * per + (per - 1 - ei), getElemU(r, rn, size, blk_i * per + ei));
                }
            }
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x00 and u_bit) { // REV32
            for (0..datasize / 4) |blk_i| {
                const per = 4 / esize;
                for (0..per) |ei| {
                    setElemU(&dst, size, blk_i * per + (per - 1 - ei), getElemU(r, rn, size, blk_i * per + ei));
                }
            }
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x01 and !u_bit) { // REV16
            for (0..datasize / 2) |blk_i| {
                dst[blk_i * 2] = getVBytes(r, rn)[blk_i * 2 + 1];
                dst[blk_i * 2 + 1] = getVBytes(r, rn)[blk_i * 2];
            }
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x02 or opc == 0x06) { // SADDLP / UADDLP (0x02), SADALP / UADALP (0x06)
            if (size >= 3) return false;
            const dst_elems = elems / 2;
            dst = if (opc == 0x06) getVBytes(r, rd) else @splat(0);
            if (!q) @memset(dst[8..16], 0);
            for (0..dst_elems) |i| {
                const a = getElemU(r, rn, size, i * 2);
                const b = getElemU(r, rn, size, i * 2 + 1);
                var sum: u64 = if (u_bit) a +% b else @bitCast(signExtend(a, size) +% signExtend(b, size));
                if (opc == 0x06) sum +%= getElemU(r, rd, size + 1, i);
                setElemU(&dst, size + 1, i, sum);
            }
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x12 and !u_bit) { // XTN / XTN2
            const dst_elems = 8 / esize;
            dst = if (q) getVBytes(r, rd) else @splat(0);
            const off: usize = if (q) dst_elems else 0;
            for (0..dst_elems) |i| {
                setElemU(&dst, size, off + i, getElemU(r, rn, size + 1, i));
            }
            setVBytes(r, rd, dst);
            return true;
        }
        // Integer compare with zero, ABS, NEG
        var handled = true;
        for (0..elems) |i| {
            const v = getElemU(r, rn, size, i);
            const sv = signExtend(v, size);
            const out_v: u64 = switch (opc) {
                0x08 => if (!u_bit) (if (sv > 0) ~@as(u64, 0) else 0) else (if (sv >= 0) ~@as(u64, 0) else 0), // CMGT #0 / CMGE #0
                0x09 => if (!u_bit) (if (sv == 0) ~@as(u64, 0) else 0) else (if (sv <= 0) ~@as(u64, 0) else 0), // CMEQ #0 / CMLE #0
                0x0A => if (!u_bit) (if (sv < 0) ~@as(u64, 0) else 0) else blk: {
                    handled = false;
                    break :blk 0;
                },
                0x0B => if (!u_bit) (if (sv < 0) @as(u64, @bitCast(-%sv)) else v) else @as(u64, @bitCast(-%sv)), // ABS / NEG
                else => blk: {
                    handled = false;
                    break :blk 0;
                },
            };
            if (!handled) break;
            setElemU(&dst, size, i, out_v);
        }
        if (handled) {
            setVBytes(r, rd, dst);
            return true;
        }
    }

    // 9. AdvSIMD Shift by Immediate: 0 Q U 01111 immh immb opcode 1 Rn Rd
    if ((w & 0x9f80_0400) == 0x0f00_0400) {
        const immh: u4 = @truncate((w >> 19) & 0xf);
        const immb: u3 = @truncate((w >> 16) & 7);
        const opc: u5 = @truncate((w >> 11) & 0x1f);
        if (immh == 0) return false;
        const size: u2 = if ((immh & 8) != 0) 3 else if ((immh & 4) != 0) 2 else if ((immh & 2) != 0) 1 else 0;
        const esize: usize = @as(usize, 1) << size;
        const elems = datasize / esize;
        const imm7: u7 = (@as(u7, immh) << 3) | immb;
        const sh_l: u6 = @intCast(imm7 - (@as(u7, 8) << size));
        const sh_r: u6 = @intCast((@as(u7, 16) << size) - imm7);
        var dst: [16]u8 = @splat(0);

        if (opc == 0x0A and !u_bit) { // SHL
            for (0..elems) |i| setElemU(&dst, size, i, getElemU(r, rn, size, i) << sh_l);
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x00) { // SSHR (!u) / USHR (u)
            for (0..elems) |i| {
                const v = getElemU(r, rn, size, i);
                const res: u64 = if (sh_r >= esize * 8)
                    (if (!u_bit and signExtend(v, size) < 0) ~@as(u64, 0) else 0)
                else if (!u_bit)
                    @bitCast(signExtend(v, size) >> sh_r)
                else
                    v >> sh_r;
                setElemU(&dst, size, i, res);
            }
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x0A and u_bit) { // SLI
            dst = getVBytes(r, rd);
            const mask: u64 = if (sh_l == 0) 0 else (@as(u64, 1) << sh_l) - 1;
            for (0..elems) |i| {
                const cur = getElemU(r, rd, size, i);
                const src = getElemU(r, rn, size, i);
                setElemU(&dst, size, i, (cur & mask) | (src << sh_l));
            }
            if (!q) @memset(dst[8..16], 0);
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x08 and u_bit) { // SRI
            dst = getVBytes(r, rd);
            const bits: u7 = @intCast(esize * 8);
            const keep_bits: u6 = @intCast(bits - sh_r);
            const src_mask: u64 = if (keep_bits == 64) ~@as(u64, 0) else (@as(u64, 1) << keep_bits) - 1;
            for (0..elems) |i| {
                const cur = getElemU(r, rd, size, i);
                const src = getElemU(r, rn, size, i);
                setElemU(&dst, size, i, (cur & ~src_mask) | ((src >> sh_r) & src_mask));
            }
            if (!q) @memset(dst[8..16], 0);
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x10 and !u_bit) { // SHRN / SHRN2
            if (size >= 3) return false;
            const dst_elems = 8 / esize;
            dst = if (q) getVBytes(r, rd) else @splat(0);
            const off: usize = if (q) dst_elems else 0;
            for (0..dst_elems) |i| {
                const v = getElemU(r, rn, size + 1, i);
                setElemU(&dst, size, off + i, v >> sh_r);
            }
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x14) { // SSHLL / USHLL (also SXTL / UXTL when sh_l == 0!)
            if (size >= 3) return false;
            const dst_elems = 8 / esize;
            const src_off: usize = if (q) dst_elems else 0;
            for (0..dst_elems) |i| {
                const v = getElemU(r, rn, size, src_off + i);
                const ext: u64 = if (!u_bit) @bitCast(signExtend(v, size)) else v;
                setElemU(&dst, size + 1, i, ext << sh_l);
            }
            setVBytes(r, rd, dst);
            return true;
        }
        if (opc == 0x02) { // SSRA / USRA (shift right and accumulate)
            dst = getVBytes(r, rd);
            if (!q) @memset(dst[8..16], 0);
            for (0..elems) |i| {
                const v = getElemU(r, rn, size, i);
                const shifted: u64 = if (u_bit) (v >> sh_r) else @bitCast(signExtend(v, size) >> sh_r);
                const acc = getElemU(r, rd, size, i);
                setElemU(&dst, size, i, acc +% shifted);
            }
            setVBytes(r, rd, dst);
            return true;
        }
    }

    // 10. AdvSIMD Three Different: 0 Q U 01110 size 1 Rm opc(4) 00 Rn Rd
    if ((w & 0x9f20_0c00) == 0x0e20_0000) {
        const size: u2 = @truncate((w >> 22) & 3);
        const opc: u4 = @truncate((w >> 12) & 0xf);
        if (size < 3) {
            const esize: usize = @as(usize, 1) << size;
            const dst_elems = 8 / esize; // widening produces 128-bit result (8/esize lanes of 2*esize)
            const src_off: usize = if (q) dst_elems else 0;
            var dst: [16]u8 = @splat(0);
            var handled = true;
            for (0..dst_elems) |i| {
                const a_raw = getElemU(r, rn, size, src_off + i);
                const b_raw = getElemU(r, rm, size, src_off + i);
                const a_ext: u64 = if (u_bit) a_raw else @bitCast(signExtend(a_raw, size));
                const b_ext: u64 = if (u_bit) b_raw else @bitCast(signExtend(b_raw, size));
                const a_wide = getElemU(r, rn, size + 1, i);
                const acc_wide = getElemU(r, rd, size + 1, i);
                const res: u64 = switch (opc) {
                    0x0 => a_ext +% b_ext, // SADDL / UADDL
                    0x1 => a_wide +% b_ext, // SADDW / UADDW
                    0x2 => a_ext -% b_ext, // SSUBL / USUBL
                    0x3 => a_wide -% b_ext, // SSUBW / USUBW
                    0x8 => acc_wide +% (a_ext *% b_ext), // SMLAL / UMLAL
                    0xA => acc_wide -% (a_ext *% b_ext), // SMLSL / UMLSL
                    0xC => a_ext *% b_ext, // SMULL / UMULL
                    else => blk: {
                        handled = false;
                        break :blk 0;
                    },
                };
                if (!handled) break;
                setElemU(&dst, size + 1, i, res);
            }
            if (handled) {
                setVBytes(r, rd, dst);
                return true;
            }
        }
    }

    // 11. AdvSIMD FCVTL / FCVTL2 (2S -> 2D): 0 Q 0 01110 0 1 10000 10111 10 Rn Rd
    if ((w & 0xbfff_fc00) == 0x0e61_7800) {
        var dst: [16]u8 = @splat(0);
        const src_off: usize = if (q) 2 else 0;
        for (0..2) |i| {
            const f: f32 = @bitCast(@as(u32, @truncate(getElemU(r, rn, 2, src_off + i))));
            const d: f64 = @floatCast(f);
            setElemU(&dst, 3, i, @bitCast(d));
        }
        setVBytes(r, rd, dst);
        return true;
    }

    return false;
}

fn execScalarFpExtra(r: *A64Regs, w: u32) bool {
    const ftype: u2 = @truncate((w >> 22) & 3);
    if (ftype > 1) return false;
    const is_d = ftype == 1;
    const rd: u5 = @truncate(w & 0x1f);
    const rn: u5 = @truncate((w >> 5) & 0x1f);
    const rm: u5 = @truncate((w >> 16) & 0x1f);
    const ra: u5 = @truncate((w >> 10) & 0x1f);

    // 1. FP 3-source: FMADD, FMSUB, FNMADD, FNMSUB: 00011111 ftype o1 Rm o0 Ra Rn Rd
    if ((w & 0xff00_0000) == 0x1f00_0000) {
        const o1 = ((w >> 21) & 1) != 0;
        const o0 = ((w >> 15) & 1) != 0;
        if (is_d) {
            var fa: f64 = @bitCast(r.v[ra][0]);
            var fnv: f64 = @bitCast(r.v[rn][0]);
            const fm: f64 = @bitCast(r.v[rm][0]);
            if (o1) fa = -fa;
            if (o0 != o1) fnv = -fnv;
            r.v[rd][0] = @bitCast(@mulAdd(f64, fnv, fm, fa));
            r.v[rd][1] = 0;
        } else {
            var fa: f32 = @bitCast(@as(u32, @truncate(r.v[ra][0])));
            var fnv: f32 = @bitCast(@as(u32, @truncate(r.v[rn][0])));
            const fm: f32 = @bitCast(@as(u32, @truncate(r.v[rm][0])));
            if (o1) fa = -fa;
            if (o0 != o1) fnv = -fnv;
            r.v[rd][0] = @as(u32, @bitCast(@mulAdd(f32, fnv, fm, fa)));
            r.v[rd][1] = 0;
        }
        return true;
    }

    // 2. FP 2-source extras: FMAX(4), FMIN(5), FMAXNM(6), FMINNM(7)
    if ((w & 0xff20_0c00) == 0x1e20_0800) {
        const opc: u4 = @truncate((w >> 12) & 0xf);
        if (opc >= 4 and opc <= 7) {
            if (is_d) {
                const a: f64 = @bitCast(r.v[rn][0]);
                const b: f64 = @bitCast(r.v[rm][0]);
                const res: f64 = switch (opc) {
                    4 => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f64) else @max(a, b),
                    5 => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f64) else @min(a, b),
                    6 => if (std.math.isNan(a)) b else if (std.math.isNan(b)) a else @max(a, b),
                    7 => if (std.math.isNan(a)) b else if (std.math.isNan(b)) a else @min(a, b),
                    else => unreachable,
                };
                r.v[rd][0] = @bitCast(res);
                r.v[rd][1] = 0;
            } else {
                const a: f32 = @bitCast(@as(u32, @truncate(r.v[rn][0])));
                const b: f32 = @bitCast(@as(u32, @truncate(r.v[rm][0])));
                const res: f32 = switch (opc) {
                    4 => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f32) else @max(a, b),
                    5 => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f32) else @min(a, b),
                    6 => if (std.math.isNan(a)) b else if (std.math.isNan(b)) a else @max(a, b),
                    7 => if (std.math.isNan(a)) b else if (std.math.isNan(b)) a else @min(a, b),
                    else => unreachable,
                };
                r.v[rd][0] = @as(u32, @bitCast(res));
                r.v[rd][1] = 0;
            }
            return true;
        }
    }

    // 3. FP 1-source rounding: FRINTN(8), FRINTP(9), FRINTM(10), FRINTZ(11), FRINTA(12), FRINTX(14), FRINTI(15)
    if ((w & 0xff20_7c00) == 0x1e20_4000) {
        const opc: u6 = @truncate((w >> 15) & 0x3f);
        if (opc >= 8 and opc <= 15 and opc != 13) {
            const mode: u3 = @truncate(opc - 8);
            if (is_d) {
                const a: f64 = @bitCast(r.v[rn][0]);
                r.v[rd][0] = @bitCast(roundFp(f64, a, mode));
                r.v[rd][1] = 0;
            } else {
                const a: f32 = @bitCast(@as(u32, @truncate(r.v[rn][0])));
                r.v[rd][0] = @as(u32, @bitCast(roundFp(f32, a, mode)));
                r.v[rd][1] = 0;
            }
            return true;
        }
    }

    // 4. FP conditional compare: FCCMP / FCCMPE
    if ((w & 0xff20_0c00) == 0x1e20_0400) {
        const cond: u4 = @truncate((w >> 12) & 0xf);
        const nzcv_imm: u32 = @as(u32, w & 0xf) << 28;
        if (evalCond(r.nzcv, cond)) {
            if (is_d) {
                r.nzcv = fpCmpFlags(f64, @bitCast(r.v[rn][0]), @bitCast(r.v[rm][0]));
            } else {
                r.nzcv = fpCmpFlags(f32, @bitCast(@as(u32, @truncate(r.v[rn][0]))), @bitCast(@as(u32, @truncate(r.v[rm][0]))));
            }
        } else {
            r.nzcv = nzcv_imm;
        }
        return true;
    }

    // 5. FP <-> Integer rounding conversions (FCVTNS/NU/PS/PU/MS/MU/AS/AU) & FMOV high-64 (D[1])
    if ((w & 0x7f20_fc00) == 0x1e20_0000) {
        const sf = (w >> 31) != 0;
        const rmode: u2 = @truncate((w >> 19) & 3);
        const opcode: u3 = @truncate((w >> 16) & 7);
        // FMOV Xd, Vn.D[1] (sf=1, ftype=2, rmode=1, opcode=6) handled below if ftype==2
        if (opcode == 0 or opcode == 1 or opcode == 4 or opcode == 5) {
            const is_u = (opcode & 1) != 0;
            const round_mode: u3 = if (opcode >= 4) 4 else rmode; // A (4) if opc=4/5 else N/P/M/Z
            if (is_d) {
                const x = roundFp(f64, @bitCast(r.v[rn][0]), round_mode);
                const val: u64 = if (sf)
                    (if (is_u) fpToIntSat(f64, u64, x) else @bitCast(fpToIntSat(f64, i64, x)))
                else
                    (if (is_u) fpToIntSat(f64, u32, x) else @as(u32, @bitCast(fpToIntSat(f64, i32, x))));
                setX(r, rd, val, false);
            } else {
                const x = roundFp(f32, @bitCast(@as(u32, @truncate(r.v[rn][0]))), round_mode);
                const val: u64 = if (sf)
                    (if (is_u) fpToIntSat(f32, u64, x) else @bitCast(fpToIntSat(f32, i64, x)))
                else
                    (if (is_u) fpToIntSat(f32, u32, x) else @as(u32, @bitCast(fpToIntSat(f32, i32, x))));
                setX(r, rd, val, false);
            }
            return true;
        }
    }

    return false;
}

fn execFallbackInsn(r: *A64Regs, mem: Mem, w: u32) u32 {
    // 1. SVC #imm -> return 1 (advance pc by 4)
    if ((w & 0xffe0_001f) == 0xd400_0001) {
        r.pc +%= 4;
        return 1;
    }

    // 2. System instructions (MRS/MSR/Hints/Barriers/DC ZVA)
    if ((w & 0xffc0_0000) == 0xd500_0000) {
        const rt: u5 = @truncate(w & 0x1f);
        if ((w & 0xffff_f01f) == 0xd503_201f or
            (w & 0xffff_f0ff) == 0xd503_30bf or
            (w & 0xffff_f0ff) == 0xd503_309f or
            (w & 0xffff_f0ff) == 0xd503_30df or
            (w & 0xffff_f0ff) == 0xd503_305f or
            (w & 0xffff_ffe0) == 0xd50b_7520 or
            (w & 0xffff_ffe0) == 0xd50b_7a20 or
            (w & 0xffff_ffe0) == 0xd50b_7b20 or
            (w & 0xffff_ffe0) == 0xd50b_7e20)
        {
            r.pc +%= 4;
            return 0;
        }
        if ((w & 0xffff_ffe0) == 0xd50b_7420) { // DC ZVA
            const va = getX(r, rt, false) & ~@as(u64, 63);
            const p = mem.ptr(va, 64);
            @memset(p[0..64], 0);
            r.pc +%= 4;
            return 0;
        }
        const sysreg = (w >> 5) & 0xffff;
        if ((w & 0xfff0_0000) == 0xd530_0000) { // MRS
            const val: u64 = switch (sysreg) {
                0xde82 => r.tpidr_el0, // TPIDR_EL0
                0xda10 => r.nzcv, // NZCV (Wait: 0xd53b4200 -> (w>>5)&0xffff = 0xda10)
                0xda20 => r.fpcr, // FPCR (0xd53b4400)
                0xda21 => r.fpsr, // FPSR (0xd53b4420)
                0xd807 => 4, // DCZID_EL0 (64B)
                0xd801 => 0x8444_c004, // CTR_EL0
                0xdf00 => 1_000_000_000, // CNTFRQ_EL0 (1 GHz)
                0xdf02 => blk: { // CNTVCT_EL0
                    var ts: c.timespec = undefined;
                    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
                    break :blk @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
                },
                else => 0,
            };
            setX(r, rt, val, false);
            r.pc +%= 4;
            return 0;
        }
        if ((w & 0xfff0_0000) == 0xd510_0000) { // MSR
            const val = getX(r, rt, false);
            switch (sysreg) {
                0xde82 => r.tpidr_el0 = val,
                0xda10 => r.nzcv = @as(u32, @truncate(val)) & 0xf000_0000,
                0xda20 => r.fpcr = @truncate(val),
                0xda21 => r.fpsr = @truncate(val),
                else => {},
            }
            r.pc +%= 4;
            return 0;
        }
    }

    // 3. FMOV Xd, Vn.D[1] (0x9eae0000) and FMOV Vd.D[1], Xn (0x9eaf0000)
    if ((w & 0xffff_fc00) == 0x9eae_0000) {
        const rd: u5 = @truncate(w & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        setX(r, rd, r.v[rn][1], false);
        r.pc +%= 4;
        return 0;
    }
    if ((w & 0xffff_fc00) == 0x9eaf_0000) {
        const rd: u5 = @truncate(w & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        r.v[rd][1] = getX(r, rn, false);
        r.pc +%= 4;
        return 0;
    }

    // 4. CRC32B/H/W/X & CRC32CB/CH/CW/CX: sf 0 0 11010110 Rm 010 C sz Rn Rd
    if ((w & 0x7fe0_f000) == 0x1ac0_4000) {
        const sf = (w >> 31) != 0;
        const c_bit = ((w >> 12) & 1) != 0;
        const sz: u2 = @truncate((w >> 10) & 3);
        const rd: u5 = @truncate(w & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        if ((sf and sz == 3) or (!sf and sz <= 2)) {
            const poly: u32 = if (c_bit) 0x82f6_3b78 else 0xedb8_8320;
            const nbytes: usize = @as(usize, 1) << sz;
            const res = crc32Step(@truncate(getX(r, rn, false)), getX(r, rm, false), nbytes, poly);
            setX(r, rd, res, false);
            r.pc +%= 4;
            return 0;
        }
    }

    // 5. LSE Atomics (SWP, LDSMAX, LDSMIN, LDUMAX, LDUMIN, LDADD..LDSET)
    if ((w & 0x3f20_0c00) == 0x3820_0000) {
        const size: u2 = @truncate((w >> 30) & 3);
        const opc: u4 = @truncate((w >> 12) & 0xf);
        const rs: u5 = @truncate((w >> 16) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rt: u5 = @truncate(w & 0x1f);
        const va = getX(r, rn, true);
        const old: u64 = switch (size) {
            0 => mem.readInt(u8, va),
            1 => mem.readInt(u16, va),
            2 => mem.readInt(u32, va),
            3 => mem.readInt(u64, va),
        };
        const arg = getX(r, rs, false);
        const new_v: u64 = switch (opc) {
            0 => old +% arg,
            1 => old & ~arg,
            2 => old ^ arg,
            3 => old | arg,
            4 => @bitCast(@max(signExtend(old, size), signExtend(arg, size))),
            5 => @bitCast(@min(signExtend(old, size), signExtend(arg, size))),
            6 => @max(old, arg & (if (size == 3) ~@as(u64, 0) else (@as(u64, 1) << (@as(u6, @as(u6, 1) << size) * 8)) - 1)),
            7 => @min(old, arg & (if (size == 3) ~@as(u64, 0) else (@as(u64, 1) << (@as(u6, @as(u6, 1) << size) * 8)) - 1)),
            8 => arg, // SWP
            else => {
                reportUnsupported(r.pc, w);
                trap(WASM_RT_TRAP_UNREACHABLE);
            },
        };
        switch (size) {
            0 => mem.writeInt(u8, va, @truncate(new_v)),
            1 => mem.writeInt(u16, va, @truncate(new_v)),
            2 => mem.writeInt(u32, va, @truncate(new_v)),
            3 => mem.writeInt(u64, va, new_v),
        }
        setX(r, rt, old, false);
        r.pc +%= 4;
        return 0;
    }

    // 6. AdvSIMD Load/Store Structures (LD1..LD4 / ST1..ST4 / LD1R..LD4R)
    if ((w & 0xbe00_0000) == 0x0c00_0000) {
        if (execAdvSimdLdSt(r, mem, w)) {
            r.pc +%= 4;
            return 0;
        }
    }

    // 7. Scalar FP extras (FMA, FMIN/FMAX, FRINT, FCCMP, FCVT*)
    if (execScalarFpExtra(r, w)) {
        r.pc +%= 4;
        return 0;
    }

    // 8. AdvSIMD data processing
    if (execAdvSimd(r, w)) {
        r.pc +%= 4;
        return 0;
    }

    // 9. Basic integer/branch/load-store fallback (for mid-block indirect jump-table entry)
    if (execBasicIntBranchLdSt(r, mem, w)) {
        return 0;
    }

    reportUnsupported(r.pc, w);
    trap(WASM_RT_TRAP_UNREACHABLE);
}

fn addSubFlags(is64: bool, is_sub: bool, a_in: u64, b_in: u64) struct { res: u64, nzcv: u32 } {
    if (is64) {
        const res = if (is_sub) a_in -% b_in else a_in +% b_in;
        var f: u32 = 0;
        if ((res >> 63) != 0) f |= 0x8000_0000;
        if (res == 0) f |= 0x4000_0000;
        if (if (is_sub) a_in >= b_in else res < a_in) f |= 0x2000_0000;
        const ovf = if (is_sub) ((a_in ^ b_in) & (a_in ^ res)) >> 63 else ((~(a_in ^ b_in)) & (a_in ^ res)) >> 63;
        if (ovf != 0) f |= 0x1000_0000;
        return .{ .res = res, .nzcv = f };
    } else {
        const a: u32 = @truncate(a_in);
        const b: u32 = @truncate(b_in);
        const res: u32 = if (is_sub) a -% b else a +% b;
        var f: u32 = 0;
        if ((res >> 31) != 0) f |= 0x8000_0000;
        if (res == 0) f |= 0x4000_0000;
        if (if (is_sub) a >= b else res < a) f |= 0x2000_0000;
        const ovf = if (is_sub) ((a ^ b) & (a ^ res)) >> 31 else ((~(a ^ b)) & (a ^ res)) >> 31;
        if (ovf != 0) f |= 0x1000_0000;
        return .{ .res = res, .nzcv = f };
    }
}

fn execBasicIntBranchLdSt(r: *A64Regs, mem: Mem, w: u32) bool {
    const op0: u4 = @truncate((w >> 25) & 0xf);
    const sf = (w >> 31) != 0;
    const rd: u5 = @truncate(w & 0x1f);
    const rn: u5 = @truncate((w >> 5) & 0x1f);
    const rm: u5 = @truncate((w >> 16) & 0x1f);

    // Branches
    if ((op0 & 0xe) == 0xA) {
        const top6 = w >> 26;
        if (top6 == 0x05 or top6 == 0x25) {
            const imm26: i64 = @as(i26, @bitCast(@as(u26, @truncate(w))));
            if (top6 == 0x25) r.x[30] = r.pc +% 4;
            r.pc = @bitCast(@as(i64, @bitCast(r.pc)) +% (imm26 << 2));
            return true;
        }
        if ((w & 0xff00_0010) == 0x5400_0000) {
            const cond: u4 = @truncate(w & 0xf);
            const imm19: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
            r.pc = if (evalCond(r.nzcv, cond)) @bitCast(@as(i64, @bitCast(r.pc)) +% (imm19 << 2)) else r.pc +% 4;
            return true;
        }
        if ((w & 0x7e00_0000) == 0x3400_0000) {
            const nz = ((w >> 24) & 1) != 0;
            const imm19: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
            const v = if (sf) getX(r, rd, false) else @as(u32, @truncate(getX(r, rd, false)));
            r.pc = if ((v != 0) == nz) @bitCast(@as(i64, @bitCast(r.pc)) +% (imm19 << 2)) else r.pc +% 4;
            return true;
        }
        if ((w & 0x7e00_0000) == 0x3600_0000) {
            const b5: u6 = @truncate((w >> 31) & 1);
            const bit_pos: u6 = (b5 << 5) | @as(u6, @truncate((w >> 19) & 0x1f));
            const nz = ((w >> 24) & 1) != 0;
            const imm14: i64 = @as(i14, @bitCast(@as(u14, @truncate(w >> 5))));
            const bit = ((getX(r, rd, false) >> bit_pos) & 1) != 0;
            r.pc = if (bit == nz) @bitCast(@as(i64, @bitCast(r.pc)) +% (imm14 << 2)) else r.pc +% 4;
            return true;
        }
        if ((w & 0xffff_fc1f) == 0xd61f_0000 or (w & 0xffff_fc1f) == 0xd65f_0000) {
            r.pc = getX(r, rn, false);
            return true;
        }
        if ((w & 0xffff_fc1f) == 0xd63f_0000) {
            const t = getX(r, rn, false);
            r.x[30] = r.pc +% 4;
            r.pc = t;
            return true;
        }
    }

    // DP Immediate (ADR/ADRP, ADD/SUB imm, MOVZ/MOVN/MOVK)
    if ((op0 & 0xe) == 0x8) {
        const op1: u3 = @truncate((w >> 23) & 7);
        if (op1 <= 1) {
            const immlo: u64 = (w >> 29) & 3;
            const immhi: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
            const imm21: i64 = (immhi << 2) | @as(i64, @intCast(immlo));
            const val: u64 = if (sf) @bitCast(@as(i64, @bitCast(r.pc & ~@as(u64, 4095))) +% (imm21 << 12)) else @bitCast(@as(i64, @bitCast(r.pc)) +% imm21);
            setX(r, rd, val, false);
            r.pc +%= 4;
            return true;
        }
        if (op1 == 2 or op1 == 3) {
            const is_sub = ((w >> 30) & 1) != 0;
            const set_f = ((w >> 29) & 1) != 0;
            const sh: u6 = if (((w >> 22) & 1) != 0) 12 else 0;
            const imm12: u64 = @as(u64, (w >> 10) & 0xfff) << sh;
            const res = addSubFlags(sf, is_sub, getX(r, rn, true), imm12);
            setX(r, rd, res.res, !set_f);
            if (set_f) r.nzcv = res.nzcv;
            r.pc +%= 4;
            return true;
        }
        if (op1 == 4) { // Logical immediate: AND/ORR/EOR/ANDS
            const opc: u2 = @truncate((w >> 29) & 3);
            const n_bit: u1 = @truncate((w >> 22) & 1);
            const immr: u6 = @truncate((w >> 16) & 0x3f);
            const imms: u6 = @truncate((w >> 10) & 0x3f);
            const comb: u7 = (@as(u7, n_bit) << 6) | (~imms);
            if (comb == 0) return false;
            const len_u: u6 = @intCast(6 - @as(u4, @clz(comb)));
            if (len_u < 1 or (!sf and (n_bit != 0 or len_u > 5))) return false;
            const esize: u7 = @as(u7, 1) << @intCast(len_u);
            const levels: u6 = @intCast(esize - 1);
            const s: u6 = imms & levels;
            const rv: u6 = immr & levels;
            if (s == levels) return false;
            const welem: u64 = if (s == 63) ~@as(u64, 0) else (@as(u64, 1) << @intCast(s + 1)) - 1;
            var rot: u64 = welem;
            if (rv != 0) {
                const emask: u64 = if (esize == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(esize)) - 1;
                rot = ((welem >> rv) | (welem << @intCast(esize - rv))) & emask;
            }
            var mask: u64 = rot;
            var step: u7 = esize;
            while (step < 64) : (step <<= 1) mask |= mask << @intCast(step);
            if (!sf) mask &= 0xffff_ffff;
            var a = getX(r, rn, false);
            if (!sf) a &= 0xffff_ffff;
            var res: u64 = switch (opc) {
                0, 3 => a & mask,
                1 => a | mask,
                2 => a ^ mask,
            };
            if (!sf) res &= 0xffff_ffff;
            setX(r, rd, res, opc != 3);
            if (opc == 3) {
                var f: u32 = 0;
                if (if (sf) (res >> 63) != 0 else ((res >> 31) & 1) != 0) f |= 0x8000_0000;
                if (res == 0) f |= 0x4000_0000;
                r.nzcv = f;
            }
            r.pc +%= 4;
            return true;
        }
        if (op1 == 5) {
            const opc: u2 = @truncate((w >> 29) & 3);
            const hw: u6 = @as(u6, @truncate((w >> 21) & 3)) * 16;
            const imm16: u64 = (w >> 5) & 0xffff;
            var v: u64 = switch (opc) {
                0 => ~(imm16 << hw),
                2 => imm16 << hw,
                3 => (getX(r, rd, false) & ~(@as(u64, 0xffff) << hw)) | (imm16 << hw),
                else => return false,
            };
            if (!sf) v &= 0xffff_ffff;
            setX(r, rd, v, false);
            r.pc +%= 4;
            return true;
        }
    }

    // DP Register (Logical shifted reg, ADD/SUB shifted reg, CSEL)
    if ((op0 & 0x7) == 0x5) {
        const op1: u1 = @truncate((w >> 28) & 1);
        const op2: u4 = @truncate((w >> 21) & 0xf);
        if (op1 == 0 and (op2 & 0x8) == 0) {
            const opc: u2 = @truncate((w >> 29) & 3);
            const stype: u2 = @truncate((w >> 22) & 3);
            const inv = ((w >> 21) & 1) != 0;
            const imm6: u6 = @truncate((w >> 10) & 0x3f);
            var b = getX(r, rm, false);
            if (!sf) {
                var b32: u32 = @truncate(b);
                const sh5: u5 = @truncate(imm6);
                b32 = switch (stype) {
                    0 => b32 << sh5,
                    1 => b32 >> sh5,
                    2 => @bitCast(@as(i32, @bitCast(b32)) >> sh5),
                    3 => std.math.rotr(u32, b32, sh5),
                };
                b = b32;
            } else {
                b = switch (stype) {
                    0 => b << imm6,
                    1 => b >> imm6,
                    2 => @bitCast(@as(i64, @bitCast(b)) >> imm6),
                    3 => std.math.rotr(u64, b, imm6),
                };
            }
            if (inv) b = ~b;
            const a = getX(r, rn, false);
            var res: u64 = switch (opc) {
                0, 3 => a & b,
                1 => a | b,
                2 => a ^ b,
            };
            if (!sf) res &= 0xffff_ffff;
            setX(r, rd, res, false);
            if (opc == 3) {
                var f: u32 = 0;
                if (if (sf) (res >> 63) != 0 else ((res >> 31) & 1) != 0) f |= 0x8000_0000;
                if (res == 0) f |= 0x4000_0000;
                r.nzcv = f;
            }
            r.pc +%= 4;
            return true;
        }
        if (op1 == 0 and (op2 & 0x9) == 0x8) {
            const is_sub = ((w >> 30) & 1) != 0;
            const set_f = ((w >> 29) & 1) != 0;
            const stype: u2 = @truncate((w >> 22) & 3);
            const imm6: u6 = @truncate((w >> 10) & 0x3f);
            var b = getX(r, rm, false);
            if (!sf) {
                var b32: u32 = @truncate(b);
                const sh5: u5 = @truncate(imm6);
                b32 = switch (stype) {
                    0 => b32 << sh5,
                    1 => b32 >> sh5,
                    2 => @bitCast(@as(i32, @bitCast(b32)) >> sh5),
                    else => return false,
                };
                b = b32;
            } else {
                b = switch (stype) {
                    0 => b << imm6,
                    1 => b >> imm6,
                    2 => @bitCast(@as(i64, @bitCast(b)) >> imm6),
                    else => return false,
                };
            }
            const res = addSubFlags(sf, is_sub, getX(r, rn, false), b);
            setX(r, rd, res.res, false);
            if (set_f) r.nzcv = res.nzcv;
            r.pc +%= 4;
            return true;
        }
        if (op1 == 1 and op2 == 4) {
            const inv = ((w >> 30) & 1) != 0;
            const inc = ((w >> 10) & 1) != 0;
            const cond: u4 = @truncate((w >> 12) & 0xf);
            var res = if (evalCond(r.nzcv, cond)) getX(r, rn, false) else blk: {
                var v = getX(r, rm, false);
                if (inv) v = ~v;
                if (inc) v +%= 1;
                break :blk v;
            };
            if (!sf) res &= 0xffff_ffff;
            setX(r, rd, res, false);
            r.pc +%= 4;
            return true;
        }
    }

    // Load/Store Pair (LDP / STP, GPR and FP/SIMD): bits[29:27]=101, bit[25]=0
    if ((w & 0x3a00_0000) == 0x2800_0000) {
        const opc: u2 = @truncate((w >> 30) & 3);
        const is_v = ((w >> 26) & 1) != 0;
        const op2: u2 = @truncate((w >> 23) & 3);
        const is_load = ((w >> 22) & 1) != 0;
        const rt2: u5 = @truncate((w >> 10) & 0x1f);
        const imm7: i64 = @as(i7, @bitCast(@as(u7, @truncate(w >> 15))));
        const is_post = op2 == 1;
        const is_pre = op2 == 3;
        const scale: u6 = if (is_v) @as(u6, opc) + 2 else (if (opc == 2) 3 else 2);
        const stride: u64 = @as(u64, 1) << scale;
        const off: u64 = @bitCast(imm7 << scale);
        const base = getX(r, rn, true);
        const va = if (is_post) base else base +% off;
        if (!is_v) {
            if (is_load) {
                const v1: u64 = switch (opc) {
                    0 => mem.readInt(u32, va),
                    1 => @bitCast(@as(i64, mem.readInt(i32, va))),
                    2 => mem.readInt(u64, va),
                    else => return false,
                };
                const v2: u64 = switch (opc) {
                    0 => mem.readInt(u32, va +% stride),
                    1 => @bitCast(@as(i64, mem.readInt(i32, va +% stride))),
                    2 => mem.readInt(u64, va +% stride),
                    else => return false,
                };
                if (is_post or is_pre) setX(r, rn, base +% off, true);
                setX(r, rd, v1, false);
                setX(r, rt2, v2, false);
            } else {
                const v1 = getX(r, rd, false);
                const v2 = getX(r, rt2, false);
                if (opc == 2) {
                    mem.writeInt(u64, va, v1);
                    mem.writeInt(u64, va +% 8, v2);
                } else {
                    mem.writeInt(u32, va, @truncate(v1));
                    mem.writeInt(u32, va +% 4, @truncate(v2));
                }
                if (is_post or is_pre) setX(r, rn, base +% off, true);
            }
        } else {
            if (opc == 3) return false;
            const sz: usize = @intCast(stride);
            if (is_load) {
                var b1: [16]u8 = @splat(0);
                var b2: [16]u8 = @splat(0);
                @memcpy(b1[0..sz], mem.ptr(va, sz)[0..sz]);
                @memcpy(b2[0..sz], mem.ptr(va +% stride, sz)[0..sz]);
                if (is_post or is_pre) setX(r, rn, base +% off, true);
                setVBytes(r, rd, b1);
                setVBytes(r, rt2, b2);
            } else {
                const b1 = getVBytes(r, rd);
                const b2 = getVBytes(r, rt2);
                @memcpy(mem.ptr(va, sz)[0..sz], b1[0..sz]);
                @memcpy(mem.ptr(va +% stride, sz)[0..sz], b2[0..sz]);
                if (is_post or is_pre) setX(r, rn, base +% off, true);
            }
        }
        r.pc +%= 4;
        return true;
    }

    // Single-reg unsigned imm LDR/STR (GPR): bits[29:24]=111001
    if ((w & 0x3f00_0000) == 0x3900_0000) {
        const size: u2 = @truncate((w >> 30) & 3);
        const opc: u2 = @truncate((w >> 22) & 3);
        const imm12: u64 = (w >> 10) & 0xfff;
        const va = getX(r, rn, true) +% (imm12 << size);
        if (opc == 0) {
            const v = getX(r, rd, false);
            switch (size) {
                0 => mem.writeInt(u8, va, @truncate(v)),
                1 => mem.writeInt(u16, va, @truncate(v)),
                2 => mem.writeInt(u32, va, @truncate(v)),
                3 => mem.writeInt(u64, va, v),
            }
        } else {
            const raw: u64 = switch (size) {
                0 => mem.readInt(u8, va),
                1 => mem.readInt(u16, va),
                2 => mem.readInt(u32, va),
                3 => mem.readInt(u64, va),
            };
            var val = raw;
            if ((opc & 2) != 0) {
                val = @bitCast(signExtend(raw, size));
                if (opc == 3 and size < 2) val &= 0xffff_ffff;
            }
            setX(r, rd, val, false);
        }
        r.pc +%= 4;
        return true;
    }

    return false;
}

fn reportUnsupported(pc: u64, w: u32) void {
    var buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[a64_step] unsupported A64 insn=0x{x:0>8} at pc=0x{x}\n", .{ w, pc }) catch return;
    _ = c.write(2, msg.ptr, msg.len);
}

/// Exported narrow fallback import `env.kw_a64_step(regs_ptr, pc) -> u32`.
/// Executes one A64 instruction at `pc` against `A64Regs` stored at `regs_ptr`
/// inside Wasm64 linear memory. Returns 0 on normal retirement, 1 on SVC,
/// or traps on OOB / illegal instruction.
pub export fn w2c_env_kw_a64_step(_: ?*anyopaque, regs_ptr: u64, pc: u64) callconv(.c) u32 {
    if (@import("builtin").is_test) unreachable;
    const mem_base = dyn_glue_mem_data() orelse trap(WASM_RT_TRAP_OOB);
    const mem_size = dyn_glue_mem_size();
    const regs_sz: u64 = @sizeOf(A64Regs);
    if ((regs_ptr & 15) != 0 or regs_ptr > mem_size or regs_sz > mem_size - regs_ptr) {
        trap(WASM_RT_TRAP_OOB);
    }
    if ((pc & 3) != 0 or pc > mem_size or 4 > mem_size - pc) {
        trap(WASM_RT_TRAP_OOB);
    }
    const mem: Mem = .{ .base = mem_base, .size = mem_size };
    const regs: *A64Regs = @ptrCast(@alignCast(mem_base + @as(usize, @intCast(regs_ptr))));
    regs.pc = pc;
    const w = mem.readInt(u32, pc);
    return execFallbackInsn(regs, mem, w);
}

pub fn stepInsnForTest(regs: *A64Regs, mem_buf: []u8, w: u32) u32 {
    const mem: Mem = .{ .base = mem_buf.ptr, .size = mem_buf.len };
    return execFallbackInsn(regs, mem, w);
}
