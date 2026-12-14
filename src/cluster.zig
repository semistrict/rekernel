// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Parallel deterministic multi-node cluster coordinator using Chandy-Misra-Bryant
// (CMB) bounded lookahead barriers over virtual hnet TCP sockets.
//
// Each cluster node runs as its own sandboxed host OS process in true parallel
// across CPU cores up to the global safe horizon `H_safe = GVT + lookahead_ns`.
// All inter-node connections and streams route through the coordinator's
// deterministic discrete-event queue sorted by `(deliver_vtime_ns, src_node, src_seq)`,
// yielding bit-exact per-node and cluster-wide SHA-256 replay across runs,
// core counts, and host ISAs (macOS arm64 <-> Linux amd64).

const std = @import("std");
const c = std.c;
const wire = @import("host_wire");

extern "c" fn waitpid(pid: c.pid_t, status: ?*c_int, options: c_int) c.pid_t;
extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn setpgid(pid: c.pid_t, pgid: c.pid_t) c_int;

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
    lookahead_ns: u64 = 1_000_000, // 1 ms default CMB lookahead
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
    exit_on_node: ?u32 = null,
};

const QueuedEvent = struct {
    hdr: wire.ClusterNetEvent,
    payload: []u8,
};

const NodeState = struct {
    id: u32,
    pid: c.pid_t = 0,
    ctrl_fd: c_int = -1,
    stdout_fd: c_int = -1,
    stderr_fd: c_int = -1,
    alive: bool = true,
    in_sync: bool = false,
    is_blocked: bool = false,
    vtime_ns: u64 = 0,
    want_vtime_ns: u64 = 0,
    exit_code: i32 = 0,
    rx_queue: std.ArrayList(QueuedEvent) = .empty,
    stdout_buf: std.ArrayList(u8) = .empty,
    stderr_buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *NodeState, gpa: std.mem.Allocator) void {
        if (self.ctrl_fd >= 0) {
            _ = c.close(self.ctrl_fd);
            self.ctrl_fd = -1;
        }
        if (self.stdout_fd >= 0) {
            _ = c.close(self.stdout_fd);
            self.stdout_fd = -1;
        }
        if (self.stderr_fd >= 0) {
            _ = c.close(self.stderr_fd);
            self.stderr_fd = -1;
        }
        for (self.rx_queue.items) |ev| {
            if (ev.payload.len > 0) gpa.free(ev.payload);
        }
        self.rx_queue.deinit(gpa);
        self.stdout_buf.deinit(gpa);
        self.stderr_buf.deinit(gpa);
    }

    fn earliestRxNs(self: *const NodeState) u64 {
        if (self.rx_queue.items.len == 0) return std.math.maxInt(u64);
        return self.rx_queue.items[0].hdr.deliver_vtime_ns;
    }

    fn lowerBoundNs(self: *const NodeState) u64 {
        if (!self.alive) return std.math.maxInt(u64);
        if (!self.in_sync or !self.is_blocked) return self.vtime_ns;
        return @max(self.vtime_ns, @min(self.want_vtime_ns, self.earliestRxNs()));
    }
};

