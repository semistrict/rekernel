// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Wasm binary section helpers, LZ4 block codec, RKSNAP01 snapshot format,
// and post-boot snapshot Wasm rewrite + Binaryen wasm-opt DCE.

const std = @import("std");

pub const SNAPSHOT_READY_MARKER = "\x1b]rekernel:ready\x07";
pub const SNAPSHOT_MAGIC = "RKSNAP01";
pub const RAW_SNAPSHOT_MAGIC = "RKRAW001";
const SNAPSHOT_VERSION: u32 = 1;
const PAGE_SIZE: usize = 4096;
const MAX_SPAN_BYTES: usize = 4 * 1024 * 1024;

pub const WasmStats = struct {
    bytes: usize,
    functions: usize,
    imports: usize,
    code_bytes: usize,
};

pub const EncodedSnapshot = struct {
    blob: []u8,
    num_spans: u32,
    non_zero_pages: usize,
    raw_bytes: usize,
    compressed_bytes: usize,
};

pub const RawSnapshot = struct {
    memory: []u8,
    monotonic_ns: u64,
    free_bytes: u64,
};

fn writeUleb(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: usize) !void {
    var v = value;
    while (true) {
        var b: u8 = @intCast(v & 0x7f);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try out.append(gpa, b);
        if (v == 0) break;
    }
}

fn readUleb(buf: []const u8, pos: *usize) !usize {
    var v: usize = 0;
    var shift: u6 = 0;
    while (true) {
        if (pos.* >= buf.len) return error.TruncatedWasm;
        const c = buf[pos.*];
        pos.* += 1;
        v |= @as(usize, c & 0x7f) << shift;
        if ((c & 0x80) == 0) return v;
        if (shift >= 56) return error.InvalidLeb128;
        shift += 7;
    }
}

fn assertWasmMagic(buf: []const u8) !void {
    if (buf.len < 8 or buf[0] != 0x00 or buf[1] != 0x61 or buf[2] != 0x73 or buf[3] != 0x6d) {
        return error.InvalidWasmMagic;
    }
}

/// Read the payload of the first Wasm custom section named `target_name`, or null if absent.
pub fn readCustomSection(buf: []const u8, target_name: []const u8) ?[]const u8 {
    assertWasmMagic(buf) catch return null;
    var pos: usize = 8;
    while (pos < buf.len) {
        const sid = buf[pos];
        pos += 1;
        const sec_len = readUleb(buf, &pos) catch return null;
        if (sec_len > buf.len - pos) return null;
        const sec_end = pos + sec_len;
        if (sid == 0) {
            var p = pos;
            const name_len = readUleb(buf[0..sec_end], &p) catch return null;
            if (name_len <= sec_end - p) {
                const name = buf[p .. p + name_len];
                if (std.mem.eql(u8, name, target_name)) {
                    return buf[p + name_len .. sec_end];
                }
            }
        }
        pos = sec_end;
    }
    return null;
}

fn appendCustomSection(gpa: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, payload: []const u8) !void {
    var name_len_buf: std.ArrayList(u8) = .empty;
    defer name_len_buf.deinit(gpa);
    try writeUleb(gpa, &name_len_buf, name.len);
    const body_len = name_len_buf.items.len + name.len + payload.len;
    try out.append(gpa, 0);
    try writeUleb(gpa, out, body_len);
    try out.appendSlice(gpa, name_len_buf.items);
    try out.appendSlice(gpa, name);
    try out.appendSlice(gpa, payload);
}

