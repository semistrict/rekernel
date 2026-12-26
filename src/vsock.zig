// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// The host's end of a guest's AF_VSOCK (kwvsock): all connections, over the one descriptor that an image has for them
// (--vsock-fd). What goes over it are packets of virtio-vsock, each after its length.
//
// The guest is not trusted: what it can make this process keep has bounds, and what breaks the rules of a connection
// costs it that connection.

const std = @import("std");
const c = std.c;
const fds = @import("fds.zig");

pub const host_cid: u64 = 2;
pub const guest_cid: u64 = 3;
pub const header_size: usize = 44;

/// Of a connection: what the guest may send before the host has taken it.
const buffer_size: u32 = 256 * 1024;
/// With its header, a packet is no more than what the guest's driver takes (KWVSOCK_RX_MAX, about 32448).
const max_data: usize = 24 * 1024;
const max_packet: usize = 512 * 1024;
/// Of what waits for the descriptor: more data than the one waits for room, and so do answers to the guest beyond the
/// other, for which it is not listened to.
const max_waiting_data: usize = 256 * 1024;
const max_waiting: usize = 1024 * 1024;

const stream_type: u16 = 1;
const shutdown_both: u32 = 3;
const shutdown_send: u32 = 2;

pub const Operation = enum(u16) {
    request = 1,
    response = 2,
    reset = 3,
    shutdown = 4,
    data = 5,
    credit_update = 6,
    credit_request = 7,
    _,
};

pub const Header = struct {
    src_cid: u64,
    dst_cid: u64,
    src_port: u32,
    dst_port: u32,
    len: u32,
    type: u16,
    op: Operation,
    flags: u32,
    buf_alloc: u32,
    fwd_cnt: u32,
};

pub fn encodeHeader(h: Header, out: *[header_size]u8) void {
    std.mem.writeInt(u64, out[0..8], h.src_cid, .little);
    std.mem.writeInt(u64, out[8..16], h.dst_cid, .little);
    std.mem.writeInt(u32, out[16..20], h.src_port, .little);
    std.mem.writeInt(u32, out[20..24], h.dst_port, .little);
    std.mem.writeInt(u32, out[24..28], h.len, .little);
    std.mem.writeInt(u16, out[28..30], h.type, .little);
    std.mem.writeInt(u16, out[30..32], @backingInt(h.op), .little);
    std.mem.writeInt(u32, out[32..36], h.flags, .little);
    std.mem.writeInt(u32, out[36..40], h.buf_alloc, .little);
    std.mem.writeInt(u32, out[40..44], h.fwd_cnt, .little);
}

pub fn decodeHeader(buf: *const [header_size]u8) Header {
    return .{
        .src_cid = std.mem.readInt(u64, buf[0..8], .little),
        .dst_cid = std.mem.readInt(u64, buf[8..16], .little),
        .src_port = std.mem.readInt(u32, buf[16..20], .little),
        .dst_port = std.mem.readInt(u32, buf[20..24], .little),
        .len = std.mem.readInt(u32, buf[24..28], .little),
        .type = std.mem.readInt(u16, buf[28..30], .little),
        .op = @fromBackingInt(std.mem.readInt(u16, buf[30..32], .little)),
        .flags = std.mem.readInt(u32, buf[32..36], .little),
        .buf_alloc = std.mem.readInt(u32, buf[36..40], .little),
        .fwd_cnt = std.mem.readInt(u32, buf[40..44], .little),
    };
}

