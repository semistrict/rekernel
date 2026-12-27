// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The command line of an image: options for the host, and arguments of the guest's program, which
// are all that is no option, and all that is after `--`.

const std = @import("std");
const Cmdline = @import("cmdline.zig").Cmdline;
const display = @import("display_wire.zig");
const PolicyCtx = @import("kwnet_broker.zig").PolicyCtx;
const report = @import("report.zig");
const schedule = @import("schedule.zig");
const wire = @import("host_wire.zig");
const gpa = std.heap.c_allocator;

/// What was wrong with it was reported.
pub const Error = error{Invalid};

/// Of the image, for when there is no option that says something else.
pub const Defaults = struct {
    mem_mib: usize,
    cmdline: []const u8,
    /// As in wire.parseEmbeddedPorts().
    ports: []const u8,
};

/// A path, or the number of a descriptor that the process was started with, perhaps with `:ro` behind it.
pub const File = union(enum) { path: [:0]const u8, inherited: [:0]const u8 };

/// Of a machine that runs the same way each time (replay.zig).
pub const Replay = struct {
    schedule: schedule.Options = .{},
    /// What clocks of the day say at the start.
    epoch_seconds: u64 = 1_704_067_200,
    /// After so many turns each, say what the hash is. 0: never.
    keyframe_every: u64 = 0,
    /// Say it at the end.
    verify_hash: bool = false,
    /// The other machines of a cluster are there, and it says all of the above but keyframe_every.
    cluster_fd: ?i32 = null,
};

pub const Display = struct {
    mode: display.DisplayModeReq = .{},
    window: bool = false,
    screenshot: ?[:0]const u8 = null,
};