pub fn attachUnkernelSections(
    gpa: std.mem.Allocator,
    vmlinux: []const u8,
    initrd: []const u8,
    cmdline: []const u8,
    memory_mib: u32,
) ![]u8 {
    try assertWasmMagic(vmlinux);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, vmlinux);
    try appendCustomSection(gpa, &out, "unkernel.initrd", initrd);
    try appendCustomSection(gpa, &out, "unkernel.cmdline", cmdline);
    const meta = try std.fmt.allocPrint(gpa, "{{\"version\":1,\"name\":\"rekernel\",\"memoryMiB\":{d}}}", .{memory_mib});
    defer gpa.free(meta);
    try appendCustomSection(gpa, &out, "unkernel.unikernel", meta);
    return try out.toOwnedSlice(gpa);
}

pub fn inspectWasm(buf: []const u8) !WasmStats {
    try assertWasmMagic(buf);
    var p: usize = 8;
    var imports: usize = 0;
    var functions: usize = 0;
    var code_bytes: usize = 0;

    while (p < buf.len) {
        const id = buf[p];
        p += 1;
        const sz = try readUleb(buf, &p);
        const body_start = p;
        if (sz > buf.len - body_start) return error.TruncatedWasm;
        const body_end = body_start + sz;
        const sec = buf[0..body_end];
        var sp = body_start;
        if (id == 2) {
            imports = try readUleb(sec, &sp);
        } else if (id == 3) {
            functions = try readUleb(sec, &sp);
        } else if (id == 10) {
            code_bytes = sz;
        }
        p = body_end;
    }
    return .{
        .bytes = buf.len,
        .functions = functions,
        .imports = imports,
        .code_bytes = code_bytes,
    };
}

fn isKeptSnapshotExport(name: []const u8) bool {
    return std.mem.eql(u8, name, "kw_resume") or
        std.mem.eql(u8, name, "kw_secondary_resume") or
        std.mem.eql(u8, name, "kw_secondary_entry") or
        std.mem.eql(u8, name, "ret_from_fork") or
        std.mem.eql(u8, name, "wasm_host_irqs") or
        std.mem.eql(u8, name, "__wasm_init_memory_flag") or
        std.mem.eql(u8, name, "linux_banner") or
        std.mem.eql(u8, name, "_end");
}

pub fn rewriteWasmForSnapshotOpts(gpa: std.mem.Allocator, src: []const u8, strip_data: bool) ![]u8 {
    try assertWasmMagic(src);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, src[0..8]);

    var p: usize = 8;
    while (p < src.len) {
        const sec_start = p;
        const id = src[p];
        p += 1;
        const sz = try readUleb(src, &p);
        const body_start = p;
        if (sz > src.len - body_start) return error.TruncatedWasm;
        const body_end = body_start + sz;
        const sec = src[0..body_end];
        p = body_end;

        // Always strip start (8); optionally strip data (11) and datacount (12)
        // (strip_data=true is safe after wasm-opt --dce removes __wasm_init_memory).
        if (id == 8) continue;
        if (strip_data and (id == 11 or id == 12)) continue;

        // Strip custom "name" debug section.
        if (id == 0) {
            var np = body_start;
            if (readUleb(sec, &np)) |nlen| {
                if (nlen <= body_end - np and std.mem.eql(u8, src[np .. np + nlen], "name")) {
                    continue;
                }
            } else |_| {}
            try out.appendSlice(gpa, src[sec_start..body_end]);
            continue;
        }

        // Filter export section (7) to keep only post-boot resume roots.
        if (id == 7) {
            var ep = body_start;
            const count = try readUleb(sec, &ep);
            if (count > body_end - ep) return error.TruncatedWasm;
            var kept_body: std.ArrayList(u8) = .empty;
            defer kept_body.deinit(gpa);
            var kept_count: usize = 0;

            for (0..count) |_| {
                const item_start = ep;
                const nlen = try readUleb(sec, &ep);
                if (nlen >= body_end - ep) return error.TruncatedWasm;
                const name = src[ep .. ep + nlen];
                ep += nlen;
                ep += 1; // export kind
                _ = try readUleb(sec, &ep); // index
                if (isKeptSnapshotExport(name)) {
                    try kept_body.appendSlice(gpa, src[item_start..ep]);
                    kept_count += 1;
                }
            }

            var sec_body: std.ArrayList(u8) = .empty;
            defer sec_body.deinit(gpa);
            try writeUleb(gpa, &sec_body, kept_count);
            try sec_body.appendSlice(gpa, kept_body.items);

            try out.append(gpa, 7);
            try writeUleb(gpa, &out, sec_body.items.len);
            try out.appendSlice(gpa, sec_body.items);
            continue;
        }

        try out.appendSlice(gpa, src[sec_start..body_end]);
    }

    return try out.toOwnedSlice(gpa);
}

