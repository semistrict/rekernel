// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Images that are a program: main(), which makes a machine of what the options say (options.zig),
// and of files and sockets of the host. All of those are open before the sandbox, in which the
// guest runs.

const std = @import("std");
const c = std.c;
const cfg = @import("uk_cfg");
const block = @import("block.zig");
const Cmdline = @import("cmdline.zig").Cmdline;
const ClusterNode = @import("cluster_node.zig").ClusterNode;
const cluster_wire = @import("cluster_wire.zig");
const dax = @import("dax.zig");
const descriptors = @import("descriptors.zig");
const Display = @import("display.zig").Display;
const ethernet = @import("ethernet.zig");
const fd_passing = @import("fd_passing.zig");
const HostTcp = @import("host_tcp.zig").HostTcp;
const kwnet = @import("kwnet_broker.zig");
const Machine = @import("machine.zig").Machine;
const PacketSocket = @import("packet_socket.zig").PacketSocket;
const PortMapping = @import("host_wire.zig").PortMapping;
const options_zig = @import("options.zig");
const Options = options_zig.Options;
const PowerButton = @import("power_button.zig").PowerButton;
const reserveSignals = @import("power_button.zig").reserveSignals;
const Replay = @import("replay.zig").Replay;
const report = @import("report.zig");
const sandbox = @import("sandbox.zig");
const storage = @import("storage.zig");
const Tcp = @import("tcp_calls.zig").Tcp;
const vsock = @import("vsock.zig");
const wasm2c = @import("wasm2c.zig");

const exit_wrong_options = 1;
const exit_trap = 254;
const exit_host = 255;

const Error = options_zig.Error || error{
    /// The host does not have what the machine needs, which was reported.
    Failed,
};

pub fn main(count: c_int, arguments: [*]const [*:0]const u8) callconv(.c) c_int {
    c._exit(run(arguments[@min(1, @as(usize, @intCast(count)))..@intCast(count)]) catch |err| switch (err) {
        error.Invalid => exit_wrong_options,
        error.Failed => exit_host,
    });
}

