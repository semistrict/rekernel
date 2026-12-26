// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Pre-sandbox pure-Zig Ethernet / ARP / DHCP / ICMP / DNS / TCP / UDP user-mode
// network broker (`kwnet`) for `rekernel`.
//
// Security model:
//   - Runs in a dedicated pre-sandbox child process spawned BEFORE macOS Seatbelt
//     or Linux seccomp-bpf is applied to the guest VM.
//   - The sandboxed guest VM exchanges ONLY raw Ethernet frames over a pre-opened
//     AF_UNIX SOCK_STREAM socketpair (`[u32_le len][frame]`) — zero direct host
//     sockets, zero DNS syscalls, and zero Seatbelt/seccomp relaxation in the VM.
//   - Enforces the exact same `--allow-host` egress policy (`host_wire.egressAllowed`)
//     on DNS queries, TCP connections, and UDP flows.
//   - A guest whose TCP connections are sockets of the host (`host_tcp.zig`) asks for them over another
//     socketpair: the broker connects, by the same policy, and passes the socket.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const fd_passing = @import("fd_passing.zig");
const host_tcp = @import("host_tcp.zig");
pub const wire = @import("host_wire.zig");

const is_macos = builtin.os.tag == .macos;
const is_linux = builtin.os.tag == .linux;

pub const GUEST_MAC = [6]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
pub const HOST_MAC = [6]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x02 };
pub const GUEST_IP = [4]u8{ 10, 0, 2, 15 };
pub const GW_IP = [4]u8{ 10, 0, 2, 2 };
pub const DNS_IP = [4]u8{ 10, 0, 2, 3 };
pub const NET_MASK = [4]u8{ 255, 255, 255, 0 };

pub fn addressText(comptime ip: [4]u8) []const u8 {
    return std.fmt.comptimePrint("{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] });
}

pub const MAX_FRAME_LEN: usize = 65600;
const TCP_MSS: usize = 1460;
const MAX_TCP_CONNS: usize = 128;
const MAX_UDP_FLOWS: usize = 32;
const TCP_UNACKED_CAP: usize = 65536;
const TCP_TX_CAP: usize = 65536;
const LOCAL_WSCALE: u4 = 2; // Advertise window * 4 (up to 256 KiB)

const ETH_TYPE_IPV4: u16 = 0x0800;
const ETH_TYPE_ARP: u16 = 0x0806;

const IP_PROTO_ICMP: u8 = 1;
const IP_PROTO_TCP: u8 = 6;
const IP_PROTO_UDP: u8 = 17;

const TCP_FIN: u8 = 0x01;
const TCP_SYN: u8 = 0x02;
const TCP_RST: u8 = 0x04;
const TCP_PSH: u8 = 0x08;
const TCP_ACK: u8 = 0x10;

extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn free(ptr: ?*anyopaque) void;

const SockAddrIn = extern struct {
    len_or_family: u16, // macOS: (len: u8, family: u8); Linux: family: u16
    port: u16,
    addr: [4]u8,
    zero: [8]u8 = @splat(0),
};

fn makeSockAddrIn(ip: [4]u8, port: u16) SockAddrIn {
    const lf: u16 = if (is_macos)
        (@as(u16, @intCast(c.AF.INET)) << 8) | @as(u16, @sizeOf(SockAddrIn))
    else
        @intCast(c.AF.INET);
    return .{
        .len_or_family = lf,
        .port = std.mem.nativeToBig(u16, port),
        .addr = ip,
    };
}

fn ipToU32(ip: [4]u8) u32 {
    return std.mem.readInt(u32, &ip, .big);
}

fn u32ToIp(v: u32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, v, .big);
    return out;
}

pub fn checksumAdd(sum_in: u32, data: []const u8) u32 {
    var sum: u32 = sum_in;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) {
        sum += (@as(u32, data[i]) << 8) | @as(u32, data[i + 1]);
    }
    if (i < data.len) {
        sum += @as(u32, data[i]) << 8;
    }
    return sum;
}

pub fn checksumFinish(sum_in: u32) u16 {
    var sum = sum_in;
    while ((sum >> 16) != 0) {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    return @truncate(~sum);
}

pub fn ipv4Checksum(hdr: []const u8) u16 {
    return checksumFinish(checksumAdd(0, hdr));
}

pub fn transportChecksum(src_ip: [4]u8, dst_ip: [4]u8, proto: u8, payload: []const u8) u16 {
    if (payload.len > 65535) return 0;
    var pseudo: [12]u8 = undefined;
    @memcpy(pseudo[0..4], &src_ip);
    @memcpy(pseudo[4..8], &dst_ip);
    pseudo[8] = 0;
    pseudo[9] = proto;
    std.mem.writeInt(u16, pseudo[10..12], @intCast(payload.len), .big);
    var sum = checksumAdd(0, &pseudo);
    sum = checksumAdd(sum, payload);
    return checksumFinish(sum);
}

fn monotonicMs() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(@divTrunc(ts.nsec, 1_000_000)));
}

fn setNonBlockCloexec(fd: c_int) void {
    const fl = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (fl >= 0) {
        const nb: c_int = if (is_macos) 0x0004 else 0o4000;
        _ = c.fcntl(fd, c.F.SETFL, fl | nb);
    }
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}

