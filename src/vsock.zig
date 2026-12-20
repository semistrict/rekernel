// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Native Zig virtio-vsock (kwvsock) host multiplexer over --vsock-fd and
// kwtty (AF_VSOCK port 1022) exec/pipes client protocol.

const std = @import("std");
const c = std.c;

pub const VSOCK_HOST_CID: u64 = 2;
pub const VSOCK_GUEST_CID: u64 = 3;
pub const VSOCK_HEADER_SIZE: usize = 44;

pub const VSOCK_TYPE_STREAM: u16 = 1;
pub const VSOCK_OP_REQUEST: u16 = 1;
pub const VSOCK_OP_RESPONSE: u16 = 2;
pub const VSOCK_OP_RST: u16 = 3;
pub const VSOCK_OP_SHUTDOWN: u16 = 4;
pub const VSOCK_OP_RW: u16 = 5;
pub const VSOCK_OP_CREDIT_UPDATE: u16 = 6;
pub const VSOCK_OP_CREDIT_REQUEST: u16 = 7;

pub const VSOCK_SHUTDOWN_RCV: u32 = 1;
pub const VSOCK_SHUTDOWN_SEND: u32 = 2;
pub const HOST_BUF_ALLOC: u32 = 256 * 1024;
pub const MAX_RW_CHUNK: usize = 24 * 1024; // must keep (44 + chunk) <= KWVSOCK_RX_MAX (~32448)

// kwtty (port 1022) and kwjs host-JS bridge (port 1023) constants
pub const TTY_PORT: u32 = 1022;
pub const KWJS_PORT: u32 = 1023;
pub const TTY_VERSION: u16 = 1;
pub const TTY_OPT_CRITICAL: u8 = 0x80;
pub const TTY_OPEN: u8 = 1;
pub const TTY_DATA: u8 = 2;
pub const TTY_EXIT: u8 = 4;
pub const TTY_ERROR: u8 = 5;
pub const TTY_EOF: u8 = 7;
pub const TTY_STDERR: u8 = 8;
pub const TTY_OPENED: u8 = 1;

pub const TTY_OPT_ENV: u8 = 2;
pub const TTY_OPT_ARG: u8 = 3;
pub const TTY_OPT_CWD: u8 = 4;
pub const TTY_OPT_PIPES: u8 = 5;
pub const TTY_OPT_USER: u8 = 7;

pub const VsockHeader = struct {
    src_cid: u64,
    dst_cid: u64,
    src_port: u32,
    dst_port: u32,
    len: u32,
    type: u16,
    op: u16,
    flags: u32,
    buf_alloc: u32,
    fwd_cnt: u32,
};

pub fn encodeHeader(h: VsockHeader, out: *[VSOCK_HEADER_SIZE]u8) void {
    std.mem.writeInt(u64, out[0..8], h.src_cid, .little);
    std.mem.writeInt(u64, out[8..16], h.dst_cid, .little);
    std.mem.writeInt(u32, out[16..20], h.src_port, .little);
    std.mem.writeInt(u32, out[20..24], h.dst_port, .little);
    std.mem.writeInt(u32, out[24..28], h.len, .little);
    std.mem.writeInt(u16, out[28..30], h.type, .little);
    std.mem.writeInt(u16, out[30..32], h.op, .little);
    std.mem.writeInt(u32, out[32..36], h.flags, .little);
    std.mem.writeInt(u32, out[36..40], h.buf_alloc, .little);
    std.mem.writeInt(u32, out[40..44], h.fwd_cnt, .little);
}

pub fn decodeHeader(buf: *const [VSOCK_HEADER_SIZE]u8) VsockHeader {
    return .{
        .src_cid = std.mem.readInt(u64, buf[0..8], .little),
        .dst_cid = std.mem.readInt(u64, buf[8..16], .little),
        .src_port = std.mem.readInt(u32, buf[16..20], .little),
        .dst_port = std.mem.readInt(u32, buf[20..24], .little),
        .len = std.mem.readInt(u32, buf[24..28], .little),
        .type = std.mem.readInt(u16, buf[28..30], .little),
        .op = std.mem.readInt(u16, buf[30..32], .little),
        .flags = std.mem.readInt(u32, buf[32..36], .little),
        .buf_alloc = std.mem.readInt(u32, buf[36..40], .little),
        .fwd_cnt = std.mem.readInt(u32, buf[40..44], .little),
    };
}

