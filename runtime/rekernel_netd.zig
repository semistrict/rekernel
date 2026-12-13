// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
//
// Tiny static Linux guest daemon (/sbin/rekernel-netd) bridging AF_VSOCK
// streams (port 100000 + P) to guest loopback TCP (127.0.0.1:P).
// Cross-compiled by `rekernel build` via `zig build-exe -target aarch64-linux-musl`.

const std = @import("std");
const linux = std.os.linux;

const AF_INET: u32 = 2;
const AF_VSOCK: u32 = 40;
const SOCK_STREAM: u32 = 1;
const SOCK_DGRAM: u32 = 2;
const SOCK_NONBLOCK: u32 = 0o4000;
const SOCK_CLOEXEC: u32 = 0o2000000;
const SOL_SOCKET: u32 = 1;
const IPPROTO_TCP: u32 = 6;
const TCP_NODELAY: u32 = 1;
const SO_ERROR: u32 = 4;
const SHUT_WR: i32 = 1;

const SIOCGIFFLAGS: u32 = 0x8913;
const SIOCSIFFLAGS: u32 = 0x8914;
const SIOCSIFADDR: u32 = 0x8916;
const SIOCSIFNETMASK: u32 = 0x891c;
const IFF_UP: u16 = 0x1;
const IFF_RUNNING: u16 = 0x40;

const VMADDR_CID_ANY: u32 = 0xFFFF_FFFF;
const VSOCK_TCP_BASE: u32 = 100000;

const MAX_PORTS: usize = 16;
const MAX_CONNS: usize = 128;
const BUF_SIZE: usize = 32768;

const SockAddrVm = extern struct {
    svm_family: u16 = AF_VSOCK,
    svm_reserved1: u16 = 0,
    svm_port: u32 = 0,
    svm_cid: u32 = VMADDR_CID_ANY,
    svm_flags: u8 = 0,
    svm_zero: [3]u8 = .{ 0, 0, 0 },
};

const SockAddrIn = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: [4]u8 = .{ 127, 0, 0, 1 },
    sin_zero: [8]u8 = @splat(0),
};

const IfReq = extern struct {
    name: [16]u8 = @splat(0),
    data: extern union {
        addr: SockAddrIn,
        flags: u16,
        pad: [24]u8,
    } = .{ .pad = @splat(0) },
};

const Listener = struct {
    fd: i32 = -1,
    guest_port: u16 = 0,
};

const Conn = struct {
    used: bool = false,
    vsock_fd: i32 = -1,
    tcp_fd: i32 = -1,
    connecting: bool = false,
    v2t_len: usize = 0,
    v2t_off: usize = 0,
    t2v_len: usize = 0,
    t2v_off: usize = 0,
    vsock_eof: bool = false,
    tcp_eof: bool = false,
    vsock_shut: bool = false,
    tcp_shut: bool = false,
};

var g_v2t_bufs: [MAX_CONNS][BUF_SIZE]u8 = undefined;
var g_t2v_bufs: [MAX_CONNS][BUF_SIZE]u8 = undefined;
var g_conns: [MAX_CONNS]Conn = @splat(.{});
var g_listeners: [MAX_PORTS]Listener = @splat(.{});
var g_num_listeners: usize = 0;

fn isErr(rc: usize) bool {
    return @as(isize, @bitCast(rc)) < 0;
}

fn errnoOf(rc: usize) u16 {
    const s: isize = @bitCast(rc);
    return if (s < 0) @intCast(-s) else 0;
}

fn bringUpLoopback() void {
    const fd_rc = linux.socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (isErr(fd_rc)) return;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var ifr: IfReq = .{};
    @memcpy(ifr.name[0..2], "lo");
    ifr.data = .{ .addr = .{ .sin_family = AF_INET, .sin_port = 0, .sin_addr = .{ 127, 0, 0, 1 } } };
    _ = linux.ioctl(fd, SIOCSIFADDR, @intFromPtr(&ifr));

    ifr.data = .{ .addr = .{ .sin_family = AF_INET, .sin_port = 0, .sin_addr = .{ 255, 0, 0, 0 } } };
    _ = linux.ioctl(fd, SIOCSIFNETMASK, @intFromPtr(&ifr));

    ifr.data = .{ .flags = 0 };
    _ = linux.ioctl(fd, SIOCGIFFLAGS, @intFromPtr(&ifr));
    ifr.data.flags |= IFF_UP | IFF_RUNNING;
    _ = linux.ioctl(fd, SIOCSIFFLAGS, @intFromPtr(&ifr));
}