/// For one thread that reads and one that writes. close() is after both.
pub const Connection = struct {
    mux: *Mux,
    host_port: u32,
    guest_port: u32,
    state: enum { opening, open, over } = .opening,
    /// The guest does not send any more.
    at_end: bool = false,
    /// Nor does it read, and waits for the host to be done as well.
    guest_is_done: bool = false,

    // As virtio-vsock counts them: all bytes since the start, modulo 2^32.
    sent: u32 = 0,
    guest_took: u32 = 0,
    guest_buffer: u32 = 0,
    took: u32 = 0,
    /// Of `took`, what the guest knows of.
    told: u32 = 0,

    /// A ring.
    received: *[buffer_size]u8,
    received_at: u32 = 0,
    received_len: u32 = 0,

    /// Waits for some. 0: there is no more to come.
    pub fn read(self: *Connection, out: []u8) usize {
        const mux = self.mux;
        mux.lock();
        defer mux.unlock();
        while (self.received_len == 0) {
            if (self.at_end or self.state == .over or mux.closed) return 0;
            mux.wait();
        }
        const len: u32 = @intCast(@min(out.len, self.received_len));
        const first = @min(len, buffer_size - self.received_at);
        @memcpy(out[0..first], self.received[self.received_at..][0..first]);
        @memcpy(out[first..len], self.received[0 .. len - first]);
        self.received_at = (self.received_at + len) % buffer_size;
        self.received_len -= len;
        self.took +%= len;
        if (self.took -% self.told >= buffer_size / 2) self.send(.credit_update, 0, "");
        return len;
    }

    pub fn writeAll(self: *Connection, data: []const u8) error{ConnectionReset}!void {
        const mux = self.mux;
        mux.lock();
        defer mux.unlock();
        var rest = data;
        var has_asked = false;
        while (rest.len > 0) {
            if (self.state == .over or mux.closed) return error.ConnectionReset;
            const room = self.guest_buffer -| (self.sent -% self.guest_took);
            if (room == 0 and !has_asked) {
                self.send(.credit_request, 0, "");
                has_asked = true;
            }
            if (room == 0 or mux.waiting.items.len > max_waiting_data) {
                mux.wait();
                continue;
            }
            has_asked = false;
            const len: u32 = @intCast(@min(rest.len, max_data, room));
            self.send(.data, 0, rest[0..len]);
            self.sent +%= len;
            rest = rest[len..];
        }
    }

    /// Ends the connection for both, whatever is under way: who reads or writes finds it over.
    pub fn hangUp(self: *Connection) void {
        self.mux.lock();
        defer self.mux.unlock();
        self.end();
    }

    pub fn close(self: *Connection) void {
        const mux = self.mux;
        mux.lock();
        defer mux.unlock();
        self.end();
        mux.forget(self);
    }

    fn end(self: *Connection) void {
        if (self.state == .over) return;
        if (self.guest_is_done) self.send(.reset, 0, "") else self.send(.shutdown, shutdown_both, "");
        self.state = .over;
        self.mux.changed.broadcast(self.mux.io);
    }

    fn send(self: *Connection, op: Operation, flags: u32, data: []const u8) void {
        self.told = self.took;
        self.mux.send(.{
            .src_cid = host_cid,
            .dst_cid = guest_cid,
            .src_port = self.host_port,
            .dst_port = self.guest_port,
            .len = @intCast(data.len),
            .type = stream_type,
            .op = op,
            .flags = flags,
            .buf_alloc = buffer_size,
            .fwd_cnt = self.took,
        }, data);
    }

    fn receive(self: *Connection, header: Header, data: []const u8) void {
        self.guest_buffer = header.buf_alloc;
        self.guest_took = header.fwd_cnt;
        switch (header.op) {
            .response => if (self.state == .opening) {
                self.state = .open;
            },
            .data => {
                if (data.len > buffer_size - self.received_len) {
                    self.send(.reset, 0, "");
                    self.state = .over;
                    return;
                }
                const len: u32 = @intCast(data.len);
                const at = (self.received_at + self.received_len) % buffer_size;
                const first = @min(len, buffer_size - at);
                @memcpy(self.received[at..][0..first], data[0..first]);
                @memcpy(self.received[0 .. len - first], data[first..]);
                self.received_len += len;
            },
            .credit_request => self.send(.credit_update, 0, ""),
            .shutdown => {
                self.at_end = self.at_end or header.flags & shutdown_send != 0;
                self.guest_is_done = self.guest_is_done or header.flags & shutdown_both == shutdown_both;
            },
            .reset => self.state = .over,
            else => {},
        }
    }
};

/// Takes the connections that the guest makes to a port of the host.
pub const Listener = struct {
    mux: *Mux,
    port: u32,
    pending: [16]*Connection = undefined,
    pending_len: usize = 0,

    /// Null: the guest is gone.
    pub fn accept(self: *Listener) ?*Connection {
        const mux = self.mux;
        mux.lock();
        defer mux.unlock();
        while (self.pending_len == 0) {
            if (mux.closed) return null;
            mux.wait();
        }
        const connection = self.pending[0];
        self.pending_len -= 1;
        std.mem.copyForwards(*Connection, self.pending[0..self.pending_len], self.pending[1..][0..self.pending_len]);
        return connection;
    }

    pub fn close(self: *Listener) void {
        const mux = self.mux;
        mux.lock();
        defer mux.unlock();
        _ = mux.listeners.remove(self.port);
        for (self.pending[0..self.pending_len]) |connection| {
            connection.end();
            mux.forget(connection);
        }
        mux.gpa.destroy(self);
    }

    fn offer(self: *Listener, header: Header) void {
        const mux = self.mux;
        if (self.pending_len == self.pending.len) return mux.refuse(header);
        const connection = mux.newConnection(self.port, header.src_port) catch return mux.refuse(header);
        connection.state = .open;
        connection.guest_buffer = header.buf_alloc;
        connection.guest_took = header.fwd_cnt;
        connection.send(.response, 0, "");
        self.pending[self.pending_len] = connection;
        self.pending_len += 1;
    }
};