/// The status that the process ends with. That is right after this returns: the machine's CPUs may still use all that
/// there is here.
fn run(arguments: []const [*:0]const u8) Error!c_int {
    // Who reads what this writes may be gone.
    _ = c.sigaction(c.SIG.PIPE, &.{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 }, null);

    const options: Options = try .parse(arguments, .{
        .mem_mib = wasm2c.uk_meta_embedded_mem_mib(),
        .cmdline = std.mem.span(wasm2c.uk_meta_embedded_cmdline()),
        .ports = std.mem.span(wasm2c.uk_meta_embedded_ports()),
    });
    // For `rekernel run`: whether other programs can run in it than its command.
    if (options.describe) return @intFromBool(!descriptors.writeAll(1, std.fmt.comptimePrint("{{\"programs\":{}}}\n", .{cfg.has_programs})));
    try refuseWhatTheImageCannot(&options);
    var cmdline = try options.wholeCmdline();

    // Processes come first: they are to have nothing of the others. Threads, which they would not have, come last.
    var display: Display = undefined;
    if (options.display) |it| {
        try display.init(it.mode);
        if (it.window) try display.openWindow();
        if (it.screenshot) |path| try display.saveTo(path);
    }
    // A machine that always runs the same way does not hear of signals.
    if (options.replay == null) reserveSignals();
    var network: Network = undefined;
    if (options.has_network) {
        try network.start(&options);
        // The virtual network's, which asks the host's.
        if (!cmdline.hasOption("kw.dns=")) try options_zig.fits(cmdline.addOption("kw.dns=" ++ comptime kwnet.addressText(kwnet.DNS_IP)));
    }

    var cluster: ClusterNode = undefined;
    var replay: Replay = undefined;
    if (options.replay) |it| {
        if (it.cluster_fd) |fd| {
            cluster = ClusterNode.join(fd) catch {
                report.say("no cluster at the other end of --cluster-fd", .{});
                return error.Failed;
            };
            const ip = cluster_wire.ipAddress(cluster.hello.node);
            try addEnvironment(&cmdline, "REKERNEL_NODE_ID={d}", .{cluster.hello.node});
            try addEnvironment(&cmdline, "REKERNEL_CLUSTER_NODES={d}", .{cluster.hello.nodes});
            try addEnvironment(&cmdline, "REKERNEL_NODE_IP={d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] });
        }
        replay = .init(it, if (it.cluster_fd != null) &cluster else null);
    }

    var disk_files: [block.max_disks]block.FileDisk = undefined;
    var disks: [block.max_disks]block.Disk = undefined;
    for (try some("--disk", options.disks.items, block.max_disks), 0..) |it, i| disks[i] = try disk_files[i].open(try openFile(it));
    var dax_files: [dax.max_devices]dax.File = undefined;
    for (try some("--dax", options.dax.items, dax.max_devices), 0..) |it, i| dax_files[i] = try openFile(it);
    var peer: vsock.Remote = undefined;
    if (options.vsock_fd) |fd| peer = .{ .socket = .{ .fd = fd } };

    const machine: *Machine = try .create(.{
        .mem_mib = options.mem_mib,
        .cmdline = cmdline.slice(),
        .initrd = if (options.initrd) |path| try readFile(path) else null,
        // With fewer, which one runs would be decided less often.
        .cpus = options.cpus orelse if (options.replay != null) 4 else null,
        .disks = disks[0..options.disks.items.len],
        .dax = dax_files[0..options.dax.items.len],
        .vsock = if (options.vsock_fd != null) peer.peer() else null,
        .console = .{ .input = if (options.isIsolated()) null else 0 },
    });
    if (options.display != null) machine.display = &display;
    if (options.replay != null) machine.replay = &replay;
    var device: ethernet.Ethernet = undefined;
    if (options.has_network) {
        device = .{ .end = .{ .broker = &network.frames }, .address = kwnet.GUEST_MAC };
        machine.ethernet = &device;
    } else if (options.replay != null and replay.cluster != null) {
        device = .{ .end = .{ .cluster = &cluster }, .address = cluster_wire.deviceAddress(cluster.hello.node) };
        machine.ethernet = &device;
    }
    if (options.has_network or options.port_count > 0) {
        machine.tcp = try makeTcp(options.ports[0..options.port_count], if (options.has_network) network.connections.taker else null);
    }
    if (options.snapshot_out) |path| {
        machine.snapshot_out = try storage.createFile(path);
        // The kernel has its drivers only for what there is when it boots. Whoever goes on with the memory may have a
        // network.
        device = .{ .end = .nothing, .address = kwnet.GUEST_MAC };
        machine.ethernet = &device;
        machine.tcp = try makeTcp(&.{}, null);
    }

    var button: PowerButton = .{ .context = machine, .ask = &askToEnd, .end = &endNow };
    if (options.replay == null) button.start() catch return noThread();
    if (options.vsock_fd != null) try startThread(vsock.Remote.serve, .{ &peer, machine });
    if (options.has_network) try startThread(ethernet.Ethernet.serve, .{ &device, machine });
    if (options.display != null) {
        try startThread(Display.showFrames, .{ &display, machine });
        if (display.input != null) try startThread(Display.takeInput, .{ &display, machine });
    }

    wasm2c.uk_meta_pgo_init();
    wasm2c.uk_meta_hugepage_text();
    sandbox.enter() catch {
        report.failed("no sandbox", .{});
        return error.Failed;
    };
    const status: c_int = switch (machine.run() catch return noThread()) {
        .exited => |status| status,
        .trapped => exit_trap,
        .stopped => exit_host,
    };

    if (options.display != null) display.finish(machine);
    if (options.replay != null) {
        if (replay.options.verify_hash) replay.printHash("REKERNEL_DET_HASH", machine, status);
        if (replay.cluster) |it| it.leave(replay.schedule.now, status);
    }
    wasm2c.uk_meta_pgo_flush();
    return status;
}

fn refuseWhatTheImageCannot(options: *const Options) Error!void {
    if (options.replay != null and !cfg.has_fuel) {
        report.say("the image cannot run the same way each time: it was not sealed with --deterministic", .{});
        return error.Invalid;
    }
    if (options.isIsolated() and cfg.has_programs) {
        report.say("the image can have no --deterministic or --snapshot-out: its programs have address spaces of their own", .{});
        return error.Invalid;
    }
}

/// Of the guest's first program.
fn addEnvironment(cmdline: *Cmdline, comptime format: []const u8, values: anytype) Error!void {
    var word: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&word, "kw.env." ++ format, values) catch unreachable;
    try options_zig.fits(cmdline.addOption(text));
}