pub fn writeAllFd(fd: c.fd_t, data: []const u8) !void {
    var done: usize = 0;
    while (done < data.len) {
        const n = c.write(fd, data.ptr + done, data.len - done);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        done += @intCast(n);
    }
}

pub fn readAllFd(fd: c.fd_t, buf: []u8) !void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = c.read(fd, buf.ptr + done, buf.len - done);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) return error.EndOfStream;
        done += @intCast(n);
    }
}

pub const VsockConn = struct {
    mux: *VsockMux,
    host_port: u32,
    guest_port: u32,

    connected: bool = false,
    reset: bool = false,
    peer_eof: bool = false,

    tx_cnt: u32 = 0,
    peer_buf_alloc: u32 = 65536,
    peer_fwd_cnt: u32 = 0,

    rx_fwd_cnt: u32 = 0,
    rx_advertised: u32 = 0,
    rx_buf: std.ArrayList(u8) = .empty,
    rx_off: usize = 0,

    pub fn read(self: *VsockConn, out: []u8) !usize {
        self.mux.mu.lock(self.mux.io) catch return error.Canceled;
        defer self.mux.mu.unlock(self.mux.io);

        while (self.rx_off >= self.rx_buf.items.len) {
            if (self.peer_eof or self.reset or self.mux.closed) return 0;
            self.mux.cond.wait(self.mux.io, &self.mux.mu) catch return error.Canceled;
        }

        const avail = self.rx_buf.items.len - self.rx_off;
        const take = @min(avail, out.len);
        @memcpy(out[0..take], self.rx_buf.items[self.rx_off .. self.rx_off + take]);
        self.rx_off += take;
        if (self.rx_off == self.rx_buf.items.len) {
            self.rx_buf.clearRetainingCapacity();
            self.rx_off = 0;
        } else if (self.rx_off >= 65536) {
            const rem = self.rx_buf.items.len - self.rx_off;
            std.mem.copyForwards(u8, self.rx_buf.items[0..rem], self.rx_buf.items[self.rx_off..]);
            self.rx_buf.items.len = rem;
            self.rx_off = 0;
        }

        self.rx_fwd_cnt +%= @intCast(take);
        const consumed_since = self.rx_fwd_cnt -% self.rx_advertised;
        if (consumed_since >= HOST_BUF_ALLOC / 2 and !self.reset and !self.mux.closed) {
            self.rx_advertised = self.rx_fwd_cnt;
            self.mux.sendPacketLocked(.{
                .src_cid = VSOCK_HOST_CID,
                .dst_cid = VSOCK_GUEST_CID,
                .src_port = self.host_port,
                .dst_port = self.guest_port,
                .len = 0,
                .type = VSOCK_TYPE_STREAM,
                .op = VSOCK_OP_CREDIT_UPDATE,
                .flags = 0,
                .buf_alloc = HOST_BUF_ALLOC,
                .fwd_cnt = self.rx_fwd_cnt,
            }, &.{}) catch {};
        }
        return take;
    }

    pub fn readExact(self: *VsockConn, out: []u8) !void {
        var done: usize = 0;
        while (done < out.len) {
            const n = try self.read(out[done..]);
            if (n == 0) return error.EndOfStream;
            done += n;
        }
    }

    pub fn writeAll(self: *VsockConn, data: []const u8) !void {
        var pos: usize = 0;
        while (pos < data.len) {
            self.mux.mu.lock(self.mux.io) catch return error.Canceled;
            defer self.mux.mu.unlock(self.mux.io);

            while (true) {
                if (self.reset or self.mux.closed) return error.ConnectionReset;
                const in_flight = self.tx_cnt -% self.peer_fwd_cnt;
                const credit = if (self.peer_buf_alloc > in_flight) self.peer_buf_alloc - in_flight else 0;
                if (credit > 0) {
                    const take = @min(@min(data.len - pos, MAX_RW_CHUNK), @as(usize, credit));
                    self.rx_advertised = self.rx_fwd_cnt;
                    try self.mux.sendPacketLocked(.{
                        .src_cid = VSOCK_HOST_CID,
                        .dst_cid = VSOCK_GUEST_CID,
                        .src_port = self.host_port,
                        .dst_port = self.guest_port,
                        .len = @intCast(take),
                        .type = VSOCK_TYPE_STREAM,
                        .op = VSOCK_OP_RW,
                        .flags = 0,
                        .buf_alloc = HOST_BUF_ALLOC,
                        .fwd_cnt = self.rx_fwd_cnt,
                    }, data[pos .. pos + take]);
                    self.tx_cnt +%= @intCast(take);
                    pos += take;
                    break;
                }
                // Ask guest for a credit update and wait briefly.
                self.mux.sendPacketLocked(.{
                    .src_cid = VSOCK_HOST_CID,
                    .dst_cid = VSOCK_GUEST_CID,
                    .src_port = self.host_port,
                    .dst_port = self.guest_port,
                    .len = 0,
                    .type = VSOCK_TYPE_STREAM,
                    .op = VSOCK_OP_CREDIT_REQUEST,
                    .flags = 0,
                    .buf_alloc = HOST_BUF_ALLOC,
                    .fwd_cnt = self.rx_fwd_cnt,
                }, &.{}) catch {};
                self.mux.cond.waitTimeout(self.mux.io, &self.mux.mu, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch {};
            }
        }
    }

    pub fn shutdownSend(self: *VsockConn) void {
        self.mux.mu.lock(self.mux.io) catch return;
        defer self.mux.mu.unlock(self.mux.io);
        if (!self.reset and !self.mux.closed) {
            self.mux.sendPacketLocked(.{
                .src_cid = VSOCK_HOST_CID,
                .dst_cid = VSOCK_GUEST_CID,
                .src_port = self.host_port,
                .dst_port = self.guest_port,
                .len = 0,
                .type = VSOCK_TYPE_STREAM,
                .op = VSOCK_OP_SHUTDOWN,
                .flags = VSOCK_SHUTDOWN_SEND,
                .buf_alloc = HOST_BUF_ALLOC,
                .fwd_cnt = self.rx_fwd_cnt,
            }, &.{}) catch {};
        }
    }

    pub fn close(self: *VsockConn) void {
        self.mux.mu.lock(self.mux.io) catch return;
        if (!self.reset and !self.mux.closed) {
            self.mux.sendPacketLocked(.{
                .src_cid = VSOCK_HOST_CID,
                .dst_cid = VSOCK_GUEST_CID,
                .src_port = self.host_port,
                .dst_port = self.guest_port,
                .len = 0,
                .type = VSOCK_TYPE_STREAM,
                .op = VSOCK_OP_SHUTDOWN,
                .flags = VSOCK_SHUTDOWN_RCV | VSOCK_SHUTDOWN_SEND,
                .buf_alloc = HOST_BUF_ALLOC,
                .fwd_cnt = self.rx_fwd_cnt,
            }, &.{}) catch {};
        }
        _ = self.mux.conns.remove(connKey(self.host_port, self.guest_port));
        self.rx_buf.deinit(self.mux.gpa);
        const mux = self.mux;
        mux.mu.unlock(mux.io);
        mux.gpa.destroy(self);
    }
};

fn connKey(host_port: u32, guest_port: u32) u64 {
    return (@as(u64, host_port) << 32) | @as(u64, guest_port);
}

pub const VsockListener = struct {
    mux: *VsockMux,
    host_port: u32,
    pending: std.ArrayList(*VsockConn) = .empty,
    closed: bool = false,

    pub fn accept(self: *VsockListener, timeout_ms: u64) !?*VsockConn {
        self.mux.mu.lock(self.mux.io) catch return error.Canceled;
        defer self.mux.mu.unlock(self.mux.io);
        var waited: u64 = 0;
        while (self.pending.items.len == 0) {
            if (self.closed or self.mux.closed) return null;
            if (timeout_ms > 0 and waited >= timeout_ms) return null;
            const step: u64 = if (timeout_ms == 0) 50 else @min(50, timeout_ms - waited);
            self.mux.cond.waitTimeout(self.mux.io, &self.mux.mu, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(step)), .clock = .awake } }) catch {};
            waited += step;
        }
        return self.pending.orderedRemove(0);
    }

    pub fn close(self: *VsockListener) void {
        self.mux.mu.lock(self.mux.io) catch return;
        self.closed = true;
        _ = self.mux.listeners.remove(self.host_port);
        for (self.pending.items) |conn| {
            _ = self.mux.conns.remove(connKey(conn.host_port, conn.guest_port));
            conn.rx_buf.deinit(self.mux.gpa);
            self.mux.gpa.destroy(conn);
        }
        self.pending.deinit(self.mux.gpa);
        self.mux.cond.broadcast(self.mux.io);
        const mux = self.mux;
        mux.mu.unlock(mux.io);
        mux.gpa.destroy(self);
    }
};