fn writeAllFd(fd: c_int, buf: [*]const u8, len: usize) bool {
    var off: usize = 0;
    while (off < len) {
        const n = c.write(fd, buf + off, len - off);
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn readAllFd(fd: c_int, buf: [*]u8, len: usize) bool {
    var off: usize = 0;
    while (off < len) {
        const n = c.read(fd, buf + off, len - off);
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn setCloexec(fd: c_int) void {
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}

fn setNonBlock(fd: c_int) void {
    const fl = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (fl >= 0) {
        const nb: c_int = @bitCast(c.O{ .NONBLOCK = true });
        _ = c.fcntl(fd, c.F.SETFL, fl | nb);
    }
}

fn drainPipeNonBlock(gpa: std.mem.Allocator, fd_ptr: *c_int, buf: *std.ArrayList(u8)) void {
    const fd = fd_ptr.*;
    if (fd < 0) return;
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &tmp, tmp.len);
        if (n > 0) {
            buf.appendSlice(gpa, tmp[0..@intCast(n)]) catch {};
            continue;
        }
        if (n == 0) {
            _ = c.close(fd);
            fd_ptr.* = -1;
            return;
        }
        const e = c._errno().*;
        if (e == @intFromEnum(c.E.INTR)) continue;
        if (e == @intFromEnum(c.E.AGAIN)) return;
        _ = c.close(fd);
        fd_ptr.* = -1;
        return;
    }
}

fn insertRxSorted(gpa: std.mem.Allocator, q: *std.ArrayList(QueuedEvent), ev: QueuedEvent) !void {
    try q.append(gpa, ev);
    var pos = q.items.len - 1;
    while (pos > 0 and wire.clusterEventLessThan(&q.items[pos].hdr, &q.items[pos - 1].hdr)) {
        const tmp = q.items[pos - 1];
        q.items[pos - 1] = q.items[pos];
        q.items[pos] = tmp;
        pos -= 1;
    }
}

fn sendSyncResp(
    gpa: std.mem.Allocator,
    nd: *NodeState,
    horizon_ns: u64,
    jump_vtime_ns: u64,
    flags: u32,
) bool {
    var deliver_count: usize = 0;
    if ((flags & wire.CLUSTER_RESP_FLAG_SHUTDOWN) == 0) {
        while (deliver_count < nd.rx_queue.items.len and
            deliver_count < wire.CLUSTER_MAX_BATCH_EVENTS and
            nd.rx_queue.items[deliver_count].hdr.deliver_vtime_ns <= horizon_ns)
        {
            deliver_count += 1;
        }
    }

    var resp: wire.ClusterSyncResp = .{
        .horizon_ns = horizon_ns,
        .jump_vtime_ns = jump_vtime_ns,
        .flags = flags,
        .num_rx = @intCast(deliver_count),
    };
    if (!writeAllFd(nd.ctrl_fd, @ptrCast(&resp), @sizeOf(wire.ClusterSyncResp))) return false;

    for (0..deliver_count) |i| {
        const ev = nd.rx_queue.items[i];
        if (!writeAllFd(nd.ctrl_fd, @ptrCast(&ev.hdr), @sizeOf(wire.ClusterNetEvent))) return false;
        if (ev.payload.len > 0) {
            if (!writeAllFd(nd.ctrl_fd, ev.payload.ptr, ev.payload.len)) return false;
            gpa.free(ev.payload);
        }
    }
    if (deliver_count > 0) {
        const rem = nd.rx_queue.items.len - deliver_count;
        if (rem > 0) {
            std.mem.copyForwards(QueuedEvent, nd.rx_queue.items[0..rem], nd.rx_queue.items[deliver_count..]);
        }
        nd.rx_queue.items.len = rem;
    }
    return true;
}

/// Computes the Global Virtual Time (GVT) lower bound across all alive nodes
/// and the resulting CMB safe horizon `G + lookahead_ns`.
pub fn computeClusterHorizon(nodes: []const NodeState, lookahead_ns: u64) struct {
    alive_count: usize,
    parked_count: usize,
    gvt_ns: u64,
    horizon_ns: u64,
} {
    var gvt: u64 = std.math.maxInt(u64);
    var alive_count: usize = 0;
    var parked_count: usize = 0;
    for (nodes) |*nd| {
        if (!nd.alive) continue;
        alive_count += 1;
        if (nd.in_sync) parked_count += 1;
        const b = nd.lowerBoundNs();
        if (b < gvt) gvt = b;
    }
    const horizon = if (gvt == std.math.maxInt(u64)) std.math.maxInt(u64) else gvt +| lookahead_ns;
    return .{
        .alive_count = alive_count,
        .parked_count = parked_count,
        .gvt_ns = gvt,
        .horizon_ns = horizon,
    };
}

fn tryWakeNodes(
    gpa: std.mem.Allocator,
    io: std.Io,
    nodes: []NodeState,
    lookahead_ns: u64,
    deadlocked: *bool,
) void {
    const info = computeClusterHorizon(nodes, lookahead_ns);
    if (info.alive_count == 0) return;

    if (info.gvt_ns == std.math.maxInt(u64)) {
        if (info.parked_count == info.alive_count) {
            deadlocked.* = true;
            std.Io.File.stderr().writeStreamingAll(
                io,
                "rekernel-cluster: cluster deadlock (all live nodes blocked with no timers or pending packets)\n",
            ) catch {};
            for (nodes) |*nd| {
                if (nd.alive and nd.in_sync) {
                    _ = sendSyncResp(gpa, nd, nd.vtime_ns, nd.vtime_ns, wire.CLUSTER_RESP_FLAG_SHUTDOWN);
                    nd.in_sync = false;
                    nd.alive = false;
                }
            }
        }
        return;
    }

    const h_safe = info.horizon_ns;
    for (nodes) |*nd| {
        if (!nd.alive or !nd.in_sync) continue;
        if (!nd.is_blocked) {
            if (h_safe > nd.vtime_ns) {
                if (!sendSyncResp(gpa, nd, h_safe, nd.vtime_ns, 0)) {
                    nd.alive = false;
                }
                nd.in_sync = false;
            }
        } else {
            const t_wake = @max(nd.vtime_ns, @min(nd.want_vtime_ns, nd.earliestRxNs()));
            if (t_wake < h_safe) {
                nd.vtime_ns = t_wake;
                if (!sendSyncResp(gpa, nd, h_safe, t_wake, 0)) {
                    nd.alive = false;
                }
                nd.in_sync = false;
            }
        }
    }
}

fn extractDetHash(stderr_bytes: []const u8) ?[]const u8 {
    const needle = "REKERNEL_DET_HASH=";
    const idx = std.mem.lastIndexOf(u8, stderr_bytes, needle) orelse return null;
    const rest = stderr_bytes[idx + needle.len ..];
    if (rest.len < 64) return null;
    return rest[0..64];
}

fn monotonicMs(io: std.Io) i64 {
    const ts = std.Io.Clock.awake.now(io);
    return @intCast(@divTrunc(ts.nanoseconds, 1_000_000));
}

pub fn runCluster(gpa: std.mem.Allocator, io: std.Io, opts: ClusterOptions) !i32 {
    if (opts.num_nodes == 0 or opts.num_nodes > wire.CLUSTER_MAX_NODES) return error.InvalidNodeCount;
    if (opts.lookahead_ns == 0) return error.InvalidLookahead;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const n: usize = opts.num_nodes;
    const nodes = try gpa.alloc(NodeState, n);
    defer {
        for (nodes) |*nd| nd.deinit(gpa);
        gpa.free(nodes);
    }
    for (nodes, 0..) |*nd, idx| {
        nd.* = .{ .id = @intCast(idx) };
    }

    const t0_ms = monotonicMs(io);

    // 1. Spawn all N node processes in parallel, each with a pre-opened AF_UNIX control pair.
    for (nodes, 0..) |*nd, idx| {
        var sv: [2]c_int = .{ -1, -1 };
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &sv) != 0) return error.SocketPairFailed;
        setCloexec(sv[0]); // parent coordinator end

        var out_p: [2]c_int = .{ -1, -1 };
        var err_p: [2]c_int = .{ -1, -1 };
        if (c.pipe(&out_p) != 0 or c.pipe(&err_p) != 0) {
            _ = c.close(sv[0]);
            _ = c.close(sv[1]);
            return error.PipeFailed;
        }
        setCloexec(out_p[0]);
        setCloexec(err_p[0]);
        setNonBlock(out_p[0]);
        setNonBlock(err_p[0]);

        var bin_path = opts.binary;
        for (opts.node_bins) |ov| {
            if (ov.node_id == nd.id) bin_path = ov.path;
        }

        // Build child argv before fork() (no allocations in child).
        var argv_list: std.ArrayList(?[*:0]const u8) = .empty;
        const bin_z = try a.dupeSentinel(u8, bin_path, 0);
        try argv_list.append(a, bin_z);

        const fd_str = try std.fmt.allocPrintSentinel(a, "{d}", .{sv[1]}, 0);
        try argv_list.append(a, "--cluster-fd");
        try argv_list.append(a, fd_str);

        const cpus_str = try std.fmt.allocPrintSentinel(a, "{d}", .{opts.cpus}, 0);
        try argv_list.append(a, "--cpus");
        try argv_list.append(a, cpus_str);

        if (opts.mem_mib) |m| {
            const mem_str = try std.fmt.allocPrintSentinel(a, "{d}", .{m}, 0);
            try argv_list.append(a, "--mem");
            try argv_list.append(a, mem_str);
        }

        for (opts.node_envs) |ev| {
            if (ev.node_id == nd.id) {
                try argv_list.append(a, "--env");
                try argv_list.append(a, try a.dupeSentinel(u8, ev.kv, 0));
            }
        }

        if (opts.guest_args.len > 0) {
            try argv_list.append(a, "--");
            for (opts.guest_args) |ga| {
                try argv_list.append(a, try a.dupeSentinel(u8, ga, 0));
            }
        }
        try argv_list.append(a, null);

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            // Put each node (and any SMP forked children) in its own process group
            // so --exit-on-node cleanly tears down the entire node tree.
            _ = setpgid(0, 0);
            // Child process: wire stdout/stderr pipes, close parent FDs, keep sv[1] open.
            _ = c.dup2(out_p[1], 1);
            _ = c.dup2(err_p[1], 2);
            _ = c.close(out_p[0]);
            _ = c.close(out_p[1]);
            _ = c.close(err_p[0]);
            _ = c.close(err_p[1]);
            _ = c.close(sv[0]);
            // Close previously spawned sibling coordinator FDs just in case.
            for (0..idx) |prev| {
                if (nodes[prev].ctrl_fd >= 0) _ = c.close(nodes[prev].ctrl_fd);
                if (nodes[prev].stdout_fd >= 0) _ = c.close(nodes[prev].stdout_fd);
                if (nodes[prev].stderr_fd >= 0) _ = c.close(nodes[prev].stderr_fd);
            }
            const argv_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(argv_list.items.ptr);
            _ = execv(bin_z, argv_ptr);
            c._exit(127);
        }

        _ = c.close(sv[1]);
        _ = c.close(out_p[1]);
        _ = c.close(err_p[1]);
        nd.pid = pid;
        nd.ctrl_fd = sv[0];
        nd.stdout_fd = out_p[0];
        nd.stderr_fd = err_p[0];

        // Send ClusterHello immediately so each node configures DetState and starts booting!
        var hello: wire.ClusterHello = .{
            .node_id = nd.id,
            .num_nodes = opts.num_nodes,
            .seed = opts.seed ^ (@as(u64, nd.id) *% 0x9e3779b97f4a7c15),
            .epoch_sec = opts.epoch_sec,
            .lookahead_ns = opts.lookahead_ns,
            .fuel_quantum = opts.fuel_quantum,
            .fuel_ns_per_unit = opts.fuel_ns_per_unit,
            .schedule = opts.schedule,
            .verify_hash = if (opts.verify_hash) 1 else 0,
        };
        if (!writeAllFd(nd.ctrl_fd, @ptrCast(&hello), @sizeOf(wire.ClusterHello))) {
            return error.HandshakeFailed;
        }
    }

    // 2. Run CMB discrete-event coordinator loop until all nodes exit.
    var total_events: u64 = 0;
    var total_syncs: u64 = 0;
    var deadlocked = false;

    const pfds = try gpa.alloc(c.pollfd, n * 3);
    defer gpa.free(pfds);

    while (true) {
        var any_alive = false;
        var any_pipe = false;
        for (nodes, 0..) |*nd, i| {
            if (nd.alive) any_alive = true;
            if (nd.stdout_fd >= 0 or nd.stderr_fd >= 0) any_pipe = true;
            pfds[i * 3 + 0] = .{
                .fd = if (nd.alive and !nd.in_sync) nd.ctrl_fd else -1,
                .events = c.POLL.IN,
                .revents = 0,
            };
            pfds[i * 3 + 1] = .{
                .fd = nd.stdout_fd,
                .events = c.POLL.IN,
                .revents = 0,
            };
            pfds[i * 3 + 2] = .{
                .fd = nd.stderr_fd,
                .events = c.POLL.IN,
                .revents = 0,
            };
        }
        if (!any_alive and !any_pipe) break;

        const pr = c.poll(pfds.ptr, @intCast(pfds.len), 100);
        if (pr < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            break;
        }

        var state_changed = false;
        for (nodes, 0..) |*nd, i| {
            if (pfds[i * 3 + 1].revents != 0) drainPipeNonBlock(gpa, &nd.stdout_fd, &nd.stdout_buf);
            if (pfds[i * 3 + 2].revents != 0) drainPipeNonBlock(gpa, &nd.stderr_fd, &nd.stderr_buf);

            if (nd.alive and !nd.in_sync and pfds[i * 3 + 0].revents != 0) {
                var req: wire.ClusterSyncReq = .{};
                if (!readAllFd(nd.ctrl_fd, @ptrCast(&req), @sizeOf(wire.ClusterSyncReq))) {
                    nd.alive = false;
                    _ = c.close(nd.ctrl_fd);
                    nd.ctrl_fd = -1;
                    state_changed = true;
                    continue;
                }
                total_syncs += 1;

                // Read and route all outgoing virtual network events from this node.
                for (0..req.num_tx) |_| {
                    var ev: wire.ClusterNetEvent = .{};
                    if (!readAllFd(nd.ctrl_fd, @ptrCast(&ev), @sizeOf(wire.ClusterNetEvent))) break;
                    var pay: []u8 = &.{};
                    if (ev.payload_len > 0 and ev.payload_len <= wire.CLUSTER_MAX_PAYLOAD) {
                        pay = try gpa.alloc(u8, ev.payload_len);
                        if (!readAllFd(nd.ctrl_fd, pay.ptr, pay.len)) {
                            gpa.free(pay);
                            break;
                        }
                    }
                    if (wire.validateClusterNetEvent(&ev, opts.num_nodes)) {
                        ev.deliver_vtime_ns = ev.emit_vtime_ns +| opts.lookahead_ns;
                        try insertRxSorted(gpa, &nodes[ev.dst_node].rx_queue, .{
                            .hdr = ev,
                            .payload = pay,
                        });
                        total_events += 1;
                    } else if (pay.len > 0) {
                        gpa.free(pay);
                    }
                }

                if (req.vtime_ns > nd.vtime_ns) nd.vtime_ns = req.vtime_ns;
                nd.want_vtime_ns = req.want_vtime_ns;
                nd.is_blocked = (req.flags & wire.CLUSTER_SYNC_FLAG_BLOCKED) != 0;

                if ((req.flags & wire.CLUSTER_SYNC_FLAG_EXITING) != 0) {
                    nd.exit_code = req.exit_code;
                    nd.alive = false;
                    nd.in_sync = false;
                    _ = sendSyncResp(gpa, nd, nd.vtime_ns, nd.vtime_ns, 0);
                    _ = c.close(nd.ctrl_fd);
                    nd.ctrl_fd = -1;
                    if (opts.exit_on_node) |target_id| {
                        if (nd.id == target_id) {
                            for (nodes) |*other| {
                                if (other.id != target_id and other.alive) {
                                    other.alive = false;
                                    other.in_sync = false;
                                    if (other.ctrl_fd >= 0) {
                                        _ = c.close(other.ctrl_fd);
                                        other.ctrl_fd = -1;
                                    }
                                    if (other.pid > 0) {
                                        _ = c.kill(-other.pid, c.SIG.KILL);
                                        _ = c.kill(other.pid, c.SIG.KILL);
                                    }
                                }
                            }
                        }
                    }
                } else {
                    nd.in_sync = true;
                }
                state_changed = true;
            }
        }

        if (state_changed) {
            tryWakeNodes(gpa, io, nodes, opts.lookahead_ns, &deadlocked);
        }
    }

    // 3. Reap all child processes and collect exit codes.
    var overall_rc: i32 = if (deadlocked) 253 else 0;
    for (nodes) |*nd| {
        if (nd.pid > 0) {
            var st: c_int = 0;
            _ = waitpid(nd.pid, &st, 0);
            const rc: i32 = if ((st & 0x7f) == 0) (st >> 8) & 0xff else 128 + (st & 0x7f);
            nd.exit_code = rc;
            const terminated_daemon = if (opts.exit_on_node) |tid| (nd.id != tid) else false;
            if (!terminated_daemon and rc != 0 and overall_rc == 0) overall_rc = rc;
        }
        drainPipeNonBlock(gpa, &nd.stdout_fd, &nd.stdout_buf);
        drainPipeNonBlock(gpa, &nd.stderr_fd, &nd.stderr_buf);
    }

    const elapsed_ms = monotonicMs(io) - t0_ms;

    // 4. Emit deterministic per-node output (ordered 0..N-1) and combined cluster hash!
    if (!opts.quiet) {
        for (nodes) |*nd| {
            var it = std.mem.splitScalar(u8, nd.stdout_buf.items, '\n');
            while (it.next()) |line| {
                const clean = std.mem.trimEnd(u8, line, "\r");
                if (clean.len == 0) continue;
                const formatted = try std.fmt.allocPrint(a, "[node {d}] {s}\n", .{ nd.id, clean });
                try std.Io.File.stdout().writeStreamingAll(io, formatted);
            }
            var eit = std.mem.splitScalar(u8, nd.stderr_buf.items, '\n');
            while (eit.next()) |line| {
                const clean = std.mem.trimEnd(u8, line, "\r");
                if (clean.len == 0) continue;
                const formatted = try std.fmt.allocPrint(a, "[node {d}] {s}\n", .{ nd.id, clean });
                try std.Io.File.stderr().writeStreamingAll(io, formatted);
            }
        }
    }

    if (opts.verify_hash) {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        for (nodes) |*nd| {
            var id_le: [4]u8 = undefined;
            std.mem.writeInt(u32, &id_le, nd.id, .little);
            hasher.update(&id_le);
            var rc_le: [4]u8 = undefined;
            std.mem.writeInt(i32, &rc_le, nd.exit_code, .little);
            hasher.update(&rc_le);
            if (extractDetHash(nd.stderr_buf.items)) |h| {
                hasher.update(h);
            } else {
                hasher.update("MISSING");
            }
        }
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        const summary = try std.fmt.allocPrint(
            a,
            "REKERNEL_CLUSTER_HASH={s} nodes={d} lookahead_ns={d} events={d} syncs={d} wall_ms={d} exit={d}\n",
            .{ hex, opts.num_nodes, opts.lookahead_ns, total_events, total_syncs, elapsed_ms, overall_rc },
        );
        try std.Io.File.stderr().writeStreamingAll(io, summary);
    }

    return overall_rc;
}

