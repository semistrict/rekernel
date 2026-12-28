// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// `rekernel cluster`: several machines that run the same way each time, and at the same time, on a
// network of their own (cluster_switch.zig). Each is a process, which asks this one how far it may
// go on, and sends and gets its Ethernet frames with that (runtime/cluster_wire.zig).

const std = @import("std");
const c = std.c;
const host = @import("host");
const descriptors = host.descriptors;
const wire = host.cluster_wire;
const Switch = @import("cluster_switch.zig").Switch;

extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

pub const NodeEnvOverride = struct {
    node_id: u32,
    kv: []const u8,
};

pub const NodeBinOverride = struct {
    node_id: u32,
    path: []const u8,
};

pub const ClusterOptions = struct {
    binary: []const u8,
    num_nodes: u32 = 2,
    seed: u64 = 1,
    epoch_sec: u64 = 1_704_067_200,
    /// How long a frame takes from one machine to another.
    lookahead_ns: u64 = 1_000_000,
    schedule: u64 = 0,
    fuel_quantum: u64 = 100_000,
    fuel_ns_per_unit: u64 = 10,
    cpus: u32 = 4,
    mem_mib: ?u32 = null,
    verify_hash: bool = false,
    quiet: bool = false,
    guest_args: []const []const u8 = &.{},
    node_envs: []const NodeEnvOverride = &.{},
    node_bins: []const NodeBinOverride = &.{},
    /// The others are ended when this one ends.
    exit_on_node: ?u32 = null,
};

/// What the cluster ends with whose machines all wait for each other.
const exit_stuck = 253;

/// One end of a socket or a pipe, until the other is closed.
const End = struct {
    fd: c.fd_t,

    fn close(self: *End) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
    }

    fn isOpen(self: End) bool {
        return self.fd >= 0;
    }
};

const Output = struct {
    pipe: End,
    text: std.ArrayList(u8) = .empty,
    /// Rolling tail kept after `max_bytes` so `REKERNEL_DET_HASH=` at the end is never lost.
    tail: [tail_bytes]u8 = undefined,
    tail_len: usize = 0,
    truncated: bool = false,

    /// Cap per-stream buffered output so a chatty or hostile guest cannot exhaust host memory.
    const max_bytes: usize = 4 << 20;
    const tail_bytes: usize = 1024;

    /// All that there is now.
    fn read(self: *Output, gpa: std.mem.Allocator) !void {
        var scratch: [4096]u8 = undefined;
        while (self.pipe.isOpen()) {
            const n = c.read(self.pipe.fd, &scratch, scratch.len);
            if (n > 0) {
                const chunk = scratch[0..@intCast(n)];
                self.appendTail(chunk);
                if (!self.truncated) {
                    const room = max_bytes - self.text.items.len;
                    if (chunk.len <= room) {
                        try self.text.appendSlice(gpa, chunk);
                    } else {
                        if (room > 0) try self.text.appendSlice(gpa, chunk[0..room]);
                        try self.text.appendSlice(gpa, "\n[rekernel cluster: output truncated]\n");
                        self.truncated = true;
                    }
                }
                continue;
            }
            if (n < 0) switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return,
                else => {},
            };
            self.pipe.close();
        }
    }

    fn appendTail(self: *Output, chunk: []const u8) void {
        if (chunk.len >= tail_bytes) {
            @memcpy(&self.tail, chunk[chunk.len - tail_bytes ..]);
            self.tail_len = tail_bytes;
        } else if (self.tail_len + chunk.len <= tail_bytes) {
            @memcpy(self.tail[self.tail_len .. self.tail_len + chunk.len], chunk);
            self.tail_len += chunk.len;
        } else {
            const keep = tail_bytes - chunk.len;
            std.mem.copyForwards(u8, self.tail[0..keep], self.tail[self.tail_len - keep .. self.tail_len]);
            @memcpy(self.tail[keep..tail_bytes], chunk);
            self.tail_len = tail_bytes;
        }
    }
};