pub const Options = struct {
    /// Say what the image is, and nothing else.
    describe: bool = false,
    mem_mib: usize,
    cpus: ?u32 = null,
    /// Words for the kernel, and maybe `--` and arguments.
    cmdline: Cmdline = .{},
    arguments: Cmdline = .{},
    has_arguments: bool = false,
    initrd: ?[:0]const u8 = null,
    disks: std.ArrayList(File) = .empty,
    dax: std.ArrayList(File) = .empty,
    vsock_fd: ?i32 = null,
    snapshot_out: ?[:0]const u8 = null,
    ports: [wire.MAX_PORT_MAPPINGS]wire.PortMapping = undefined,
    port_count: usize = 0,
    has_network: bool = true,
    allowed_hosts: std.ArrayList([*:0]const u8) = .empty,
    replay: ?Replay = null,
    display: ?Display = null,

    const Option = enum {
        mem,
        cpus,
        cmdline,
        initrd,
        disk,
        @"blk-fd",
        dax,
        @"dax-fd",
        @"vsock-fd",
        @"snapshot-out",
        port,
        @"no-ports",
        @"no-net",
        @"allow-host",
        env,
        deterministic,
        seed,
        epoch,
        schedule,
        @"fuel-quantum",
        @"fuel-ns",
        @"keyframe-every",
        @"verify-hash",
        @"cluster-fd",
        display,
        @"display-headless",
        @"display-screenshot",
        @"rekernel-describe",
    };

    /// `arguments` stay as long as the options.
    pub fn parse(arguments: []const [*:0]const u8, defaults: Defaults) Error!Options {
        var self: Options = .{ .mem_mib = defaults.mem_mib };
        try fits(self.cmdline.append(defaults.cmdline));
        wire.parseEmbeddedPorts(defaults.ports, &self.ports, &self.port_count);
        var rest: Arguments = .{ .rest = arguments };
        while (rest.next()) |argument| {
            if (std.mem.eql(u8, argument, "--")) {
                while (rest.next()) |other| try self.addArgument(other);
            } else if (optionOf(argument)) |option| {
                try self.apply(option, argument, &rest);
            } else try self.addArgument(argument);
        }
        if (self.isIsolated()) {
            self.port_count = 0;
            self.has_network = false;
            self.display = null;
        }
        return self;
    }

    /// Nothing of the host decides what becomes of the machine: it has to run the same way each time, or others go on
    /// with its memory.
    pub fn isIsolated(self: *const Options) bool {
        return self.replay != null or self.snapshot_out != null;
    }

    /// The guest's command line.
    pub fn wholeCmdline(self: *const Options) Error!Cmdline {
        var whole = self.cmdline;
        if (self.has_arguments) {
            if (!whole.hasArguments()) try fits(whole.append("--"));
            try fits(whole.append(self.arguments.slice()));
        }
        return whole;
    }

    fn optionOf(argument: []const u8) ?Option {
        if (std.mem.eql(u8, argument, "-p")) return .port;
        if (!std.mem.startsWith(u8, argument, "--")) return null;
        const name = argument[2..];
        inline for (.{ .display, .@"display-headless" }) |option| {
            if (std.mem.startsWith(u8, name, @tagName(option) ++ "=")) return option;
        }
        return std.meta.stringToEnum(Option, name);
    }

    fn apply(self: *Options, option: Option, argument: [:0]const u8, rest: *Arguments) Error!void {
        switch (option) {
            .mem => self.mem_mib = try rest.number(usize, argument),
            .cpus => self.cpus = try rest.number(u32, argument),
            .cmdline => {
                self.cmdline = .{};
                self.arguments = .{};
                self.has_arguments = false;
                try fits(self.cmdline.append(try rest.value(argument)));
            },
            .initrd => self.initrd = try rest.value(argument),
            .disk => try add(File, &self.disks, .{ .path = try rest.value(argument) }),
            .@"blk-fd" => try add(File, &self.disks, .{ .inherited = try rest.value(argument) }),
            .dax => try add(File, &self.dax, .{ .path = try rest.value(argument) }),
            .@"dax-fd" => try add(File, &self.dax, .{ .inherited = try rest.value(argument) }),
            .@"vsock-fd" => self.vsock_fd = try rest.number(i32, argument),
            .@"snapshot-out" => self.snapshot_out = try rest.value(argument),
            .port => {
                const text = try rest.value(argument);
                const port = wire.parsePortSpec(text) orelse return invalid("{s} is no port: [HOST:]GUEST", .{text});
                wire.addOrUpdatePort(&self.ports, &self.port_count, port);
            },
            .@"no-ports" => self.port_count = 0,
            .@"no-net" => self.has_network = false,
            .@"allow-host" => {
                const text = try rest.value(argument);
                if (!PolicyCtx.isRule(text)) return invalid("--allow-host {s} allows nothing: HOST[:PORT], ADDRESS[/BITS][:PORT], or 10.0.2.2:PORT for a port of this host", .{text});
                try add([*:0]const u8, &self.allowed_hosts, text);
            },
            .env => {
                var word: [Cmdline.SIZE]u8 = undefined;
                const text = std.fmt.bufPrint(&word, "kw.env.{s}", .{try rest.value(argument)}) catch return tooLong();
                try fits(self.cmdline.addOption(text));
            },
            .deterministic => _ = self.replayed(),
            .seed => self.replayed().schedule.seed = try rest.number(u64, argument),
            .epoch => self.replayed().epoch_seconds = try rest.number(u64, argument),
            .schedule => self.replayed().schedule.order = try rest.number(u64, argument),
            .@"fuel-quantum" => self.replayed().schedule.quantum = try rest.number(u64, argument),
            .@"fuel-ns" => self.replayed().schedule.unit_ns = try rest.number(u64, argument),
            .@"keyframe-every" => self.replayed().keyframe_every = try rest.number(u64, argument),
            .@"verify-hash" => self.replayed().verify_hash = true,
            .@"cluster-fd" => self.replayed().cluster_fd = try rest.number(i32, argument),
            .display, .@"display-headless" => {
                self.displayed().window = option == .display;
                if (std.mem.indexOfScalar(u8, argument, '=')) |equals| {
                    const text = argument[equals + 1 ..];
                    self.displayed().mode = display.parseDisplaySpec(text) orelse return invalid("{s} is no size of a display: WxH[@DPI]", .{text});
                } else if (rest.rest.len > 0) if (display.parseDisplaySpec(std.mem.span(rest.rest[0]))) |mode| {
                    self.displayed().mode = mode;
                    _ = rest.next();
                };
            },
            .@"display-screenshot" => self.displayed().screenshot = try rest.value(argument),
            .@"rekernel-describe" => self.describe = true,
        }
    }

    fn replayed(self: *Options) *Replay {
        if (self.replay == null) self.replay = .{};
        return &self.replay.?;
    }
    fn displayed(self: *Options) *Display {
        if (self.display == null) self.display = .{};
        return &self.display.?;
    }

    fn addArgument(self: *Options, argument: []const u8) Error!void {
        self.has_arguments = true;
        try fits(self.arguments.appendArg(argument));
    }

    fn add(comptime T: type, list: *std.ArrayList(T), item: T) Error!void {
        list.append(gpa, item) catch return invalid("no memory for the options", .{});
    }
};

