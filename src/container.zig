// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Docker-like container lifecycle backed by persistent real ext2/ext4 disks
// (kwblk /dev/wda + optional extra --disk volumes) and a Unix control socket
// (~/.rekernel/run/<name>.sock) multiplexed over AF_VSOCK -> kwbox tty serve.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const ext2 = @import("ext2.zig");
const xfs = @import("xfs.zig");
const native = @import("native.zig");
const spec_mod = @import("spec.zig");
const vsock = @import("vsock.zig");

const VSOCK_TCP_BASE: u32 = 100000;

extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

// Control socket frame types
const CTRL_EXEC_REQ: u8 = 1;
const CTRL_STDIN_DATA: u8 = 2;
const CTRL_STDIN_EOF: u8 = 3;
const CTRL_STOP_REQ: u8 = 4;
const CTRL_PING_REQ: u8 = 5;

const CTRL_STDOUT_DATA: u8 = 10;
const CTRL_STDERR_DATA: u8 = 11;
const CTRL_EXIT_STATUS: u8 = 12;
const CTRL_ERROR_MSG: u8 = 13;
const CTRL_PONG: u8 = 14;

pub const ContainerState = struct {
    name: []const u8,
    binary: []const u8,
    root_disk: []const u8,
    root_size_mib: u32,
    root_mode: []const u8 = "dax",
    root_fs: []const u8 = "xfs",
    extra_disks: []const []const u8,
    dax_disks: []const []const u8 = &.{},
    ports: []const []const u8 = &.{},
    no_net: bool = false,
    allow_hosts: []const []const u8 = &.{},
    enable_wasm_exec: bool = false,
    enable_arm64_exec: bool = false,
    wasm_exec_cache: ?[]const u8 = null,
    wasm_exec_builder: ?[]const u8 = null,
    socket_path: []const u8,
    cpus: u32 = 0,
    memory_mib: u32,
    pid: i32,
    status: []const u8,
};

pub const RunContainerOptions = struct {
    name: []const u8,
    binary: []const u8,
    root_size_mib: u32 = 256,
    root_mode: []const u8 = "dax",
    root_fs: ?[]const u8 = null,
    extra_disks: []const []const u8 = &.{},
    dax_disks: []const []const u8 = &.{},
    ports: []const []const u8 = &.{},
    no_net: bool = false,
    allow_hosts: []const []const u8 = &.{},
    enable_wasm_exec: bool = false,
    enable_arm64_exec: bool = false,
    wasm_exec_cache: ?[]const u8 = null,
    wasm_exec_builder: ?[]const u8 = null,
    cpus: u32 = 0,
    detach: bool = false,
    memory_mib: u32 = 128,
    home_override: ?[]const u8 = null,
};

/// Format a DAX-ready sparse filesystem image in pure Zig with zero external tools.
/// Defaults to XFS v5 (materialized from the embedded sparse 64 MiB template and
/// grown online inside the Linux 7.3 guest via `XFS_IOC_FSGROWFSDATA`) on both
/// macOS and Linux. Formats `ext2`/`ext4` only when explicitly requested.
/// Returns the filesystem type string ("xfs", "ext4", or "ext2").
pub fn mkfsDaxImage(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    size_mib: u32,
    label: []const u8,
    preferred_fs: ?[]const u8,
) ![]const u8 {
    const fs = preferred_fs orelse "xfs";
    if (std.mem.eql(u8, fs, "xfs") or std.mem.eql(u8, fs, "auto")) {
        try xfs.mkfsXfs(gpa, io, path, size_mib, label);
        return "xfs";
    }
    if (std.mem.eql(u8, fs, "ext4")) {
        try ext2.mkfsExt2(gpa, io, path, size_mib, label);
        return "ext4";
    }
    if (std.mem.eql(u8, fs, "ext2")) {
        try ext2.mkfsExt2(gpa, io, path, size_mib, label);
        return "ext2";
    }
    return error.UnsupportedFilesystem;
}

fn detectDiskFs(io: std.Io, path: []const u8) []const u8 {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return "xfs";
    defer file.close(io);
    var magic: [4]u8 = undefined;
    const n = file.readPositionalAll(io, &magic, 0) catch return "xfs";
    if (n == 4 and std.mem.eql(u8, &magic, "XFSB")) return "xfs";
    return "ext4";
}

pub const ExecContainerOptions = struct {
    name: []const u8,
    argv: []const []const u8,
    env: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    home_override: ?[]const u8 = null,
};

const ExecRequestPayload = struct {
    argv: []const []const u8,
    env: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
};

pub fn resolveRekernelHome(gpa: std.mem.Allocator, env_map: *const std.process.Environ.Map, override: ?[]const u8) ![]u8 {
    if (override) |o| return try gpa.dupe(u8, o);
    if (env_map.get("REKERNEL_HOME")) |h| {
        if (h.len > 0) return try gpa.dupe(u8, h);
    }
    const home = env_map.get("HOME") orelse "/tmp";
    return std.fmt.allocPrint(gpa, "{s}/.rekernel", .{home});
}

