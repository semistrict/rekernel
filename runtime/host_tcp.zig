// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// TCP connections of the guest that are sockets of the host (the guest's side: net/ipv4/kwtcp.c). The guest's
// kernel has a socket for each of them too, which programs use, but the host's kernel does the protocol.
//
// The process is in its sandbox when the guest runs, where it cannot open sockets. Connections from outside come
// from the listeners of the published ports, which are older than the sandbox. For those to outside, a broker
// (kwnet_broker.zig) that is not in the sandbox looks at the rules, connects, and passes the socket on.
//
// Nothing here waits, but `wait`: a CPU of the guest that has nothing else to do calls it, one at a time, and it
// returns what has happened to any connection. An event says that something came or that there is room again, once
// for each time, not for as long as it is so. So who finds nothing waits for the next event, and never misses one.
// If all CPUs have something to do, another thread watches for events with `waitForMissed`, and interrupts one.
//
// All that the guest's kernel says is unchecked: any handle can be stale or none, and all CPUs call at once.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const linux = std.os.linux;
const descriptors = @import("descriptors.zig");
const fd_passing = @import("fd_passing.zig");
const is_linux = builtin.os.tag == .linux;

/// What the guest's kernel knows a connection by, and what it calls it in events: `port_event` and the number of a
/// published port, or the number that it chose, which is less.
pub const Event = extern struct { id: u32, what: u32 };
pub const port_event: u32 = 1 << 31;

/// `Event.what`.
pub const What = struct {
    pub const readable: u32 = 1 << 0;
    pub const writable: u32 = 1 << 1;
    /// The other side has ended its half.
    pub const ended: u32 = 1 << 2;
    /// `takeError` says which.
    pub const failed: u32 = 1 << 3;
};

/// To the broker, whose answer has the socket, already connecting, or an error. The socket does not wait: O_NONBLOCK.
pub const Request = extern struct { handle: u32, address: [4]u8, port: u16, unused: u16 = 0 };
pub const Answer = extern struct { handle: u32, @"error": u32 };

/// Of the host's. `linuxNumber` is what the guest calls it.
pub const Error = c.E;

pub fn linuxNumber(err: Error) i32 {
    @setEvalBranchQuota(10_000);
    if (is_linux) return @backingInt(err);
    inline for (@typeInfo(linux.E).@"enum".field_names) |name| {
        if (@hasField(c.E, name) and err == @field(c.E, name)) return @backingInt(@field(linux.E, name));
    }
    return @backingInt(linux.E.IO);
}

pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, failed: Error };
}

fn lastError(comptime T: type) Result(T) {
    return .{ .failed = @fromBackingInt(@intCast(c._errno().*)) };
}

const Connection = struct {
    state: std.atomic.Value(State) = .init(.{}),
    /// -1 before the broker's answer.
    socket: std.atomic.Value(c_int) = .init(-1),
    id: u32 = 0,
    /// The broker's, if there is no socket.
    refusal: std.atomic.Value(u16) = .init(0),
    /// In the list of the free, or of the refused.
    next: ?u16 = null,

    const State = packed struct(u32) {
        /// The guest's, and those of the calls that use the socket now. The last one closes it.
        references: u16 = 0,
        /// Of the handles that name this place.
        generation: u15 = 0,
        closing: bool = false,
    };
};

const Handle = packed struct(u32) {
    index: u16,
    generation: u15,
    unused: u1 = 0,
};