test "CMB horizon math advances blocked idle node without stalling active sender" {
    var nodes = [_]NodeState{
        .{ .id = 0, .alive = true, .in_sync = true, .is_blocked = true, .vtime_ns = 100, .want_vtime_ns = std.math.maxInt(u64) },
        .{ .id = 1, .alive = true, .in_sync = false, .is_blocked = false, .vtime_ns = 5_000_000, .want_vtime_ns = 5_000_000 },
    };
    const h = computeClusterHorizon(&nodes, 1_000_000);
    try std.testing.expectEqual(@as(usize, 2), h.alive_count);
    try std.testing.expectEqual(@as(u64, 5_000_000), h.gvt_ns);
    try std.testing.expectEqual(@as(u64, 6_000_000), h.horizon_ns);

    // Queue an incoming packet for node 0 at 5.5ms; node 1 hits 6.0ms -> GVT=5.5ms, horizon=6.5ms!
    try insertRxSorted(std.testing.allocator, &nodes[0].rx_queue, .{
        .hdr = .{ .deliver_vtime_ns = 5_500_000, .src_node = 1, .dst_node = 0, .src_seq = 1, .kind = wire.CLUSTER_EV_CONNECT },
        .payload = &.{},
    });
    defer nodes[0].rx_queue.deinit(std.testing.allocator);

    nodes[1].in_sync = true;
    nodes[1].vtime_ns = 6_000_000;
    const h2 = computeClusterHorizon(&nodes, 1_000_000);
    try std.testing.expectEqual(@as(u64, 5_500_000), h2.gvt_ns);
    try std.testing.expectEqual(@as(u64, 6_500_000), h2.horizon_ns);
    // Both node 0 (t_wake=5.5ms < 6.5ms) and node 1 (6.0ms < 6.5ms) wake in parallel!
    try std.testing.expect(nodes[0].earliestRxNs() < h2.horizon_ns);
    try std.testing.expect(nodes[1].vtime_ns < h2.horizon_ns);
}

