// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the host of an image reads that comes from elsewhere, and who it lets the guest connect to:
// functions that use nothing of the system, which src/fuzz_tests.zig tests with anything.

const std = @import("std");

pub const SnapHeader = struct {
    num_spans: u32,
    mem_bytes: u64,
    mono_ns: u64,
};

pub const EgressReq = extern struct {
    af: u8,
    sock_type: u8,
    nonblock: u8,
    pad0: u8 = 0,
    port_be: u16,
    pad1: u16 = 0,
    addr: [16]u8,
};

pub const EgressResp = extern struct {
    status: i32,
    pad: u32 = 0,
};

pub const EgressRule = struct {
    af: u8 = 0,
    prefix_len: u8 = 0,
    port_be: u16 = 0, // 0 = any port
    addr: [16]u8 = @splat(0),
};

pub const MAX_PORT_MAPPINGS: usize = 16;

pub const PortMapping = struct {
    host_port: u16 = 0,
    guest_port: u16 = 0,
};

pub fn parseRksnap01Header(blob: []const u8) ?SnapHeader {
    if (blob.len < 32) return null;
    if (!std.mem.eql(u8, blob[0..8], "RKSNAP01")) return null;
    const ver = std.mem.readInt(u32, blob[8..12], .little);
    if (ver != 1) return null;
    return .{
        .num_spans = std.mem.readInt(u32, blob[12..16], .little),
        .mem_bytes = std.mem.readInt(u64, blob[16..24], .little),
        .mono_ns = std.mem.readInt(u64, blob[24..32], .little),
    };
}

pub fn lz4DecompressSafe(src: []const u8, dst: []u8) bool {
    var ip: usize = 0;
    var op: usize = 0;
    while (ip < src.len) {
        const tok = src[ip];
        ip += 1;
        var lit_len: usize = tok >> 4;
        if (lit_len == 15) {
            while (true) {
                if (ip >= src.len) return false;
                const b = src[ip];
                ip += 1;
                const add = @addWithOverflow(lit_len, @as(usize, b));
                if (add[1] != 0) return false;
                lit_len = add[0];
                if (lit_len > src.len - ip or lit_len > dst.len - op) return false;
                if (b != 255) break;
            }
        }
        if (lit_len > src.len - ip or lit_len > dst.len - op) return false;
        if (lit_len > 0) {
            @memcpy(dst[op .. op + lit_len], src[ip .. ip + lit_len]);
            ip += lit_len;
            op += lit_len;
        }
        if (ip >= src.len) break;
        if (src.len - ip < 2) return false;
        const off: usize = @as(usize, src[ip]) | (@as(usize, src[ip + 1]) << 8);
        ip += 2;
        if (off == 0 or off > op) return false;
        var ml: usize = (tok & 0x0f) + 4;
        if ((tok & 0x0f) == 15) {
            while (true) {
                if (ip >= src.len) return false;
                const b = src[ip];
                ip += 1;
                const add = @addWithOverflow(ml, @as(usize, b));
                if (add[1] != 0) return false;
                ml = add[0];
                if (ml > dst.len - op) return false;
                if (b != 255) break;
            }
        }
        if (ml > dst.len - op) return false;
        if (off == 1) {
            const fill = dst[op - 1];
            if (fill == 0) {
                // Destination starts as fresh zeroed MAP_ANON pages: skip zero RLE without faulting!
                op += ml;
            } else {
                @memset(dst[op .. op + ml], fill);
                op += ml;
            }
        } else if (off >= ml) {
            @memcpy(dst[op .. op + ml], dst[op - off .. op - off + ml]);
            op += ml;
        } else {
            var k: usize = 0;
            while (k < ml) : (k += 1) {
                dst[op + k] = dst[op + k - off];
            }
            op += ml;
        }
    }
    return op == dst.len;
}