const Node = struct {
    id: u32,
    pid: c.pid_t,
    /// Open for as long as the machine runs.
    control: End,
    out: Output,
    err: Output,
    /// It waits for an answer, and writes nothing until then.
    is_asking: bool = false,
    exit_code: i32 = 0,

    fn deinit(self: *Node, gpa: std.mem.Allocator) void {
        self.control.close();
        for ([_]*Output{ &self.out, &self.err }) |output| {
            output.pipe.close();
            output.text.deinit(gpa);
        }
    }

    /// Start the machine. `argv` is on its way to execv(), and has a place for the descriptor in `fd_word`.
    fn start(id: u32, argv: [*:null]const ?[*:0]const u8, fd_word: []u8) !Node {
        var control: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &control) != 0) return error.SocketPairFailed;
        const out = try pipeFrom();
        const err = try pipeFrom();
        _ = c.fcntl(control[0], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        _ = std.fmt.bufPrintSentinel(fd_word, "{d}", .{control[1]}, 0) catch unreachable;

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = c.dup2(out[1], 1);
            _ = c.dup2(err[1], 2);
            _ = execv(argv[0].?, argv);
            c._exit(127);
        }
        for ([_]c.fd_t{ control[1], out[1], err[1] }) |fd| _ = c.close(fd);
        return .{
            .id = id,
            .pid = pid,
            .control = .{ .fd = control[0] },
            .out = .{ .pipe = .{ .fd = out[0] } },
            .err = .{ .pipe = .{ .fd = err[0] } },
        };
    }

    /// Both ends are closed in other programs. The first is for reading.
    fn pipeFrom() ![2]c.fd_t {
        var ends: [2]c.fd_t = undefined;
        if (c.pipe(&ends) != 0) return error.PipeFailed;
        for (ends) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        descriptors.setNonBlocking(ends[0]);
        return ends;
    }

    /// By a signal, that is 128 and its number, as in a shell.
    fn wait(self: *Node) void {
        var status: c_int = 0;
        while (c.waitpid(self.pid, &status, 0) < 0 and std.posix.errno(@as(c_int, -1)) == .INTR) {}
        const signal = status & 0x7f;
        self.exit_code = if (signal == 0) status >> 8 & 0xff else 128 + signal;
    }

    /// That the machine printed.
    fn hash(self: *const Node) ?[]const u8 {
        const name = "REKERNEL_DET_HASH=";
        const haystack = if (self.err.truncated) self.err.tail[0..self.err.tail_len] else self.err.text.items;
        const place = std.mem.lastIndexOf(u8, haystack, name) orelse return null;
        const rest = haystack[place + name.len ..];
        return if (rest.len >= 64) rest[0..64] else null;
    }
};