pub fn rewriteWasmForSnapshot(gpa: std.mem.Allocator, src: []const u8) ![]u8 {
    return rewriteWasmForSnapshotOpts(gpa, src, true);
}

pub fn stripDataSections(gpa: std.mem.Allocator, src: []const u8) ![]u8 {
    try assertWasmMagic(src);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, src[0..8]);
    var p: usize = 8;
    while (p < src.len) {
        const sec_start = p;
        const id = src[p];
        p += 1;
        const sz = try readUleb(src, &p);
        if (sz > src.len - p) return error.TruncatedWasm;
        const body_end = p + sz;
        p = body_end;
        if (id == 11 or id == 12) continue;
        try out.appendSlice(gpa, src[sec_start..body_end]);
    }
    return try out.toOwnedSlice(gpa);
}

pub fn parseRawSnapshot(gpa: std.mem.Allocator, raw: []const u8) !RawSnapshot {
    if (raw.len < 32 or !std.mem.eql(u8, raw[0..8], RAW_SNAPSHOT_MAGIC)) {
        return error.InvalidRawSnapshot;
    }
    const mem_len_u64 = std.mem.readInt(u64, raw[8..16], .little);
    const mono_ns = std.mem.readInt(u64, raw[16..24], .little);
    const free_bytes = std.mem.readInt(u64, raw[24..32], .little);
    if (mem_len_u64 > raw.len - 32) return error.TruncatedRawSnapshot;
    const mem_len: usize = @intCast(mem_len_u64);
    return .{
        .memory = try gpa.dupe(u8, raw[32 .. 32 + mem_len]),
        .monotonic_ns = mono_ns,
        .free_bytes = free_bytes,
    };
}

// ---- LZ4 raw block codec (wire-compatible with rekernel-snapshot-host.c) ----

