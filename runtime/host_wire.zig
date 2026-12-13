// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Pure, zero-OS-dependency parsers and policy evaluators shared between
// runtime/rekernel_host.zig (inside every sealed native unikernel) and
// src/fuzz_tests.zig (coverage-guided Zig fuzzing & unit tests).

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

pub const HostDnsInfo = struct {
    guest_ips: [3][4]u8 = @splat(.{ 0, 0, 0, 0 }),
    num_guest_ips: usize = 0,
    has_loopback_map: bool = false,
    loopback_target: [4]u8 = .{ 127, 0, 0, 53 },
    cmdline_buf: [128]u8 = @splat(0),
    cmdline_len: usize = 0,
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

pub fn parseResolvConfText(text: []const u8) HostDnsInfo {
    var info: HostDnsInfo = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        if (info.num_guest_ips >= 3) break;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "nameserver")) continue;
        const after = std.mem.trim(u8, line["nameserver".len..], " \t\r");
        if (after.len == 0) continue;
        const tok_end = std.mem.indexOfAny(u8, after, " \t\r#") orelse after.len;
        const ip_str = after[0..tok_end];
        if (parseIpv4Bytes(ip_str)) |ip4| {
            if (ip4[0] == 127) {
                if (!info.has_loopback_map) {
                    info.has_loopback_map = true;
                    info.loopback_target = ip4;
                    info.guest_ips[info.num_guest_ips] = .{ 169, 254, 169, 53 };
                    info.num_guest_ips += 1;
                }
            } else if (ip4[0] != 0) {
                info.guest_ips[info.num_guest_ips] = ip4;
                info.num_guest_ips += 1;
            }
        }
    }
    if (info.num_guest_ips == 0) {
        info.guest_ips[0] = .{ 1, 1, 1, 1 };
        info.guest_ips[1] = .{ 8, 8, 8, 8 };
        info.num_guest_ips = 2;
    }
    var pos: usize = 0;
    const prefix = "kw.dns=";
    @memcpy(info.cmdline_buf[0..prefix.len], prefix);
    pos = prefix.len;
    for (0..info.num_guest_ips) |i| {
        if (i > 0 and pos < info.cmdline_buf.len) {
            info.cmdline_buf[pos] = ',';
            pos += 1;
        }
        const ip = info.guest_ips[i];
        const s = std.fmt.bufPrint(info.cmdline_buf[pos..], "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch "";
        pos += s.len;
    }
    info.cmdline_len = pos;
    return info;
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