pub const HostTcp = struct {
    /// Places for them, of which the first `used` ever had one.
    connections: []Connection,
    used: std.atomic.Value(u32) = .init(0),
    /// For the two lists.
    lists_mutex: std.atomic.Mutex = .unlocked,
    first_free: ?u16 = null,
    /// By the broker. The list has a reference to each, until an event says it.
    first_refused: ?u16 = null,
    listeners: []const c_int,
    /// Null: nothing outside can be reached.
    broker: ?fd_passing.Taker,
    answers_mutex: std.atomic.Mutex = .unlocked,
    poller: Poller,
    /// The CPU in `wait`, or nobody.
    waiting: std.atomic.Value(u32) = .init(nobody),

    const nobody = std.math.maxInt(u32);

    pub const max_connections = 1 << 16;

    /// Before the sandbox. The descriptors stay the caller's.
    pub fn init(listeners: []const c_int, broker: ?fd_passing.Taker) error{ OutOfMemory, NoPoller }!HostTcp {
        const connections = try std.heap.page_allocator.alloc(Connection, max_connections);
        errdefer std.heap.page_allocator.free(connections);
        var poller = Poller.init() catch return error.NoPoller;
        errdefer poller.deinit();
        for (listeners, 0..) |listener, port| {
            // Its connections have that from it. What the guest sends at once shall go at once.
            const on: c_int = 1;
            _ = c.setsockopt(listener, c.IPPROTO.TCP, c.TCP.NODELAY, &on, @sizeOf(c_int));
            if (!poller.add(listener, .of(.connection, port_event | @as(u32, @intCast(port))), .listener)) return error.NoPoller;
        }
        if (broker) |it| if (!poller.add(it.socket, .of(.broker, 0), .always)) return error.NoPoller;
        return .{ .connections = connections, .listeners = listeners, .broker = broker, .poller = poller };
    }

    pub fn deinit(self: *HostTcp) void {
        for (self.connections[0..self.used.raw]) |*connection| {
            const socket = connection.socket.load(.acquire);
            if (connection.state.load(.acquire).references > 0 and socket >= 0) _ = c.close(socket);
        }
        self.poller.deinit();
        std.heap.page_allocator.free(self.connections);
    }

    // ---- Handles ----

    fn takePlace(self: *HostTcp) ?u16 {
        lock(&self.lists_mutex);
        defer self.lists_mutex.unlock();
        if (self.first_free) |index| {
            self.first_free = self.connections[index].next;
            return index;
        }
        const index = self.used.raw;
        if (index == self.connections.len) return null;
        self.connections[index] = .{};
        self.used.store(index + 1, .release);
        return @intCast(index);
    }

    fn create(self: *HostTcp, id: u32) ?Handle {
        return self.createWithRefs(id, 1);
    }

    fn createWithRefs(self: *HostTcp, id: u32, refs: u16) ?Handle {
        const index = self.takePlace() orelse return null;
        const connection = &self.connections[index];
        connection.id = id;
        connection.socket.store(-1, .monotonic);
        connection.refusal.store(0, .monotonic);
        const generation = connection.state.load(.monotonic).generation +% 1;
        connection.state.store(.{ .references = refs, .generation = generation }, .release);
        return .{ .index = index, .generation = generation };
    }

    /// Whose it is until `release`.
    fn acquire(self: *HostTcp, handle: u32) ?*Connection {
        const it: Handle = @bitCast(handle);
        if (it.index >= self.used.load(.acquire)) return null;
        const connection = &self.connections[it.index];
        var state = connection.state.load(.monotonic);
        while (true) {
            if (state.references == 0 or state.closing or state.generation != it.generation or it.unused != 0) return null;
            var more = state;
            more.references += 1;
            state = connection.state.cmpxchgWeak(state, more, .acquire, .monotonic) orelse return connection;
        }
    }

    fn release(self: *HostTcp, connection: *Connection) void {
        var state = connection.state.load(.monotonic);
        while (true) {
            var less = state;
            less.references -= 1;
            state = connection.state.cmpxchgWeak(state, less, .acq_rel, .monotonic) orelse break;
        }
        if (state.references > 1) return;
        const socket = connection.socket.load(.acquire);
        // Which ends the events for it as well.
        if (socket >= 0) _ = c.close(socket);
        lock(&self.lists_mutex);
        defer self.lists_mutex.unlock();
        connection.next = self.first_free;
        self.first_free = self.indexOf(connection);
    }

    fn indexOf(self: *const HostTcp, connection: *const Connection) u16 {
        return @intCast((@intFromPtr(connection) - @intFromPtr(self.connections.ptr)) / @sizeOf(Connection));
    }

    const Use = struct { connection: *Connection, socket: c_int };

    fn use(self: *HostTcp, handle: u32) Result(Use) {
        const connection = self.acquire(handle) orelse return .{ .failed = .BADF };
        const socket = connection.socket.load(.acquire);
        if (socket >= 0) return .{ .ok = .{ .connection = connection, .socket = socket } };
        self.release(connection);
        return .{ .failed = .AGAIN };
    }

    /// The events of `connection` begin.
    fn attach(self: *HostTcp, connection: *Connection, socket: c_int) bool {
        const on: c_int = 1;
        // The guest's programs decide what to send at once, and what later.
        _ = c.setsockopt(socket, c.IPPROTO.TCP, tcp_nodelay, &on, @sizeOf(c_int));
        if (!is_linux) _ = c.setsockopt(socket, c.SOL.SOCKET, c.SO.NOSIGPIPE, &on, @sizeOf(c_int));
        connection.socket.store(socket, .release);
        return self.poller.add(socket, .of(.connection, connection.id), .connection);
    }

    // ---- What the guest's kernel can do ----

    /// Begin to connect. An event says when that is done, or that it failed.
    pub fn connect(self: *HostTcp, id: u32, address: [4]u8, port: u16) Result(u32) {
        const broker = self.broker orelse return .{ .failed = .NETUNREACH };
        const handle = self.create(id) orelse return .{ .failed = .MFILE };
        const request: Request = .{ .handle = @bitCast(handle), .address = address, .port = port };
        while (true) {
            const sent = broker.send(request, .now) catch {
                _ = self.close(@bitCast(handle), true);
                return .{ .failed = .NETUNREACH };
            };
            if (sent) break;
            // The broker may wait in turn, for room for its answers. The CPU in `wait` has to hear of them.
            self.takeAnswers(broker);
            self.poller.wake();
            var either = [_]c.pollfd{.{ .fd = broker.socket, .events = c.POLL.IN | c.POLL.OUT, .revents = 0 }};
            _ = c.poll(&either, either.len, -1);
        }
        return .{ .ok = @bitCast(handle) };
    }

    pub const Accepted = struct { handle: u32, address: [4]u8, port: u16 };

    /// The next connection to a published port. AGAIN: none now.
    pub fn accept(self: *HostTcp, listener: u32, id: u32) Result(Accepted) {
        if (listener >= self.listeners.len) return .{ .failed = .BADF };
        var from: c.sockaddr.in = undefined;
        const socket = while (true) {
            var len: c.socklen_t = @sizeOf(c.sockaddr.in);
            const fd = if (is_linux)
                c.accept4(self.listeners[listener], @ptrCast(&from), &len, c.SOCK.CLOEXEC | c.SOCK.NONBLOCK)
            else
                c.accept(self.listeners[listener], @ptrCast(&from), &len);
            if (fd >= 0) break fd;
            switch (@as(Error, @fromBackingInt(@intCast(c._errno().*)))) {
                .INTR, .CONNABORTED => continue,
                else => |err| return .{ .failed = err },
            }
        };
        if (!is_linux) descriptors.setNonBlocking(socket);
        // Hold our own reference across attach() so a concurrent close() on another CPU
        // cannot free or recycle this slot before attach() finishes.
        const handle = self.createWithRefs(id, 2) orelse {
            _ = c.close(socket);
            return .{ .failed = .MFILE };
        };
        const connection = &self.connections[handle.index];
        defer self.release(connection);
        if (!self.attach(connection, socket)) {
            _ = self.close(@bitCast(handle), true);
            return .{ .failed = .NOMEM };
        }
        return .{ .ok = .{ .handle = @bitCast(handle), .address = @bitCast(from.addr), .port = std.mem.bigToNative(u16, from.port) } };
    }

    pub fn send(self: *HostTcp, handle: u32, data: []const u8) Result(usize) {
        const it = switch (self.use(handle)) {
            .ok => |it| it,
            .failed => |err| return .{ .failed = err },
        };
        defer self.release(it.connection);
        while (true) {
            const n = c.send(it.socket, data.ptr, data.len, if (is_linux) c.MSG.NOSIGNAL else 0);
            if (n >= 0) return .{ .ok = @intCast(n) };
            if (c._errno().* != @backingInt(Error.INTR)) return lastError(usize);
        }
    }

    pub const Keep = enum { take, peek };

    /// 0 at the end of what the other side sends.
    pub fn receive(self: *HostTcp, handle: u32, buffer: []u8, keep: Keep) Result(usize) {
        const it = switch (self.use(handle)) {
            .ok => |it| it,
            .failed => |err| return .{ .failed = err },
        };
        defer self.release(it.connection);
        const flags: c_int = switch (keep) {
            .take => 0,
            .peek => c.MSG.PEEK,
        };
        while (true) {
            const n = c.recv(it.socket, buffer.ptr, buffer.len, flags);
            if (n >= 0) return .{ .ok = @intCast(n) };
            if (c._errno().* != @backingInt(Error.INTR)) return lastError(usize);
        }
    }

    /// How many bytes `receive` could return now.
    pub fn unread(self: *HostTcp, handle: u32) Result(usize) {
        const it = switch (self.use(handle)) {
            .ok => |it| it,
            .failed => |err| return .{ .failed = err },
        };
        defer self.release(it.connection);
        if (is_linux) {
            // Which copies nothing.
            const n = c.recv(it.socket, null, std.math.maxInt(i32), c.MSG.PEEK | c.MSG.TRUNC);
            return .{ .ok = if (n > 0) @intCast(n) else 0 };
        }
        var n: c_int = 0;
        var len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(it.socket, c.SOL.SOCKET, c.SO.NREAD, &n, &len) != 0) return .{ .ok = 0 };
        return .{ .ok = @intCast(@max(n, 0)) };
    }

    /// Send no more.
    pub fn end(self: *HostTcp, handle: u32) void {
        const it = switch (self.use(handle)) {
            .ok => |it| it,
            .failed => return,
        };
        defer self.release(it.connection);
        _ = c.shutdown(it.socket, c.SHUT.WR);
    }

    /// The guest is done with it. The host still sends what it has, unless the guest wants to `abort`.
    pub fn close(self: *HostTcp, handle: u32, abort: bool) bool {
        const connection = self.acquire(handle) orelse return false;
        defer self.release(connection);
        const socket = connection.socket.load(.acquire);
        if (abort and socket >= 0) {
            const at_once: c.linger = .{ .onoff = 1, .linger = 0 };
            _ = c.setsockopt(socket, c.SOL.SOCKET, c.SO.LINGER, &at_once, @sizeOf(c.linger));
        }
        // Two CPUs may do this at once, but only one has the guest's reference.
        var state = connection.state.load(.monotonic);
        while (!state.closing) {
            var closing = state;
            closing.closing = true;
            state = connection.state.cmpxchgWeak(state, closing, .acq_rel, .monotonic) orelse {
                self.release(connection);
                return true;
            };
        }
        return false;
    }

    pub const KeepAlive = struct { idle: u32, interval: u32, count: u32 };

    /// Null: none.
    pub fn keepAlive(self: *HostTcp, handle: u32, how: ?KeepAlive) void {
        const it = switch (self.use(handle)) {
            .ok => |it| it,
            .failed => return,
        };
        defer self.release(it.connection);
        const on: c_int = @intFromBool(how != null);
        if (how) |values| inline for (.{ tcp_keepidle, tcp_keepintvl, tcp_keepcnt }, .{ values.idle, values.interval, values.count }) |option, value| {
            const number: c_int = std.math.cast(c_int, value) orelse std.math.maxInt(c_int);
            _ = c.setsockopt(it.socket, c.IPPROTO.TCP, option, &number, @sizeOf(c_int));
        };
        _ = c.setsockopt(it.socket, c.SOL.SOCKET, c.SO.KEEPALIVE, &on, @sizeOf(c_int));
    }

    /// Why it failed: once, and after that null, as before.
    pub fn takeError(self: *HostTcp, handle: u32) ?Error {
        const connection = self.acquire(handle) orelse return null;
        defer self.release(connection);
        const refusal = connection.refusal.swap(0, .acq_rel);
        if (refusal != 0) return @fromBackingInt(@intCast(refusal));
        const socket = connection.socket.load(.acquire);
        if (socket < 0) return null;
        var number: c_int = 0;
        var len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(socket, c.SOL.SOCKET, c.SO.ERROR, &number, &len) != 0 or number == 0) return null;
        return @fromBackingInt(@intCast(number));
    }

    // ---- Waiting ----

    /// Wait until something happens, `cpu` has an interrupt (its `interrupts` are not 0), or the time is over; null:
    /// there is none. The result may be nothing. BUSY: another CPU waits already.
    pub fn wait(self: *HostTcp, cpu: u32, interrupts: *const u32, events: []Event, timeout_ns: ?u64) Result(usize) {
        if (self.waiting.cmpxchgStrong(nobody, cpu, .seq_cst, .monotonic) != null) return .{ .failed = .BUSY };
        defer self.waiting.store(nobody, .release);
        var count = self.takeRefused(events);
        if (count == events.len) return .{ .ok = count };
        // Whoever sets the interrupts looks after that at who waits (`kick`).
        const at_once = count > 0 or @atomicLoad(u32, interrupts, .seq_cst) != 0;
        for (self.poller.wait(events.len - count, if (at_once) 0 else timeout_ns)) |event| switch (Poller.dataOf(event).kind) {
            .connection => {
                const what = Poller.whatOf(event);
                if (what == 0) continue;
                events[count] = .{ .id = Poller.dataOf(event).id, .what = what };
                count += 1;
            },
            .broker => self.takeAnswers(self.broker.?),
            .wake => {},
        };
        count += self.takeRefused(events[count..]);
        return .{ .ok = count };
    }

    /// Until there is something for `wait` that nobody waits for, or the time is over. False: there is nothing.
    pub fn waitForMissed(self: *HostTcp, timeout_ns: u64) bool {
        if (self.waiting.load(.seq_cst) != nobody) {
            _ = c.nanosleep(&Poller.timespecOf(timeout_ns), null);
            return false;
        }
        const some = self.hasRefused() or self.poller.waitForAny(timeout_ns);
        return some and self.waiting.load(.seq_cst) == nobody;
    }

    /// Somebody set the interrupts of `cpu`, which may be in `wait`.
    pub fn kick(self: *HostTcp, cpu: u32) void {
        if (self.waiting.load(.seq_cst) == cpu) self.poller.wake();
    }

    /// Those of the broker that are there.
    fn takeAnswers(self: *HostTcp, broker: fd_passing.Taker) void {
        while (true) {
            const answer = answer: {
                lock(&self.answers_mutex);
                defer self.answers_mutex.unlock();
                break :answer broker.take(Answer, .now) catch {
                    self.poller.remove(broker.socket);
                    return;
                } orelse return;
            };
            const connection = self.acquire(answer.message.handle) orelse {
                // The guest did not wait for it.
                if (answer.fd) |socket| _ = c.close(socket);
                continue;
            };
            if (answer.fd) |socket| {
                if (self.attach(connection, socket)) self.release(connection) else self.refuse(connection, .NOMEM);
            } else {
                // Without an error, there was no descriptor left for the socket.
                const err: Error = @fromBackingInt(@intCast(answer.message.@"error"));
                self.refuse(connection, if (err != .SUCCESS) err else .MFILE);
            }
        }
    }

    /// The reference to `connection` is the list's from now on.
    fn refuse(self: *HostTcp, connection: *Connection, err: Error) void {
        connection.refusal.store(@backingInt(err), .release);
        lock(&self.lists_mutex);
        defer self.lists_mutex.unlock();
        connection.next = self.first_refused;
        self.first_refused = self.indexOf(connection);
    }

    fn hasRefused(self: *HostTcp) bool {
        lock(&self.lists_mutex);
        defer self.lists_mutex.unlock();
        return self.first_refused != null;
    }

    fn takeRefused(self: *HostTcp, events: []Event) usize {
        for (events, 0..) |*event, count| {
            const connection = connection: {
                lock(&self.lists_mutex);
                defer self.lists_mutex.unlock();
                const connection = &self.connections[self.first_refused orelse return count];
                self.first_refused = connection.next;
                break :connection connection;
            };
            event.* = .{ .id = connection.id, .what = What.failed };
            self.release(connection);
        }
        return events.len;
    }
};