pub fn applyRksnap01ToBuf(blob: []const u8, mem: []u8) ?SnapHeader {
    const hdr = parseRksnap01Header(blob) orelse return null;
    if (hdr.mem_bytes > mem.len) return null;

    const tbl_mul = @mulWithOverflow(@as(usize, hdr.num_spans), @as(usize, 16));
    if (tbl_mul[1] != 0) return null;
    const tbl_bytes = tbl_mul[0];
    if (tbl_bytes > blob.len - 32) return null;

    var data_pos: usize = 32 + tbl_bytes;
    for (0..hdr.num_spans) |si| {
        const tp = 32 + si * 16;
        const off = std.mem.readInt(u64, blob[tp..][0..8], .little);
        const raw_len = std.mem.readInt(u32, blob[tp + 8 ..][0..4], .little);
        const comp_len = std.mem.readInt(u32, blob[tp + 12 ..][0..4], .little);
        if (off > hdr.mem_bytes or raw_len > hdr.mem_bytes - off) return null;
        const dst = mem[@intCast(off) .. @intCast(off + raw_len)];
        if (comp_len == 0) {
            if (raw_len > blob.len - data_pos) return null;
            @memcpy(dst, blob[data_pos .. data_pos + raw_len]);
            data_pos += raw_len;
        } else {
            if (comp_len > blob.len - data_pos) return null;
            if (!lz4DecompressSafe(blob[data_pos .. data_pos + comp_len], dst)) return null;
            data_pos += comp_len;
        }
    }
    return hdr;
}

pub fn parseIpv4Bytes(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    var idx: usize = 0;
    while (it.next()) |part| {
        if (idx >= 4 or part.len == 0 or part.len > 3) return null;
        const v = std.fmt.parseInt(u8, part, 10) catch return null;
        out[idx] = v;
        idx += 1;
    }
    if (idx != 4) return null;
    return out;
}

pub fn egressPrefixMatch(rule_addr: [16]u8, req_addr: [16]u8, prefix_len: u8) bool {
    const clamped: u8 = @min(prefix_len, 128);
    const full_bytes: usize = clamped / 8;
    const rem_bits: u3 = @intCast(clamped % 8);
    if (full_bytes > 0 and !std.mem.eql(u8, rule_addr[0..full_bytes], req_addr[0..full_bytes])) return false;
    if (rem_bits > 0 and full_bytes < 16) {
        const mask: u8 = @as(u8, 0xff) << @intCast(@as(u4, 8) - rem_bits);
        if ((rule_addr[full_bytes] & mask) != (req_addr[full_bytes] & mask)) return false;
    }
    return true;
}

/// Evaluate outbound egress allowlist.
/// - When `has_allowlist == false`, default-allow outbound policy applies.
/// - When `has_allowlist == true`, FAIL CLOSED: an empty resolved `rules` slice
///   (e.g. unresolvable hostname in `--allow-host`) MUST deny all requests.
pub fn egressAllowed(has_allowlist: bool, rules: []const EgressRule, req: *const EgressReq) bool {
    if (!has_allowlist) return true;
    for (rules) |r| {
        if (r.af != req.af) continue;
        if (r.port_be != 0 and r.port_be != req.port_be) continue;
        const max_p: u8 = if (r.af == 2) 32 else 128;
        if (egressPrefixMatch(r.addr, req.addr, @min(r.prefix_len, max_p))) return true;
    }
    return false;
}

pub fn parsePortSpec(spec: []const u8) ?PortMapping {
    var trimmed = std.mem.trim(u8, spec, " \t\r\n");
    if (std.mem.endsWith(u8, trimmed, "/tcp")) {
        trimmed = trimmed[0 .. trimmed.len - 4];
    }
    if (trimmed.len == 0) return null;
    if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon| {
        const h = std.fmt.parseInt(u16, trimmed[0..colon], 10) catch return null;
        const g = std.fmt.parseInt(u16, trimmed[colon + 1 ..], 10) catch return null;
        if (h == 0 or g == 0) return null;
        return .{ .host_port = h, .guest_port = g };
    }
    const p = std.fmt.parseInt(u16, trimmed, 10) catch return null;
    if (p == 0) return null;
    return .{ .host_port = p, .guest_port = p };
}

pub fn addOrUpdatePort(ports: *[MAX_PORT_MAPPINGS]PortMapping, count: *usize, m: PortMapping) void {
    for (0..count.*) |k| {
        if (ports[k].guest_port == m.guest_port) {
            ports[k].host_port = m.host_port;
            return;
        }
    }
    if (count.* < MAX_PORT_MAPPINGS) {
        ports[count.*] = m;
        count.* += 1;
    }
}

pub fn parseEmbeddedPorts(s: []const u8, ports: *[MAX_PORT_MAPPINGS]PortMapping, count: *usize) void {
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |tok| {
        if (parsePortSpec(tok)) |m| addOrUpdatePort(ports, count, m);
    }
}

