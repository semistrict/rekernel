// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Canonicalizes kwemu-emitted JIT Wasm modules by parameterizing ephemeral
// per-run `cpu.priv.blocks` slot offsets (`at`) and decode-ring indices (`b.op`)
// into exported mutable Wasm globals (`a0`/`o0`, `a1`/`o1`, ...).
//
// This produces 100% spec-valid WebAssembly whose SHA-256 depends only on the
// guest ARM64 code and region structure — NOT on ephemeral decode-ring numbers
// or 2-way block-cache way selection — enabling high cache hit rates across
// iterative warmup rounds, different --seed runs, and different workloads.

const std = @import("std");

pub const MAX_JIT_PARAMS: usize = 32;
pub const MAX_CANON_BYTES: usize = 96 * 1024;
pub const WASM_MAGIC = [_]u8{ 0x00, 'a', 's', 'm', 0x01, 0x00, 0x00, 0x00 };

pub const CanonResult = struct {
    wasm: []const u8,
    sha256: [32]u8,
    num_params: u32,
    at_vals: [MAX_JIT_PARAMS]u64,
    op_vals: [MAX_JIT_PARAMS]u32,
};

fn readUleb(b: []const u8, pos: *usize) ?u64 {
    var val: u64 = 0;
    var shift: u6 = 0;
    var steps: usize = 0;
    while (pos.* < b.len and steps < 10) : (steps += 1) {
        const byte = b[pos.*];
        pos.* += 1;
        if (shift < 64) {
            val |= @as(u64, byte & 0x7f) << shift;
        }
        if ((byte & 0x80) == 0) return val;
        if (shift >= 57) return null;
        shift += 7;
    }
    return null;
}

fn readSleb32(b: []const u8, pos: *usize) ?i32 {
    var val: u64 = 0;
    var shift: u6 = 0;
    var steps: usize = 0;
    while (pos.* < b.len and steps < 5) : (steps += 1) {
        const byte = b[pos.*];
        pos.* += 1;
        val |= @as(u64, byte & 0x7f) << shift;
        shift += 7;
        if ((byte & 0x80) == 0) {
            if (shift < 64 and (byte & 0x40) != 0) {
                val |= (~@as(u64, 0)) << shift;
            }
            return @truncate(@as(i64, @bitCast(val)));
        }
    }
    return null;
}

fn readSleb64(b: []const u8, pos: *usize) ?i64 {
    var val: u64 = 0;
    var shift: u6 = 0;
    var steps: usize = 0;
    while (pos.* < b.len and steps < 10) : (steps += 1) {
        const byte = b[pos.*];
        pos.* += 1;
        if (shift < 64) {
            val |= @as(u64, byte & 0x7f) << shift;
        }
        if ((byte & 0x80) == 0) {
            if (shift + 7 < 64 and (byte & 0x40) != 0) {
                val |= (~@as(u64, 0)) << (shift + 7);
            }
            return @bitCast(val);
        }
        if (shift >= 57) return null;
        shift += 7;
    }
    return null;
}

fn writeUleb(buf: []u8, pos: *usize, v_in: u64) bool {
    var v = v_in;
    while (true) {
        if (pos.* >= buf.len) return false;
        var byte: u8 = @intCast(v & 0x7f);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        buf[pos.*] = byte;
        pos.* += 1;
        if (v == 0) return true;
    }
}

fn appendBytes(buf: []u8, pos: *usize, src: []const u8) bool {
    if (pos.* + src.len > buf.len) return false;
    @memcpy(buf[pos.* .. pos.* + src.len], src);
    pos.* += src.len;
    return true;
}

fn appendByte(buf: []u8, pos: *usize, b: u8) bool {
    if (pos.* >= buf.len) return false;
    buf[pos.*] = b;
    pos.* += 1;
    return true;
}

fn fallbackResult(raw: []const u8) CanonResult {
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &sha, .{});
    return .{
        .wasm = raw,
        .sha256 = sha,
        .num_params = 0,
        .at_vals = @splat(0),
        .op_vals = @splat(0),
    };
}