const Cluster = struct {
    gpa: std.mem.Allocator,
    nodes: []Node,
    network: Switch,
    /// How often a machine asked.
    questions: u64 = 0,
    is_stuck: bool = false,

    /// Until all machines have ended.
    fn run(self: *Cluster, exit_on_node: ?u32) !void {
        const polled = try self.gpa.alloc([3]c.pollfd, self.nodes.len);
        defer self.gpa.free(polled);
        while (true) {
            var is_over = true;
            for (self.nodes, polled) |*node, *fds| {
                // Those that are less than 0 are none.
                const ends = [3]c.fd_t{ if (node.is_asking) -1 else node.control.fd, node.out.pipe.fd, node.err.pipe.fd };
                for (ends, fds) |fd, *it| it.* = .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
                if (node.control.isOpen() or node.out.pipe.isOpen() or node.err.pipe.isOpen()) is_over = false;
            }
            if (is_over) return;
            if (c.poll(@ptrCast(polled.ptr), @intCast(polled.len * 3), -1) < 0) {
                if (std.posix.errno(@as(c_int, -1)) == .INTR) continue;
                return error.PollFailed;
            }
            for (self.nodes, polled) |*node, *fds| {
                if (fds[1].revents != 0) try node.out.read(self.gpa);
                if (fds[2].revents != 0) try node.err.read(self.gpa);
                if (fds[0].revents == 0 or !node.control.isOpen()) continue;
                try self.hear(node);
                if (node.control.isOpen() or node.id != exit_on_node) continue;
                for (self.nodes) |*other| if (other.control.isOpen()) {
                    _ = c.kill(other.pid, c.SIG.KILL);
                    self.leave(other);
                };
            }
            try self.answer();
        }
    }

    /// A machine asks, or has ended.
    fn hear(self: *Cluster, node: *Node) !void {
        var request: wire.Request = undefined;
        if (!descriptors.readAll(node.control.fd, std.mem.asBytes(&request))) return self.leave(node);
        self.questions += 1;
        for (0..request.frames) |_| {
            var header: wire.FrameHeader = undefined;
            var buffer: [wire.max_frame]u8 = undefined;
            if (!descriptors.readAll(node.control.fd, std.mem.asBytes(&header)) or !header.isValid()) return self.leave(node);
            const frame = buffer[0..header.len];
            if (!descriptors.readAll(node.control.fd, frame)) return self.leave(node);
            self.network.send(node.id, header, frame) catch |err| switch (err) {
                error.TooManyFrames => {
                    // End only the flooding machine so the rest of the cluster stays up.
                    _ = c.kill(node.pid, c.SIG.KILL);
                    return self.leave(node);
                },
                else => return err,
            };
        }
        if (request.kind != .run) {
            _ = descriptors.writeAll(node.control.fd, std.mem.asBytes(&wire.Answer{}));
            return self.leave(node);
        }
        node.is_asking = true;
        self.network.ask(node.id, request.now, request.idle_until);
    }

    fn leave(self: *Cluster, node: *Node) void {
        node.control.close();
        self.network.leave(node.id);
    }

    /// Let all machines go on that can.
    fn answer(self: *Cluster) !void {
        const horizon = self.network.horizon() orelse {
            for (self.nodes) |*node| if (node.control.isOpen()) {
                self.is_stuck = true;
                _ = descriptors.writeAll(node.control.fd, std.mem.asBytes(&wire.Answer{ .kind = .stop }));
                self.leave(node);
            };
            return;
        };
        for (self.nodes) |*node| {
            if (!self.network.wake(node.id, horizon)) continue;
            node.is_asking = false;
            const reply: wire.Answer = .{ .horizon = horizon, .frames = self.network.countBefore(node.id, horizon) };
            // One that is gone does not say so here, but when it is heard next.
            var is_there = descriptors.writeAll(node.control.fd, std.mem.asBytes(&reply));
            while (self.network.nextBefore(node.id, horizon)) |frame| {
                defer self.network.free(frame);
                is_there = is_there and descriptors.writeParts(node.control.fd, &.{ std.mem.asBytes(&frame.header), frame.bytes });
            }
        }
    }
};

/// What a machine is started with, up to the arguments of its program. The word that is at 2 is for a descriptor.
fn argumentsOf(a: std.mem.Allocator, options: *const ClusterOptions, id: u32, fd_word: []u8) ![*:null]const ?[*:0]const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var binary = options.binary;
    for (options.node_bins) |it| if (it.node_id == id) {
        binary = it.path;
    };
    try words.appendSlice(a, &.{ "--cpus", try std.fmt.allocPrint(a, "{d}", .{options.cpus}) });
    if (options.mem_mib) |mem| try words.appendSlice(a, &.{ "--mem", try std.fmt.allocPrint(a, "{d}", .{mem}) });
    for (options.node_envs) |it| if (it.node_id == id) try words.appendSlice(a, &.{ "--env", it.kv });
    if (options.guest_args.len > 0) try words.append(a, "--");
    try words.appendSlice(a, options.guest_args);

    const argv = try a.allocSentinel(?[*:0]const u8, 3 + words.items.len, null);
    argv[0] = try a.dupeSentinel(u8, binary, 0);
    argv[1] = "--cluster-fd";
    argv[2] = @ptrCast(fd_word.ptr);
    for (words.items, argv[3..]) |word, *it| it.* = try a.dupeSentinel(u8, word, 0);
    return argv.ptr;
}