pub fn lz4CompressBlock(gpa: std.mem.Allocator, src: []const u8) !?[]u8 {
    const len = src.len;
    if (len < 16) return null;

    const hash_log: u5 = 16;
    const hash_size: usize = 1 << hash_log;
    const hash_table = try gpa.alloc(i32, hash_size);
    defer gpa.free(hash_table);
    @memset(hash_table, -1);

    const max_out = len - 1;
    const out = try gpa.alloc(u8, len + 64);
    errdefer gpa.free(out);

    var op: usize = 0;
    var ip: usize = 0;
    var anchor: usize = 0;
    const mf_limit = len - 12;
    const match_limit = len - 5;

    while (ip < mf_limit) {
        const seq: u32 = std.mem.readInt(u32, src[ip..][0..4], .little);
        const h: usize = @intCast((seq *% 2654435761) >> 16);
        var ref: i32 = undefined;
        if (seq == 0 and ip > 0 and src[ip - 1] == 0) {
            ref = @intCast(ip - 1);
            hash_table[h] = @intCast(ip);
        } else {
            ref = hash_table[h];
            hash_table[h] = @intCast(ip);
        }

        if (ref >= 0) {
            const r: usize = @intCast(ref);
            if (ip - r <= 65535 and std.mem.eql(u8, src[r .. r + 4], src[ip .. ip + 4])) {
                var ml: usize = 4;
                while (ip + ml < match_limit and src[r + ml] == src[ip + ml]) ml += 1;
                const is_zero_rle = (r == ip - 1 and seq == 0);
                if (!is_zero_rle and ml < 12) {
                    ip += 1;
                    continue;
                }
                const lit_len = ip - anchor;
                const ml_code = ml - 4;
                if (op + 1 + (lit_len / 255) + 1 + lit_len + 2 + (ml_code / 255) + 1 >= max_out) {
                    gpa.free(out);
                    return null;
                }

                const tok_pos = op;
                op += 1;
                const ll_nib: u8 = if (lit_len < 15) @intCast(lit_len) else 15;
                const ml_nib: u8 = if (ml_code < 15) @intCast(ml_code) else 15;
                out[tok_pos] = (ll_nib << 4) | ml_nib;
                if (lit_len >= 15) {
                    var rem = lit_len - 15;
                    while (rem >= 255) : (rem -= 255) {
                        out[op] = 255;
                        op += 1;
                    }
                    out[op] = @intCast(rem);
                    op += 1;
                }
                if (lit_len > 0) {
                    @memcpy(out[op .. op + lit_len], src[anchor .. anchor + lit_len]);
                    op += lit_len;
                }
                const off = ip - r;
                out[op] = @intCast(off & 0xff);
                out[op + 1] = @intCast((off >> 8) & 0xff);
                op += 2;
                if (ml_code >= 15) {
                    var rem = ml_code - 15;
                    while (rem >= 255) : (rem -= 255) {
                        out[op] = 255;
                        op += 1;
                    }
                    out[op] = @intCast(rem);
                    op += 1;
                }
                ip += ml;
                anchor = ip;
                continue;
            }
        }
        ip += 1;
    }

    const last_lit = len - anchor;
    if (op + 1 + (last_lit / 255) + 1 + last_lit >= max_out) {
        gpa.free(out);
        return null;
    }
    const tok_pos = op;
    op += 1;
    out[tok_pos] = (if (last_lit < 15) @as(u8, @intCast(last_lit)) else 15) << 4;
    if (last_lit >= 15) {
        var rem = last_lit - 15;
        while (rem >= 255) : (rem -= 255) {
            out[op] = 255;
            op += 1;
        }
        out[op] = @intCast(rem);
        op += 1;
    }
    if (last_lit > 0) {
        @memcpy(out[op .. op + last_lit], src[anchor .. anchor + last_lit]);
        op += last_lit;
    }

    if (op >= len) {
        gpa.free(out);
        return null;
    }
    const shrunk = try gpa.dupe(u8, out[0..op]);
    gpa.free(out);
    return shrunk;
}

pub fn lz4DecompressBlock(src: []const u8, dst: []u8) !usize {
    var ip: usize = 0;
    var op: usize = 0;
    while (ip < src.len) {
        const tok = src[ip];
        ip += 1;
        var lit_len: usize = tok >> 4;
        if (lit_len == 15) {
            while (true) {
                if (ip >= src.len) return error.CorruptLz4;
                const extra = src[ip];
                ip += 1;
                const add = @addWithOverflow(lit_len, @as(usize, extra));
                if (add[1] != 0) return error.CorruptLz4;
                lit_len = add[0];
                if (lit_len > src.len - ip or lit_len > dst.len - op) return error.CorruptLz4;
                if (extra != 255) break;
            }
        }
        if (lit_len > src.len - ip or lit_len > dst.len - op) return error.CorruptLz4;
        @memcpy(dst[op .. op + lit_len], src[ip .. ip + lit_len]);
        ip += lit_len;
        op += lit_len;
        if (ip >= src.len) break;
        if (src.len - ip < 2) return error.CorruptLz4;
        const off: usize = @as(usize, src[ip]) | (@as(usize, src[ip + 1]) << 8);
        ip += 2;
        if (off == 0 or off > op) return error.CorruptLz4;
        var ml: usize = (tok & 0x0f) + 4;
        if ((tok & 0x0f) == 15) {
            while (true) {
                if (ip >= src.len) return error.CorruptLz4;
                const extra = src[ip];
                ip += 1;
                const add = @addWithOverflow(ml, @as(usize, extra));
                if (add[1] != 0) return error.CorruptLz4;
                ml = add[0];
                if (ml > dst.len - op) return error.CorruptLz4;
                if (extra != 255) break;
            }
        }
        if (ml > dst.len - op) return error.CorruptLz4;
        for (0..ml) |_| {
            dst[op] = dst[op - off];
            op += 1;
        }
    }
    return op;
}