/// Validate a framed virtio-vsock packet before delivering it into the guest
/// kernel's kwvsock driver (prevents hdr.len != payload_len / invalid type/op
/// from triggering guest virtio_transport BUG_ON).
pub fn validateVsockFrame(pkt: []const u8) bool {
    if (pkt.len < 44 or pkt.len > 512 * 1024) return false;
    const claimed_len = std.mem.readInt(u32, pkt[24..28], .little);
    if (claimed_len != pkt.len - 44) return false;
    const vtype = std.mem.readInt(u16, pkt[28..30], .little);
    if (vtype != 1) return false; // VIRTIO_VSOCK_TYPE_STREAM
    const op = std.mem.readInt(u16, pkt[30..32], .little);
    if (op < 1 or op > 7) return false; // REQUEST..CREDIT_REQUEST
    return true;
}

// ---- Programs that were compiled with the image ----
//
// A file of the guest that stands for one is a Wasm module with nothing in it but two custom sections:
// "dylink.0", which every program starts with and the kernel looks for, and the name that the host knows it by.

const program_file_header = "\x00asm\x01\x00\x00\x00";
const program_file_section = "rekernel.program";

/// The file for the program `name`, whose data takes `mem_size` bytes, in `buf`.
pub fn writeProgramFile(buf: []u8, name: []const u8, mem_size: u64, mem_align: u64) error{NoSpaceLeft}![]const u8 {
    var info_buf: [32]u8 = undefined;
    var info: std.Io.Writer = .fixed(&info_buf);
    info.writeUleb128(mem_size) catch return error.NoSpaceLeft;
    info.writeUleb128(std.math.log2_int(u64, @max(mem_align, 1))) catch return error.NoSpaceLeft;
    info.writeAll("\x00\x00") catch return error.NoSpaceLeft; // no table
    var out: std.Io.Writer = .fixed(buf);
    writeProgramFileTo(&out, name, info.buffered()) catch return error.NoSpaceLeft;
    return out.buffered();
}

fn writeProgramFileTo(out: *std.Io.Writer, name: []const u8, info: []const u8) std.Io.Writer.Error!void {
    try out.writeAll(program_file_header);
    // WASM_DYLINK_MEM_INFO
    const dylink = "\x08dylink.0\x01";
    try out.writeByte(0);
    try out.writeUleb128(dylink.len + 1 + info.len);
    try out.writeAll(dylink);
    try out.writeUleb128(info.len);
    try out.writeAll(info);
    try out.writeByte(0);
    try out.writeUleb128(1 + program_file_section.len + name.len);
    try out.writeUleb128(program_file_section.len);
    try out.writeAll(program_file_section);
    try out.writeAll(name);
}

/// The name in such a file. Null if it is something else.
pub fn programFileName(file: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, file, program_file_header)) return null;
    var in: std.Io.Reader = .fixed(file[program_file_header.len..]);
    var name: ?[]const u8 = null;
    while (in.bufferedLen() != 0) {
        const id = in.takeByte() catch return null;
        const len = in.takeLeb128(u32) catch return null;
        const section = in.take(len) catch return null;
        if (id != 0) return null;
        const prefix = std.fmt.comptimePrint("{c}{s}", .{ program_file_section.len, program_file_section });
        if (std.mem.startsWith(u8, section, prefix)) name = section[prefix.len..];
    }
    return name;
}

test "a program's file has its name" {
    var buf: [128]u8 = undefined;
    const file = try writeProgramFile(&buf, "clang", 5 << 20, 64);
    try std.testing.expectEqualStrings("clang", programFileName(file).?);
    try std.testing.expectEqualStrings("\x00asm\x01\x00\x00\x00\x00\x12\x08dylink.0\x01\x07\x80\x80\xc0\x02\x06\x00\x00", file[0..28]);
    for (0..file.len) |len| {
        const name = programFileName(file[0..len]) orelse continue;
        try std.testing.expect(name.len < 5);
    }
    try std.testing.expectError(error.NoSpaceLeft, writeProgramFile(buf[0..40], "clang", 0, 1));
    // A program that is there itself.
    try std.testing.expectEqual(null, programFileName(program_file_header ++ "\x00\x0a\x08dylink.0\x00\x01\x04\x01\x60\x00\x00"));
}