// ---- The network ----

/// A process that has one for the guest.
const Network = struct {
    frames: PacketSocket,
    connections: fd_passing.Pair,

    /// `self` stays where it is.
    fn start(self: *Network, options: *const Options) error{Failed}!void {
        self.connections = fd_passing.pair() orelse {
            report.failed("sockets for connections", .{});
            return error.Failed;
        };
        const not_its: []const c.fd_t = if (options.vsock_fd) |*fd| fd[0..1] else &.{};
        self.frames = try ethernet.startBroker(options.allowed_hosts.items, &self.connections, not_its);
    }
};

/// Those of the guest's connections, each of which is a descriptor here.
fn makeTcp(ports: []const PortMapping, broker: ?fd_passing.Taker) error{Failed}!*Tcp {
    raiseDescriptorLimit(HostTcp.max_connections);
    // Neither is ever given back.
    const its_ports = std.heap.c_allocator.dupe(PortMapping, ports) catch return noMemory();
    const listeners = std.heap.c_allocator.alloc(c.fd_t, ports.len) catch return noMemory();
    for (ports, listeners) |port, *listener| listener.* = try listen(port.host_port);
    return Tcp.create(its_ports, listeners, broker) catch {
        report.failed("no room for the guest's connections", .{});
        return error.Failed;
    };
}

/// On 127.0.0.1.
fn listen(port: u16) error{Failed}!c.fd_t {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    const yes: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &yes, @sizeOf(c_int));
    const address: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (c.bind(fd, @ptrCast(&address), @sizeOf(c.sockaddr.in)) != 0 or c.listen(fd, 128) != 0) {
        report.failed("port 127.0.0.1:{d}", .{port});
        return error.Failed;
    }
    descriptors.setNonBlocking(fd);
    return fd;
}

/// Let the process have more descriptors: `wanted`, if the system gives that many to one.
fn raiseDescriptorLimit(wanted: c.rlim_t) void {
    var limit: c.rlimit = undefined;
    if (c.getrlimit(.NOFILE, &limit) != 0) return;
    // macOS refuses more than kern.maxfilesperproc, whatever the limit says.
    for ([_]c.rlim_t{ wanted, 10240, 4096 }) |count| {
        const target = @min(count, wanted, limit.max);
        if (limit.cur >= target) return;
        if (c.setrlimit(.NOFILE, &.{ .cur = target, .max = limit.max }) == 0) return;
    }
}

// ---- Files ----

/// What there is of an option, if that is not more than `most`.
fn some(option: []const u8, files: []const options_zig.File, most: usize) Error![]const options_zig.File {
    if (files.len <= most) return files;
    report.say("more than {d} of {s}", .{ most, option });
    return error.Invalid;
}

fn openFile(file: options_zig.File) error{Failed}!storage.File {
    return switch (file) {
        .path => |spec| .open(spec),
        .inherited => |spec| .inherited(spec),
    };
}

fn readFile(path: [:0]const u8) error{Failed}![]const u8 {
    const fd = c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return notRead(path);
    defer _ = c.close(fd);
    const size = descriptors.fileSize(fd) orelse return notRead(path);
    const bytes = std.heap.c_allocator.alloc(u8, @intCast(size)) catch return noMemory();
    return if (descriptors.readAll(fd, bytes)) bytes else notRead(path);
}
fn notRead(path: []const u8) error{Failed} {
    report.failed("{s}", .{path});
    return error.Failed;
}

// ---- Threads ----

fn startThread(comptime function: anytype, arguments: anytype) error{Failed}!void {
    const thread = std.Thread.spawn(.{}, function, arguments) catch return noThread();
    thread.detach();
}
fn noThread() error{Failed} {
    report.say("no thread for the machine", .{});
    return error.Failed;
}
fn noMemory() error{Failed} {
    report.say("no memory for the machine", .{});
    return error.Failed;
}

fn askToEnd(context: *anyopaque) void {
    const machine: *Machine = @ptrCast(@alignCast(context));
    machine.interrupt(.power);
}
fn endNow(_: *anyopaque, signal: c_int) void {
    wasm2c.uk_meta_pgo_flush();
    c._exit(128 + signal);
}