fn writeAllFd(fd: c_int, buf: []const u8) bool {
    var off: usize = 0;
    while (off < buf.len) {
        const n = c.write(fd, buf.ptr + off, buf.len - off);
        if (n < 0) {
            const e = c._errno().*;
            if (e == @backingInt(c.E.INTR)) continue;
            if (e == @backingInt(c.E.AGAIN)) {
                var pfd = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.OUT, .revents = 0 }};
                _ = c.poll(&pfd, 1, 100);
                continue;
            }
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn readExactFd(fd: c_int, buf: []u8) bool {
    var off: usize = 0;
    while (off < buf.len) {
        const n = c.read(fd, buf.ptr + off, buf.len - off);
        if (n < 0) {
            const e = c._errno().*;
            if (e == @backingInt(c.E.INTR)) continue;
            if (e == @backingInt(c.E.AGAIN)) {
                var pfd = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
                const pr = c.poll(&pfd, 1, 1000);
                if (pr <= 0) return false;
                continue;
            }
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn sendFrame(vm_fd: c_int, frame: []const u8) void {
    if (frame.len < 14 or frame.len > MAX_FRAME_LEN) return;
    var hdr: [4]u8 = undefined;
    std.mem.writeInt(u32, &hdr, @intCast(frame.len), .little);
    if (!writeAllFd(vm_fd, &hdr)) return;
    _ = writeAllFd(vm_fd, frame);
}

// ---- Policy ----

pub const PolicyCtx = struct {
    has_allowlist: bool = false,
    rules: [256]wire.EgressRule = @splat(.{}),
    num_rules: usize = 0,
    allow_domains: [32][256]u8 = @splat(@splat(0)),
    allow_domain_lens: [32]u16 = @splat(0),
    allow_domain_ports_be: [32]u16 = @splat(0),
    num_domains: usize = 0,

    fn addRule(self: *PolicyCtx, r: wire.EgressRule) void {
        for (self.rules[0..self.num_rules]) |existing| {
            if (existing.af == r.af and existing.prefix_len == r.prefix_len and
                existing.port_be == r.port_be and std.mem.eql(u8, &existing.addr, &r.addr))
            {
                return;
            }
        }
        if (self.num_rules < self.rules.len) {
            self.rules[self.num_rules] = r;
            self.num_rules += 1;
        }
    }

    fn stripTrailingDot(name: []const u8) []const u8 {
        return if (name.len > 0 and name[name.len - 1] == '.') name[0 .. name.len - 1] else name;
    }

    fn parseSpec(raw: []const u8) ?struct { host: []const u8, prefix: ?u8, port: ?u16 } {
        var s = raw;
        if (s.len == 0) return null;
        var port: ?u16 = null;
        if (std.mem.lastIndexOfScalar(u8, s, ':')) |colon| {
            port = std.fmt.parseInt(u16, s[colon + 1 ..], 10) catch return null;
            s = s[0..colon];
        }
        var prefix: ?u8 = null;
        if (std.mem.indexOfScalar(u8, s, '/')) |slash| {
            prefix = std.fmt.parseInt(u8, s[slash + 1 ..], 10) catch return null;
            s = s[0..slash];
        }
        if (s.len == 0) return null;
        return .{ .host = s, .prefix = prefix, .port = port };
    }

    pub fn initWithResolve(allow_specs: []const [*:0]const u8, resolve_dns: bool) PolicyCtx {
        var self: PolicyCtx = .{};
        if (allow_specs.len == 0) return self;
        self.has_allowlist = true;
        for (allow_specs) |sp_z| {
            const sp = std.mem.span(sp_z);
            const parsed = parseSpec(sp) orelse continue;
            const port_be: u16 = if (parsed.port) |p| std.mem.nativeToBig(u16, p) else 0;
            if (wire.parseIpv4Bytes(parsed.host)) |ip4| {
                var addr: [16]u8 = @splat(0);
                @memcpy(addr[0..4], &ip4);
                self.addRule(.{ .af = 2, .prefix_len = @min(parsed.prefix orelse 32, 32), .port_be = port_be, .addr = addr });
                continue;
            }
            const host_clean = stripTrailingDot(parsed.host);
            if (host_clean.len > 0 and host_clean.len < 255 and self.num_domains < self.allow_domains.len) {
                @memcpy(self.allow_domains[self.num_domains][0..host_clean.len], host_clean);
                self.allow_domains[self.num_domains][host_clean.len] = 0;
                self.allow_domain_lens[self.num_domains] = @intCast(host_clean.len);
                self.allow_domain_ports_be[self.num_domains] = port_be;
                self.num_domains += 1;
            }
            if (!resolve_dns) continue;
            var hbuf: [256]u8 = @splat(0);
            if (host_clean.len < hbuf.len) {
                @memcpy(hbuf[0..host_clean.len], host_clean);
                var hints: c.addrinfo = std.mem.zeroes(c.addrinfo);
                hints.family = c.AF.INET;
                hints.socktype = c.SOCK.STREAM;
                var res_opt: ?*c.addrinfo = null;
                const gai = c.getaddrinfo(@ptrCast(&hbuf), null, &hints, &res_opt);
                if (gai == @as(@TypeOf(gai), @fromBackingInt(@intCast(0)))) {
                    defer if (res_opt) |r| c.freeaddrinfo(r);
                    var cur = res_opt;
                    while (cur) |ai| : (cur = ai.next) {
                        if (ai.addr) |sa| {
                            const sin: *const SockAddrIn = @ptrCast(@alignCast(sa));
                            var addr: [16]u8 = @splat(0);
                            @memcpy(addr[0..4], &sin.addr);
                            self.addRule(.{ .af = 2, .prefix_len = @min(parsed.prefix orelse 32, 32), .port_be = port_be, .addr = addr });
                        }
                    }
                }
            }
        }
        return self;
    }

    pub fn init(allow_specs: []const [*:0]const u8) PolicyCtx {
        return initWithResolve(allow_specs, true);
    }

    pub fn recordDns(self: *PolicyCtx, ip: [4]u8, domain: []const u8) void {
        if (!self.has_allowlist) return;
        const clean = stripTrailingDot(domain);
        for (0..self.num_domains) |i| {
            const pat = self.allow_domains[i][0..self.allow_domain_lens[i]];
            if (std.ascii.eqlIgnoreCase(clean, pat)) {
                var addr: [16]u8 = @splat(0);
                @memcpy(addr[0..4], &ip);
                self.addRule(.{
                    .af = 2,
                    .prefix_len = 32,
                    .port_be = self.allow_domain_ports_be[i],
                    .addr = addr,
                });
            }
        }
    }

    pub fn isDomainAllowed(self: *const PolicyCtx, domain: []const u8) bool {
        if (!self.has_allowlist) return true;
        const clean = stripTrailingDot(domain);
        for (0..self.num_domains) |i| {
            const pat = self.allow_domains[i][0..self.allow_domain_lens[i]];
            if (std.ascii.eqlIgnoreCase(clean, pat)) return true;
        }
        return false;
    }

    /// What the guest calls `ip` is this for the host, if the guest may use `port` there. The gateway is the host
    /// itself, its loopback interface, and only for who names it: `--allow-host 10.0.2.2:PORT`.
    pub fn destination(self: *const PolicyCtx, ip: [4]u8, port: u16) ?[4]u8 {
        if (std.mem.eql(u8, &ip, &GW_IP)) return if (self.names(ip, port)) .{ 127, 0, 0, 1 } else null;
        // The rest of the virtual network, and what is the host's own by another name.
        if (ip[0] == 10 and ip[1] == 0 and ip[2] == 2) return null;
        if (ip[0] == 127 or ip[0] == 0) return null;
        const wanted = request(ip, port);
        return if (wire.egressAllowed(self.has_allowlist, self.rules[0..self.num_rules], &wanted)) ip else null;
    }

    /// Whether a rule is for this address alone.
    fn names(self: *const PolicyCtx, ip: [4]u8, port: u16) bool {
        const wanted = request(ip, port);
        for (self.rules[0..self.num_rules]) |*rule| {
            if (rule.prefix_len == 32 and wire.egressAllowed(true, rule[0..1], &wanted)) return true;
        }
        return false;
    }

    fn request(ip: [4]u8, port: u16) wire.EgressReq {
        return .{ .af = 2, .sock_type = 1, .nonblock = 1, .port_be = std.mem.nativeToBig(u16, port), .addr = ip ++ @as([12]u8, @splat(0)) };
    }
};

// ---- ARP / ICMP / DHCP / DNS packet builders ----

fn handleArp(vm_fd: c_int, frame: []const u8) void {
    if (frame.len < 42) return;
    const htype = std.mem.readInt(u16, frame[14..16], .big);
    const ptype = std.mem.readInt(u16, frame[16..18], .big);
    const oper = std.mem.readInt(u16, frame[20..22], .big);
    if (htype != 1 or ptype != ETH_TYPE_IPV4 or oper != 1) return;

    const target_ip = frame[38..42];
    if (!std.mem.eql(u8, target_ip, &GW_IP) and !std.mem.eql(u8, target_ip, &DNS_IP)) return;

    var reply: [42]u8 = @splat(0);
    @memcpy(reply[0..6], frame[6..12]); // dst = requester MAC
    @memcpy(reply[6..12], &HOST_MAC);
    std.mem.writeInt(u16, reply[12..14], ETH_TYPE_ARP, .big);
    std.mem.writeInt(u16, reply[14..16], 1, .big);
    std.mem.writeInt(u16, reply[16..18], ETH_TYPE_IPV4, .big);
    reply[18] = 6;
    reply[19] = 4;
    std.mem.writeInt(u16, reply[20..22], 2, .big); // reply
    @memcpy(reply[22..28], &HOST_MAC);
    @memcpy(reply[28..32], target_ip);
    @memcpy(reply[32..38], frame[22..28]);
    @memcpy(reply[38..42], frame[28..32]);
    sendFrame(vm_fd, &reply);
}

var g_ip_id: u16 = 1;

fn buildIpv4EthHeader(
    buf: []u8,
    dst_mac: [6]u8,
    src_ip: [4]u8,
    dst_ip: [4]u8,
    proto: u8,
    payload_len: usize,
) void {
    @memcpy(buf[0..6], &dst_mac);
    @memcpy(buf[6..12], &HOST_MAC);
    std.mem.writeInt(u16, buf[12..14], ETH_TYPE_IPV4, .big);

    const ip = buf[14..34];
    ip[0] = 0x45; // v4, ihl=5
    ip[1] = 0;
    std.mem.writeInt(u16, ip[2..4], @intCast(20 + payload_len), .big);
    g_ip_id +%= 1;
    std.mem.writeInt(u16, ip[4..6], g_ip_id, .big);
    std.mem.writeInt(u16, ip[6..8], 0x4000, .big); // DF
    ip[8] = 64; // TTL
    ip[9] = proto;
    ip[10] = 0;
    ip[11] = 0;
    @memcpy(ip[12..16], &src_ip);
    @memcpy(ip[16..20], &dst_ip);
    const csum = ipv4Checksum(ip);
    std.mem.writeInt(u16, ip[10..12], csum, .big);
}

fn sendUdpFrame(
    vm_fd: c_int,
    dst_mac: [6]u8,
    src_ip: [4]u8,
    dst_ip: [4]u8,
    src_port: u16,
    dst_port: u16,
    payload: []const u8,
) void {
    if (payload.len > 1472) return;
    var buf: [1518]u8 = undefined;
    const udp_len = 8 + payload.len;
    buildIpv4EthHeader(&buf, dst_mac, src_ip, dst_ip, IP_PROTO_UDP, udp_len);
    const udp = buf[34 .. 34 + udp_len];
    std.mem.writeInt(u16, udp[0..2], src_port, .big);
    std.mem.writeInt(u16, udp[2..4], dst_port, .big);
    std.mem.writeInt(u16, udp[4..6], @intCast(udp_len), .big);
    udp[6] = 0;
    udp[7] = 0;
    @memcpy(udp[8..], payload);
    var csum = transportChecksum(src_ip, dst_ip, IP_PROTO_UDP, udp);
    if (csum == 0) csum = 0xffff;
    std.mem.writeInt(u16, udp[6..8], csum, .big);
    sendFrame(vm_fd, buf[0 .. 34 + udp_len]);
}

fn handleIcmp(vm_fd: c_int, src_mac: [6]u8, src_ip: [4]u8, dst_ip: [4]u8, payload: []const u8) void {
    if (payload.len < 8 or payload.len > 1480) return;
    if (payload[0] != 8) return; // Echo Request only
    if (!std.mem.eql(u8, &dst_ip, &GW_IP) and !std.mem.eql(u8, &dst_ip, &DNS_IP)) return;
    var buf: [1518]u8 = undefined;
    buildIpv4EthHeader(&buf, src_mac, dst_ip, src_ip, IP_PROTO_ICMP, payload.len);
    const icmp = buf[34 .. 34 + payload.len];
    @memcpy(icmp, payload);
    icmp[0] = 0; // Echo Reply
    icmp[2] = 0;
    icmp[3] = 0;
    std.mem.writeInt(u16, icmp[2..4], ipv4Checksum(icmp), .big);
    sendFrame(vm_fd, buf[0 .. 34 + payload.len]);
}

fn handleDhcp(vm_fd: c_int, src_mac: [6]u8, payload: []const u8) void {
    if (payload.len < 240) return;
    if (payload[0] != 1) return; // BOOTREQUEST
    if (payload[236] != 99 or payload[237] != 130 or payload[238] != 83 or payload[239] != 99) return;

    var msg_type: u8 = 0;
    var i: usize = 240;
    while (i < payload.len) {
        const opt = payload[i];
        if (opt == 255) break;
        if (opt == 0) {
            i += 1;
            continue;
        }
        if (i + 1 >= payload.len) break;
        const olen = payload[i + 1];
        if (i + 2 + olen > payload.len) break;
        if (opt == 53 and olen >= 1) msg_type = payload[i + 2];
        i += 2 + olen;
    }

    const reply_type: u8 = switch (msg_type) {
        1 => 2, // DISCOVER -> OFFER
        3 => 5, // REQUEST -> ACK
        else => return,
    };

    var resp: [300]u8 = @splat(0);
    resp[0] = 2; // BOOTREPLY
    resp[1] = 1; // Ethernet
    resp[2] = 6; // MAC len
    @memcpy(resp[4..8], payload[4..8]); // xid
    @memcpy(resp[10..12], payload[10..12]); // flags
    @memcpy(resp[16..20], &GUEST_IP); // yiaddr
    @memcpy(resp[20..24], &GW_IP); // siaddr
    @memcpy(resp[28..44], payload[28..44]); // chaddr
    // Magic cookie
    resp[236] = 99;
    resp[237] = 130;
    resp[238] = 83;
    resp[239] = 99;

    var pos: usize = 240;
    // Option 53: DHCP Message Type
    resp[pos] = 53;
    resp[pos + 1] = 1;
    resp[pos + 2] = reply_type;
    pos += 3;
    // Option 54: Server Identifier
    resp[pos] = 54;
    resp[pos + 1] = 4;
    @memcpy(resp[pos + 2 .. pos + 6], &GW_IP);
    pos += 6;
    // Option 51: Lease Time (86400s)
    resp[pos] = 51;
    resp[pos + 1] = 4;
    std.mem.writeInt(u32, resp[pos + 2 ..][0..4], 86400, .big);
    pos += 6;
    // Option 1: Subnet Mask
    resp[pos] = 1;
    resp[pos + 1] = 4;
    @memcpy(resp[pos + 2 .. pos + 6], &NET_MASK);
    pos += 6;
    // Option 3: Router
    resp[pos] = 3;
    resp[pos + 1] = 4;
    @memcpy(resp[pos + 2 .. pos + 6], &GW_IP);
    pos += 6;
    // Option 6: DNS Server
    resp[pos] = 6;
    resp[pos + 1] = 4;
    @memcpy(resp[pos + 2 .. pos + 6], &DNS_IP);
    pos += 6;
    // End
    resp[pos] = 255;
    pos += 1;

    const bcast = (std.mem.readInt(u16, payload[10..12], .big) & 0x8000) != 0;
    const dst_mac: [6]u8 = if (bcast) .{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff } else src_mac;
    const dst_ip: [4]u8 = if (bcast) .{ 255, 255, 255, 255 } else GUEST_IP;
    sendUdpFrame(vm_fd, dst_mac, GW_IP, dst_ip, 67, 68, resp[0..pos]);
}

pub fn parseDnsQname(pkt: []const u8, start_pos: usize, out: *[256]u8) ?struct { len: usize, next: usize } {
    var pos = start_pos;
    var olen: usize = 0;
    var jumps: usize = 0;
    var end_pos: ?usize = null;
    while (pos < pkt.len) {
        const b = pkt[pos];
        if (b == 0) {
            if (end_pos == null) end_pos = pos + 1;
            out[olen] = 0;
            return .{ .len = olen, .next = end_pos.? };
        }
        if ((b & 0xc0) == 0xc0) {
            if (pos + 1 >= pkt.len or jumps >= 8) return null;
            if (end_pos == null) end_pos = pos + 2;
            const ptr = (@as(usize, b & 0x3f) << 8) | pkt[pos + 1];
            if (ptr >= pkt.len) return null;
            pos = ptr;
            jumps += 1;
            continue;
        }
        if ((b & 0xc0) != 0) return null;
        const llen: usize = b;
        pos += 1;
        if (pos + llen > pkt.len) return null;
        if (olen > 0) {
            if (olen >= out.len - 1) return null;
            out[olen] = '.';
            olen += 1;
        }
        if (olen + llen >= out.len) return null;
        @memcpy(out[olen .. olen + llen], pkt[pos .. pos + llen]);
        olen += llen;
        pos += llen;
    }
    return null;
}

/// A question of the guest's, which can take the host long to answer: that is for a thread, so that nothing else waits.
const DnsQuery = struct {
    mac: [6]u8,
    ip: [4]u8,
    port: u16,
    /// The question, as the answer repeats it.
    packet: [512]u8 = undefined,
    packet_len: usize = 0,
    name: [256]u8 = @splat(0),
    name_len: usize = 0,
    wants_address: bool = false,
    addresses: [4][4]u8 = undefined,
    num_addresses: usize = 0,
    done: c_int = -1,

    const Code = enum(u8) { ok = 0, server_failed = 2, no_such_name = 3, refused = 5 };

    fn parse(self: *DnsQuery, payload: []const u8) bool {
        if (payload.len < 12 or std.mem.readInt(u16, payload[4..6], .big) == 0) return false;
        const parsed = parseDnsQname(payload, 12, &self.name) orelse return false;
        const end = parsed.next + 4;
        if (end > payload.len or end > self.packet.len) return false;
        const qtype = std.mem.readInt(u16, payload[parsed.next..][0..2], .big);
        const qclass = std.mem.readInt(u16, payload[parsed.next + 2 ..][0..2], .big);
        self.name_len = parsed.len;
        self.wants_address = qtype == 1 and qclass == 1 and parsed.len > 0;
        @memcpy(self.packet[0..end], payload[0..end]);
        self.packet_len = end;
        return true;
    }

    /// The thread: `done` gets a pointer to the query, which has the addresses.
    fn lookUp(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
        const self: *DnsQuery = @ptrCast(@alignCast(arg.?));
        var hints: c.addrinfo = std.mem.zeroes(c.addrinfo);
        hints.family = c.AF.INET;
        hints.socktype = c.SOCK.STREAM;
        var first: ?*c.addrinfo = null;
        if (c.getaddrinfo(@ptrCast(&self.name), null, &hints, &first) == @as(c.EAI, @fromBackingInt(@intCast(0)))) {
            defer if (first) |it| c.freeaddrinfo(it);
            var next = first;
            while (next) |it| : (next = it.next) {
                if (self.num_addresses == self.addresses.len) break;
                const address: *const SockAddrIn = @ptrCast(@alignCast(it.addr orelse continue));
                self.addresses[self.num_addresses] = address.addr;
                self.num_addresses += 1;
            }
        }
        const pointer = @intFromPtr(self);
        _ = writeAllFd(self.done, std.mem.asBytes(&pointer));
        return null;
    }

    fn answer(self: *const DnsQuery, vm_fd: c_int, code: Code) void {
        var resp: [self.packet.len + 4 * 16]u8 = undefined;
        @memcpy(resp[0..self.packet_len], self.packet[0..self.packet_len]);
        resp[2] = 0x80 | (resp[2] & 0x01); // QR=1, RD as asked
        resp[3] = 0x80 | @backingInt(code); // RA=1
        // One question, the answers, and nothing else.
        for ([_]usize{ 1, self.num_addresses, 0, 0 }, 0..) |count, i| std.mem.writeInt(u16, resp[4 + 2 * i ..][0..2], @intCast(count), .big);
        var pos = self.packet_len;
        for (self.addresses[0..self.num_addresses]) |address| {
            const record = resp[pos..][0..16];
            std.mem.writeInt(u16, record[0..2], 0xc00c, .big); // the name in the question
            std.mem.writeInt(u16, record[2..4], 1, .big); // A
            std.mem.writeInt(u16, record[4..6], 1, .big); // IN
            std.mem.writeInt(u32, record[6..10], 60, .big); // TTL=60s
            std.mem.writeInt(u16, record[10..12], 4, .big); // RDLENGTH=4
            record[12..16].* = address;
            pos += record.len;
        }
        sendUdpFrame(vm_fd, self.mac, DNS_IP, self.ip, 53, self.port, resp[0..pos]);
    }
};

/// The questions that threads look for answers to.
const Dns = struct {
    /// Where those say that they are done.
    pipe: [2]c_int,
    waiting: usize = 0,

    const max_waiting = 64;

    fn init() Dns {
        var self: Dns = .{ .pipe = undefined };
        if (c.pipe(&self.pipe) != 0) c._exit(1);
        return self;
    }

    fn ask(self: *Dns, vm_fd: c_int, policy: *const PolicyCtx, src_mac: [6]u8, src_ip: [4]u8, src_port: u16, payload: []const u8) void {
        var query: DnsQuery = .{ .mac = src_mac, .ip = src_ip, .port = src_port, .done = self.pipe[1] };
        if (!query.parse(payload)) return;
        if (!policy.isDomainAllowed(query.name[0..query.name_len])) return query.answer(vm_fd, .refused);
        // For AAAA and others: there is none.
        if (!query.wants_address) return query.answer(vm_fd, .ok);
        // The guest asks again.
        if (self.waiting == max_waiting) return;
        const heap = std.heap.c_allocator.create(DnsQuery) catch return;
        heap.* = query;
        var thread: c.pthread_t = undefined;
        if (c.pthread_create(&thread, null, DnsQuery.lookUp, heap) != .SUCCESS) {
            std.heap.c_allocator.destroy(heap);
            return query.answer(vm_fd, .server_failed);
        }
        _ = c.pthread_detach(thread);
        self.waiting += 1;
    }

    fn finish(self: *Dns, vm_fd: c_int, policy: *PolicyCtx) void {
        var pointer: usize = undefined;
        if (!readExactFd(self.pipe[0], std.mem.asBytes(&pointer))) return;
        const query: *DnsQuery = @ptrFromInt(pointer);
        defer std.heap.c_allocator.destroy(query);
        self.waiting -= 1;
        for (query.addresses[0..query.num_addresses]) |address| policy.recordDns(address, query.name[0..query.name_len]);
        query.answer(vm_fd, if (query.num_addresses > 0) .ok else .no_such_name);
    }
};

/// A connection for a guest whose sockets are the host's.
fn handleConnect(guest: *fd_passing.Giver, policy: *const PolicyCtx) error{Closed}!void {
    const request = try guest.receive(host_tcp.Request, .now) orelse return;
    var err: c.E = .SUCCESS;
    const socket: ?c_int = connectTcp(policy, request.address, request.port) catch |why| no_socket: {
        err = switch (why) {
            error.NotAllowed => .CONNREFUSED,
            error.Failed => @fromBackingInt(@intCast(c._errno().*)),
        };
        break :no_socket null;
    };
    try guest.give(host_tcp.Answer{ .handle = request.handle, .@"error" = @backingInt(err) }, socket);
}

/// A socket that is connected, or will be.
fn connectTcp(policy: *const PolicyCtx, ip: [4]u8, port: u16) error{ NotAllowed, Failed }!c_int {
    const destination = policy.destination(ip, port) orelse return error.NotAllowed;
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.Failed;
    setNonBlockCloexec(fd);
    const address = makeSockAddrIn(destination, port);
    if (c.connect(fd, @ptrCast(&address), @sizeOf(SockAddrIn)) == 0) return fd;
    const err = c._errno().*;
    if (err == @backingInt(c.E.INPROGRESS)) return fd;
    _ = c.close(fd);
    c._errno().* = err;
    return error.Failed;
}

// ---- TCP NAT engine ----

const TcpState = enum(u8) {
    closed = 0,
    connecting = 1,
    established = 2,
    fin_sent = 3,
};

const TcpConn = struct {
    state: TcpState = .closed,
    host_fd: c_int = -1,
    gen: u64 = 0,
    guest_mac: [6]u8 = GUEST_MAC,
    guest_ip: [4]u8 = GUEST_IP,
    guest_port: u16 = 0,
    remote_ip: [4]u8 = @splat(0),
    remote_port: u16 = 0,
    snd_una: u32 = 0,
    snd_nxt: u32 = 0,
    rcv_nxt: u32 = 0,
    peer_wnd: u32 = 65535,
    peer_wscale: u4 = 0,
    syn_acked: bool = false,
    host_eof: bool = false,
    guest_fin: bool = false,
    last_tx_ms: u64 = 0,
    last_act_ms: u64 = 0,
    // Bytes written by guest waiting for host socket writeability
    tx_buf: ?[*]u8 = null,
    tx_len: usize = 0,
    // Bytes sent to guest awaiting TCP ACK (retransmit buffer)
    unacked_buf: ?[*]u8 = null,
    unacked_len: usize = 0,

    fn close(self: *TcpConn) void {
        if (self.host_fd >= 0) {
            _ = c.close(self.host_fd);
            self.host_fd = -1;
        }
        if (self.tx_buf) |p| {
            free(p);
            self.tx_buf = null;
        }
        if (self.unacked_buf) |p| {
            free(p);
            self.unacked_buf = null;
        }
        self.tx_len = 0;
        self.unacked_len = 0;
        self.state = .closed;
        self.gen +%= 1;
    }

    fn sendSegment(self: *const TcpConn, vm_fd: c_int, seq: u32, flags: u8, payload: []const u8, is_syn: bool) void {
        var buf: [1540]u8 = undefined;
        const opt_len: usize = if (is_syn) 8 else 0;
        const tcp_hdr_len = 20 + opt_len;
        const tcp_total = tcp_hdr_len + payload.len;
        if (34 + tcp_total > buf.len) return;

        buildIpv4EthHeader(&buf, self.guest_mac, self.remote_ip, self.guest_ip, IP_PROTO_TCP, tcp_total);
        const tcp = buf[34 .. 34 + tcp_total];
        std.mem.writeInt(u16, tcp[0..2], self.remote_port, .big);
        std.mem.writeInt(u16, tcp[2..4], self.guest_port, .big);
        std.mem.writeInt(u32, tcp[4..8], seq, .big);
        std.mem.writeInt(u32, tcp[8..12], self.rcv_nxt, .big);
        tcp[12] = @intCast((tcp_hdr_len / 4) << 4);
        tcp[13] = flags;
        const avail = if (self.tx_len < TCP_TX_CAP) TCP_TX_CAP - self.tx_len else 0;
        const wnd_scaled: u16 = if (is_syn)
            65535
        else
            @intCast(@min(@as(usize, 65535), avail >> LOCAL_WSCALE));
        std.mem.writeInt(u16, tcp[14..16], wnd_scaled, .big);
        tcp[16] = 0;
        tcp[17] = 0;
        tcp[18] = 0;
        tcp[19] = 0;
        if (is_syn) {
            // MSS=1460 (4 bytes) + NOP (1) + WScale=2 (3 bytes) = 8 bytes
            tcp[20] = 2;
            tcp[21] = 4;
            std.mem.writeInt(u16, tcp[22..24], TCP_MSS, .big);
            tcp[24] = 1; // NOP
            tcp[25] = 3; // WScale
            tcp[26] = 3;
            tcp[27] = LOCAL_WSCALE;
        }
        if (payload.len > 0) @memcpy(tcp[tcp_hdr_len..], payload);
        const csum = transportChecksum(self.remote_ip, self.guest_ip, IP_PROTO_TCP, tcp);
        std.mem.writeInt(u16, tcp[16..18], csum, .big);
        sendFrame(vm_fd, buf[0 .. 34 + tcp_total]);
    }
};

fn sendStandaloneRst(
    vm_fd: c_int,
    guest_mac: [6]u8,
    guest_ip: [4]u8,
    guest_port: u16,
    remote_ip: [4]u8,
    remote_port: u16,
    seq: u32,
    ack: u32,
) void {
    var buf: [60]u8 = undefined;
    buildIpv4EthHeader(&buf, guest_mac, remote_ip, guest_ip, IP_PROTO_TCP, 20);
    const tcp = buf[34..54];
    std.mem.writeInt(u16, tcp[0..2], remote_port, .big);
    std.mem.writeInt(u16, tcp[2..4], guest_port, .big);
    std.mem.writeInt(u32, tcp[4..8], seq, .big);
    std.mem.writeInt(u32, tcp[8..12], ack, .big);
    tcp[12] = 5 << 4;
    tcp[13] = TCP_RST | TCP_ACK;
    std.mem.writeInt(u16, tcp[14..16], 0, .big);
    tcp[16] = 0;
    tcp[17] = 0;
    tcp[18] = 0;
    tcp[19] = 0;
    std.mem.writeInt(u16, tcp[16..18], transportChecksum(remote_ip, guest_ip, IP_PROTO_TCP, tcp), .big);
    sendFrame(vm_fd, buf[0..54]);
}

fn parseSynWscale(tcp_hdr: []const u8) u4 {
    if (tcp_hdr.len <= 20) return 0;
    var i: usize = 20;
    while (i < tcp_hdr.len) {
        const kind = tcp_hdr[i];
        if (kind == 0) break;
        if (kind == 1) {
            i += 1;
            continue;
        }
        if (i + 1 >= tcp_hdr.len) break;
        const len = tcp_hdr[i + 1];
        if (len < 2 or i + len > tcp_hdr.len) break;
        if (kind == 3 and len == 3) {
            return @intCast(@min(tcp_hdr[i + 2], 14));
        }
        i += len;
    }
    return 0;
}

const UdpFlow = struct {
    active: bool = false,
    host_fd: c_int = -1,
    gen: u64 = 0,
    guest_mac: [6]u8 = GUEST_MAC,
    guest_ip: [4]u8 = GUEST_IP,
    guest_port: u16 = 0,
    remote_ip: [4]u8 = @splat(0),
    remote_port: u16 = 0,
    last_act_ms: u64 = 0,

    fn close(self: *UdpFlow) void {
        if (self.host_fd >= 0) {
            _ = c.close(self.host_fd);
            self.host_fd = -1;
        }
        self.active = false;
        self.gen +%= 1;
    }
};

fn flushTcpTx(conn: *TcpConn) bool {
    if (conn.host_fd < 0 or conn.tx_len == 0) return true;
    const buf = conn.tx_buf orelse return true;
    while (conn.tx_len > 0) {
        const n = c.write(conn.host_fd, buf, conn.tx_len);
        if (n < 0) {
            const e = c._errno().*;
            if (e == @backingInt(c.E.INTR)) continue;
            if (e == @backingInt(c.E.AGAIN)) return true;
            return false;
        }
        if (n == 0) return false;
        const sent: usize = @intCast(n);
        if (sent < conn.tx_len) {
            std.mem.copyForwards(u8, buf[0 .. conn.tx_len - sent], buf[sent..conn.tx_len]);
        }
        conn.tx_len -= sent;
    }
    return true;
}

fn handleTcp(
    vm_fd: c_int,
    policy: *const PolicyCtx,
    conns: *[MAX_TCP_CONNS]TcpConn,
    src_mac: [6]u8,
    src_ip: [4]u8,
    dst_ip: [4]u8,
    seg: []const u8,
    now: u64,
) void {
    if (seg.len < 20) return;
    const sport = std.mem.readInt(u16, seg[0..2], .big);
    const dport = std.mem.readInt(u16, seg[2..4], .big);
    const seq = std.mem.readInt(u32, seg[4..8], .big);
    const ack = std.mem.readInt(u32, seg[8..12], .big);
    const hdr_len: usize = @as(usize, seg[12] >> 4) * 4;
    if (hdr_len < 20 or hdr_len > seg.len) return;
    const flags = seg[13];
    const wnd_raw = std.mem.readInt(u16, seg[14..16], .big);
    const data = seg[hdr_len..];

    var found: ?*TcpConn = null;
    for (conns) |*cn| {
        if (cn.state != .closed and cn.guest_port == sport and cn.remote_port == dport and
            std.mem.eql(u8, &cn.remote_ip, &dst_ip))
        {
            found = cn;
            break;
        }
    }

    if ((flags & TCP_RST) != 0) {
        if (found) |cn| cn.close();
        return;
    }

    if ((flags & TCP_SYN) != 0 and (flags & TCP_ACK) == 0) {
        if (found) |cn| {
            // Retransmitted SYN for an existing handshake: preserve the pending connect()
            // or re-send SYN-ACK instead of tearing down and restarting the socket.
            if (cn.rcv_nxt == seq +% 1) {
                cn.last_act_ms = now;
                if (cn.state == .connecting) return;
                if (cn.state == .established and !cn.syn_acked) {
                    cn.last_tx_ms = now;
                    cn.sendSegment(vm_fd, cn.snd_una, TCP_SYN | TCP_ACK, &.{}, true);
                    return;
                }
            }
            cn.close();
        }
        var slot: ?*TcpConn = null;
        for (conns) |*cn| {
            if (cn.state == .closed) {
                slot = cn;
                break;
            }
        }
        const cn = slot orelse {
            sendStandaloneRst(vm_fd, src_mac, src_ip, sport, dst_ip, dport, 0, seq +% 1);
            return;
        };
        const fd = connectTcp(policy, dst_ip, dport) catch {
            sendStandaloneRst(vm_fd, src_mac, src_ip, sport, dst_ip, dport, 0, seq +% 1);
            return;
        };
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.IPPROTO.TCP, 1, &one, @sizeOf(c_int)); // TCP_NODELAY = 1 on macOS & Linux

        const tx_raw = malloc(TCP_TX_CAP) orelse {
            _ = c.close(fd);
            return;
        };
        const unacked_raw = malloc(TCP_UNACKED_CAP) orelse {
            free(tx_raw);
            _ = c.close(fd);
            return;
        };

        const iss: u32 = @truncate((now *% 2654435761) ^ (@as(u64, sport) << 16) ^ dport);
        const next_gen = cn.gen +% 1;
        cn.* = .{
            .state = .connecting,
            .host_fd = fd,
            .gen = next_gen,
            .guest_mac = src_mac,
            .guest_ip = src_ip,
            .guest_port = sport,
            .remote_ip = dst_ip,
            .remote_port = dport,
            .snd_una = iss,
            .snd_nxt = iss +% 1,
            .rcv_nxt = seq +% 1,
            .peer_wscale = parseSynWscale(seg[0..hdr_len]),
            .peer_wnd = wnd_raw,
            .syn_acked = false,
            .last_tx_ms = now,
            .last_act_ms = now,
            .tx_buf = @ptrCast(tx_raw),
            .unacked_buf = @ptrCast(unacked_raw),
        };
        return;
    }

    const cn = found orelse {
        if ((flags & TCP_ACK) != 0) {
            sendStandaloneRst(vm_fd, src_mac, src_ip, sport, dst_ip, dport, ack, seq +% @as(u32, @intCast(data.len)));
        }
        return;
    };
    cn.last_act_ms = now;
    cn.peer_wnd = @as(u32, wnd_raw) << cn.peer_wscale;

    if ((flags & TCP_ACK) != 0) {
        const acked_diff: i32 = @bitCast(ack -% cn.snd_una);
        const inflight: i32 = @bitCast(cn.snd_nxt -% cn.snd_una);
        if (acked_diff > 0 and acked_diff <= inflight) {
            var adv: usize = @intCast(acked_diff);
            if (!cn.syn_acked) {
                cn.syn_acked = true;
                adv -= 1; // SYN consumed 1 seq
            }
            if (adv > 0 and cn.unacked_len > 0) {
                const drop = @min(adv, cn.unacked_len);
                if (cn.unacked_buf) |ub| {
                    if (drop < cn.unacked_len) {
                        std.mem.copyForwards(u8, ub[0 .. cn.unacked_len - drop], ub[drop..cn.unacked_len]);
                    }
                }
                cn.unacked_len -= drop;
            }
            cn.snd_una = ack;
            if (cn.state == .fin_sent and cn.snd_una == cn.snd_nxt and cn.guest_fin) {
                cn.close();
                return;
            }
        }
    }

    if (data.len > 0 and cn.state != .connecting) {
        const diff: i32 = @bitCast(seq -% cn.rcv_nxt);
        if (diff <= 0) {
            const overlap: usize = @intCast(cn.rcv_nxt -% seq);
            if (overlap < data.len) {
                const fresh = data[overlap..];
                if (cn.tx_buf) |tb| {
                    const take = @min(fresh.len, TCP_TX_CAP - cn.tx_len);
                    if (take > 0) {
                        @memcpy(tb[cn.tx_len .. cn.tx_len + take], fresh[0..take]);
                        cn.tx_len += take;
                        cn.rcv_nxt +%= @intCast(take);
                        if (!flushTcpTx(cn)) {
                            cn.sendSegment(vm_fd, cn.snd_nxt, TCP_RST | TCP_ACK, &.{}, false);
                            cn.close();
                            return;
                        }
                    }
                }
            }
        }
        cn.sendSegment(vm_fd, cn.snd_nxt, TCP_ACK, &.{}, false);
    }

    if ((flags & TCP_FIN) != 0 and !cn.guest_fin) {
        const fin_seq = seq +% @as(u32, @intCast(data.len));
        if (fin_seq == cn.rcv_nxt) {
            cn.guest_fin = true;
            cn.rcv_nxt +%= 1;
            _ = flushTcpTx(cn);
            if (cn.tx_len == 0 and cn.host_fd >= 0) {
                _ = c.shutdown(cn.host_fd, c.SHUT.WR);
            }
            cn.sendSegment(vm_fd, cn.snd_nxt, TCP_ACK, &.{}, false);
            if (cn.state == .fin_sent and cn.snd_una == cn.snd_nxt) {
                cn.close();
            }
        }
    }
}

fn handleUdpFlow(
    policy: *const PolicyCtx,
    flows: *[MAX_UDP_FLOWS]UdpFlow,
    src_mac: [6]u8,
    src_ip: [4]u8,
    sport: u16,
    dst_ip: [4]u8,
    dport: u16,
    payload: []const u8,
    now: u64,
) void {
    const destination = policy.destination(dst_ip, dport) orelse return;
    var found: ?*UdpFlow = null;
    for (flows) |*fl| {
        if (fl.active and fl.guest_port == sport and fl.remote_port == dport and
            std.mem.eql(u8, &fl.remote_ip, &dst_ip))
        {
            found = fl;
            break;
        }
    }
    if (found == null) {
        for (flows) |*fl| {
            if (!fl.active) {
                const fd = c.socket(c.AF.INET, c.SOCK.DGRAM, 0);
                if (fd < 0) return;
                setNonBlockCloexec(fd);
                var sa = makeSockAddrIn(destination, dport);
                if (c.connect(fd, @ptrCast(&sa), @sizeOf(SockAddrIn)) != 0) {
                    _ = c.close(fd);
                    return;
                }
                const next_gen = fl.gen +% 1;
                fl.* = .{
                    .active = true,
                    .host_fd = fd,
                    .gen = next_gen,
                    .guest_mac = src_mac,
                    .guest_ip = src_ip,
                    .guest_port = sport,
                    .remote_ip = dst_ip,
                    .remote_port = dport,
                    .last_act_ms = now,
                };
                found = fl;
                break;
            }
        }
    }
    if (found) |fl| {
        fl.last_act_ms = now;
        _ = c.send(fl.host_fd, payload.ptr, payload.len, 0);
    }
}

fn handleGuestFrame(
    vm_fd: c_int,
    policy: *PolicyCtx,
    dns: *Dns,
    conns: *[MAX_TCP_CONNS]TcpConn,
    flows: *[MAX_UDP_FLOWS]UdpFlow,
    frame: []const u8,
    now: u64,
) void {
    if (frame.len < 14) return;
    const eth_type = std.mem.readInt(u16, frame[12..14], .big);
    if (eth_type == ETH_TYPE_ARP) {
        handleArp(vm_fd, frame);
        return;
    }
    if (eth_type != ETH_TYPE_IPV4 or frame.len < 34) return;

    const ip = frame[14..];
    if ((ip[0] >> 4) != 4) return;
    const ihl: usize = @as(usize, ip[0] & 0x0f) * 4;
    if (ihl < 20 or ihl > ip.len) return;
    const total_len: usize = std.mem.readInt(u16, ip[2..4], .big);
    const ip_end: usize = if (total_len >= ihl and total_len <= ip.len) total_len else ip.len;
    if (ip_end <= ihl) return;
    // Drop IPv4 fragments (MF bit or non-zero fragment offset) rather than misparsing payload headers.
    const frag_field = std.mem.readInt(u16, ip[6..8], .big);
    if ((frag_field & 0x3fff) != 0) return;

    const proto = ip[9];
    var src_mac: [6]u8 = undefined;
    @memcpy(&src_mac, frame[6..12]);
    var src_ip: [4]u8 = undefined;
    var dst_ip: [4]u8 = undefined;
    @memcpy(&src_ip, ip[12..16]);
    @memcpy(&dst_ip, ip[16..20]);
    const payload = ip[ihl..ip_end];

    switch (proto) {
        IP_PROTO_ICMP => handleIcmp(vm_fd, src_mac, src_ip, dst_ip, payload),
        IP_PROTO_UDP => {
            if (payload.len < 8) return;
            const sport = std.mem.readInt(u16, payload[0..2], .big);
            const dport = std.mem.readInt(u16, payload[2..4], .big);
            const ulen: usize = std.mem.readInt(u16, payload[4..6], .big);
            const uend = if (ulen >= 8 and ulen <= payload.len) ulen else payload.len;
            const udata = payload[8..uend];
            if (dport == 67 and sport == 68) {
                handleDhcp(vm_fd, src_mac, udata);
            } else if (dport == 53 and std.mem.eql(u8, &dst_ip, &DNS_IP)) {
                dns.ask(vm_fd, policy, src_mac, src_ip, sport, udata);
            } else {
                handleUdpFlow(policy, flows, src_mac, src_ip, sport, dst_ip, dport, udata, now);
            }
        },
        IP_PROTO_TCP => handleTcp(vm_fd, policy, conns, src_mac, src_ip, dst_ip, payload, now),
        else => {},
    }
}

/// What a descriptor that has something is.
const Source = union(enum) {
    vm,
    /// Requests of `host_tcp`, and that sockets have arrived there.
    requests,
    arrivals,
    dns,
    tcp: Slot,
    udp: Slot,

    const Slot = struct { index: usize, gen: u64 };
};

const max_sources = 4 + MAX_TCP_CONNS + MAX_UDP_FLOWS;

/// `requests` is for those of `host_tcp`, if the guest has that.
pub fn brokerLoop(vm_fd: c_int, requests: ?*fd_passing.Giver, allow_specs: []const [*:0]const u8) noreturn {
    var policy = PolicyCtx.init(allow_specs);
    var dns: Dns = .init();
    var conns: [MAX_TCP_CONNS]TcpConn = @splat(.{});
    var flows: [MAX_UDP_FLOWS]UdpFlow = @splat(.{});

    const frame_raw = malloc(MAX_FRAME_LEN) orelse c._exit(1);
    const frame_buf: [*]u8 = @ptrCast(frame_raw);

    var pfds: [max_sources]c.pollfd = undefined;
    var sources: [max_sources]Source = undefined;

    while (true) {
        var nfds: usize = 0;
        const giver_fds: [2]c_int = if (requests) |giver| .{ giver.socket, giver.arrivals } else .{ -1, -1 };
        for ([_]c_int{ vm_fd, giver_fds[0], giver_fds[1], dns.pipe[0] }, [_]Source{ .vm, .requests, .arrivals, .dns }) |fd, source| {
            if (fd < 0) continue;
            pfds[nfds] = .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
            sources[nfds] = source;
            nfds += 1;
        }

        for (&conns, 0..) |*cn, idx| {
            if (cn.state == .closed or cn.host_fd < 0) continue;
            var ev: i16 = 0;
            if (cn.state == .connecting) {
                ev = c.POLL.OUT;
            } else {
                if (cn.tx_len > 0) ev |= c.POLL.OUT;
                if (!cn.host_eof and cn.syn_acked and cn.unacked_len + TCP_MSS <= TCP_UNACKED_CAP) {
                    const inflight: u32 = cn.snd_nxt -% cn.snd_una;
                    if (inflight < cn.peer_wnd) ev |= c.POLL.IN;
                }
            }
            if (ev != 0) {
                pfds[nfds] = .{ .fd = cn.host_fd, .events = ev, .revents = 0 };
                sources[nfds] = .{ .tcp = .{ .index = idx, .gen = cn.gen } };
                nfds += 1;
            }
        }
        for (&flows, 0..) |*fl, idx| {
            if (!fl.active or fl.host_fd < 0) continue;
            pfds[nfds] = .{ .fd = fl.host_fd, .events = c.POLL.IN, .revents = 0 };
            sources[nfds] = .{ .udp = .{ .index = idx, .gen = fl.gen } };
            nfds += 1;
        }

        const pr = c.poll(&pfds, @intCast(nfds), 50);
        const now = monotonicMs();

        if (pr < 0) {
            if (c._errno().* == @backingInt(c.E.INTR)) continue;
            break;
        }

        if (pr > 0) {
            // 1. VM -> Broker Ethernet frames
            if ((pfds[0].revents & (c.POLL.ERR | c.POLL.NVAL)) != 0) break;
            if ((pfds[0].revents & c.POLL.IN) != 0) {
                var hdr: [4]u8 = undefined;
                if (!readExactFd(vm_fd, &hdr)) break;
                const flen = std.mem.readInt(u32, &hdr, .little);
                if (flen > MAX_FRAME_LEN) break;
                if (flen > 0) {
                    if (!readExactFd(vm_fd, frame_buf[0..flen])) break;
                    handleGuestFrame(vm_fd, &policy, &dns, &conns, &flows, frame_buf[0..flen], now);
                }
            } else if ((pfds[0].revents & c.POLL.HUP) != 0) {
                break;
            }

            // 2. Connections for the guest, answers to its questions, and what its sockets have for it
            for (1..nfds) |pi| {
                const rev = pfds[pi].revents;
                if (rev == 0) continue;
                switch (sources[pi]) {
                    .vm => unreachable,
                    .requests => handleConnect(requests.?, &policy) catch c._exit(0),
                    .arrivals => requests.?.settle() catch c._exit(0),
                    .dns => dns.finish(vm_fd, &policy),
                    .tcp => |slot| {
                        const cn = &conns[slot.index];
                        if (cn.state == .closed or cn.gen != slot.gen) continue;
                        if (cn.state == .connecting) {
                            var so_err: c_int = 0;
                            var slen: c.socklen_t = @sizeOf(c_int);
                            _ = c.getsockopt(cn.host_fd, c.SOL.SOCKET, c.SO.ERROR, &so_err, &slen);
                            if (so_err != 0 or (rev & c.POLL.ERR) != 0) {
                                cn.sendSegment(vm_fd, cn.snd_una, TCP_RST | TCP_ACK, &.{}, false);
                                cn.close();
                            } else {
                                cn.state = .established;
                                cn.last_tx_ms = now;
                                cn.last_act_ms = now;
                                cn.sendSegment(vm_fd, cn.snd_una, TCP_SYN | TCP_ACK, &.{}, true);
                            }
                            continue;
                        }
                        if ((rev & c.POLL.OUT) != 0 and cn.tx_len > 0) {
                            if (!flushTcpTx(cn)) {
                                cn.sendSegment(vm_fd, cn.snd_nxt, TCP_RST | TCP_ACK, &.{}, false);
                                cn.close();
                                continue;
                            }
                            if (cn.guest_fin and cn.tx_len == 0) {
                                _ = c.shutdown(cn.host_fd, c.SHUT.WR);
                            }
                        }
                        if ((rev & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0 and !cn.host_eof) {
                            const inflight: u32 = cn.snd_nxt -% cn.snd_una;
                            const wnd_room: usize = if (cn.peer_wnd > inflight) cn.peer_wnd - inflight else 0;
                            const buf_room: usize = TCP_UNACKED_CAP - cn.unacked_len;
                            const max_read = @min(@min(wnd_room, buf_room), 16 * TCP_MSS);
                            if (max_read > 0) {
                                var rbuf: [16 * TCP_MSS]u8 = undefined;
                                const n = c.read(cn.host_fd, &rbuf, max_read);
                                if (n > 0) {
                                    const got: usize = @intCast(n);
                                    cn.last_act_ms = now;
                                    cn.last_tx_ms = now;
                                    if (cn.unacked_buf) |ub| {
                                        @memcpy(ub[cn.unacked_len .. cn.unacked_len + got], rbuf[0..got]);
                                        cn.unacked_len += got;
                                    }
                                    var off: usize = 0;
                                    while (off < got) {
                                        const chunk = @min(TCP_MSS, got - off);
                                        const fl: u8 = if (off + chunk == got) TCP_ACK | TCP_PSH else TCP_ACK;
                                        cn.sendSegment(vm_fd, cn.snd_nxt, fl, rbuf[off .. off + chunk], false);
                                        cn.snd_nxt +%= @intCast(chunk);
                                        off += chunk;
                                    }
                                } else if (n == 0) {
                                    cn.host_eof = true;
                                } else {
                                    const e = c._errno().*;
                                    if (e != @backingInt(c.E.AGAIN) and e != @backingInt(c.E.INTR)) {
                                        cn.sendSegment(vm_fd, cn.snd_nxt, TCP_RST | TCP_ACK, &.{}, false);
                                        cn.close();
                                        continue;
                                    }
                                }
                            }
                        }
                        if (cn.host_eof and cn.state == .established) {
                            cn.state = .fin_sent;
                            cn.last_tx_ms = now;
                            cn.sendSegment(vm_fd, cn.snd_nxt, TCP_FIN | TCP_ACK, &.{}, false);
                            cn.snd_nxt +%= 1;
                        }
                    },
                    .udp => |slot| {
                        const fl = &flows[slot.index];
                        if (!fl.active or fl.gen != slot.gen) continue;
                        var ubuf: [1473]u8 = undefined;
                        const n = c.recv(fl.host_fd, &ubuf, ubuf.len, 0);
                        if (n > 0 and n <= 1472) {
                            fl.last_act_ms = now;
                            sendUdpFrame(vm_fd, fl.guest_mac, fl.remote_ip, fl.guest_ip, fl.remote_port, fl.guest_port, ubuf[0..@intCast(n)]);
                        }
                    },
                }
            }
        }

        // 3. Periodic TCP retransmit & idle cleanup
        for (&conns) |*cn| {
            if (cn.state == .closed) continue;
            if (now > cn.last_act_ms + 300_000) {
                cn.close();
                continue;
            }
            if (cn.state != .connecting and cn.snd_una != cn.snd_nxt and now >= cn.last_tx_ms + 300) {
                cn.last_tx_ms = now;
                if (!cn.syn_acked) {
                    cn.sendSegment(vm_fd, cn.snd_una, TCP_SYN | TCP_ACK, &.{}, true);
                } else if (cn.unacked_len > 0) {
                    if (cn.unacked_buf) |ub| {
                        const chunk = @min(TCP_MSS, cn.unacked_len);
                        cn.sendSegment(vm_fd, cn.snd_una, TCP_ACK | TCP_PSH, ub[0..chunk], false);
                    }
                } else if (cn.state == .fin_sent) {
                    cn.sendSegment(vm_fd, cn.snd_una, TCP_FIN | TCP_ACK, &.{}, false);
                }
            }
        }
        for (&flows) |*fl| {
            if (fl.active and now > fl.last_act_ms + 60_000) {
                fl.close();
            }
        }
    }

    for (&conns) |*cn| cn.close();
    for (&flows) |*fl| fl.close();
    free(frame_raw);
    _ = c.close(vm_fd);
    c._exit(0);
}

// ---- Tests ----

const testing = std.testing;

fn listenAnywhere() !struct { socket: c_int, port: u16 } {
    const socket = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    var address = makeSockAddrIn(.{ 127, 0, 0, 1 }, 0);
    try testing.expectEqual(0, c.bind(socket, @ptrCast(&address), @sizeOf(SockAddrIn)));
    try testing.expectEqual(0, c.listen(socket, 4));
    var len: c.socklen_t = @sizeOf(SockAddrIn);
    try testing.expectEqual(0, c.getsockname(socket, @ptrCast(&address), &len));
    return .{ .socket = socket, .port = std.mem.bigToNative(u16, address.port) };
}

test "it connects a guest whose sockets are the host's, where the rules let it" {
    const allowed = try listenAnywhere();
    defer _ = c.close(allowed.socket);
    const other = try listenAnywhere();
    defer _ = c.close(other.socket);
    const unused = try listenAnywhere();
    _ = c.close(unused.socket);

    var rules: [2][32]u8 = undefined;
    const specs = [_][*:0]const u8{
        try std.fmt.bufPrintSentinel(&rules[0], "10.0.2.2:{d}", .{allowed.port}, 0),
        try std.fmt.bufPrintSentinel(&rules[1], "10.0.2.2:{d}", .{unused.port}, 0),
    };
    var requests = fd_passing.pair().?;
    var frames: [2]c_int = undefined;
    try testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &frames));
    const pid = c.fork();
    if (pid == 0) {
        _ = c.close(frames[0]);
        requests.taker.close();
        brokerLoop(frames[1], &requests.giver, &specs);
    }
    _ = c.close(frames[1]);
    requests.giver.close();
    var tcp: host_tcp.HostTcp = try .init(&.{}, requests.taker);
    defer tcp.deinit();

    const What = host_tcp.What;
    const cases = [_]struct { address: [4]u8, port: u16, connects: bool = false }{
        .{ .address = GW_IP, .port = allowed.port, .connects = true },
        .{ .address = GW_IP, .port = unused.port }, // nobody listens
        .{ .address = GW_IP, .port = other.port }, // no rule names it
        .{ .address = .{ 127, 0, 0, 1 }, .port = allowed.port }, // the host's own
        .{ .address = DNS_IP, .port = allowed.port },
        .{ .address = .{ 203, 0, 113, 1 }, .port = allowed.port },
    };
    for (cases, 0..) |case, id| {
        const handle = tcp.connect(@intCast(id), case.address, case.port).ok;
        var interrupts: u32 = 0;
        var event: [1]host_tcp.Event = undefined;
        var what: u32 = 0;
        const deadline = monotonicMs() + 10_000;
        while (what & (What.writable | What.failed) == 0) {
            if (monotonicMs() > deadline) return error.TestTimeout;
            // It can be only the broker that has answered.
            if (tcp.wait(0, &interrupts, &event, 10 * std.time.ns_per_s).ok == 0) continue;
            if (event[0].id == id) what |= event[0].what;
        }
        testing.expectEqual(case.connects, what & What.failed == 0) catch |err| {
            std.debug.print("{any}:{d}\n", .{ case.address, case.port });
            return err;
        };
        if (!case.connects) {
            try testing.expectEqual(host_tcp.Error.CONNREFUSED, tcp.takeError(handle).?);
        } else {
            const peer = c.accept(allowed.socket, null, null);
            defer _ = c.close(peer);
            try testing.expectEqual(5, tcp.send(handle, "hello").ok);
            var buffer: [8]u8 = undefined;
            try testing.expectEqual(5, c.recv(peer, &buffer, buffer.len, 0));
            try testing.expectEqualStrings("hello", buffer[0..5]);
        }
        try testing.expect(tcp.close(handle, false));
    }

    // The broker ends when the guest does.
    _ = c.close(frames[0]);
    var status: c_int = undefined;
    try testing.expectEqual(pid, c.waitpid(pid, &status, 0));
    try testing.expectEqual(0, status);
    requests.taker.close();
}