fn closeConn(idx: usize) void {
    const cn = &g_conns[idx];
    if (cn.vsock_fd >= 0) _ = linux.close(cn.vsock_fd);
    if (cn.tcp_fd >= 0) _ = linux.close(cn.tcp_fd);
    cn.* = .{};
}

fn acceptOne(listener: Listener) void {
    const cfd_rc = linux.accept4(listener.fd, null, null, SOCK_NONBLOCK | SOCK_CLOEXEC);
    if (isErr(cfd_rc)) return;
    const vsock_fd: i32 = @intCast(cfd_rc);

    // Find free connection slot.
    var slot: ?usize = null;
    for (0..MAX_CONNS) |i| {
        if (!g_conns[i].used) {
            slot = i;
            break;
        }
    }
    const idx = slot orelse {
        _ = linux.close(vsock_fd);
        return;
    };

    const tfd_rc = linux.socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (isErr(tfd_rc)) {
        _ = linux.close(vsock_fd);
        return;
    }
    const tcp_fd: i32 = @intCast(tfd_rc);

    const one: i32 = 1;
    _ = linux.setsockopt(tcp_fd, IPPROTO_TCP, TCP_NODELAY, std.mem.asBytes(&one), @sizeOf(i32));

    const sa: SockAddrIn = .{
        .sin_family = AF_INET,
        .sin_port = std.mem.nativeToBig(u16, listener.guest_port),
        .sin_addr = .{ 127, 0, 0, 1 },
    };
    const crc = linux.connect(tcp_fd, @ptrCast(&sa), @sizeOf(SockAddrIn));
    var connecting = false;
    if (isErr(crc)) {
        const e = errnoOf(crc);
        if (e == 115) { // EINPROGRESS
            connecting = true;
        } else {
            _ = linux.close(tcp_fd);
            _ = linux.close(vsock_fd);
            return;
        }
    }

    g_conns[idx] = .{
        .used = true,
        .vsock_fd = vsock_fd,
        .tcp_fd = tcp_fd,
        .connecting = connecting,
    };
}

fn pumpRead(fd: i32, buf: *[BUF_SIZE]u8, off: *usize, len: *usize, eof: *bool) bool {
    if (len.* > off.* or eof.*) return true;
    off.* = 0;
    len.* = 0;
    const rc = linux.read(fd, buf, BUF_SIZE);
    if (isErr(rc)) {
        const e = errnoOf(rc);
        if (e == 11 or e == 4) return true; // EAGAIN / EINTR
        return false;
    }
    if (rc == 0) {
        eof.* = true;
        return true;
    }
    len.* = rc;
    return true;
}

