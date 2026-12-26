// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// The command line of containers: `rekernel run`, `exec`, `ps`, `stop`, `start` and `rm`.

const std = @import("std");
const c = std.c;
const container = @import("container.zig");
const spec = @import("spec.zig");
const xfs = @import("xfs.zig");

pub const usage =
    \\  rekernel run [options] --name NAME IMAGE [COMMAND ARG...]
    \\  rekernel exec [-i] [-e K=V]... [-w DIR] NAME COMMAND [ARG...]
    \\  rekernel ps
    \\  rekernel stop NAME...
    \\  rekernel start NAME...
    \\  rekernel rm [-f] NAME...
    \\
;

pub const run_usage =
    \\Run options:
    \\  --name NAME             Of the container, which stays when its command has ended (`rekernel rm` removes it)
    \\  -d, --detach            Run in the background: its output goes to console.log in its directory
    \\  -e, --env K=V           Environment variable (repeatable)
    \\  -p, --port [H:]G        TCP port of the guest to publish on the host's 127.0.0.1 (repeatable)
    \\  --cpus N                CPUs of the guest
    \\  --mem MiB               Memory of the guest
    \\  --root-size MiB         Size of the disk for what programs write to the root directory (default: 256)
    \\  --root-mode dax|blk     How the guest gets to that disk (default: dax)
    \\  --dax PATH[:ro]         Another disk, as /dev/kwdax0 and so on (repeatable)
    \\  --disk PATH[:ro]        Another disk, as /dev/wda and so on (repeatable)
    \\  --no-net                No network
    \\  --allow-host H[:PORT]   Nothing on the network but this (repeatable)
    \\  --enable-wasm-exec, --enable-arm64-exec, --wasm-exec-cache DIR, --wasm-exec-builder PATH
    \\                          Let the guest have programs compiled that it has made itself
    \\
;

const Command = enum { run, exec, ps, stop, start, rm };

/// Null: `name` is no command of this. Otherwise the exit code.
pub fn main(arena: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, name: []const u8, args: []const []const u8) !?u8 {
    const command = std.meta.stringToEnum(Command, name) orelse return null;
    if (args.len > 0 and is(args[0], "--help", "-h")) {
        try std.Io.File.stdout().writeStreamingAll(io, "Usage:\n" ++ usage ++ "\n" ++ run_usage);
        return 0;
    }
    var cli: Cli = .{
        .host = .{ .arena = arena, .io = io, .home = try container.homeDirectory(arena, environ) },
        .command = command,
        .args = args,
    };
    return switch (command) {
        .run => cli.run(),
        .exec => cli.exec(),
        .ps => cli.ps(),
        .stop => cli.forEach(container.stop),
        .start => cli.forEach(container.start),
        .rm => cli.rm(),
    } catch |err| switch (err) {
        error.Usage => 2,
        else => cli.fail(err),
    };
}