/// One thread reads the descriptor and one writes it. Neither waits for the other, for the guest may not read until it
/// could write.
pub const Mux = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    fd: c.fd_t,
    mutex: std.Io.Mutex = .init,
    /// Anything of what the mutex is for.
    changed: std.Io.Condition = .init,
    connections: std.AutoHashMapUnmanaged(u64, *Connection) = .empty,
    listeners: std.AutoHashMapUnmanaged(u32, *Listener) = .empty,
    next_port: u32 = first_port,
    /// Packets for the thread that writes.
    waiting: std.ArrayList(u8) = .empty,
    closed: bool = false,
    reader: std.Thread = undefined,
    writer: std.Thread = undefined,

    const first_port = 49152;

    /// Takes `fd`.
    pub fn create(gpa: std.mem.Allocator, io: std.Io, fd: c.fd_t) !*Mux {
        const self = try gpa.create(Mux);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .fd = fd };
        self.reader = try std.Thread.spawn(.{}, readPackets, .{self});
        errdefer {
            _ = c.shutdown(fd, c.SHUT.RDWR);
            self.reader.join();
        }
        self.writer = try std.Thread.spawn(.{}, writePackets, .{self});
        return self;
    }

    /// After all connections and listeners are closed.
    pub fn destroy(self: *Mux) void {
        _ = c.shutdown(self.fd, c.SHUT.RDWR);
        self.lock();
        self.close();
        self.unlock();
        self.reader.join();
        self.writer.join();
        _ = c.close(self.fd);
        self.connections.deinit(self.gpa);
        self.listeners.deinit(self.gpa);
        self.waiting.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn listen(self: *Mux, port: u32) !*Listener {
        self.lock();
        defer self.unlock();
        const entry = try self.listeners.getOrPut(self.gpa, port);
        if (entry.found_existing) return error.AddressInUse;
        errdefer _ = self.listeners.remove(port);
        entry.value_ptr.* = try self.gpa.create(Listener);
        entry.value_ptr.*.* = .{ .mux = self, .port = port };
        return entry.value_ptr.*;
    }

    /// Who is to listen in the guest may only be about to: this tries for as long as `patience`.
    pub fn connect(self: *Mux, guest_port: u32, patience: std.Io.Duration) !*Connection {
        const clock: std.Io.Clock = .awake;
        const start = clock.now(self.io);
        while (true) {
            if (try self.tryConnect(guest_port)) |connection| return connection;
            if (start.durationTo(clock.now(self.io)).nanoseconds >= patience.nanoseconds) return error.NoAnswer;
            self.io.sleep(.fromMilliseconds(10), clock) catch return error.NoAnswer;
        }
    }

    fn tryConnect(self: *Mux, guest_port: u32) !?*Connection {
        self.lock();
        defer self.unlock();
        while (self.connections.contains(key(self.next_port, guest_port))) self.advancePort();
        const connection = try self.newConnection(self.next_port, guest_port);
        self.advancePort();
        connection.send(.request, 0, "");
        // A guest that has no driver yet does not refuse. So this asks again after a while.
        const clock: std.Io.Clock = .awake;
        const until = clock.now(self.io).addDuration(.fromMilliseconds(200));
        while (connection.state == .opening and !self.closed) {
            self.changed.waitTimeout(self.io, &self.mutex, .{ .deadline = until.withClock(clock) }) catch break;
        }
        if (connection.state == .open) return connection;
        self.forget(connection);
        return if (self.closed) error.GuestGone else null;
    }

    fn advancePort(self: *Mux) void {
        self.next_port = if (self.next_port == std.math.maxInt(u16)) first_port else self.next_port + 1;
    }

    // All of what follows is for who has the mutex, but for the two threads.

    fn key(host_port: u32, guest_port: u32) u64 {
        return @as(u64, host_port) << 32 | guest_port;
    }

    fn newConnection(self: *Mux, host_port: u32, guest_port: u32) !*Connection {
        const connection = try self.gpa.create(Connection);
        errdefer self.gpa.destroy(connection);
        const received = try self.gpa.create([buffer_size]u8);
        errdefer self.gpa.destroy(received);
        connection.* = .{ .mux = self, .host_port = host_port, .guest_port = guest_port, .received = received };
        try self.connections.putNoClobber(self.gpa, key(host_port, guest_port), connection);
        return connection;
    }

    fn forget(self: *Mux, connection: *Connection) void {
        _ = self.connections.remove(key(connection.host_port, connection.guest_port));
        self.gpa.destroy(connection.received);
        self.gpa.destroy(connection);
    }

    fn send(self: *Mux, header: Header, data: []const u8) void {
        if (self.closed) return;
        self.waiting.ensureUnusedCapacity(self.gpa, 4 + header_size + data.len) catch return self.close();
        var prefix: [4 + header_size]u8 = undefined;
        std.mem.writeInt(u32, prefix[0..4], @intCast(header_size + data.len), .little);
        encodeHeader(header, prefix[4..]);
        self.waiting.appendSliceAssumeCapacity(&prefix);
        self.waiting.appendSliceAssumeCapacity(data);
        self.changed.broadcast(self.io);
    }

    /// There is no such connection, or will not be.
    fn refuse(self: *Mux, header: Header) void {
        self.send(.{
            .src_cid = host_cid,
            .dst_cid = guest_cid,
            .src_port = header.dst_port,
            .dst_port = header.src_port,
            .len = 0,
            .type = stream_type,
            .op = .reset,
            .flags = 0,
            .buf_alloc = 0,
            .fwd_cnt = 0,
        }, "");
    }

    fn receive(self: *Mux, packet: []const u8) void {
        const header = decodeHeader(packet[0..header_size]);
        if (self.connections.get(key(header.dst_port, header.src_port))) |connection| {
            connection.receive(header, packet[header_size..]);
        } else if (header.op == .request and self.listeners.contains(header.dst_port)) {
            self.listeners.get(header.dst_port).?.offer(header);
        } else if (header.op != .reset) {
            self.refuse(header);
        }
        self.changed.broadcast(self.io);
    }

    fn readPackets(self: *Mux) void {
        defer {
            self.lock();
            self.close();
            self.unlock();
        }
        const packet = self.gpa.alloc(u8, max_packet) catch return;
        defer self.gpa.free(packet);
        while (true) {
            var len_bytes: [4]u8 = undefined;
            fds.read(self.fd, &len_bytes) catch return;
            const len = std.mem.readInt(u32, &len_bytes, .little);
            if (len < header_size or len > max_packet) return;
            fds.read(self.fd, packet[0..len]) catch return;

            self.lock();
            defer self.unlock();
            while (self.waiting.items.len > max_waiting and !self.closed) self.wait();
            self.receive(packet[0..len]);
        }
    }

    fn writePackets(self: *Mux) void {
        var batch: std.ArrayList(u8) = .empty;
        defer batch.deinit(self.gpa);
        while (true) {
            {
                self.lock();
                defer self.unlock();
                while (self.waiting.items.len == 0 and !self.closed) self.wait();
                if (self.closed) return;
                std.mem.swap(std.ArrayList(u8), &batch, &self.waiting);
                self.changed.broadcast(self.io);
            }
            // If that fails, the guest is gone, which the other thread finds too.
            fds.write(self.fd, batch.items) catch return;
            batch.clearRetainingCapacity();
        }
    }

    fn close(self: *Mux) void {
        self.closed = true;
        self.changed.broadcast(self.io);
    }

    fn lock(self: *Mux) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Mux) void {
        self.mutex.unlock(self.io);
    }

    fn wait(self: *Mux) void {
        self.changed.waitUncancelable(self.io, &self.mutex);
    }
};