fn writeCtrlFrame(fd: c.fd_t, kind: u8, payload: []const u8) !void {
    var hdr: [5]u8 = undefined;
    hdr[0] = kind;
    std.mem.writeInt(u32, hdr[1..5], @intCast(payload.len), .little);
    try vsock.writeAllFd(fd, &hdr);
    if (payload.len > 0) try vsock.writeAllFd(fd, payload);
}

const CtrlFrame = struct {
    kind: u8,
    payload: []u8,
};

fn readCtrlFrame(gpa: std.mem.Allocator, fd: c.fd_t) !CtrlFrame {
    var hdr: [5]u8 = undefined;
    try vsock.readAllFd(fd, &hdr);
    const len = std.mem.readInt(u32, hdr[1..5], .little);
    if (len > 16 * 1024 * 1024) return error.FrameTooLarge;
    const payload = try gpa.alloc(u8, len);
    errdefer gpa.free(payload);
    if (len > 0) try vsock.readAllFd(fd, payload);
    return .{ .kind = hdr[0], .payload = payload };
}

fn fillSockaddrUn(path: []const u8) !c.sockaddr.un {
    var addr: c.sockaddr.un = std.mem.zeroes(c.sockaddr.un);
    addr.family = c.AF.UNIX;
    if (path.len >= addr.path.len) return error.SocketPathTooLong;
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

fn bindUnixListener(path: []const u8) !c.fd_t {
    var addr = try fillSockaddrUn(path);
    // Remove stale socket file if present.
    _ = c.unlink(@ptrCast(&addr.path));
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.BindFailed;
    if (c.listen(fd, 64) != 0) return error.ListenFailed;
    return fd;
}

fn connectUnixSocket(path: []const u8) !c.fd_t {
    var addr = try fillSockaddrUn(path);
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.ConnectFailed;
    return fd;
}

fn isPidAlive(pid: i32) bool {
    if (pid <= 0) return false;
    return c.kill(pid, @enumFromInt(0)) == 0;
}

fn saveContainerState(gpa: std.mem.Allocator, io: std.Io, home: []const u8, state: ContainerState) !void {
    const dir = try std.fmt.allocPrint(gpa, "{s}/containers/{s}", .{ home, state.name });
    defer gpa.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fmt.allocPrint(gpa, "{s}/state.json", .{dir});
    defer gpa.free(path);
    const json = try std.json.Stringify.valueAlloc(gpa, state, .{ .whitespace = .indent_2 });
    defer gpa.free(json);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json });
}

fn loadContainerState(arena: std.mem.Allocator, io: std.Io, home: []const u8, name: []const u8) !ContainerState {
    const path = try std.fmt.allocPrint(arena, "{s}/containers/{s}/state.json", .{ home, name });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch return error.ContainerNotFound;
    const parsed = try std.json.parseFromSlice(ContainerState, arena, bytes, .{ .ignore_unknown_fields = true });
    return parsed.value;
}

const ClientHandlerCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mux: *vsock.VsockMux,
    client_fd: c.fd_t,
    stop_flag: *std.atomic.Value(bool),
};

fn stdinForwardThread(gpa: std.mem.Allocator, client_fd: c.fd_t, conn: *vsock.VsockConn) void {
    while (true) {
        const frame = readCtrlFrame(gpa, client_fd) catch break;
        defer gpa.free(frame.payload);
        if (frame.kind == CTRL_STDIN_DATA) {
            if (frame.payload.len > 0) {
                vsock.writeTtyFrame(conn, vsock.TTY_DATA, 0, frame.payload) catch break;
            }
        } else if (frame.kind == CTRL_STDIN_EOF) {
            vsock.writeTtyFrame(conn, vsock.TTY_EOF, 0, &.{}) catch {};
            break;
        }
    }
}

