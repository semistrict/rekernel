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

// ---- Parallel Deterministic Cluster Mode Wire Protocol (CMB Lookahead) ----

pub const CLUSTER_MAGIC: u32 = 0x524B434C; // "RKCL"
pub const CLUSTER_VERSION: u32 = 1;
pub const CLUSTER_MAX_NODES: usize = 64;
pub const CLUSTER_MAX_PAYLOAD: usize = 16384;
pub const CLUSTER_MAX_BATCH_EVENTS: usize = 256;

pub const CLUSTER_SYNC_FLAG_BLOCKED: u32 = 1 << 0;
pub const CLUSTER_SYNC_FLAG_EXITING: u32 = 1 << 1;

pub const CLUSTER_RESP_FLAG_SHUTDOWN: u32 = 1 << 0;

pub const CLUSTER_EV_CONNECT: u8 = 1;
pub const CLUSTER_EV_CONN_ACK: u8 = 2;
pub const CLUSTER_EV_DATA: u8 = 3;
pub const CLUSTER_EV_FIN: u8 = 4;
pub const CLUSTER_EV_RST: u8 = 5;

pub const ClusterHello = extern struct {
    magic: u32 = CLUSTER_MAGIC,
    version: u32 = CLUSTER_VERSION,
    node_id: u32 = 0,
    num_nodes: u32 = 1,
    seed: u64 = 1,
    epoch_sec: u64 = 1_704_067_200,
    lookahead_ns: u64 = 1_000_000,
    fuel_quantum: u64 = 100_000,
    fuel_ns_per_unit: u64 = 10,
    schedule: u64 = 0,
    verify_hash: u32 = 0,
    _pad: u32 = 0,
};

pub const ClusterSyncReq = extern struct {
    vtime_ns: u64 = 0,
    want_vtime_ns: u64 = 0,
    flags: u32 = 0,
    exit_code: i32 = 0,
    num_tx: u32 = 0,
    _pad: u32 = 0,
};

pub const ClusterSyncResp = extern struct {
    horizon_ns: u64 = 0,
    jump_vtime_ns: u64 = 0,
    flags: u32 = 0,
    num_rx: u32 = 0,
};

pub const ClusterNetEvent = extern struct {
    emit_vtime_ns: u64 = 0,
    deliver_vtime_ns: u64 = 0,
    conn_id: u64 = 0,
    src_node: u32 = 0,
    dst_node: u32 = 0,
    src_seq: u64 = 0,
    src_port: u16 = 0,
    dst_port: u16 = 0,
    kind: u8 = 0,
    dir: u8 = 0, // 0 = client->server, 1 = server->client
    status: i16 = 0,
    payload_len: u32 = 0,
};

pub fn clusterNodeToIpv4(node_id: u32) [4]u8 {
    return .{ 10, 0, 0, @intCast((node_id % 250) + 1) };
}

pub fn clusterIpv4ToNode(addr: [4]u8, num_nodes: u32) ?u32 {
    if (addr[0] != 10 or addr[1] != 0 or addr[2] != 0) return null;
    if (addr[3] == 0) return null;
    const id: u32 = @as(u32, addr[3]) - 1;
    if (id >= num_nodes or id >= CLUSTER_MAX_NODES) return null;
    return id;
}

pub fn validateClusterHello(h: *const ClusterHello) bool {
    if (h.magic != CLUSTER_MAGIC or h.version != CLUSTER_VERSION) return false;
    if (h.num_nodes == 0 or h.num_nodes > CLUSTER_MAX_NODES) return false;
    if (h.node_id >= h.num_nodes) return false;
    if (h.lookahead_ns == 0) return false;
    return true;
}

pub fn validateClusterNetEvent(ev: *const ClusterNetEvent, num_nodes: u32) bool {
    if (ev.kind < CLUSTER_EV_CONNECT or ev.kind > CLUSTER_EV_RST) return false;
    if (ev.src_node >= num_nodes or ev.dst_node >= num_nodes) return false;
    if (ev.payload_len > CLUSTER_MAX_PAYLOAD) return false;
    if (ev.kind != CLUSTER_EV_DATA and ev.payload_len != 0) return false;
    return true;
}

pub fn clusterEventLessThan(a: *const ClusterNetEvent, b: *const ClusterNetEvent) bool {
    if (a.deliver_vtime_ns != b.deliver_vtime_ns) return a.deliver_vtime_ns < b.deliver_vtime_ns;
    if (a.src_node != b.src_node) return a.src_node < b.src_node;
    return a.src_seq < b.src_seq;
}