/// Never held for long.
fn lock(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

const tcp_nodelay = 1;
const tcp_keepidle = if (is_linux) linux.TCP.KEEPIDLE else 0x10; // TCP_KEEPALIVE
const tcp_keepintvl = if (is_linux) linux.TCP.KEEPINTVL else 0x101;
const tcp_keepcnt = if (is_linux) linux.TCP.KEEPCNT else 0x102;

/// The kernel's way to wait for many descriptors: epoll, or kqueue.
const Poller = struct {
    fd: c_int,
    /// Linux: what `wake` writes to. macOS: another of the kind, which has an event while `fd` has any.
    second: c_int,
    /// For the one who waits.
    ready: [max_ready]Native = undefined,

    const Native = if (is_linux) linux.epoll_event else c.Kevent;
    const max_ready = 64;

    const Kind = enum(u32) { connection, broker, wake };
    const Data = packed struct(u64) {
        id: u32,
        kind: Kind,

        fn of(kind: Kind, id: u32) Data {
            return .{ .kind = kind, .id = id };
        }
    };
    /// When there is an event: each time that something comes, or for as long as there is something.
    const When = enum { connection, listener, always };

    fn init() error{Failed}!Poller {
        if (is_linux) {
            const fd = c.epoll_create1(linux.EPOLL.CLOEXEC);
            if (fd < 0) return error.Failed;
            errdefer _ = c.close(fd);
            const waker = c.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
            if (waker < 0) return error.Failed;
            errdefer _ = c.close(waker);
            var self: Poller = .{ .fd = fd, .second = waker };
            // As a listener: an event for each write, without a need to read.
            if (!self.add(waker, .of(.wake, 0), .listener)) return error.Failed;
            return self;
        }
        const fd = c.kqueue();
        if (fd < 0) return error.Failed;
        errdefer _ = c.close(fd);
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        const second = c.kqueue();
        if (second < 0) return error.Failed;
        errdefer _ = c.close(second);
        _ = c.fcntl(second, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        if (!change(second, @intCast(fd), c.EVFILT.READ, c.EV.ADD, 0, .of(.wake, 0))) return error.Failed;
        if (!change(fd, 0, c.EVFILT.USER, c.EV.ADD | c.EV.CLEAR, 0, .of(.wake, 0))) return error.Failed;
        return .{ .fd = fd, .second = second };
    }

    fn deinit(self: *Poller) void {
        _ = c.close(self.second);
        _ = c.close(self.fd);
    }

    fn change(queue: c_int, ident: usize, filter: i16, flags: u16, fflags: u32, data: Data) bool {
        const changes = [_]c.Kevent{.{ .ident = ident, .filter = filter, .flags = flags, .fflags = fflags, .data = 0, .udata = @bitCast(data) }};
        return c.kevent(queue, &changes, changes.len, undefined, 0, null) == 0;
    }

    fn add(self: *Poller, fd: c_int, data: Data, when: When) bool {
        if (is_linux) {
            const E = linux.EPOLL;
            var event: linux.epoll_event = .{
                .events = switch (when) {
                    .connection => E.IN | E.OUT | E.RDHUP | E.ET,
                    .listener => E.IN | E.ET,
                    .always => E.IN,
                },
                .data = .{ .u64 = @bitCast(data) },
            };
            return c.epoll_ctl(self.fd, E.CTL_ADD, fd, &event) == 0;
        }
        const flags: u16 = if (when == .always) c.EV.ADD else c.EV.ADD | c.EV.CLEAR;
        if (!change(self.fd, @intCast(fd), c.EVFILT.READ, flags, 0, data)) return false;
        return when != .connection or change(self.fd, @intCast(fd), c.EVFILT.WRITE, flags, 0, data);
    }

    fn remove(self: *Poller, fd: c_int) void {
        if (is_linux) {
            _ = c.epoll_ctl(self.fd, linux.EPOLL.CTL_DEL, fd, null);
        } else _ = change(self.fd, @intCast(fd), c.EVFILT.READ, c.EV.DELETE, 0, .of(.broker, 0));
    }

    fn wake(self: *Poller) void {
        if (is_linux) {
            const one: u64 = 1;
            _ = c.write(self.second, @ptrCast(&one), @sizeOf(u64));
        } else _ = change(self.fd, 0, c.EVFILT.USER, 0, c.NOTE.TRIGGER, .of(.wake, 0));
    }

    fn wait(self: *Poller, max: usize, timeout_ns: ?u64) []const Native {
        const count = @min(max, self.ready.len);
        const n = if (is_linux)
            self.waitLinux(count, timeout_ns)
        else
            c.kevent(self.fd, undefined, 0, &self.ready, @intCast(count), if (timeout_ns) |ns| &timespecOf(ns) else null);
        // A signal, at worst.
        return self.ready[0..@intCast(@max(n, 0))];
    }

    /// Is there an event, before the time is over? It stays for `wait`.
    fn waitForAny(self: *const Poller, timeout_ns: u64) bool {
        const time = timespecOf(timeout_ns);
        if (is_linux) {
            var watched = [_]c.pollfd{.{ .fd = self.fd, .events = c.POLL.IN, .revents = 0 }};
            return c.ppoll(&watched, watched.len, &time, null) > 0;
        }
        var event: [1]c.Kevent = undefined;
        return c.kevent(self.second, undefined, 0, &event, event.len, &time) > 0;
    }

    fn timespecOf(ns: u64) c.timespec {
        return .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    }

    fn waitLinux(self: *Poller, count: usize, timeout_ns: ?u64) isize {
        const time: linux.kernel_timespec = .{
            .sec = @intCast((timeout_ns orelse 0) / std.time.ns_per_s),
            .nsec = @intCast((timeout_ns orelse 0) % std.time.ns_per_s),
        };
        const result = linux.syscall6(
            .epoll_pwait2,
            @bitCast(@as(isize, self.fd)),
            @intFromPtr(&self.ready),
            count,
            if (timeout_ns != null) @intFromPtr(&time) else 0,
            0,
            0,
        );
        if (linux.errno(result) != .NOSYS) return @bitCast(result);
        // Before Linux 5.11: milliseconds, and not less than was asked for.
        const ms: c_int = if (timeout_ns) |ns| std.math.cast(c_int, std.math.divCeil(u64, ns, std.time.ns_per_ms) catch unreachable) orelse std.math.maxInt(c_int) else -1;
        return c.epoll_wait(self.fd, &self.ready, @intCast(count), ms);
    }

    fn dataOf(event: Native) Data {
        return @bitCast(if (is_linux) event.data.u64 else @as(u64, event.udata));
    }

    fn whatOf(event: Native) u32 {
        var what: u32 = 0;
        if (is_linux) {
            const E = linux.EPOLL;
            if (event.events & E.IN != 0) what |= What.readable;
            if (event.events & E.OUT != 0) what |= What.writable;
            if (event.events & (E.RDHUP | E.HUP) != 0) what |= What.ended;
            if (event.events & E.ERR != 0) what |= What.failed;
            return what;
        }
        const is_end = event.flags & c.EV.EOF != 0;
        if (event.filter == c.EVFILT.READ) {
            what |= What.readable;
            if (is_end) what |= What.ended;
        } else what |= What.writable;
        // Those of the socket: of a connection that failed, or that the other side has given up.
        if (is_end and event.fflags != 0) what |= What.failed;
        return what;
    }
};

// ---- Tests ----

const testing = std.testing;

/// A machine with one published port, and a broker that connects to it.
const Outside = struct {
    listeners: [1]c_int,
    address: c.sockaddr.in,
    broker: fd_passing.Pair,
    tcp: HostTcp,
    interrupts: u32 = 0,

    fn init(self: *Outside) !void {
        const listener = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        self.address = std.mem.zeroes(c.sockaddr.in);
        self.address.family = c.AF.INET;
        self.address.addr = std.mem.nativeToBig(u32, 0x7f000001);
        try testing.expectEqual(0, c.bind(listener, @ptrCast(&self.address), @sizeOf(c.sockaddr.in)));
        try testing.expectEqual(0, c.listen(listener, 16));
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        try testing.expectEqual(0, c.getsockname(listener, @ptrCast(&self.address), &len));
        descriptors.setNonBlocking(listener);
        self.listeners = .{listener};
        self.broker = fd_passing.pair().?;
        self.interrupts = 0;
        self.tcp = try .init(&self.listeners, self.broker.taker);
    }

    fn deinit(self: *Outside) void {
        self.tcp.deinit();
        _ = c.close(self.listeners[0]);
        self.broker.giver.close();
        self.broker.taker.close();
    }

    fn client(self: *Outside) !c_int {
        const socket = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        try testing.expectEqual(0, c.connect(socket, @ptrCast(&self.address), @sizeOf(c.sockaddr.in)));
        return socket;
    }

    /// Until there is `what` for `id`.
    fn waitFor(self: *Outside, id: u32, what: u32) !void {
        var got: u32 = 0;
        while (got & what != what) {
            var events: [4]Event = undefined;
            const n = self.tcp.wait(0, &self.interrupts, &events, 10 * std.time.ns_per_s).ok;
            if (n == 0) return error.TestTimeout;
            for (events[0..n]) |event| if (event.id == id) {
                got |= event.what;
            };
        }
    }

    fn expectQuiet(self: *Outside) !void {
        var events: [4]Event = undefined;
        try testing.expectEqual(0, self.tcp.wait(0, &self.interrupts, &events, std.time.ns_per_ms).ok);
    }

    fn accept(self: *Outside, id: u32) !u32 {
        try self.waitFor(port_event | 0, What.readable);
        return self.tcp.accept(0, id).ok.handle;
    }
};

test "a connection from outside, both ways and to its end" {
    var outside: Outside = undefined;
    try outside.init();
    defer outside.deinit();
    const tcp = &outside.tcp;
    try testing.expectEqual(Error.AGAIN, tcp.accept(0, 7).failed);
    try testing.expectEqual(Error.BADF, tcp.accept(1, 7).failed);

    const client = try outside.client();
    const handle = try outside.accept(7);
    try outside.waitFor(7, What.writable);
    var no_delay: c_int = 0;
    var size: c.socklen_t = @sizeOf(c_int);
    const connection = tcp.acquire(handle).?;
    try testing.expectEqual(0, c.getsockopt(connection.socket.raw, c.IPPROTO.TCP, c.TCP.NODELAY, &no_delay, &size));
    tcp.release(connection);
    try testing.expect(no_delay != 0);
    var buffer: [16]u8 = undefined;
    try testing.expectEqual(Error.AGAIN, tcp.receive(handle, &buffer, .take).failed);
    try testing.expectEqual(5, c.send(client, "hello", 5, 0));
    try outside.waitFor(7, What.readable);
    try testing.expectEqual(5, tcp.unread(handle).ok);
    try testing.expectEqual(2, tcp.receive(handle, buffer[0..2], .peek).ok);
    try testing.expectEqual(5, tcp.receive(handle, &buffer, .take).ok);
    try testing.expectEqualStrings("hello", buffer[0..5]);
    try testing.expectEqual(0, tcp.unread(handle).ok);
    // It says so once.
    try outside.expectQuiet();

    try testing.expectEqual(3, tcp.send(handle, "abc").ok);
    try testing.expectEqual(3, c.recv(client, &buffer, buffer.len, 0));
    tcp.end(handle);
    try testing.expectEqual(0, c.recv(client, &buffer, buffer.len, 0));
    _ = c.close(client);
    try outside.waitFor(7, What.ended);
    try testing.expectEqual(0, tcp.receive(handle, &buffer, .take).ok);
    try testing.expectEqual(null, tcp.takeError(handle));
    try testing.expect(tcp.close(handle, false));
}

test "handles that name nothing, or nothing any more" {
    var outside: Outside = undefined;
    try outside.init();
    defer outside.deinit();
    const tcp = &outside.tcp;
    var buffer: [16]u8 = undefined;
    for ([_]u32{ 0, 1, 0x1_0000, 0xffff_ffff, 0x8000_0000 }) |handle| {
        try testing.expectEqual(Error.BADF, tcp.send(handle, "x").failed);
        try testing.expectEqual(Error.BADF, tcp.receive(handle, &buffer, .take).failed);
        try testing.expect(!tcp.close(handle, true));
        try testing.expectEqual(null, tcp.takeError(handle));
    }
    const first = try outside.client();
    const handle = try outside.accept(1);
    try testing.expect(tcp.close(handle, true));
    try testing.expect(!tcp.close(handle, true));
    // What it aborts, the other side sees.
    try testing.expectEqual(-1, c.recv(first, &buffer, buffer.len, 0));
    try testing.expectEqual(@backingInt(Error.CONNRESET), c._errno().*);
    _ = c.close(first);
    // Another one is in its place.
    const second = try outside.client();
    const other = try outside.accept(2);
    try testing.expectEqual(@as(Handle, @bitCast(handle)).index, @as(Handle, @bitCast(other)).index);
    try testing.expectEqual(Error.BADF, tcp.send(handle, "x").failed);
    try testing.expectEqual(1, tcp.send(other, "x").ok);
    _ = c.close(second);
}

test "a full connection says when there is room again, and a reset one why" {
    var outside: Outside = undefined;
    try outside.init();
    defer outside.deinit();
    const tcp = &outside.tcp;
    const client = try outside.client();
    const handle = try outside.accept(3);
    try outside.waitFor(3, What.writable);
    const block: [65536]u8 = @splat(1);
    var sent: usize = 0;
    const full = while (true) switch (tcp.send(handle, &block)) {
        .ok => |n| sent += n,
        .failed => |err| break err,
    };
    try testing.expectEqual(Error.AGAIN, full);
    var got: usize = 0;
    var buffer: [65536]u8 = undefined;
    while (got < sent) got += @intCast(c.recv(client, &buffer, buffer.len, 0));
    try outside.waitFor(3, What.writable);
    try testing.expect(tcp.send(handle, "x").ok == 1);

    const at_once: c.linger = .{ .onoff = 1, .linger = 0 };
    _ = c.setsockopt(client, c.SOL.SOCKET, c.SO.LINGER, &at_once, @sizeOf(c.linger));
    _ = c.close(client);
    try outside.waitFor(3, What.ended | What.failed);
    try testing.expectEqual(Error.CONNRESET, tcp.takeError(handle).?);
    try testing.expectEqual(null, tcp.takeError(handle));
}

test "connections to outside are the broker's, or are refused" {
    var outside: Outside = undefined;
    try outside.init();
    defer outside.deinit();
    const tcp = &outside.tcp;
    const good = tcp.connect(10, .{ 1, 2, 3, 4 }, 80).ok;
    const bad = tcp.connect(11, .{ 1, 2, 3, 4 }, 81).ok;
    const gone = tcp.connect(12, .{ 1, 2, 3, 4 }, 82).ok;
    try testing.expectEqual(Error.AGAIN, tcp.send(good, "x").failed);
    try testing.expect(tcp.close(gone, false));
    for ([_]u32{ good, bad, gone }, [_]u16{ 80, 81, 82 }) |handle, port| {
        const request = (try outside.broker.giver.receive(Request, .now)).?;
        try testing.expectEqual(Request{ .handle = handle, .address = .{ 1, 2, 3, 4 }, .port = port }, request);
        const socket: ?c_int = if (port == 81) null else try outside.client();
        try outside.broker.giver.give(Answer{ .handle = handle, .@"error" = if (port == 81) @backingInt(Error.CONNREFUSED) else 0 }, socket);
    }
    try outside.waitFor(11, What.failed);
    try testing.expectEqual(Error.CONNREFUSED, tcp.takeError(bad).?);
    try testing.expectEqual(111, linuxNumber(.CONNREFUSED));
    if (tcp.send(good, "x") == .failed) try outside.waitFor(10, What.writable);
    try testing.expectEqual(1, tcp.send(good, "x").ok);
}

test "answers of the broker leave room for the other events" {
    var outside: Outside = undefined;
    try outside.init();
    defer outside.deinit();
    const tcp = &outside.tcp;
    var clients: [4]c_int = undefined;
    for (&clients, 0..) |*client, i| {
        client.* = try outside.client();
        const handle = try outside.accept(@intCast(i));
        try outside.waitFor(@intCast(i), What.writable);
        try testing.expect(tcp.unread(handle).ok == 0);
    }
    defer for (clients) |client| {
        _ = c.close(client);
    };
    for (0..8) |i| {
        const handle = tcp.connect(@intCast(100 + i), .{ 1, 2, 3, 4 }, 80).ok;
        try outside.broker.giver.give(Answer{ .handle = handle, .@"error" = @backingInt(Error.CONNREFUSED) }, null);
    }
    for (clients) |client| try testing.expectEqual(1, c.send(client, "x", 1, 0));
    // All of them, in turns of four, and nothing beyond those.
    var readable: usize = 0;
    var failed: usize = 0;
    while (readable < clients.len or failed < 8) {
        const none: Event = .{ .id = 999, .what = 0 };
        var events: [6]Event = @splat(none);
        const n = tcp.wait(0, &outside.interrupts, events[0..4], 10 * std.time.ns_per_s).ok;
        if (n == 0) return error.TestTimeout;
        for (events[4..]) |event| try testing.expectEqual(none, event);
        for (events[0..n]) |event| {
            if (event.what & What.readable != 0) readable += 1;
            if (event.what & What.failed != 0) failed += 1;
        }
    }
    try testing.expectEqual(clients.len, readable);
    try testing.expectEqual(8, failed);
}

test "one CPU begins more connections than the broker's socket holds" {
    var outside: Outside = undefined;
    try outside.init();
    defer outside.deinit();
    const Broker = struct {
        fn run(giver: *fd_passing.Giver, count: usize) !void {
            for (0..count) |_| {
                const request = (try giver.receive(Request, .wait)).?;
                try giver.give(Answer{ .handle = request.handle, .@"error" = @backingInt(Error.CONNREFUSED) }, null);
            }
        }
    };
    const count = 5000;
    const thread = try std.Thread.spawn(.{}, Broker.run, .{ &outside.broker.giver, count });
    for (0..count) |i| _ = outside.tcp.connect(@intCast(i), .{ 1, 2, 3, 4 }, 80).ok;
    var failed: [count]bool = @splat(false);
    for (0..count) |_| {
        var event: [1]Event = undefined;
        while (outside.tcp.wait(0, &outside.interrupts, &event, 10 * std.time.ns_per_s).ok == 0) {}
        try testing.expectEqual(What.failed, event[0].what);
        try testing.expect(!failed[event[0].id]);
        failed[event[0].id] = true;
    }
    thread.join();
}

test "one CPU waits, until another has something for it" {
    var outside: Outside = undefined;
    try outside.init();
    defer outside.deinit();
    const Waiter = struct {
        fn run(it: *Outside) void {
            var events: [4]Event = undefined;
            while (@atomicLoad(u32, &it.interrupts, .seq_cst) == 0) _ = it.tcp.wait(5, &it.interrupts, &events, null);
        }
    };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&outside});
    while (outside.tcp.waiting.load(.seq_cst) != 5) try std.Thread.yield();
    var events: [4]Event = undefined;
    try testing.expectEqual(Error.BUSY, outside.tcp.wait(6, &outside.interrupts, &events, 0).failed);
    outside.tcp.kick(6);
    @atomicStore(u32, &outside.interrupts, 1, .seq_cst);
    outside.tcp.kick(5);
    thread.join();
    // Its interrupts are there already.
    _ = outside.tcp.wait(5, &outside.interrupts, &events, null);
}