fn handleControlClient(ctx: *ClientHandlerCtx) void {
    defer {
        _ = c.close(ctx.client_fd);
        ctx.gpa.destroy(ctx);
    }

    const first = readCtrlFrame(ctx.gpa, ctx.client_fd) catch return;
    defer ctx.gpa.free(first.payload);

    if (first.kind == CTRL_PING_REQ) {
        writeCtrlFrame(ctx.client_fd, CTRL_PONG, &.{}) catch {};
        return;
    }

    if (first.kind == CTRL_STOP_REQ) {
        ctx.stop_flag.store(true, .release);
        // Trigger clean sync + unmount + poweroff inside the guest over kwtty.
        if (vsock.openTtyPipesSession(ctx.gpa, ctx.mux, .{
            .argv = &.{ "/bin/sh", "-c", "sync; exec poweroff -f" },
            .timeout_ms = 5000,
        })) |conn| {
            defer conn.close();
            while (true) {
                const f = vsock.readTtyFrame(ctx.gpa, conn) catch break;
                ctx.gpa.free(f.payload);
                if (f.frame_type == vsock.TTY_EXIT or f.frame_type == vsock.TTY_ERROR) break;
            }
        } else |_| {}
        writeCtrlFrame(ctx.client_fd, CTRL_EXIT_STATUS, &.{0}) catch {};
        return;
    }

    if (first.kind != CTRL_EXEC_REQ) {
        writeCtrlFrame(ctx.client_fd, CTRL_ERROR_MSG, "unexpected control request") catch {};
        return;
    }

    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = std.json.parseFromSlice(ExecRequestPayload, a, first.payload, .{ .ignore_unknown_fields = true }) catch {
        writeCtrlFrame(ctx.client_fd, CTRL_ERROR_MSG, "invalid exec request JSON") catch {};
        return;
    };
    const req = parsed.value;
    if (req.argv.len == 0) {
        writeCtrlFrame(ctx.client_fd, CTRL_ERROR_MSG, "exec requires a command") catch {};
        return;
    }

    const conn = vsock.openTtyPipesSession(ctx.gpa, ctx.mux, .{
        .argv = req.argv,
        .env = req.env,
        .cwd = req.cwd,
        .timeout_ms = 15000,
    }) catch |err| {
        const msg = std.fmt.allocPrint(a, "exec connect failed: {s}", .{@errorName(err)}) catch "exec connect failed";
        writeCtrlFrame(ctx.client_fd, CTRL_ERROR_MSG, msg) catch {};
        return;
    };
    defer conn.close();

    // Forward client stdin -> guest kwtty on a helper thread.
    const stdin_th = std.Thread.spawn(.{}, stdinForwardThread, .{ ctx.gpa, ctx.client_fd, conn }) catch null;

    var exit_code: u8 = 0;
    while (true) {
        const frame = vsock.readTtyFrame(ctx.gpa, conn) catch break;
        defer ctx.gpa.free(frame.payload);
        switch (frame.frame_type) {
            vsock.TTY_DATA => {
                writeCtrlFrame(ctx.client_fd, CTRL_STDOUT_DATA, frame.payload) catch break;
            },
            vsock.TTY_STDERR => {
                writeCtrlFrame(ctx.client_fd, CTRL_STDERR_DATA, frame.payload) catch break;
            },
            vsock.TTY_EXIT => {
                if (frame.payload.len >= 2) {
                    exit_code = if (frame.payload[0] == 0) frame.payload[1] else (128 +% frame.payload[1]);
                }
                break;
            },
            vsock.TTY_ERROR => {
                writeCtrlFrame(ctx.client_fd, CTRL_ERROR_MSG, frame.payload) catch {};
                exit_code = 127;
                break;
            },
            else => {},
        }
    }

    writeCtrlFrame(ctx.client_fd, CTRL_EXIT_STATUS, &.{exit_code}) catch {};
    _ = c.shutdown(ctx.client_fd, c.SHUT.RDWR);
    if (stdin_th) |th| th.join();
}

const AcceptLoopCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    listen_fd: c.fd_t,
    mux: *vsock.VsockMux,
    stop_flag: *std.atomic.Value(bool),
};

fn acceptLoop(ctx: *AcceptLoopCtx) void {
    while (!ctx.stop_flag.load(.acquire)) {
        var pfd = [_]c.pollfd{.{ .fd = ctx.listen_fd, .events = c.POLL.IN, .revents = 0 }};
        const pr = c.poll(&pfd, 1, 100);
        if (pr <= 0) continue;
        if ((pfd[0].revents & c.POLL.IN) == 0) continue;
        const client_fd = c.accept(ctx.listen_fd, null, null);
        if (client_fd < 0) continue;

        const hctx = ctx.gpa.create(ClientHandlerCtx) catch {
            _ = c.close(client_fd);
            continue;
        };
        hctx.* = .{
            .gpa = ctx.gpa,
            .io = ctx.io,
            .mux = ctx.mux,
            .client_fd = client_fd,
            .stop_flag = ctx.stop_flag,
        };
        if (std.Thread.spawn(.{}, handleControlClient, .{hctx})) |th| {
            th.detach();
        } else |_| {
            _ = c.close(client_fd);
            ctx.gpa.destroy(hctx);
        }
    }
}

const TcpFwdClientCtx = struct {
    gpa: std.mem.Allocator,
    mux: *vsock.VsockMux,
    tcp_fd: c.fd_t,
    guest_port: u16,
};

fn tcpToVsockPump(tcp_fd: c.fd_t, conn: *vsock.VsockConn) void {
    var buf: [32 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(tcp_fd, &buf, buf.len);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) {
            conn.shutdownSend();
            break;
        }
        conn.writeAll(buf[0..@intCast(n)]) catch break;
    }
}