fn importSectionHasGlobals(sec: []const u8) bool {
    var p: usize = 0;
    const count = readUleb(sec, &p) orelse return true;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const mod_len = readUleb(sec, &p) orelse return true;
        if (p + mod_len > sec.len) return true;
        p += @intCast(mod_len);
        const name_len = readUleb(sec, &p) orelse return true;
        if (p + name_len > sec.len) return true;
        p += @intCast(name_len);
        if (p >= sec.len) return true;
        const kind = sec[p];
        p += 1;
        switch (kind) {
            0x00 => { // func
                _ = readUleb(sec, &p) orelse return true;
            },
            0x01 => { // table: reftype + limits
                if (p >= sec.len) return true;
                p += 1;
                const flags = readUleb(sec, &p) orelse return true;
                _ = readUleb(sec, &p) orelse return true;
                if ((flags & 0x01) != 0) _ = readUleb(sec, &p) orelse return true;
            },
            0x02 => { // memory: limits
                const flags = readUleb(sec, &p) orelse return true;
                _ = readUleb(sec, &p) orelse return true;
                if ((flags & 0x01) != 0) _ = readUleb(sec, &p) orelse return true;
            },
            0x03 => return true, // imported global — bail to raw
            else => return true,
        }
    }
    return false;
}

/// Canonicalizes `raw` Wasm into `out_buf` (which should be at least
/// `MAX_CANON_BYTES`). If `raw` has no parameterizable region guards or is
/// non-standard, returns `raw` unchanged with `num_params == 0`.
pub fn canonicalize(raw: []const u8, out_buf: []u8) CanonResult {
    if (raw.len < WASM_MAGIC.len or !std.mem.eql(u8, raw[0..WASM_MAGIC.len], &WASM_MAGIC)) {
        return fallbackResult(raw);
    }

    const Section = struct {
        id: u8,
        data: []const u8,
    };
    var sections: [16]Section = undefined;
    var nsec: usize = 0;
    var orig_globals: u32 = 0;
    var orig_globals_body: []const u8 = &.{};
    var orig_exports: u32 = 0;
    var orig_exports_body: []const u8 = &.{};
    var code_sec_idx: ?usize = null;

    var p: usize = 8;
    while (p < raw.len) {
        if (nsec >= sections.len) return fallbackResult(raw);
        const id = raw[p];
        p += 1;
        const slen = readUleb(raw, &p) orelse return fallbackResult(raw);
        if (p + slen > raw.len) return fallbackResult(raw);
        const sdata = raw[p .. p + @as(usize, @intCast(slen))];
        p += @intCast(slen);
        sections[nsec] = .{ .id = id, .data = sdata };
        if (id == 2) {
            if (importSectionHasGlobals(sdata)) return fallbackResult(raw);
        } else if (id == 6) {
            var gp: usize = 0;
            const gcnt = readUleb(sdata, &gp) orelse return fallbackResult(raw);
            if (gcnt > 16) return fallbackResult(raw);
            orig_globals = @intCast(gcnt);
            orig_globals_body = sdata[gp..];
        } else if (id == 7) {
            var ep: usize = 0;
            const ecnt = readUleb(sdata, &ep) orelse return fallbackResult(raw);
            if (ecnt > 64) return fallbackResult(raw);
            orig_exports = @intCast(ecnt);
            orig_exports_body = sdata[ep..];
        } else if (id == 10) {
            code_sec_idx = nsec;
        }
        nsec += 1;
    }

    const cidx = code_sec_idx orelse return fallbackResult(raw);
    const code_sec = sections[cidx].data;

    // Rewrite code section into a staging buffer first so we know exact `num_params`.
    // Reserve the upper half of `out_buf`? Better: use a small stack buffer? No,
    // code can be up to 64 KiB, so split `out_buf` or rewrite directly if caller
    // passes >= 2 * MAX_CANON_BYTES. Actually we can scan/rewrite into a stack
    // buffer of MAX_CANON_BYTES (96 KiB fits easily on 1 MiB host stacks, or
    // better: two-pass / caller buffer!). Let's use a 96 KiB scratch buffer on
    // stack? Wait: host fiber stacks are 1 MiB, Zig main stack is 8 MiB, still
    // let's pass `scratch_buf` OR keep `code_buf` in `out_buf`!
    // Even cleaner: write the rewritten code section into `out_buf[out_buf.len/2 ..]`
    // if `out_buf.len >= 2 * 65536`, OR just split `out_buf`! Wait — let's check
    // exact space: `raw` is <= 65536 bytes, rewritten code is <= raw.len + 1024,
    // so with `out_buf.len >= 160 * 1024`, putting staged code at `out_buf[80*1024..]`
    // uses ZERO extra stack!
    if (out_buf.len < 160 * 1024) return fallbackResult(raw);
    const code_stage = out_buf[80 * 1024 ..];
    var stage_pos: usize = 0;

    var res: CanonResult = .{
        .wasm = raw,
        .sha256 = undefined,
        .num_params = 0,
        .at_vals = @splat(0),
        .op_vals = @splat(0),
    };

    var cp: usize = 0;
    const nfuncs = readUleb(code_sec, &cp) orelse return fallbackResult(raw);
    if (!writeUleb(code_stage, &stage_pos, nfuncs)) return fallbackResult(raw);

    var fi: u64 = 0;
    while (fi < nfuncs) : (fi += 1) {
        const blen = readUleb(code_sec, &cp) orelse return fallbackResult(raw);
        if (cp + blen > code_sec.len) return fallbackResult(raw);
        const body = code_sec[cp .. cp + @as(usize, @intCast(blen))];
        cp += @intCast(blen);

        // Skip local declarations cleanly so we never touch local-decl bytes.
        var bp: usize = 0;
        const nlocal_groups = readUleb(body, &bp) orelse return fallbackResult(raw);
        var lg: u64 = 0;
        while (lg < nlocal_groups) : (lg += 1) {
            _ = readUleb(body, &bp) orelse return fallbackResult(raw);
            if (bp >= body.len) return fallbackResult(raw);
            bp += 1; // valtype
        }
        const locals_end = bp;

        // Reserve 5-byte space for body length? Easier: write body into `out_buf[0..76*1024]` temporarily!
        const body_tmp = out_buf[0 .. 76 * 1024];
        var bpos: usize = 0;
        if (!appendBytes(body_tmp, &bpos, body[0..locals_end])) return fallbackResult(raw);

        var i: usize = locals_end;
        while (i < body.len) {
            // Pattern 1: checkedEntry guard right after `i64.and; i64.eqz; if void` (83 50 04 40):
            //   20 01 [a7] 28 02 <uleb off1> 41 <sleb32 op_val> 47 20 01 [a7] 29 03 <uleb off2> 22
            if (res.num_params < MAX_JIT_PARAMS and
                i >= locals_end + 4 and i + 12 < body.len and
                body[i - 4] == 0x83 and body[i - 3] == 0x50 and body[i - 2] == 0x04 and body[i - 1] == 0x40 and
                body[i] == 0x20 and body[i + 1] == 0x01)
            {
                var q = i + 2;
                const mem32 = body[q] == 0xa7;
                if (mem32) q += 1;
                if (q + 3 < body.len and body[q] == 0x28 and body[q + 1] == 0x02) {
                    q += 2;
                    if (readUleb(body, &q)) |off1| {
                        if (q < body.len and body[q] == 0x41) {
                            q += 1;
                            if (readSleb32(body, &q)) |op_s32| {
                                if (q + 4 < body.len and body[q] == 0x47 and body[q + 1] == 0x20 and body[q + 2] == 0x01) {
                                    q += 3;
                                    if (!mem32 or (q < body.len and body[q] == 0xa7)) {
                                        if (mem32) q += 1;
                                        if (q + 2 < body.len and body[q] == 0x29 and body[q + 1] == 0x03) {
                                            q += 2;
                                            if (readUleb(body, &q)) |off2| {
                                                if (q < body.len and body[q] == 0x22 and off1 >= 32 and off1 >= off2 and off1 - off2 == 24) {
                                                    const at: u64 = off2 - 8;
                                                    const idx = res.num_params;
                                                    res.num_params += 1;
                                                    res.at_vals[idx] = at;
                                                    res.op_vals[idx] = @bitCast(op_s32);
                                                    const g_at: u64 = @as(u64, orig_globals) + 2 * @as(u64, idx);
                                                    const g_op: u64 = g_at + 1;

                                                    // local.get 1; global.get g_at; i64.add; [i32.wrap_i64]; i32.load align=2 offset=32
                                                    // global.get g_op; i32.ne
                                                    // local.get 1; global.get g_at; i64.add; [i32.wrap_i64]; i64.load align=3 offset=8
                                                    if (!appendBytes(body_tmp, &bpos, &.{ 0x20, 0x01, 0x23 })) return fallbackResult(raw);
                                                    if (!writeUleb(body_tmp, &bpos, g_at)) return fallbackResult(raw);
                                                    if (!appendByte(body_tmp, &bpos, 0x7c)) return fallbackResult(raw);
                                                    if (mem32 and !appendByte(body_tmp, &bpos, 0xa7)) return fallbackResult(raw);
                                                    if (!appendBytes(body_tmp, &bpos, &.{ 0x28, 0x02, 32, 0x23 })) return fallbackResult(raw);
                                                    if (!writeUleb(body_tmp, &bpos, g_op)) return fallbackResult(raw);
                                                    if (!appendBytes(body_tmp, &bpos, &.{ 0x47, 0x20, 0x01, 0x23 })) return fallbackResult(raw);
                                                    if (!writeUleb(body_tmp, &bpos, g_at)) return fallbackResult(raw);
                                                    if (!appendByte(body_tmp, &bpos, 0x7c)) return fallbackResult(raw);
                                                    if (mem32 and !appendByte(body_tmp, &bpos, 0xa7)) return fallbackResult(raw);
                                                    if (!appendBytes(body_tmp, &bpos, &.{ 0x29, 0x03, 8 })) return fallbackResult(raw);

                                                    i = q;
                                                    continue;
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Pattern 2: emitMember `l_cur = cpu + at` right after `end` (0b) and before `loop void` (03 40):
            //   20 01 42 <sleb64 at> 7c 21 <uleb l_cur> 03 40
            if (res.num_params > 0 and
                i >= locals_end + 1 and i + 6 < body.len and
                body[i - 1] == 0x0b and
                body[i] == 0x20 and body[i + 1] == 0x01 and body[i + 2] == 0x42)
            {
                var q = i + 3;
                if (readSleb64(body, &q)) |at_s64| {
                    if (at_s64 >= 0 and q + 4 < body.len and body[q] == 0x7c and body[q + 1] == 0x21) {
                        var q2 = q + 2;
                        if (readUleb(body, &q2)) |l_cur| {
                            if (q2 + 1 < body.len and body[q2] == 0x03 and body[q2 + 1] == 0x40) {
                                const at_u64: u64 = @intCast(at_s64);
                                var match_idx: ?u32 = null;
                                // Prefer the most recent matching `at` (which is the checkedEntry right above).
                                var k: u32 = res.num_params;
                                while (k > 0) {
                                    k -= 1;
                                    if (res.at_vals[k] == at_u64) {
                                        match_idx = k;
                                        break;
                                    }
                                }
                                if (match_idx) |midx| {
                                    const g_at: u64 = @as(u64, orig_globals) + 2 * @as(u64, midx);
                                    if (!appendBytes(body_tmp, &bpos, &.{ 0x20, 0x01, 0x23 })) return fallbackResult(raw);
                                    if (!writeUleb(body_tmp, &bpos, g_at)) return fallbackResult(raw);
                                    if (!appendBytes(body_tmp, &bpos, &.{ 0x7c, 0x21 })) return fallbackResult(raw);
                                    if (!writeUleb(body_tmp, &bpos, l_cur)) return fallbackResult(raw);
                                    i = q2;
                                    continue;
                                }
                            }
                        }
                    }
                }
            }

            if (!appendByte(body_tmp, &bpos, body[i])) return fallbackResult(raw);
            i += 1;
        }

        if (!writeUleb(code_stage, &stage_pos, bpos)) return fallbackResult(raw);
        if (!appendBytes(code_stage, &stage_pos, body_tmp[0..bpos])) return fallbackResult(raw);
    }

    if (res.num_params == 0) {
        return fallbackResult(raw);
    }

    // Re-assemble the full canonical Wasm module into `out_buf[0 .. 80*1024]`.
    const final_buf = out_buf[0 .. 80 * 1024];
    var fpos: usize = 0;
    if (!appendBytes(final_buf, &fpos, &WASM_MAGIC)) return fallbackResult(raw);

    var emitted_globals = false;
    var emitted_exports = false;

    const emitGlobalsSection = struct {
        fn write(dst: []u8, pos: *usize, orig_n: u32, orig_body: []const u8, np: u32) bool {
            var tmp: [2048]u8 = undefined;
            var tp: usize = 0;
            if (!writeUleb(&tmp, &tp, @as(u64, orig_n) + 2 * @as(u64, np))) return false;
            if (!appendBytes(&tmp, &tp, orig_body)) return false;
            var k: u32 = 0;
            while (k < np) : (k += 1) {
                // (global (mut i64) (i64.const 0))
                if (!appendBytes(&tmp, &tp, &.{ 0x7e, 0x01, 0x42, 0x00, 0x0b })) return false;
                // (global (mut i32) (i32.const 0))
                if (!appendBytes(&tmp, &tp, &.{ 0x7f, 0x01, 0x41, 0x00, 0x0b })) return false;
            }
            if (!appendByte(dst, pos, 0x06)) return false;
            if (!writeUleb(dst, pos, tp)) return false;
            return appendBytes(dst, pos, tmp[0..tp]);
        }
    }.write;

    const emitExportsSection = struct {
        fn write(dst: []u8, pos: *usize, orig_n: u32, orig_body: []const u8, orig_g: u32, np: u32) bool {
            var tmp: [2048]u8 = undefined;
            var tp: usize = 0;
            if (!writeUleb(&tmp, &tp, @as(u64, orig_n) + 2 * @as(u64, np))) return false;
            if (!appendBytes(&tmp, &tp, orig_body)) return false;
            var k: u32 = 0;
            while (k < np) : (k += 1) {
                var nbuf: [8]u8 = undefined;
                const aname = std.fmt.bufPrint(&nbuf, "a{d}", .{k}) catch return false;
                if (!writeUleb(&tmp, &tp, aname.len)) return false;
                if (!appendBytes(&tmp, &tp, aname)) return false;
                if (!appendByte(&tmp, &tp, 0x03)) return false;
                if (!writeUleb(&tmp, &tp, @as(u64, orig_g) + 2 * @as(u64, k))) return false;

                const oname = std.fmt.bufPrint(&nbuf, "o{d}", .{k}) catch return false;
                if (!writeUleb(&tmp, &tp, oname.len)) return false;
                if (!appendBytes(&tmp, &tp, oname)) return false;
                if (!appendByte(&tmp, &tp, 0x03)) return false;
                if (!writeUleb(&tmp, &tp, @as(u64, orig_g) + 2 * @as(u64, k) + 1)) return false;
            }
            if (!appendByte(dst, pos, 0x07)) return false;
            if (!writeUleb(dst, pos, tp)) return false;
            return appendBytes(dst, pos, tmp[0..tp]);
        }
    }.write;

    for (sections[0..nsec]) |sec| {
        if (!emitted_globals and sec.id > 6) {
            if (!emitGlobalsSection(final_buf, &fpos, orig_globals, orig_globals_body, res.num_params)) return fallbackResult(raw);
            emitted_globals = true;
        }
        if (!emitted_exports and sec.id > 7) {
            if (!emitExportsSection(final_buf, &fpos, orig_exports, orig_exports_body, orig_globals, res.num_params)) return fallbackResult(raw);
            emitted_exports = true;
        }
        if (sec.id == 6) {
            if (!emitGlobalsSection(final_buf, &fpos, orig_globals, orig_globals_body, res.num_params)) return fallbackResult(raw);
            emitted_globals = true;
        } else if (sec.id == 7) {
            if (!emitExportsSection(final_buf, &fpos, orig_exports, orig_exports_body, orig_globals, res.num_params)) return fallbackResult(raw);
            emitted_exports = true;
        } else if (sec.id == 10) {
            if (!appendByte(final_buf, &fpos, 0x0a)) return fallbackResult(raw);
            if (!writeUleb(final_buf, &fpos, stage_pos)) return fallbackResult(raw);
            if (!appendBytes(final_buf, &fpos, code_stage[0..stage_pos])) return fallbackResult(raw);
        } else {
            if (!appendByte(final_buf, &fpos, sec.id)) return fallbackResult(raw);
            if (!writeUleb(final_buf, &fpos, sec.data.len)) return fallbackResult(raw);
            if (!appendBytes(final_buf, &fpos, sec.data)) return fallbackResult(raw);
        }
    }

    res.wasm = final_buf[0..fpos];
    std.crypto.hash.sha2.Sha256.hash(res.wasm, &res.sha256, .{});
    return res;
}

test "canonicalize collapses identical regions with differing at and op" {
    // Build two minimal modules differing only in `at` (way 0 vs way 1) and `b.op`.
    const makeMod = struct {
        fn build(a: std.mem.Allocator, at: u64, op_val: i32) ![]u8 {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(a);
            // 1 local group: 2 i64 locals (l_g=4, l_tg=5)
            try body.appendSlice(a, &.{ 0x01, 0x02, 0x7e });
            // i64.and; i64.eqz; if void
            try body.appendSlice(a, &.{ 0x20, 0x04, 0x42, 0x01, 0x83, 0x50, 0x04, 0x40 });
            // local.get 1; i32.wrap_i64; i32.load align=2 offset=(at+32); i32.const op; i32.ne
            try body.appendSlice(a, &.{ 0x20, 0x01, 0xa7, 0x28, 0x02 });
            var ubuf: [16]u8 = undefined;
            var up: usize = 0;
            _ = writeUleb(&ubuf, &up, at + 32);
            try body.appendSlice(a, ubuf[0..up]);
            try body.append(a, 0x41);
            // sleb32
            var sv: i32 = op_val;
            while (true) {
                var byte: u8 = @intCast(sv & 0x7f);
                sv >>= 7;
                const done = (sv == 0 and (byte & 0x40) == 0) or (sv == -1 and (byte & 0x40) != 0);
                if (!done) byte |= 0x80;
                try body.append(a, byte);
                if (done) break;
            }
            try body.appendSlice(a, &.{ 0x47, 0x20, 0x01, 0xa7, 0x29, 0x03 });
            up = 0;
            _ = writeUleb(&ubuf, &up, at + 8);
            try body.appendSlice(a, ubuf[0..up]);
            // local.tee 5; drop; drop; end (end if)
            try body.appendSlice(a, &.{ 0x22, 0x05, 0x1a, 0x1a, 0x0b });
            // local.get 1; i64.const at; i64.add; local.set 4; loop void; end; i64.const 0; end
            try body.appendSlice(a, &.{ 0x20, 0x01, 0x42 });
            var sv64: i64 = @intCast(at);
            while (true) {
                var byte: u8 = @intCast(sv64 & 0x7f);
                sv64 >>= 7;
                const done = (sv64 == 0 and (byte & 0x40) == 0) or (sv64 == -1 and (byte & 0x40) != 0);
                if (!done) byte |= 0x80;
                try body.append(a, byte);
                if (done) break;
            }
            try body.appendSlice(a, &.{ 0x7c, 0x21, 0x04, 0x03, 0x40, 0x0b, 0x42, 0x00, 0x0b });

            var mod: std.ArrayList(u8) = .empty;
            try mod.appendSlice(a, &WASM_MAGIC);
            // type 0: (i64,i64,i64,i64)->i64
            try mod.appendSlice(a, &.{ 0x01, 0x09, 0x01, 0x60, 0x04, 0x7e, 0x7e, 0x7e, 0x7e, 0x01, 0x7e });
            // import env.memory (shared 0..65536)
            try mod.appendSlice(a, &.{ 0x02, 0x12, 0x01, 0x03, 'e', 'n', 'v', 0x06, 'm', 'e', 'm', 'o', 'r', 'y', 0x02, 0x03, 0x00, 0x80, 0x80, 0x04 });
            // func 0 -> type 0
            try mod.appendSlice(a, &.{ 0x03, 0x02, 0x01, 0x00 });
            // export "f" -> func 0
            try mod.appendSlice(a, &.{ 0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00 });
            // code section
            var csec: std.ArrayList(u8) = .empty;
            defer csec.deinit(a);
            try csec.append(a, 0x01);
            up = 0;
            _ = writeUleb(&ubuf, &up, body.items.len);
            try csec.appendSlice(a, ubuf[0..up]);
            try csec.appendSlice(a, body.items);

            try mod.append(a, 0x0a);
            up = 0;
            _ = writeUleb(&ubuf, &up, csec.items.len);
            try mod.appendSlice(a, ubuf[0..up]);
            try mod.appendSlice(a, csec.items);
            return try mod.toOwnedSlice(a);
        }
    }.build;

    const m1 = try makeMod(std.testing.allocator, 2225208, 308491);
    defer std.testing.allocator.free(m1);
    const m2 = try makeMod(std.testing.allocator, 2225152, 343083);
    defer std.testing.allocator.free(m2);
    try std.testing.expect(!std.mem.eql(u8, m1, m2));

    const buf1 = try std.testing.allocator.alloc(u8, 160 * 1024);
    defer std.testing.allocator.free(buf1);
    const buf2 = try std.testing.allocator.alloc(u8, 160 * 1024);
    defer std.testing.allocator.free(buf2);

    const r1 = canonicalize(m1, buf1);
    const r2 = canonicalize(m2, buf2);
    try std.testing.expectEqual(@as(u32, 1), r1.num_params);
    try std.testing.expectEqual(@as(u32, 1), r2.num_params);
    try std.testing.expectEqual(@as(u64, 2225208), r1.at_vals[0]);
    try std.testing.expectEqual(@as(u32, 308491), r1.op_vals[0]);
    try std.testing.expectEqual(@as(u64, 2225152), r2.at_vals[0]);
    try std.testing.expectEqual(@as(u32, 343083), r2.op_vals[0]);
    try std.testing.expectEqualSlices(u8, &r1.sha256, &r2.sha256);
    try std.testing.expectEqualSlices(u8, r1.wasm, r2.wasm);
}