test "what nobody waits for is missed" {
    var outside: Outside = undefined;
    try outside.init();
    defer outside.deinit();
    const tcp = &outside.tcp;
    const long = 10 * std.time.ns_per_s;
    try testing.expect(!tcp.waitForMissed(std.time.ns_per_ms));
    const client = try outside.client();
    defer _ = c.close(client);
    // It stays missed until somebody has it.
    for (0..2) |_| try testing.expect(tcp.waitForMissed(long));
    try outside.waitFor(port_event, What.readable);
    try testing.expect(!tcp.waitForMissed(0));
    _ = tcp.accept(0, 1).ok;
    try testing.expect(tcp.waitForMissed(long));
    try outside.waitFor(1, What.writable);
    try testing.expectEqual(1, c.send(client, "x", 1, 0));
    try testing.expect(tcp.waitForMissed(long));

    // The one that waits gets it.
    tcp.waiting.store(5, .seq_cst);
    try testing.expect(!tcp.waitForMissed(std.time.ns_per_ms));
    tcp.waiting.store(HostTcp.nobody, .seq_cst);
    try outside.waitFor(1, What.readable);
    try testing.expect(!tcp.waitForMissed(0));

    // Of two refusals, one at a time.
    for ([_]u32{ 2, 3 }) |id| {
        const handle = tcp.connect(id, .{ 1, 2, 3, 4 }, 80).ok;
        try outside.broker.giver.give(Answer{ .handle = handle, .@"error" = @backingInt(Error.CONNREFUSED) }, null);
    }
    var event: [1]Event = undefined;
    while (tcp.wait(0, &outside.interrupts, &event, long).ok == 0) {}
    try testing.expect(tcp.waitForMissed(long));
    while (tcp.wait(0, &outside.interrupts, &event, long).ok == 0) {}
    // macOS sees only at the next look that the broker's socket has nothing more.
    try testing.expectEqual(0, tcp.wait(0, &outside.interrupts, &event, 0).ok);
    try testing.expect(!tcp.waitForMissed(0));
}