pub const VsockMux = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    fd: c.fd_t,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    conns: std.AutoHashMapUnmanaged(u64, *VsockConn) = .empty,
    listeners: std.AutoHashMapUnmanaged(u32, *VsockListener) = .empty,
    next_port: u32 = 49152,
    closed: bool = false,
    rx_thread: ?std.Thread = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, fd: c.fd_t) !*VsockMux {
        const self = try gpa.create(VsockMux);
        self.* = .{ .gpa = gpa, .io = io, .fd = fd };
        self.rx_thread = try std.Thread.spawn(.{}, rxLoop, .{self});
        return self;
    }

    pub fn shutdownAndDestroy(self: *VsockMux) void {
        _ = c.shutdown(self.fd, c.SHUT.RDWR);
        if (self.rx_thread) |th| th.join();
        self.mu.lock(self.io) catch {};
        self.closed = true;
        self.cond.broadcast(self.io);
        self.conns.deinit(self.gpa);
        self.listeners.deinit(self.gpa);
        self.mu.unlock(self.io);
        _ = c.close(self.fd);
        self.gpa.destroy(self);
    }

    /// Listen for incoming guest -> host AF_VSOCK connections (e.g. KWJS_PORT = 1023).
    pub fn listen(self: *VsockMux, host_port: u32) !*VsockListener {
        self.mu.lock(self.io) catch return error.Canceled;
        defer self.mu.unlock(self.io);
        if (self.closed) return error.VsockClosed;
        if (self.listeners.contains(host_port)) return error.AddressInUse;
        const l = try self.gpa.create(VsockListener);
        l.* = .{ .mux = self, .host_port = host_port };
        try self.listeners.put(self.gpa, host_port, l);
        return l;
    }

    fn sendPacketLocked(self: *VsockMux, h: VsockHeader, payload: []const u8) !void {
        const total: u32 = @intCast(VSOCK_HEADER_SIZE + payload.len);
        var prefix: [4 + VSOCK_HEADER_SIZE]u8 = undefined;
        std.mem.writeInt(u32, prefix[0..4], total, .little);
        encodeHeader(h, prefix[4 .. 4 + VSOCK_HEADER_SIZE]);
        try writeAllFd(self.fd, &prefix);
        if (payload.len > 0) try writeAllFd(self.fd, payload);
    }

    fn rxLoop(self: *VsockMux) void {
        var pkt_buf: std.ArrayList(u8) = .empty;
        defer pkt_buf.deinit(self.gpa);

        while (true) {
            var len_le: [4]u8 = undefined;
            readAllFd(self.fd, &len_le) catch break;
            const total: usize = std.mem.readInt(u32, &len_le, .little);
            if (total < VSOCK_HEADER_SIZE or total > 512 * 1024) break;

            pkt_buf.resize(self.gpa, total) catch break;
            readAllFd(self.fd, pkt_buf.items) catch break;

            const h = decodeHeader(pkt_buf.items[0..VSOCK_HEADER_SIZE]);
            const payload = pkt_buf.items[VSOCK_HEADER_SIZE..total];

            self.mu.lock(self.io) catch break;
            if (h.op == VSOCK_OP_REQUEST) {
                if (self.listeners.get(h.dst_port)) |listener| {
                    const key = connKey(h.dst_port, h.src_port);
                    if (!self.conns.contains(key)) {
                        if (self.gpa.create(VsockConn)) |conn| {
                            conn.* = .{
                                .mux = self,
                                .host_port = h.dst_port,
                                .guest_port = h.src_port,
                                .connected = true,
                                .peer_buf_alloc = if (h.buf_alloc > 0) h.buf_alloc else 65536,
                                .peer_fwd_cnt = h.fwd_cnt,
                            };
                            if (self.conns.put(self.gpa, key, conn)) |_| {
                                if (listener.pending.append(self.gpa, conn)) |_| {
                                    self.sendPacketLocked(.{
                                        .src_cid = VSOCK_HOST_CID,
                                        .dst_cid = VSOCK_GUEST_CID,
                                        .src_port = h.dst_port,
                                        .dst_port = h.src_port,
                                        .len = 0,
                                        .type = VSOCK_TYPE_STREAM,
                                        .op = VSOCK_OP_RESPONSE,
                                        .flags = 0,
                                        .buf_alloc = HOST_BUF_ALLOC,
                                        .fwd_cnt = 0,
                                    }, &.{}) catch {};
                                    self.cond.broadcast(self.io);
                                } else |_| {
                                    _ = self.conns.remove(key);
                                    self.gpa.destroy(conn);
                                }
                            } else |_| {
                                self.gpa.destroy(conn);
                            }
                        } else |_| {}
                    }
                } else {
                    self.sendPacketLocked(.{
                        .src_cid = VSOCK_HOST_CID,
                        .dst_cid = VSOCK_GUEST_CID,
                        .src_port = h.dst_port,
                        .dst_port = h.src_port,
                        .len = 0,
                        .type = VSOCK_TYPE_STREAM,
                        .op = VSOCK_OP_RST,
                        .flags = 0,
                        .buf_alloc = 0,
                        .fwd_cnt = 0,
                    }, &.{}) catch {};
                }
            } else if (self.conns.get(connKey(h.dst_port, h.src_port))) |conn| {
                conn.peer_buf_alloc = h.buf_alloc;
                conn.peer_fwd_cnt = h.fwd_cnt;
                switch (h.op) {
                    VSOCK_OP_RESPONSE => {
                        conn.connected = true;
                    },
                    VSOCK_OP_RW => {
                        if (payload.len > 0) {
                            conn.rx_buf.appendSlice(self.gpa, payload) catch {};
                        }
                    },
                    VSOCK_OP_CREDIT_REQUEST => {
                        conn.rx_advertised = conn.rx_fwd_cnt;
                        self.sendPacketLocked(.{
                            .src_cid = VSOCK_HOST_CID,
                            .dst_cid = VSOCK_GUEST_CID,
                            .src_port = conn.host_port,
                            .dst_port = conn.guest_port,
                            .len = 0,
                            .type = VSOCK_TYPE_STREAM,
                            .op = VSOCK_OP_CREDIT_UPDATE,
                            .flags = 0,
                            .buf_alloc = HOST_BUF_ALLOC,
                            .fwd_cnt = conn.rx_fwd_cnt,
                        }, &.{}) catch {};
                    },
                    VSOCK_OP_SHUTDOWN => {
                        if ((h.flags & VSOCK_SHUTDOWN_SEND) != 0) conn.peer_eof = true;
                    },
                    VSOCK_OP_RST => {
                        conn.reset = true;
                        conn.peer_eof = true;
                    },
                    else => {},
                }
                self.cond.broadcast(self.io);
            }
            self.mu.unlock(self.io);
        }

        self.mu.lock(self.io) catch return;
        self.closed = true;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    pub fn connect(self: *VsockMux, guest_port: u32, timeout_ms: u64) !*VsockConn {
        const deadline_ns: i64 = @intCast(timeout_ms * 1_000_000);
        var elapsed_ms: u64 = 0;

        while (elapsed_ms < timeout_ms) {
            self.mu.lock(self.io) catch return error.Canceled;
            if (self.closed) {
                self.mu.unlock(self.io);
                return error.VsockClosed;
            }
            const port = self.next_port;
            self.next_port = if (self.next_port >= 65000) 49152 else self.next_port + 1;

            const conn = try self.gpa.create(VsockConn);
            conn.* = .{
                .mux = self,
                .host_port = port,
                .guest_port = guest_port,
            };
            try self.conns.put(self.gpa, connKey(port, guest_port), conn);
            self.sendPacketLocked(.{
                .src_cid = VSOCK_HOST_CID,
                .dst_cid = VSOCK_GUEST_CID,
                .src_port = port,
                .dst_port = guest_port,
                .len = 0,
                .type = VSOCK_TYPE_STREAM,
                .op = VSOCK_OP_REQUEST,
                .flags = 0,
                .buf_alloc = HOST_BUF_ALLOC,
                .fwd_cnt = 0,
            }, &.{}) catch |err| {
                _ = self.conns.remove(connKey(port, guest_port));
                self.gpa.destroy(conn);
                self.mu.unlock(self.io);
                return err;
            };

            // Wait for RESPONSE or RST (guest listener might still be starting).
            var waited: u64 = 0;
            while (!conn.connected and !conn.reset and !self.closed and waited < 500) {
                self.cond.waitTimeout(self.io, &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
                waited += 50;
            }
            if (conn.connected) {
                self.mu.unlock(self.io);
                return conn;
            }
            const closed = self.closed;
            _ = self.conns.remove(connKey(port, guest_port));
            conn.rx_buf.deinit(self.gpa);
            self.gpa.destroy(conn);
            self.mu.unlock(self.io);

            if (closed) return error.VsockClosed;
            _ = deadline_ns;
            self.io.sleep(.fromMilliseconds(50), .awake) catch {};
            elapsed_ms += waited + 50;
        }
        return error.ConnectTimedOut;
    }
};

// ---- kwtty (port 1022) client protocol ----

pub const TtyExecOptions = struct {
    argv: []const []const u8,
    env: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    timeout_ms: u64 = 15000,
};

fn appendTtyOpt(gpa: std.mem.Allocator, out: *std.ArrayList(u8), tag: u8, val: []const u8) !void {
    try out.append(gpa, tag);
    var lbuf: [2]u8 = undefined;
    std.mem.writeInt(u16, &lbuf, @intCast(val.len), .little);
    try out.appendSlice(gpa, &lbuf);
    try out.appendSlice(gpa, val);
}

pub fn writeTtyFrame(conn: *VsockConn, frame_type: u8, flags: u8, payload: []const u8) !void {
    var hdr: [4]u8 = .{ frame_type, flags, 0, 0 };
    std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .little);
    try conn.writeAll(&hdr);
    if (payload.len > 0) try conn.writeAll(payload);
}