fn handleTcpFwdClient(ctx: *TcpFwdClientCtx) void {
    defer {
        _ = c.close(ctx.tcp_fd);
        ctx.gpa.destroy(ctx);
    }
    const one: c_int = 1;
    _ = c.setsockopt(ctx.tcp_fd, c.IPPROTO.TCP, c.TCP.NODELAY, &one, @sizeOf(c_int));
    const conn = ctx.mux.connect(VSOCK_TCP_BASE + @as(u32, ctx.guest_port), 5000) catch return;
    defer conn.close();

    const tx_th = std.Thread.spawn(.{}, tcpToVsockPump, .{ ctx.tcp_fd, conn }) catch null;
    var buf: [32 * 1024]u8 = undefined;
    while (true) {
        const n = conn.read(&buf) catch break;
        if (n == 0) {
            _ = c.shutdown(ctx.tcp_fd, c.SHUT.WR);
            break;
        }
        vsock.writeAllFd(ctx.tcp_fd, buf[0..n]) catch break;
    }
    _ = c.shutdown(ctx.tcp_fd, c.SHUT.RDWR);
    if (tx_th) |th| th.join();
}

const TcpListenerInfo = struct {
    fd: c.fd_t,
    host_port: u16,
    guest_port: u16,
};

const TcpFwdLoopCtx = struct {
    gpa: std.mem.Allocator,
    listeners: []const TcpListenerInfo,
    mux: *vsock.VsockMux,
    stop_flag: *std.atomic.Value(bool),
};

fn bindHostTcpListener(host_port: u16) !c.fd_t {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    var sa: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
    sa.family = c.AF.INET;
    sa.port = std.mem.nativeToBig(u16, host_port);
    sa.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (c.bind(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in)) != 0) return error.BindFailed;
    if (c.listen(fd, 128) != 0) return error.ListenFailed;
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    return fd;
}

fn tcpForwardAcceptLoop(ctx: *TcpFwdLoopCtx) void {
    var pfds: [32]c.pollfd = undefined;
    const count = @min(ctx.listeners.len, pfds.len);
    while (!ctx.stop_flag.load(.acquire)) {
        for (0..count) |i| {
            pfds[i] = .{ .fd = ctx.listeners[i].fd, .events = c.POLL.IN, .revents = 0 };
        }
        const pr = c.poll(&pfds, @intCast(count), 100);
        if (pr <= 0) continue;
        for (0..count) |i| {
            if ((pfds[i].revents & c.POLL.IN) == 0) continue;
            const cfd = c.accept(ctx.listeners[i].fd, null, null);
            if (cfd < 0) continue;
            const cctx = ctx.gpa.create(TcpFwdClientCtx) catch {
                _ = c.close(cfd);
                continue;
            };
            cctx.* = .{
                .gpa = ctx.gpa,
                .mux = ctx.mux,
                .tcp_fd = cfd,
                .guest_port = ctx.listeners[i].guest_port,
            };
            if (std.Thread.spawn(.{}, handleTcpFwdClient, .{cctx})) |th| {
                th.detach();
            } else |_| {
                _ = c.close(cfd);
                ctx.gpa.destroy(cctx);
            }
        }
    }
}