test "clusterIpv4ToNode and clusterEventLessThan deterministic total order" {
    try std.testing.expectEqual(@as(?u32, 0), wire.clusterIpv4ToNode(.{ 10, 0, 0, 1 }, 3));
    try std.testing.expectEqual(@as(?u32, 2), wire.clusterIpv4ToNode(.{ 10, 0, 0, 3 }, 3));
    try std.testing.expectEqual(@as(?u32, null), wire.clusterIpv4ToNode(.{ 10, 0, 0, 4 }, 3));
    try std.testing.expectEqual(@as(?u32, null), wire.clusterIpv4ToNode(.{ 127, 0, 0, 1 }, 3));

    const a: wire.ClusterNetEvent = .{ .deliver_vtime_ns = 1000, .src_node = 1, .src_seq = 2 };
    const b: wire.ClusterNetEvent = .{ .deliver_vtime_ns = 1000, .src_node = 2, .src_seq = 1 };
    const c_ev: wire.ClusterNetEvent = .{ .deliver_vtime_ns = 1000, .src_node = 1, .src_seq = 3 };
    try std.testing.expect(wire.clusterEventLessThan(&a, &b));
    try std.testing.expect(wire.clusterEventLessThan(&a, &c_ev));
    try std.testing.expect(!wire.clusterEventLessThan(&b, &a));
}