pub const TtyFrame = struct {
    frame_type: u8,
    flags: u8,
    payload: []u8,
};

pub fn readTtyFrame(gpa: std.mem.Allocator, conn: *VsockConn) !TtyFrame {
    var hdr: [4]u8 = undefined;
    try conn.readExact(&hdr);
    const len = std.mem.readInt(u16, hdr[2..4], .little);
    const payload = try gpa.alloc(u8, len);
    errdefer gpa.free(payload);
    if (len > 0) try conn.readExact(payload);
    return .{
        .frame_type = hdr[0],
        .flags = hdr[1],
        .payload = payload,
    };
}

pub fn openTtyPipesSession(gpa: std.mem.Allocator, mux: *VsockMux, opts: TtyExecOptions) !*VsockConn {
    const conn = try mux.connect(TTY_PORT, opts.timeout_ms);
    errdefer conn.close();

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);

    var open_hdr: [10]u8 = undefined;
    std.mem.writeInt(u16, open_hdr[0..2], TTY_VERSION, .little);
    std.mem.writeInt(u16, open_hdr[2..4], 24, .little);
    std.mem.writeInt(u16, open_hdr[4..6], 80, .little);
    std.mem.writeInt(u16, open_hdr[6..8], 0, .little);
    std.mem.writeInt(u16, open_hdr[8..10], 0, .little);
    try payload.appendSlice(gpa, &open_hdr);

    try appendTtyOpt(gpa, &payload, TTY_OPT_PIPES | TTY_OPT_CRITICAL, &.{});
    try appendTtyOpt(gpa, &payload, TTY_OPT_USER, &.{});
    if (opts.cwd) |cwd| {
        if (cwd.len > 0) try appendTtyOpt(gpa, &payload, TTY_OPT_CWD | TTY_OPT_CRITICAL, cwd);
    }
    for (opts.env) |kv| {
        try appendTtyOpt(gpa, &payload, TTY_OPT_ENV, kv);
    }
    for (opts.argv) |arg| {
        try appendTtyOpt(gpa, &payload, TTY_OPT_ARG | TTY_OPT_CRITICAL, arg);
    }

    try writeTtyFrame(conn, TTY_OPEN, 0, payload.items);

    const resp = try readTtyFrame(gpa, conn);
    defer gpa.free(resp.payload);
    if (resp.frame_type == TTY_ERROR) {
        return error.TtyRemoteError;
    }
    if (resp.frame_type != TTY_OPENED) {
        return error.TtyProtocolError;
    }
    return conn;
}