const Cli = struct {
    host: container.Host,
    command: Command,
    args: []const []const u8,
    /// The container that an error is about.
    name: []const u8 = "",

    fn run(self: *Cli) !u8 {
        const arena = self.host.arena;
        var new: container.NewContainer = .{ .name = "", .image = "" };
        var options: std.ArrayList([]const u8) = .empty;
        var disks: std.ArrayList([]const u8) = .empty;
        var dax_disks: std.ArrayList([]const u8) = .empty;
        while (try self.nextOption()) |option| {
            if (is(option, "--name", null)) {
                new.name = try self.value(option);
            } else if (is(option, "--detach", "-d")) {
                new.in_background = true;
            } else if (is(option, "--root-size", null)) {
                new.root_size_mib = try self.number(option);
            } else if (is(option, "--root-mode", null)) {
                new.root = std.meta.stringToEnum(container.RootDisk, try self.value(option)) orelse
                    return self.complain("--root-mode is dax or blk", .{});
            } else if (is(option, "--disk", null)) {
                try disks.append(arena, try self.value(option));
            } else if (is(option, "--dax", null)) {
                try dax_disks.append(arena, try self.value(option));
            } else if (is(option, "--env", "-e")) {
                try options.appendSlice(arena, &.{ "--env", try self.variable(option) });
            } else if (is(option, "--port", "-p")) {
                const port = try self.value(option);
                _ = spec.parsePortSpec(port) catch return self.complain("{s}: {s} is not [HOST:]GUEST", .{ option, port });
                try options.appendSlice(arena, &.{ "-p", port });
            } else if (is(option, "--cpus", null) or is(option, "--mem", null)) {
                const text = try std.fmt.allocPrint(arena, "{d}", .{try self.number(option)});
                try options.appendSlice(arena, &.{ option, text });
            } else if (is(option, "--allow-host", null)) {
                try options.appendSlice(arena, &.{ option, try self.value(option) });
            } else if (is(option, "--wasm-exec-cache", null) or is(option, "--wasm-exec-builder", null)) {
                try options.appendSlice(arena, &.{ option, try container.absolutePath(&self.host, try self.value(option)) });
            } else if (is(option, "--no-net", null) or is(option, "--enable-wasm-exec", null) or
                is(option, "--enable-arm64-exec", null))
            {
                try options.append(arena, option);
            } else return self.unknown(option);
        }
        if (new.name.len == 0) return self.complain("--name NAME is missing", .{});
        if (self.args.len == 0) return self.complain("the image is missing", .{});
        self.name = new.name;
        new.image = self.args[0];
        new.command = withoutSeparator(self.args[1..]);
        new.options = options.items;
        new.disks = disks.items;
        new.dax_disks = dax_disks.items;
        return container.run(&self.host, new);
    }

    fn exec(self: *Cli) !u8 {
        var env: std.ArrayList([]const u8) = .empty;
        var cwd: ?[]const u8 = null;
        var input: ?c.fd_t = null;
        while (try self.nextOption()) |option| {
            if (is(option, "--interactive", "-i")) {
                input = 0;
            } else if (is(option, "--env", "-e")) {
                try env.append(self.host.arena, try self.variable(option));
            } else if (is(option, "--workdir", "-w")) {
                cwd = try self.value(option);
            } else return self.unknown(option);
        }
        if (self.args.len == 0) return self.complain("the container is missing", .{});
        self.name = self.args[0];
        const argv = withoutSeparator(self.args[1..]);
        if (argv.len == 0) return self.complain("the command is missing", .{});
        switch (try container.exec(&self.host, self.name, .{ .argv = argv, .env = env.items, .cwd = cwd }, input)) {
            .exit => |code| return code,
            // As a shell has it.
            .refused => |reason| {
                self.say("{s}", .{reason});
                return if (std.mem.endsWith(u8, reason, "No such file or directory")) 127 else 126;
            },
        }
    }

    fn ps(self: *Cli) !u8 {
        if (self.args.len > 0) return self.complain("there are no arguments", .{});
        const entries = try container.list(&self.host);
        var widths = [_]usize{ "NAME".len, "STATUS".len };
        for (entries) |entry| {
            widths[0] = @max(widths[0], entry.name.len);
            widths[1] = @max(widths[1], entry.status.len);
        }
        var out: std.Io.Writer.Allocating = .init(self.host.arena);
        const row = "{[name]s:<[a]}  {[status]s:<[b]}  {[image]s}\n";
        try out.writer.print(row, .{ .name = "NAME", .a = widths[0], .status = "STATUS", .b = widths[1], .image = "IMAGE" });
        for (entries) |entry| {
            try out.writer.print(row, .{
                .name = entry.name,
                .a = widths[0],
                .status = entry.status,
                .b = widths[1],
                .image = entry.image,
            });
        }
        try std.Io.File.stdout().writeStreamingAll(self.host.io, out.written());
        return 0;
    }

    fn rm(self: *Cli) !u8 {
        var is_forced = false;
        while (try self.nextOption()) |option| {
            if (is(option, "--force", "-f")) is_forced = true else return self.unknown(option);
        }
        return if (is_forced) self.forEach(removeRunning) else self.forEach(removeEnded);
    }

    fn removeRunning(host: *container.Host, name: []const u8) !void {
        return container.remove(host, name, true);
    }

    fn removeEnded(host: *container.Host, name: []const u8) !void {
        return container.remove(host, name, false);
    }

    fn forEach(self: *Cli, function: anytype) !u8 {
        if (try self.nextOption()) |option| return self.unknown(option);
        if (self.args.len == 0) return self.complain("the container is missing", .{});
        var code: u8 = 0;
        for (self.args) |name| {
            self.name = name;
            function(&self.host, name) catch |err| {
                code = self.fail(err);
            };
        }
        return code;
    }

    /// Null: what follows are no options.
    fn nextOption(self: *Cli) !?[]const u8 {
        if (self.args.len == 0 or self.args[0].len < 2 or self.args[0][0] != '-') return null;
        const option = self.args[0];
        self.args = self.args[1..];
        return if (std.mem.eql(u8, option, "--")) null else option;
    }

    fn value(self: *Cli, option: []const u8) ![]const u8 {
        if (self.args.len == 0) return self.complain("{s}: its value is missing", .{option});
        defer self.args = self.args[1..];
        return self.args[0];
    }

    fn number(self: *Cli, option: []const u8) !u32 {
        const text = try self.value(option);
        const n = std.fmt.parseInt(u32, text, 10) catch 0;
        return if (n > 0) n else self.complain("{s}: {s} is not a number", .{ option, text });
    }

    fn variable(self: *Cli, option: []const u8) ![]const u8 {
        const text = try self.value(option);
        return if (std.mem.indexOfScalar(u8, text, '=') orelse 0 > 0) text else self.complain("{s}: {s} is not KEY=VALUE", .{ option, text });
    }

    fn unknown(self: *Cli, option: []const u8) error{Usage} {
        return self.complain("unknown option {s}", .{option});
    }

    fn complain(self: *Cli, comptime format: []const u8, args: anytype) error{Usage} {
        self.say(format, args);
        return error.Usage;
    }

    fn say(self: *Cli, comptime format: []const u8, args: anytype) void {
        self.print("rekernel {t}: " ++ format ++ "\n", .{self.command} ++ args);
    }

    fn print(self: *Cli, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.host.arena, format, args) catch return;
        std.Io.File.stderr().writeStreamingAll(self.host.io, text) catch {};
    }

    /// The exit code.
    fn fail(self: *Cli, err: anyerror) u8 {
        const name = self.name;
        switch (err) {
            error.BadName => self.say("'{s}' cannot be a name: letters, digits and _.- can, after a letter or digit", .{name}),
            error.NameTaken => self.say("there is a container {s} already: start it, or remove it first", .{name}),
            error.NoSuchContainer => self.say("there is no container {s}", .{name}),
            error.IsRunning => self.say("{s} is running", .{name}),
            error.NotRunning => self.say("{s} is not running", .{name}),
            error.NoState => self.say("{s} is unusable: another version made it, or it was never finished", .{name}),
            error.NoSuchImage => self.say("there is no such image", .{}),
            error.NotAnImage => self.say("the image is not one that this rekernel has sealed", .{}),
            error.ImageTooSmall => self.say("--root-size has to be {d} at least, or --root-mode blk", .{xfs.MIN_SIZE_MIB}),
            error.EndedAtOnce => self.say("{s} has ended before it was ready", .{name}),
            error.NotReady => self.say("{s} is not ready", .{name}),
            error.SupervisorFailed => self.say("the supervisor of {s} has failed", .{name}),
            error.CannotExec => self.say("no program can run in {s}", .{name}),
            error.EndOfStream => self.say("the connection to {s} is lost", .{name}),
            error.CommandTooLong => self.say("the command and its environment are longer than 64 KiB", .{}),
            else => self.say("{s}: {t}", .{ name, err }),
        }
        if (self.host.details.len > 0) self.print("{s}\n", .{self.host.details});
        self.host.details = "";
        // Those of `exec` are the program's, as with ssh.
        return if (self.command == .exec) 255 else 1;
    }
};

fn is(option: []const u8, long: []const u8, short: ?[]const u8) bool {
    return std.mem.eql(u8, option, long) or (short != null and std.mem.eql(u8, option, short.?));
}

fn withoutSeparator(args: []const []const u8) []const []const u8 {
    return if (args.len > 0 and std.mem.eql(u8, args[0], "--")) args[1..] else args;
}