fn pageIsNonZero(page: []const u8) bool {
    for (page) |b| {
        if (b != 0) return true;
    }
    return false;
}

pub fn encodeSnapshotBlob(gpa: std.mem.Allocator, memory: []const u8, monotonic_ns: u64) !EncodedSnapshot {
    const Span = struct { offset: u64, raw_len: u32, comp_len: u32, data: []const u8, owned: bool };
    var spans: std.ArrayList(Span) = .empty;
    defer {
        for (spans.items) |s| {
            if (s.owned) gpa.free(s.data);
        }
        spans.deinit(gpa);
    }

    const total_pages = memory.len / PAGE_SIZE;
    var non_zero_pages: usize = 0;
    var raw_bytes: usize = 0;
    var pg: usize = 0;

    while (pg < total_pages) {
        if (!pageIsNonZero(memory[pg * PAGE_SIZE .. (pg + 1) * PAGE_SIZE])) {
            pg += 1;
            continue;
        }
        const start_pg = pg;
        var end_pg = pg;
        var gap: usize = 0;
        while (pg < total_pages) {
            if (pageIsNonZero(memory[pg * PAGE_SIZE .. (pg + 1) * PAGE_SIZE])) {
                non_zero_pages += 1;
                end_pg = pg + 1;
                gap = 0;
            } else {
                gap += 1;
                if (gap >= 4) break;
            }
            pg += 1;
            if ((end_pg - start_pg) * PAGE_SIZE >= MAX_SPAN_BYTES) break;
        }
        const span_off = start_pg * PAGE_SIZE;
        const span_len = (end_pg - start_pg) * PAGE_SIZE;
        const slice = memory[span_off .. span_off + span_len];
        raw_bytes += span_len;
        if (try lz4CompressBlock(gpa, slice)) |comp| {
            try spans.append(gpa, .{
                .offset = span_off,
                .raw_len = @intCast(span_len),
                .comp_len = @intCast(comp.len),
                .data = comp,
                .owned = true,
            });
        } else {
            try spans.append(gpa, .{
                .offset = span_off,
                .raw_len = @intCast(span_len),
                .comp_len = 0,
                .data = slice,
                .owned = false,
            });
        }
    }

    const header_len: usize = 32;
    const table_len: usize = spans.items.len * 16;
    var payload_len: usize = 0;
    for (spans.items) |s| payload_len += s.data.len;

    const blob = try gpa.alloc(u8, header_len + table_len + payload_len);
    @memcpy(blob[0..8], SNAPSHOT_MAGIC);
    std.mem.writeInt(u32, blob[8..12], SNAPSHOT_VERSION, .little);
    std.mem.writeInt(u32, blob[12..16], @intCast(spans.items.len), .little);
    std.mem.writeInt(u64, blob[16..24], memory.len, .little);
    std.mem.writeInt(u64, blob[24..32], monotonic_ns, .little);

    var tbl_pos: usize = header_len;
    var data_pos: usize = header_len + table_len;
    for (spans.items) |s| {
        std.mem.writeInt(u64, blob[tbl_pos..][0..8], s.offset, .little);
        std.mem.writeInt(u32, blob[tbl_pos + 8 ..][0..4], s.raw_len, .little);
        std.mem.writeInt(u32, blob[tbl_pos + 12 ..][0..4], s.comp_len, .little);
        tbl_pos += 16;
        @memcpy(blob[data_pos .. data_pos + s.data.len], s.data);
        data_pos += s.data.len;
    }

    return .{
        .blob = blob,
        .num_spans = @intCast(spans.items.len),
        .non_zero_pages = non_zero_pages,
        .raw_bytes = raw_bytes,
        .compressed_bytes = blob.len,
    };
}