/// Core container supervisor loop: boots the sealed binary with persistent real
/// ext4 root disk (/dev/wda) + extra volumes + --vsock-fd, serves control socket,
/// waits for clean exit, and updates state.json to "stopped".
pub fn superviseContainer(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    state: ContainerState,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Ensure run dir exists.
    const run_dir = try std.fmt.allocPrint(a, "{s}/run", .{home});
    try std.Io.Dir.cwd().createDirPath(io, run_dir);

    // Ensure persistent root disk exists (FS-DAX XFS/ext4 by default to avoid guest page cache).
    const use_dax_root = !std.mem.eql(u8, state.root_mode, "blk");
    var root_fs = state.root_fs;
    if (!native.fileExists(io, state.root_disk)) {
        if (use_dax_root) {
            root_fs = try mkfsDaxImage(gpa, io, state.root_disk, state.root_size_mib, "rekernel-rt", null);
        } else {
            try ext2.mkfsExt2(gpa, io, state.root_disk, state.root_size_mib, "rekernel-root");
            root_fs = "ext4";
        }
    }

    // Create socketpair for --vsock-fd (host end = sv[0], guest end = sv[1]).
    var sv: [2]c.fd_t = .{ -1, -1 };
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &sv) != 0) return error.SocketpairFailed;
    const host_vsock_fd = sv[0];
    const guest_vsock_fd = sv[1];

    // Ensure guest_vsock_fd is inherited across exec (clear FD_CLOEXEC) while host end stays CLOEXEC.
    _ = c.fcntl(host_vsock_fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    _ = c.fcntl(guest_vsock_fd, c.F.SETFD, @as(c_int, 0));

    const listen_fd = try bindUnixListener(state.socket_path);
    _ = c.fcntl(listen_fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

    var tcp_listeners: std.ArrayList(TcpListenerInfo) = .empty;
    var guest_ports_env: std.ArrayList(u8) = .empty;
    for (state.ports) |pspec| {
        const parsed = try spec_mod.parsePortSpec(pspec);
        const lfd = try bindHostTcpListener(parsed.host_port);
        try tcp_listeners.append(a, .{
            .fd = lfd,
            .host_port = parsed.host_port,
            .guest_port = parsed.guest_port,
        });
        if (guest_ports_env.items.len > 0) try guest_ports_env.append(a, ',');
        const gstr = try std.fmt.allocPrint(a, "{d}", .{parsed.guest_port});
        try guest_ports_env.appendSlice(a, gstr);
    }

    const console_log = try std.fmt.allocPrint(a, "{s}/containers/{s}/console.log", .{ home, state.name });

    // Build argv for sealed binary.
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, state.binary);
    if (state.cpus > 0) {
        const cpus_str = try std.fmt.allocPrint(a, "{d}", .{state.cpus});
        try argv.appendSlice(a, &.{ "--cpus", cpus_str });
    }
    if (use_dax_root) {
        try argv.appendSlice(a, &.{ "--dax", state.root_disk });
    } else {
        try argv.appendSlice(a, &.{ "--disk", state.root_disk });
    }
    for (state.extra_disks) |d| {
        try argv.appendSlice(a, &.{ "--disk", d });
    }
    for (state.dax_disks) |d| {
        try argv.appendSlice(a, &.{ "--dax", d });
    }
    if (state.no_net) {
        try argv.append(a, "--no-net");
    }
    for (state.allow_hosts) |ah| {
        try argv.appendSlice(a, &.{ "--allow-host", ah });
    }
    if (state.enable_wasm_exec) {
        try argv.append(a, "--enable-wasm-exec");
    }
    if (state.enable_arm64_exec) {
        try argv.append(a, "--enable-arm64-exec");
    }
    if (state.enable_wasm_exec or state.enable_arm64_exec) {
        if (state.wasm_exec_cache) |cdir| {
            try argv.appendSlice(a, &.{ "--wasm-exec-cache", cdir });
        }
        if (state.wasm_exec_builder) |bpath| {
            try argv.appendSlice(a, &.{ "--wasm-exec-builder", bpath });
        }
    }
    const vsock_fd_str = try std.fmt.allocPrint(a, "{d}", .{guest_vsock_fd});
    try argv.appendSlice(a, &.{ "--vsock-fd", vsock_fd_str });
    if (guest_ports_env.items.len > 0) {
        const penv = try std.fmt.allocPrint(a, "REKERNEL_PORTS={s}", .{guest_ports_env.items});
        try argv.appendSlice(a, &.{ "--env", penv });
    }
    if (use_dax_root) {
        const fs_env = try std.fmt.allocPrint(a, "REKERNEL_ROOT_FS={s}", .{root_fs});
        try argv.appendSlice(a, &.{ "--env", "REKERNEL_ROOT_DAX=1", "--env", fs_env, "--env", "REKERNEL_DAEMON=1" });
    } else {
        // Legacy kwblk (/dev/wda) root disk mode.
        try argv.appendSlice(a, &.{ "--env", "REKERNEL_ROOT_DISK=1", "--env", "REKERNEL_DAEMON=1" });
    }
    try argv.appendSlice(a, &.{ "--", "/sbin/rekernel-daemon" });

    // Spawn guest binary via POSIX fork+exec so guest_vsock_fd is cleanly inherited!
    const argv_z = try a.alloc(?[*:0]const u8, argv.items.len + 1);
    for (argv.items, 0..) |arg, i| {
        argv_z[i] = (try a.dupeSentinel(u8, arg, 0)).ptr;
    }
    argv_z[argv.items.len] = null;
    const log_z = try a.dupeSentinel(u8, console_log, 0);

    const child_pid = c.fork();
    if (child_pid < 0) {
        _ = c.close(host_vsock_fd);
        _ = c.close(guest_vsock_fd);
        _ = c.close(listen_fd);
        return error.ForkFailed;
    }
    if (child_pid == 0) {
        // Child: redirect stdout/stderr to console.log, stdin to /dev/null, exec binary.
        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(c.mode_t, 0));
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            if (devnull > 2) _ = c.close(devnull);
        }
        const logfd = c.open(log_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o644));
        if (logfd >= 0) {
            _ = c.dup2(logfd, 1);
            _ = c.dup2(logfd, 2);
            if (logfd > 2) _ = c.close(logfd);
        }
        _ = execv(argv_z[0].?, @ptrCast(argv_z.ptr));
        c._exit(127);
    }

    // Parent closes its copy of guest_vsock_fd.
    _ = c.close(guest_vsock_fd);

    var live_state = state;
    live_state.pid = @intCast(c.getpid());
    live_state.status = "running";
    try saveContainerState(gpa, io, home, live_state);

    const mux = try vsock.VsockMux.init(gpa, io, host_vsock_fd);
    var stop_flag = std.atomic.Value(bool).init(false);

    var accept_ctx: AcceptLoopCtx = .{
        .gpa = gpa,
        .io = io,
        .listen_fd = listen_fd,
        .mux = mux,
        .stop_flag = &stop_flag,
    };
    const accept_th = try std.Thread.spawn(.{}, acceptLoop, .{&accept_ctx});

    var tcp_fwd_ctx: TcpFwdLoopCtx = .{
        .gpa = gpa,
        .listeners = tcp_listeners.items,
        .mux = mux,
        .stop_flag = &stop_flag,
    };
    const tcp_fwd_th: ?std.Thread = if (tcp_listeners.items.len > 0)
        try std.Thread.spawn(.{}, tcpForwardAcceptLoop, .{&tcp_fwd_ctx})
    else
        null;

    // Wait for guest binary to exit.
    var wstatus: c_int = 0;
    while (c.waitpid(child_pid, &wstatus, 0) < 0) {
        if (std.posix.errno(@as(isize, -1)) != .INTR) break;
    }

    stop_flag.store(true, .release);
    _ = c.close(listen_fd);
    for (tcp_listeners.items) |tl| _ = c.close(tl.fd);
    accept_th.join();
    if (tcp_fwd_th) |th| th.join();
    mux.shutdownAndDestroy();

    // Remove socket file and mark state stopped (preserving root.img!).
    if (fillSockaddrUn(state.socket_path)) |addr| {
        _ = c.unlink(@ptrCast(&addr.path));
    } else |_| {}

    live_state.pid = 0;
    live_state.status = "stopped";
    try saveContainerState(gpa, io, home, live_state);
}