fn pumpWrite(fd: i32, buf: *const [BUF_SIZE]u8, off: *usize, len: *usize) bool {
    while (off.* < len.*) {
        const rc = linux.write(fd, @ptrCast(buf[off.*..len.*].ptr), len.* - off.*);
        if (isErr(rc)) {
            const e = errnoOf(rc);
            if (e == 11 or e == 4) return true; // EAGAIN / EINTR
            return false;
        }
        if (rc == 0) return false;
        off.* += rc;
    }
    off.* = 0;
    len.* = 0;
    return true;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    // Ignore SIGPIPE so closed client sockets don't terminate the daemon.
    var sa: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.PIPE, &sa, null);

    bringUpLoopback();

    for (args[1..]) |arg| {
        if (g_num_listeners >= MAX_PORTS) break;
        const port = std.fmt.parseInt(u16, arg, 10) catch continue;
        if (port == 0) continue;

        const sfd_rc = linux.socket(AF_VSOCK, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (isErr(sfd_rc)) continue;
        const sfd: i32 = @intCast(sfd_rc);

        const svm: SockAddrVm = .{
            .svm_family = AF_VSOCK,
            .svm_port = VSOCK_TCP_BASE + @as(u32, port),
            .svm_cid = VMADDR_CID_ANY,
        };
        if (isErr(linux.bind(sfd, @ptrCast(&svm), @sizeOf(SockAddrVm))) or isErr(linux.listen(sfd, 128))) {
            _ = linux.close(sfd);
            continue;
        }
        g_listeners[g_num_listeners] = .{ .fd = sfd, .guest_port = port };
        g_num_listeners += 1;
    }

    if (g_num_listeners == 0) return;

    var pfds: [MAX_PORTS + MAX_CONNS * 2]linux.pollfd = undefined;
    var conn_v_idx: [MAX_CONNS]i32 = @splat(-1);
    var conn_t_idx: [MAX_CONNS]i32 = @splat(-1);

    while (true) {
        var nfds: usize = 0;
        for (0..g_num_listeners) |i| {
            pfds[nfds] = .{ .fd = g_listeners[i].fd, .events = linux.POLL.IN, .revents = 0 };
            nfds += 1;
        }

        for (0..MAX_CONNS) |i| {
            conn_v_idx[i] = -1;
            conn_t_idx[i] = -1;
            const cn = &g_conns[i];
            if (!cn.used) continue;

            if (cn.connecting) {
                conn_t_idx[i] = @intCast(nfds);
                pfds[nfds] = .{ .fd = cn.tcp_fd, .events = linux.POLL.OUT, .revents = 0 };
                nfds += 1;
                continue;
            }

            // Handle pending half-closes
            if (cn.vsock_eof and cn.v2t_off == cn.v2t_len and !cn.tcp_shut) {
                _ = linux.shutdown(cn.tcp_fd, SHUT_WR);
                cn.tcp_shut = true;
            }
            if (cn.tcp_eof and cn.t2v_off == cn.t2v_len and !cn.vsock_shut) {
                _ = linux.shutdown(cn.vsock_fd, SHUT_WR);
                cn.vsock_shut = true;
            }
            if (cn.tcp_shut and cn.vsock_shut) {
                closeConn(i);
                continue;
            }

            var vev: i16 = 0;
            if (!cn.vsock_eof and cn.v2t_off == cn.v2t_len) vev |= linux.POLL.IN;
            if (cn.t2v_off < cn.t2v_len) vev |= linux.POLL.OUT;
            if (vev != 0) {
                conn_v_idx[i] = @intCast(nfds);
                pfds[nfds] = .{ .fd = cn.vsock_fd, .events = vev, .revents = 0 };
                nfds += 1;
            }

            var tev: i16 = 0;
            if (!cn.tcp_eof and cn.t2v_off == cn.t2v_len) tev |= linux.POLL.IN;
            if (cn.v2t_off < cn.v2t_len) tev |= linux.POLL.OUT;
            if (tev != 0) {
                conn_t_idx[i] = @intCast(nfds);
                pfds[nfds] = .{ .fd = cn.tcp_fd, .events = tev, .revents = 0 };
                nfds += 1;
            }
        }

        const prc = linux.poll(&pfds, nfds, 1000);
        if (isErr(prc) or prc == 0) continue;

        for (0..g_num_listeners) |i| {
            if ((pfds[i].revents & linux.POLL.IN) != 0) {
                acceptOne(g_listeners[i]);
            }
        }

        for (0..MAX_CONNS) |i| {
            const cn = &g_conns[i];
            if (!cn.used) continue;

            if (cn.connecting) {
                const ti = conn_t_idx[i];
                if (ti >= 0 and pfds[@intCast(ti)].revents != 0) {
                    var so_err: i32 = 0;
                    var optlen: linux.socklen_t = @sizeOf(i32);
                    const grc = linux.getsockopt(cn.tcp_fd, SOL_SOCKET, SO_ERROR, std.mem.asBytes(&so_err), &optlen);
                    if (isErr(grc) or so_err != 0 or (pfds[@intCast(ti)].revents & (linux.POLL.ERR | linux.POLL.HUP)) != 0) {
                        closeConn(i);
                        continue;
                    }
                    cn.connecting = false;
                }
                continue;
            }

            const vi = conn_v_idx[i];
            const ti = conn_t_idx[i];
            const vrev: i16 = if (vi >= 0) pfds[@intCast(vi)].revents else 0;
            const trev: i16 = if (ti >= 0) pfds[@intCast(ti)].revents else 0;

            if ((vrev & linux.POLL.ERR) != 0 or (trev & linux.POLL.ERR) != 0) {
                closeConn(i);
                continue;
            }

            if ((vrev & (linux.POLL.IN | linux.POLL.HUP)) != 0) {
                if (!pumpRead(cn.vsock_fd, &g_v2t_bufs[i], &cn.v2t_off, &cn.v2t_len, &cn.vsock_eof)) {
                    closeConn(i);
                    continue;
                }
            }
            if ((trev & (linux.POLL.IN | linux.POLL.HUP)) != 0) {
                if (!pumpRead(cn.tcp_fd, &g_t2v_bufs[i], &cn.t2v_off, &cn.t2v_len, &cn.tcp_eof)) {
                    closeConn(i);
                    continue;
                }
            }
            if (cn.v2t_off < cn.v2t_len) {
                if (!pumpWrite(cn.tcp_fd, &g_v2t_bufs[i], &cn.v2t_off, &cn.v2t_len)) {
                    closeConn(i);
                    continue;
                }
            }
            if (cn.t2v_off < cn.t2v_len) {
                if (!pumpWrite(cn.vsock_fd, &g_t2v_bufs[i], &cn.t2v_off, &cn.t2v_len)) {
                    closeConn(i);
                    continue;
                }
            }
        }
    }
}