const Arguments = struct {
    rest: []const [*:0]const u8,

    fn next(self: *Arguments) ?[:0]const u8 {
        if (self.rest.len == 0) return null;
        defer self.rest = self.rest[1..];
        return std.mem.span(self.rest[0]);
    }

    fn value(self: *Arguments, option: []const u8) Error![:0]const u8 {
        return self.next() orelse invalid("{s} needs something behind it", .{option});
    }

    fn number(self: *Arguments, comptime T: type, option: []const u8) Error!T {
        const text = try self.value(option);
        const it = std.fmt.parseInt(T, text, 0) catch return invalid("{s} needs a number, not {s}", .{ option, text });
        if (it < 0) return invalid("{s} is less than 0", .{option});
        return it;
    }
};

fn invalid(comptime format: []const u8, arguments: anytype) Error {
    report.say(format, arguments);
    return error.Invalid;
}

/// Of additions to a command line, for which there may be no room.
pub fn fits(result: Cmdline.Error!void) Error!void {
    result catch return tooLong();
}
fn tooLong() Error {
    return invalid("{s}", .{Cmdline.TOO_LONG});
}

// ---- Tests ----

const testing = std.testing;
const of_image: Defaults = .{ .mem_mib = 64, .cmdline = "quiet", .ports = "80" };

test "options are for the host, and the rest for the program" {
    const options: Options = try .parse(&.{ "--mem", "128", "a b", "--env", "X=1 2", "-p", "8080:80", "--unknown", "--", "--mem", "5" }, of_image);
    try testing.expectEqual(128, options.mem_mib);
    try testing.expectEqualSlices(wire.PortMapping, &.{.{ .host_port = 8080, .guest_port = 80 }}, options.ports[0..options.port_count]);
    const cmdline = try options.wholeCmdline();
    try testing.expectEqualStrings(
        \\quiet "kw.env.X=1 2" -- "a b" --unknown --mem 5
    , cmdline.slice());
}

test "without options, all is as in the image" {
    const options: Options = try .parse(&.{}, of_image);
    try testing.expectEqual(64, options.mem_mib);
    try testing.expectEqual(1, options.port_count);
    try testing.expectEqual(null, options.replay);
    try testing.expectEqualStrings("quiet", (try options.wholeCmdline()).slice());
}

test "options of the display and of deterministic runs" {
    const options: Options = try .parse(&.{ "--display-headless", "640x480", "--display-screenshot", "x.png" }, of_image);
    try testing.expectEqual(640, options.display.?.mode.width);
    try testing.expect(!options.display.?.window);
    try testing.expectEqualStrings("x.png", options.display.?.screenshot.?);
    const other: Options = try .parse(&.{ "--display=800x600@144", "word" }, of_image);
    try testing.expectEqual(144, other.display.?.mode.dpi);
    try testing.expect(other.display.?.window and other.has_arguments);
    const replayed: Options = try .parse(&.{ "--seed", "0x10", "--display" }, of_image);
    try testing.expectEqual(16, replayed.replay.?.schedule.seed);
    try testing.expect(replayed.display == null and !replayed.has_network and replayed.port_count == 0);
}