pub fn runContainer(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    self_exe: []const u8,
    opts: RunContainerOptions,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const home = try resolveRekernelHome(a, env_map, opts.home_override);
    const bin_abs = try std.fs.path.resolve(a, &.{opts.binary});
    if (!native.fileExists(io, bin_abs)) return error.BinaryNotFound;

    const cdir = try std.fmt.allocPrint(a, "{s}/containers/{s}", .{ home, opts.name });
    try std.Io.Dir.cwd().createDirPath(io, cdir);
    const run_dir = try std.fmt.allocPrint(a, "{s}/run", .{home});
    try std.Io.Dir.cwd().createDirPath(io, run_dir);

    const use_dax_root = !std.mem.eql(u8, opts.root_mode, "blk");
    const root_disk = try std.fmt.allocPrint(a, "{s}/{s}", .{
        cdir,
        if (use_dax_root) "root.dax.img" else "root.img",
    });
    const sock_path = try std.fmt.allocPrint(a, "{s}/{s}.sock", .{ run_dir, opts.name });

    // Resolve extra disk and DAX paths (preserving optional :ro suffix).
    var resolved_disks: std.ArrayList([]const u8) = .empty;
    for (opts.extra_disks) |spec| {
        if (std.mem.endsWith(u8, spec, ":ro")) {
            const p = try std.fs.path.resolve(a, &.{spec[0 .. spec.len - 3]});
            try resolved_disks.append(a, try std.fmt.allocPrint(a, "{s}:ro", .{p}));
        } else {
            try resolved_disks.append(a, try std.fs.path.resolve(a, &.{spec}));
        }
    }
    var resolved_dax: std.ArrayList([]const u8) = .empty;
    for (opts.dax_disks) |spec| {
        if (std.mem.endsWith(u8, spec, ":ro")) {
            const p = try std.fs.path.resolve(a, &.{spec[0 .. spec.len - 3]});
            try resolved_dax.append(a, try std.fmt.allocPrint(a, "{s}:ro", .{p}));
        } else {
            try resolved_dax.append(a, try std.fs.path.resolve(a, &.{spec}));
        }
    }

    // Create sparse persistent root image (FS-DAX XFS v5 by default to avoid guest page cache).
    var root_fs: []const u8 = opts.root_fs orelse if (use_dax_root) "xfs" else "ext4";
    if (!native.fileExists(io, root_disk)) {
        if (use_dax_root) {
            root_fs = try mkfsDaxImage(gpa, io, root_disk, opts.root_size_mib, "rekernel-rt", opts.root_fs);
        } else {
            try ext2.mkfsExt2(gpa, io, root_disk, opts.root_size_mib, "rekernel-root");
            root_fs = "ext4";
        }
    } else if (opts.root_fs == null and use_dax_root) {
        root_fs = detectDiskFs(io, root_disk);
    }

    const state: ContainerState = .{
        .name = opts.name,
        .binary = bin_abs,
        .root_disk = root_disk,
        .root_size_mib = opts.root_size_mib,
        .root_mode = opts.root_mode,
        .root_fs = root_fs,
        .extra_disks = resolved_disks.items,
        .dax_disks = resolved_dax.items,
        .ports = opts.ports,
        .no_net = opts.no_net,
        .allow_hosts = opts.allow_hosts,
        .enable_wasm_exec = opts.enable_wasm_exec,
        .enable_arm64_exec = opts.enable_arm64_exec,
        .wasm_exec_cache = opts.wasm_exec_cache,
        .wasm_exec_builder = opts.wasm_exec_builder,
        .socket_path = sock_path,
        .cpus = opts.cpus,
        .memory_mib = opts.memory_mib,
        .pid = 0,
        .status = "starting",
    };
    try saveContainerState(gpa, io, home, state);

    if (!opts.detach) {
        try superviseContainer(gpa, io, home, state);
        return;
    }

    // Detached mode: spawn `rekernel _supervise --home <home> <name>` in its own session,
    // wait until the control socket responds to PING and guest kwtty is ready!
    const sup_pid = c.fork();
    if (sup_pid < 0) return error.ForkFailed;
    if (sup_pid == 0) {
        _ = c.setsid();
        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(c.mode_t, 0));
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
            _ = c.dup2(devnull, 2);
            if (devnull > 2) _ = c.close(devnull);
        }
        const exe_z = a.dupeSentinel(u8, self_exe, 0) catch c._exit(127);
        const cmd_z = a.dupeSentinel(u8, "_supervise", 0) catch c._exit(127);
        const hflag_z = a.dupeSentinel(u8, "--home", 0) catch c._exit(127);
        const home_z = a.dupeSentinel(u8, home, 0) catch c._exit(127);
        const name_z = a.dupeSentinel(u8, opts.name, 0) catch c._exit(127);
        var sup_argv = [_:null]?[*:0]const u8{ exe_z.ptr, cmd_z.ptr, hflag_z.ptr, home_z.ptr, name_z.ptr, null };
        _ = execv(exe_z.ptr, @ptrCast(&sup_argv));
        c._exit(127);
    }

    // Wait up to 15s for control socket to accept PING.
    var waited: u64 = 0;
    var ready = false;
    while (waited < 15000) : (waited += 50) {
        if (connectUnixSocket(sock_path)) |fd| {
            defer _ = c.close(fd);
            if (writeCtrlFrame(fd, CTRL_PING_REQ, &.{})) |_| {
                if (readCtrlFrame(a, fd)) |pong| {
                    if (pong.kind == CTRL_PONG) {
                        ready = true;
                        break;
                    }
                } else |_| {}
            } else |_| {}
        } else |_| {}
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ContainerStartTimeout;

    const msg = try std.fmt.allocPrint(a, "rekernel: started container {s} (disk {s}, {d} MiB sparse {s} {s}, socket {s})\n", .{
        opts.name,
        root_disk,
        opts.root_size_mib,
        root_fs,
        if (use_dax_root) "FS-DAX" else "kwblk",
        sock_path,
    });
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

pub fn runSuperviseEntry(gpa: std.mem.Allocator, io: std.Io, home: []const u8, name: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const state = try loadContainerState(arena_state.allocator(), io, home, name);
    try superviseContainer(gpa, io, home, state);
}

pub fn startContainer(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    self_exe: []const u8,
    name: []const u8,
    home_override: ?[]const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const home = try resolveRekernelHome(a, env_map, home_override);
    const state = try loadContainerState(a, io, home, name);
    if (std.mem.eql(u8, state.status, "running") and isPidAlive(state.pid)) {
        return error.ContainerAlreadyRunning;
    }
    try runContainer(gpa, io, env_map, self_exe, .{
        .name = state.name,
        .binary = state.binary,
        .root_size_mib = state.root_size_mib,
        .root_mode = state.root_mode,
        .root_fs = state.root_fs,
        .extra_disks = state.extra_disks,
        .dax_disks = state.dax_disks,
        .ports = state.ports,
        .cpus = state.cpus,
        .detach = true,
        .memory_mib = state.memory_mib,
        .home_override = home,
    });
}

pub fn execContainer(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    opts: ExecContainerOptions,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const home = try resolveRekernelHome(a, env_map, opts.home_override);
    const state = try loadContainerState(a, io, home, opts.name);

    const fd = connectUnixSocket(state.socket_path) catch return error.ContainerNotRunning;
    defer _ = c.close(fd);

    const payload = try std.json.Stringify.valueAlloc(a, ExecRequestPayload{
        .argv = opts.argv,
        .env = opts.env,
        .cwd = opts.cwd,
    }, .{});
    try writeCtrlFrame(fd, CTRL_EXEC_REQ, payload);
    // Close guest stdin cleanly for non-interactive exec.
    try writeCtrlFrame(fd, CTRL_STDIN_EOF, &.{});

    while (true) {
        const frame = readCtrlFrame(gpa, fd) catch return 1;
        defer gpa.free(frame.payload);
        switch (frame.kind) {
            CTRL_STDOUT_DATA => {
                if (frame.payload.len > 0) {
                    try std.Io.File.stdout().writeStreamingAll(io, frame.payload);
                }
            },
            CTRL_STDERR_DATA => {
                if (frame.payload.len > 0) {
                    try std.Io.File.stderr().writeStreamingAll(io, frame.payload);
                }
            },
            CTRL_EXIT_STATUS => {
                return if (frame.payload.len > 0) frame.payload[0] else 0;
            },
            CTRL_ERROR_MSG => {
                try std.Io.File.stderr().writeStreamingAll(io, "rekernel exec: ");
                try std.Io.File.stderr().writeStreamingAll(io, frame.payload);
                try std.Io.File.stderr().writeStreamingAll(io, "\n");
                return 1;
            },
            else => {},
        }
    }
}

pub fn stopContainer(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    name: []const u8,
    home_override: ?[]const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const home = try resolveRekernelHome(a, env_map, home_override);
    var state = try loadContainerState(a, io, home, name);

    if (connectUnixSocket(state.socket_path)) |fd| {
        defer _ = c.close(fd);
        writeCtrlFrame(fd, CTRL_STOP_REQ, &.{}) catch {};
        _ = readCtrlFrame(a, fd) catch {};
    } else |_| {}

    // Wait up to 5s for supervisor to exit cleanly, then SIGTERM as fallback.
    var waited: u64 = 0;
    while (waited < 5000 and isPidAlive(state.pid)) : (waited += 50) {
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    if (isPidAlive(state.pid)) {
        _ = c.kill(state.pid, c.SIG.TERM);
        io.sleep(.fromMilliseconds(200), .awake) catch {};
    }
    state.pid = 0;
    state.status = "stopped";
    try saveContainerState(gpa, io, home, state);

    const msg = try std.fmt.allocPrint(a, "rekernel: stopped container {s} (persistent disk preserved at {s})\n", .{
        name,
        state.root_disk,
    });
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

pub fn removeContainer(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    name: []const u8,
    force: bool,
    home_override: ?[]const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const home = try resolveRekernelHome(a, env_map, home_override);
    const state = try loadContainerState(a, io, home, name);
    if (isPidAlive(state.pid)) {
        if (!force) return error.ContainerRunning;
        try stopContainer(gpa, io, env_map, name, home);
    }
    const cdir = try std.fmt.allocPrint(a, "{s}/containers/{s}", .{ home, name });
    try std.Io.Dir.cwd().deleteTree(io, cdir);
    if (fillSockaddrUn(state.socket_path)) |addr| {
        _ = c.unlink(@ptrCast(&addr.path));
    } else |_| {}
    const msg = try std.fmt.allocPrint(a, "rekernel: removed container {s}\n", .{name});
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

pub fn listContainers(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    home_override: ?[]const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const home = try resolveRekernelHome(a, env_map, home_override);
    const croot = try std.fmt.allocPrint(a, "{s}/containers", .{home});

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "NAME\tSTATUS\tPID\tDISK\tBINARY\n");

    if (std.Io.Dir.cwd().openDir(io, croot, .{ .iterate = true })) |dir_val| {
        var dir = dir_val;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |ent| {
            if (ent.kind != .directory) continue;
            const st = loadContainerState(a, io, home, ent.name) catch continue;
            const alive = isPidAlive(st.pid);
            const status = if (alive) "running" else "stopped";
            const pid_show: i32 = if (alive) st.pid else 0;
            const line = try std.fmt.allocPrint(a, "{s}\t{s}\t{d}\t{d}MiB ({s})\t{s}\n", .{
                st.name,
                status,
                pid_show,
                st.root_size_mib,
                st.root_disk,
                st.binary,
            });
            try out.appendSlice(a, line);
        }
    } else |_| {}

    try std.Io.File.stdout().writeStreamingAll(io, out.items);
}

test "container defaults to FS-DAX XFS root mode and mkfsDaxImage supports xfs and ext4" {
    const opts: RunContainerOptions = .{ .name = "demo", .binary = "/bin/true" };
    try std.testing.expectEqualStrings("dax", opts.root_mode);

    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const tmp_xfs = "/tmp/rekernel-test-dax-root-xfs.img";
    defer std.Io.Dir.cwd().deleteFile(io, tmp_xfs) catch {};
    const fs_xfs = try mkfsDaxImage(gpa, io, tmp_xfs, 128, "dax-xfs", null);
    try std.testing.expectEqualStrings("xfs", fs_xfs);
    const st_xfs = try std.Io.Dir.cwd().statFile(io, tmp_xfs, .{});
    try std.testing.expectEqual(@as(u64, 128 * 1024 * 1024), st_xfs.size);
    try std.testing.expectEqualStrings("xfs", detectDiskFs(io, tmp_xfs));

    const tmp_ext4 = "/tmp/rekernel-test-dax-root-ext4.img";
    defer std.Io.Dir.cwd().deleteFile(io, tmp_ext4) catch {};
    const fs_ext4 = try mkfsDaxImage(gpa, io, tmp_ext4, 8, "dax-test", "ext4");
    try std.testing.expectEqualStrings("ext4", fs_ext4);
    const st_ext4 = try std.Io.Dir.cwd().statFile(io, tmp_ext4, .{});
    try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), st_ext4.size);
    try std.testing.expectEqualStrings("ext4", detectDiskFs(io, tmp_ext4));

    try std.testing.expectError(error.UnsupportedFilesystem, mkfsDaxImage(gpa, io, tmp_ext4, 64, "bad", "btrfs"));
}