test "many threads use, and close, the same connections" {
    var outside: Outside = undefined;
    try outside.init();
    defer outside.deinit();
    const Hostile = struct {
        fn run(tcp: *HostTcp, handles: []const std.atomic.Value(u32), done: *const std.atomic.Value(bool)) void {
            var buffer: [16]u8 = undefined;
            while (!done.load(.acquire)) for (handles) |*handle| {
                _ = tcp.send(handle.load(.monotonic), "x");
                _ = tcp.receive(handle.load(.monotonic), &buffer, .take);
                _ = tcp.close(handle.load(.monotonic), true);
            };
        }
    };
    var handles: [4]std.atomic.Value(u32) = @splat(.init(0));
    var done: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try .spawn(.{}, Hostile.run, .{ &outside.tcp, &handles, &done });
    for (0..200) |i| {
        const client = try outside.client();
        var fd: c.pollfd = .{ .fd = outside.listeners[0], .events = c.POLL.IN, .revents = 0 };
        _ = c.poll(@ptrCast(&fd), 1, 10_000);
        const replaced = handles[i % handles.len].swap(outside.tcp.accept(0, 1).ok.handle, .monotonic);
        // No thread may have come to it yet, and none finds it any more.
        _ = outside.tcp.close(replaced, true);
        _ = c.close(client);
    }
    done.store(true, .release);
    for (threads) |thread| thread.join();
    for (&handles) |*handle| _ = outside.tcp.close(handle.load(.monotonic), true);
    // All places are free again.
    var free: u32 = 0;
    var next = outside.tcp.first_free;
    while (next) |index| : (next = outside.tcp.connections[index].next) free += 1;
    try testing.expectEqual(outside.tcp.used.raw, free);
}