test "a header is the same after it was encoded" {
    var raw: [header_size]u8 = undefined;
    const header: Header = .{
        .src_cid = host_cid,
        .dst_cid = guest_cid,
        .src_port = 50000,
        .dst_port = 1022,
        .len = 128,
        .type = stream_type,
        .op = .data,
        .flags = 0,
        .buf_alloc = buffer_size,
        .fwd_cnt = 4096,
    };
    encodeHeader(header, &raw);
    try std.testing.expectEqual(header, decodeHeader(&raw));
}

/// The other end of the descriptor, in the tests.
const TestGuest = struct {
    fd: c.fd_t,

    fn start() !struct { TestGuest, *Mux } {
        var ends: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends) != 0) return error.NoSocketPair;
        return .{ .{ .fd = ends[1] }, try Mux.create(std.testing.allocator, std.testing.io, ends[0]) };
    }

    fn send(self: TestGuest, from: u32, to: u32, op: Operation, flags: u32, data: []const u8) !void {
        var prefix: [4 + header_size]u8 = undefined;
        std.mem.writeInt(u32, prefix[0..4], @intCast(header_size + data.len), .little);
        encodeHeader(.{
            .src_cid = guest_cid,
            .dst_cid = host_cid,
            .src_port = from,
            .dst_port = to,
            .len = @intCast(data.len),
            .type = stream_type,
            .op = op,
            .flags = flags,
            .buf_alloc = 1000,
            .fwd_cnt = 0,
        }, prefix[4..]);
        try fds.write(self.fd, &prefix);
        try fds.write(self.fd, data);
    }

    fn receive(self: TestGuest, data: []u8) !struct { Header, []u8 } {
        var prefix: [4 + header_size]u8 = undefined;
        try fds.read(self.fd, &prefix);
        const header = decodeHeader(prefix[4..]);
        try fds.read(self.fd, data[0..header.len]);
        return .{ header, data[0..header.len] };
    }

    /// Accepts one connection, of which it returns the host's port.
    fn accept(self: TestGuest, port: u32) !u32 {
        const request, _ = try self.receive(&.{});
        try std.testing.expectEqual(Operation.request, request.op);
        try std.testing.expectEqual(port, request.dst_port);
        try self.send(port, request.src_port, .response, 0, "");
        return request.src_port;
    }
};