/// The status that `rekernel cluster` ends with.
pub fn runCluster(gpa: std.mem.Allocator, io: std.Io, options: ClusterOptions) !i32 {
    if (options.num_nodes == 0 or options.num_nodes > wire.max_nodes) return error.InvalidNodeCount;
    if (options.lookahead_ns == 0) return error.InvalidLookahead;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // One of them may be gone when this writes to it.
    _ = c.sigaction(c.SIG.PIPE, &.{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 }, null);
    const start = std.Io.Clock.awake.now(io);

    var nodes: std.ArrayList(Node) = try .initCapacity(a, options.num_nodes);
    defer for (nodes.items) |*node| node.deinit(gpa);
    for (0..options.num_nodes) |i| {
        const id: u32 = @intCast(i);
        const fd_word = try a.alloc(u8, 16);
        const node: Node = try .start(id, try argumentsOf(a, &options, id, fd_word), fd_word);
        nodes.appendAssumeCapacity(node);
        const hello: wire.Hello = .{
            .node = id,
            .nodes = options.num_nodes,
            .seed = options.seed ^ (@as(u64, id) *% 0x9e3779b97f4a7c15),
            .epoch_seconds = options.epoch_sec,
            .fuel_quantum = options.fuel_quantum,
            .fuel_ns = options.fuel_ns_per_unit,
            .schedule = options.schedule,
            .verify_hash = @intFromBool(options.verify_hash),
        };
        // If it is gone already, that is seen soon.
        _ = descriptors.writeAll(node.control.fd, std.mem.asBytes(&hello));
    }

    var cluster: Cluster = .{ .gpa = gpa, .nodes = nodes.items, .network = try .init(gpa, options.num_nodes, options.lookahead_ns) };
    defer cluster.network.deinit();
    try cluster.run(options.exit_on_node);
    if (cluster.is_stuck) try std.Io.File.stderr().writeStreamingAll(io, "rekernel cluster: all machines wait for each other\n");

    var status: i32 = if (cluster.is_stuck) exit_stuck else 0;
    for (nodes.items) |*node| {
        node.wait();
        const was_ended = if (options.exit_on_node) |id| node.id != id else false;
        if (status == 0 and !was_ended) status = node.exit_code;
    }
    if (!options.quiet) for (nodes.items) |*node| {
        try std.Io.File.stdout().writeStreamingAll(io, try markLines(a, node.id, node.out.text.items));
        try std.Io.File.stderr().writeStreamingAll(io, try markLines(a, node.id, node.err.text.items));
    };
    if (options.verify_hash) {
        const elapsed_ns = std.Io.Clock.awake.now(io).nanoseconds - start.nanoseconds;
        // Scripts read this line.
        try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(
            a,
            "REKERNEL_CLUSTER_HASH={s} nodes={d} lookahead_ns={d} events={d} syncs={d} wall_ms={d} exit={d}\n",
            .{ hashOf(nodes.items), options.num_nodes, options.lookahead_ns, cluster.network.frames, cluster.questions, @divTrunc(elapsed_ns, std.time.ns_per_ms), status },
        ));
    }
    return status;
}

/// What a machine wrote, in lines that say which one it was.
fn markLines(a: std.mem.Allocator, id: u32, text: []const u8) ![]const u8 {
    var marked: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const clean = std.mem.trimEnd(u8, line, "\r");
        if (clean.len > 0) try marked.print(a, "[node {d}] {s}\n", .{ id, clean });
    }
    return marked.items;
}

/// Of the hashes of all machines, and what they ended with.
fn hashOf(nodes: []const Node) [64]u8 {
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (nodes) |*node| {
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, node.id)));
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(i32, node.exit_code)));
        hasher.update(node.hash() orelse "MISSING");
    }
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}

test "lines say which machine wrote them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("[node 3] a\n[node 3] b\n", try markLines(arena_state.allocator(), 3, "a\r\n\nb"));
}

test "cluster output tail preserves hash after truncation" {
    var out: Output = .{ .pipe = .{ .fd = -1 } };
    out.truncated = true;
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    for (0..200) |_| out.appendTail("noise ");
    out.appendTail("REKERNEL_DET_HASH=" ++ hash ++ "\n");
    const node: Node = .{
        .id = 0,
        .pid = 0,
        .control = .{ .fd = -1 },
        .out = .{ .pipe = .{ .fd = -1 } },
        .err = out,
    };
    try std.testing.expectEqualStrings(hash, node.hash().?);
}