test "LZ4 round-trip and RKSNAP01 snapshot blob encoding" {
    const gpa = std.testing.allocator;
    var mem = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(mem);
    @memset(mem, 0);
    // Write repeating pattern into page 2 and page 3
    @memset(mem[8192..12288], 'A');
    @memcpy(mem[12288 .. 12288 + 12], "hello-rekrnl");

    const enc = try encodeSnapshotBlob(gpa, mem, 123456789);
    defer gpa.free(enc.blob);
    try std.testing.expectEqualStrings(SNAPSHOT_MAGIC, enc.blob[0..8]);
    try std.testing.expectEqual(@as(u32, 1), enc.num_spans);
    try std.testing.expect(enc.compressed_bytes < enc.raw_bytes);

    // Decompress span 0 and verify exact round-trip
    const comp_len = std.mem.readInt(u32, enc.blob[32 + 12 ..][0..4], .little);
    const raw_len = std.mem.readInt(u32, enc.blob[32 + 8 ..][0..4], .little);
    const out = try gpa.alloc(u8, raw_len);
    defer gpa.free(out);
    if (comp_len > 0) {
        const dec_n = try lz4DecompressBlock(enc.blob[48 .. 48 + comp_len], out);
        try std.testing.expectEqual(@as(usize, raw_len), dec_n);
    } else {
        @memcpy(out, enc.blob[48 .. 48 + raw_len]);
    }
    try std.testing.expectEqualSlices(u8, mem[8192 .. 8192 + raw_len], out);
}

test "rewriteWasmForSnapshotOpts preserves SMP resume roots and strips start/data" {
    const gpa = std.testing.allocator;
    // Minimal synthetic Wasm module: header + export section (kw_resume, _start, kw_secondary_resume) + start section (8) + data section (11)
    var mod: std.ArrayList(u8) = .empty;
    defer mod.deinit(gpa);
    try mod.appendSlice(gpa, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Export section (id=7): 3 exports
    var exp: std.ArrayList(u8) = .empty;
    defer exp.deinit(gpa);
    try exp.append(gpa, 3);
    for ([_][]const u8{ "kw_resume", "_start", "kw_secondary_resume" }) |nm| {
        try exp.append(gpa, @intCast(nm.len));
        try exp.appendSlice(gpa, nm);
        try exp.appendSlice(gpa, &.{ 0x00, 0x00 });
    }
    try mod.append(gpa, 7);
    try mod.append(gpa, @intCast(exp.items.len));
    try mod.appendSlice(gpa, exp.items);
    // Start section (id=8): func 0
    try mod.appendSlice(gpa, &.{ 8, 1, 0 });
    // Data section (id=11): 0 segments
    try mod.appendSlice(gpa, &.{ 11, 1, 0 });

    const keep_data = try rewriteWasmForSnapshotOpts(gpa, mod.items, false);
    defer gpa.free(keep_data);
    try std.testing.expect(std.mem.indexOf(u8, keep_data, "kw_resume") != null);
    try std.testing.expect(std.mem.indexOf(u8, keep_data, "kw_secondary_resume") != null);
    try std.testing.expect(std.mem.indexOf(u8, keep_data, "_start") == null);
    // Data section preserved when strip_data=false, stripped by stripDataSections
    try std.testing.expect(keep_data.len > 8);

    const no_data = try stripDataSections(gpa, keep_data);
    defer gpa.free(no_data);
    try std.testing.expect(no_data.len < keep_data.len);
}