test "vsock header round-trip" {
    var raw: [VSOCK_HEADER_SIZE]u8 = undefined;
    const h: VsockHeader = .{
        .src_cid = VSOCK_HOST_CID,
        .dst_cid = VSOCK_GUEST_CID,
        .src_port = 50000,
        .dst_port = TTY_PORT,
        .len = 128,
        .type = VSOCK_TYPE_STREAM,
        .op = VSOCK_OP_RW,
        .flags = 0,
        .buf_alloc = HOST_BUF_ALLOC,
        .fwd_cnt = 4096,
    };
    encodeHeader(h, &raw);
    const dec = decodeHeader(&raw);
    try std.testing.expectEqual(h.src_cid, dec.src_cid);
    try std.testing.expectEqual(h.dst_cid, dec.dst_cid);
    try std.testing.expectEqual(h.src_port, dec.src_port);
    try std.testing.expectEqual(h.dst_port, dec.dst_port);
    try std.testing.expectEqual(h.len, dec.len);
    try std.testing.expectEqual(h.op, dec.op);
    try std.testing.expectEqual(h.buf_alloc, dec.buf_alloc);
    try std.testing.expectEqual(h.fwd_cnt, dec.fwd_cnt);
}

test "VsockMux listen accepts guest KWJS_PORT connection and relays data" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var sv: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &sv) != 0) return error.SocketPairFailed;
    defer _ = c.close(sv[1]);

    const mux = try VsockMux.init(gpa, io, sv[0]);
    defer mux.shutdownAndDestroy();

    const listener = try mux.listen(KWJS_PORT);
    defer listener.close();

    // Simulate guest sending VSOCK_OP_REQUEST to host port KWJS_PORT (1023)
    var req_pkt: [4 + VSOCK_HEADER_SIZE]u8 = undefined;
    std.mem.writeInt(u32, req_pkt[0..4], VSOCK_HEADER_SIZE, .little);
    encodeHeader(.{
        .src_cid = VSOCK_GUEST_CID,
        .dst_cid = VSOCK_HOST_CID,
        .src_port = 40001,
        .dst_port = KWJS_PORT,
        .len = 0,
        .type = VSOCK_TYPE_STREAM,
        .op = VSOCK_OP_REQUEST,
        .flags = 0,
        .buf_alloc = 65536,
        .fwd_cnt = 0,
    }, req_pkt[4..]);
    try writeAllFd(sv[1], &req_pkt);

    const conn = (try listener.accept(2000)) orelse return error.AcceptTimedOut;
    defer conn.close();
    try std.testing.expectEqual(@as(u32, KWJS_PORT), conn.host_port);
    try std.testing.expectEqual(@as(u32, 40001), conn.guest_port);

    // Host should have sent VSOCK_OP_RESPONSE
    var resp_len_le: [4]u8 = undefined;
    try readAllFd(sv[1], &resp_len_le);
    var resp_hdr_raw: [VSOCK_HEADER_SIZE]u8 = undefined;
    try readAllFd(sv[1], &resp_hdr_raw);
    const resp_hdr = decodeHeader(&resp_hdr_raw);
    try std.testing.expectEqual(@as(u16, VSOCK_OP_RESPONSE), resp_hdr.op);
    try std.testing.expectEqual(@as(u32, KWJS_PORT), resp_hdr.src_port);
    try std.testing.expectEqual(@as(u32, 40001), resp_hdr.dst_port);

    // Guest -> host payload
    const msg = "kwjs-hello";
    var rw_pkt: [4 + VSOCK_HEADER_SIZE + msg.len]u8 = undefined;
    std.mem.writeInt(u32, rw_pkt[0..4], VSOCK_HEADER_SIZE + msg.len, .little);
    encodeHeader(.{
        .src_cid = VSOCK_GUEST_CID,
        .dst_cid = VSOCK_HOST_CID,
        .src_port = 40001,
        .dst_port = KWJS_PORT,
        .len = msg.len,
        .type = VSOCK_TYPE_STREAM,
        .op = VSOCK_OP_RW,
        .flags = 0,
        .buf_alloc = 65536,
        .fwd_cnt = 0,
    }, rw_pkt[4 .. 4 + VSOCK_HEADER_SIZE]);
    @memcpy(rw_pkt[4 + VSOCK_HEADER_SIZE ..], msg);
    try writeAllFd(sv[1], &rw_pkt);

    var got: [msg.len]u8 = undefined;
    try conn.readExact(&got);
    try std.testing.expectEqualStrings(msg, &got);
}