test "a connection to the guest, whose room it does not exceed" {
    const guest, const mux = try TestGuest.start();
    defer _ = c.close(guest.fd);
    defer mux.destroy();
    var accepting = std.testing.io.async(TestGuest.accept, .{ guest, 7 });
    const connection = try mux.connect(7, .fromSeconds(10));
    defer connection.close();
    const port = try accepting.await(std.testing.io);

    const writer = try std.Thread.spawn(.{}, struct {
        fn write(to: *Connection) void {
            to.writeAll(&@as([1500]u8, @splat('x'))) catch {};
        }
    }.write, .{connection});
    defer writer.join();
    var data: [2000]u8 = undefined;
    _, const first = try guest.receive(&data);
    try std.testing.expectEqual(1000, first.len);
    const question, _ = try guest.receive(&data);
    try std.testing.expectEqual(Operation.credit_request, question.op);

    try guest.send(7, port, .data, 0, "text");
    try std.testing.expectEqualStrings("text", data[0..connection.read(&data)]);
    try guest.send(7, port, .shutdown, shutdown_send, "");
    try std.testing.expectEqual(0, connection.read(&data));
    connection.hangUp();
    const end, _ = try guest.receive(&data);
    try std.testing.expectEqual(Operation.shutdown, end.op);
}

test "a guest that sends more than there is room for loses the connection" {
    const guest, const mux = try TestGuest.start();
    defer _ = c.close(guest.fd);
    defer mux.destroy();
    var accepting = std.testing.io.async(TestGuest.accept, .{ guest, 7 });
    const connection = try mux.connect(7, .fromSeconds(10));
    defer connection.close();
    const port = try accepting.await(std.testing.io);

    const block: [64 * 1024]u8 = @splat('x');
    for (0..5) |_| try guest.send(7, port, .data, 0, &block);
    const answer, _ = try guest.receive(&.{});
    try std.testing.expectEqual(Operation.reset, answer.op);
    try std.testing.expectError(error.ConnectionReset, connection.writeAll("x"));
}

test "a connection from the guest" {
    const guest, const mux = try TestGuest.start();
    defer _ = c.close(guest.fd);
    defer mux.destroy();
    const listener = try mux.listen(1023);
    defer listener.close();

    try guest.send(40001, 1023, .request, 0, "");
    const connection = listener.accept().?;
    defer connection.close();
    const response, _ = try guest.receive(&.{});
    try std.testing.expectEqual(Operation.response, response.op);
    try std.testing.expectEqual(40001, response.dst_port);
    try guest.send(40001, 1023, .data, 0, "text");
    var data: [10]u8 = undefined;
    try std.testing.expectEqualStrings("text", data[0..connection.read(&data)]);

    // Nobody listens there.
    try guest.send(40002, 1024, .request, 0, "");
    const refusal, _ = try guest.receive(&.{});
    try std.testing.expectEqual(Operation.reset, refusal.op);
    try std.testing.expectEqual(40002, refusal.dst_port);
}

test "a guest that has ended" {
    const guest, const mux = try TestGuest.start();
    defer mux.destroy();
    _ = c.close(guest.fd);
    try std.testing.expectError(error.GuestGone, mux.connect(7, .fromSeconds(10)));
}
