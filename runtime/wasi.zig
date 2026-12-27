// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the guest's kernel has through WASI preview 1 (arch/wasm/kernel/wasi.c): its clocks, the
// console, random numbers, the first CPU's wait for interrupts, the command line, which are the
// arguments of a program, and the initrd, which is a file. And the few other host functions like these.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const cfg = @import("uk_cfg");
const clock = @import("clock.zig");
const descriptors = @import("descriptors.zig");
const machine_zig = @import("machine.zig");
const waits = @import("waits.zig");
const wasm2c = @import("wasm2c.zig");
const Cpu = machine_zig.Cpu;
const Machine = machine_zig.Machine;
const Stack = @import("fibers.zig").Stack;

/// What a host function returns.
const Errno = enum(u32) { success = 0, again = 6, badf = 8, inval = 28, noent = 44, notdir = 54, rofs = 69 };

// ---- The guest's memory ----

/// The buffers of a read or a write.
const Buffers = struct {
    machine: *const Machine,
    list: u64,
    left: u32,

    fn next(self: *Buffers) ?[]u8 {
        if (self.left == 0) return null;
        const address = self.machine.read(u32, self.list);
        const len = self.machine.read(u32, self.list + 4);
        self.list += 8;
        self.left -= 1;
        return self.machine.slice(address, len);
    }
};

// ---- The command line ----

const program_name = "vmlinux";

export fn w2c_wasi__snapshot__preview1_args_sizes_get(cpu: *Cpu, count: u32, size: u32) callconv(.c) Errno {
    cpu.machine.write(u32, count, 2);
    cpu.machine.write(u32, size, @intCast(program_name.len + 1 + cpu.machine.cmdline.slice().len + 1));
    return .success;
}

export fn w2c_wasi__snapshot__preview1_args_get(cpu: *Cpu, pointers: u32, buffer: u32) callconv(.c) Errno {
    var at: u64 = buffer;
    for ([_][]const u8{ program_name, cpu.machine.cmdline.slice() }, 0..) |argument, i| {
        cpu.machine.write(u32, @as(u64, pointers) + i * 4, @truncate(at));
        const to = cpu.machine.slice(at, argument.len + 1);
        @memcpy(to[0..argument.len], argument);
        to[argument.len] = 0;
        at += to.len;
    }
    return .success;
}

// ---- Clocks and random numbers ----

const clock_realtime = 0;

/// The guest's: time went by in a snapshot, too.
pub fn monotonicTime(machine: *const Machine) u64 {
    return clock.now(.MONOTONIC) +% machine.clock_ahead;
}

fn timeOf(machine: *const Machine, id: u32) ?u64 {
    if (id > 3) return null;
    if (machine.replay) |replay| return if (id == clock_realtime) (replay.options.epoch_seconds *| std.time.ns_per_s) +| replay.time() else replay.time();
    return if (id == clock_realtime) clock.now(.REALTIME) else monotonicTime(machine);
}

export fn w2c_wasi__snapshot__preview1_clock_time_get(cpu: *Cpu, id: u32, _: u64, time: u32) callconv(.c) Errno {
    cpu.check();
    cpu.machine.write(u64, time, timeOf(cpu.machine, id) orelse return .inval);
    return .success;
}

extern "c" fn arc4random_buf(buffer: [*]u8, len: usize) void;

export fn w2c_wasi__snapshot__preview1_random_get(cpu: *Cpu, address: u32, len: u32) callconv(.c) Errno {
    const buffer = cpu.machine.slice(address, len);
    if (cpu.machine.replay) |replay| {
        replay.random(buffer);
    } else if (builtin.os.tag == .linux) {
        var rest = buffer;
        while (rest.len > 0) {
            const n = c.getrandom(rest.ptr, rest.len, 0);
            if (n > 0) rest = rest[@intCast(n)..] else if (std.posix.errno(n) != .INTR) return .inval;
        }
    } else arc4random_buf(buffer.ptr, buffer.len);
    return .success;
}

// ---- The console ----

/// How many descriptors select() can have.
const fd_setsize = 1024;

pub const Console = struct {
    /// Null: standard output has what the guest writes.
    write: ?*const fn (context: ?*anyopaque, bytes: [*]const u8, len: usize) callconv(.c) void = null,
    context: ?*anyopaque = null,
    /// Null: the guest reads nothing.
    input: ?c.fd_t = null,

    /// Whether reading returns at once: with input, or because there is no more.
    fn hasInput(self: *const Console) bool {
        const fd = self.input orelse return false;
        if (builtin.os.tag == .macos and fd < fd_setsize) {
            // Its poll() has no devices, such as /dev/null.
            var readable: [fd_setsize / 32]u32 = @splat(0);
            readable[@intCast(@divTrunc(fd, 32))] = @as(u32, 1) << @intCast(@mod(fd, 32));
            var at_once: c.timeval = .{ .sec = 0, .usec = 0 };
            return select(fd + 1, &readable, null, null, &at_once) > 0;
        }
        var polled = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        return c.poll(&polled, 1, 0) > 0;
    }

    /// Null if there is none yet. The console is a terminal, whose input has no end but a key that says so to the
    /// program that reads. Where the input has ended, somebody leans on that key: the first one may only end a line,
    /// and whoever reads later is to know it too. The guest takes as many as its buffers hold.
    fn read(self: *const Console, buffer: []u8) ?usize {
        const ctrl_d = 0x04;
        if (!self.hasInput()) return null;
        const n = c.read(self.input.?, buffer.ptr, buffer.len);
        if (n > 0) return @intCast(n);
        if (n < 0) switch (std.posix.errno(n)) {
            .INTR, .AGAIN => return null,
            else => {},
        };
        @memset(buffer, ctrl_d);
        return buffer.len;
    }
};

extern "c" fn select(count: c_int, readable: [*]u32, writable: ?[*]u32, exceptional: ?[*]u32, timeout: *c.timeval) c_int;

export fn w2c_wasi__snapshot__preview1_fd_write(cpu: *Cpu, fd: u32, list: u32, count: u32, written: u32) callconv(.c) Errno {
    if (fd != 1 and fd != 2) return .badf;
    const console = &cpu.machine.console;
    var buffers: Buffers = .{ .machine = cpu.machine, .list = list, .left = count };
    var total: usize = 0;
    while (buffers.next()) |bytes| : (total +|= bytes.len) {
        if (console.write) |write| write(console.context, bytes.ptr, bytes.len) else {
            // If nobody reads it any more, the guest goes on without.
            _ = descriptors.writeAll(@intCast(fd), bytes);
        }
    }
    cpu.machine.write(u32, written, std.math.lossyCast(u32, total));
    return .success;
}

export fn w2c_unkernel_wasm_driver_console_size(cpu: *Cpu) callconv(.c) u32 {
    var size: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    if (cpu.machine.replay == null) {
        var of_terminal: std.posix.winsize = undefined;
        if (c.ioctl(1, @bitCast(@as(u32, c.T.IOCGWINSZ)), &of_terminal) == 0 and of_terminal.row > 0 and of_terminal.col > 0) size = of_terminal;
    }
    return @as(u32, size.row) << 16 | size.col;
}

/// Where the CPU is, as text.
export fn w2c_unkernel_wasm_dump_stacktrace(cpu: *Cpu, address: u64, max: u64) callconv(.c) void {
    if (address == 0 or max == 0) return;
    const buffer = cpu.machine.slice(address, @min(max, 64 << 10));
    const stack: Stack = .at(@frameAddress());
    _ = wasm2c.uk_meta_format_backtrace(buffer.ptr, buffer.len, stack.bottom(), stack.top());
}

// ---- The initrd, a file in a directory that the kernel finds open ----

const directory_fd = 3;
const first_file_fd = 4;

pub const Files = struct {
    initrd: []const u8,
    lock: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    /// How much was read of each that is open.
    positions: [16]?usize = @splat(null),

    fn open(self: *Files) ?u32 {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        for (&self.positions, first_file_fd..) |*position, fd| if (position.* == null) {
            position.* = 0;
            return @intCast(fd);
        };
        return null;
    }

    /// The next of it, at most `len`. Null if `fd` is not open.
    fn read(self: *Files, fd: u32, len: usize) ?[]const u8 {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        const position = self.find(fd) orelse return null;
        const rest = self.initrd[position.*.?..];
        const some = rest[0..@min(len, rest.len)];
        position.*.? += some.len;
        return some;
    }

    fn isOpen(self: *Files, fd: u32) bool {
        return self.read(fd, 0) != null;
    }

    fn close(self: *Files, fd: u32) bool {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        (self.find(fd) orelse return false).* = null;
        return true;
    }

    fn find(self: *Files, fd: u32) ?*?usize {
        const i = fd -% first_file_fd;
        if (i >= self.positions.len or self.positions[i] == null) return null;
        return &self.positions[i];
    }
};

export fn w2c_wasi__snapshot__preview1_fd_read(cpu: *Cpu, fd: u32, list: u32, count: u32, read: u32) callconv(.c) Errno {
    const machine = cpu.machine;
    var buffers: Buffers = .{ .machine = machine, .list = list, .left = count };
    var total: usize = 0;
    while (buffers.next()) |buffer| {
        if (buffer.len == 0) continue;
        const n = if (fd == 0) machine.console.read(buffer) orelse break else n: {
            const bytes = machine.files.read(fd, buffer.len) orelse return .badf;
            @memcpy(buffer[0..bytes.len], bytes);
            break :n bytes.len;
        };
        total +|= n;
        if (n < buffer.len) break;
    }
    machine.write(u32, read, std.math.lossyCast(u32, total));
    return if (fd == 0 and total == 0) .again else .success;
}

export fn w2c_wasi__snapshot__preview1_fd_close(cpu: *Cpu, fd: u32) callconv(.c) Errno {
    return if (cpu.machine.files.close(fd)) .success else .badf;
}

export fn w2c_wasi__snapshot__preview1_fd_filestat_get(cpu: *Cpu, fd: u32, stat: u32) callconv(.c) Errno {
    const character_device = 2;
    const directory = 3;
    const regular_file = 4;
    const kind: u8 = if (fd < directory_fd) character_device else if (fd == directory_fd) directory else regular_file;
    if (kind == regular_file and !cpu.machine.files.isOpen(fd)) return .badf;
    const buffer = cpu.machine.slice(stat, 64);
    @memset(buffer, 0);
    buffer[16] = kind;
    std.mem.writeInt(u64, buffer[24..32], 1, .little);
    if (kind == regular_file) std.mem.writeInt(u64, buffer[32..40], cpu.machine.files.initrd.len, .little);
    return .success;
}

export fn w2c_wasi__snapshot__preview1_fd_prestat_get(cpu: *Cpu, fd: u32, stat: u32) callconv(.c) Errno {
    if (fd != directory_fd) return .badf;
    cpu.machine.write(u32, stat, 0); // a directory
    cpu.machine.write(u32, @as(u64, stat) + 4, "/".len); // its name
    return .success;
}

export fn w2c_wasi__snapshot__preview1_path_open(
    cpu: *Cpu,
    directory: u32,
    _: u32,
    path: u32,
    path_len: u32,
    how: u32,
    _: u64,
    _: u64,
    _: u32,
    opened: u32,
) callconv(.c) Errno {
    const create = 1 << 0;
    const only_directory = 1 << 1;
    const truncate = 1 << 3;
    if (directory != directory_fd) return .badf;
    if (how & (create | truncate) != 0) return .rofs;
    if (how & only_directory != 0) return .notdir;
    var copy: [32]u8 = undefined;
    if (path_len > copy.len) return .noent;
    @memcpy(copy[0..path_len], cpu.machine.slice(path, path_len));
    var name: []const u8 = copy[0..path_len];
    while (std.mem.startsWith(u8, name, "./") or std.mem.startsWith(u8, name, "/")) name = name[std.mem.findScalar(u8, name, '/').? + 1 ..];
    if (cpu.machine.files.initrd.len == 0 or !std.mem.eql(u8, name, "initrd")) return .noent;
    cpu.machine.write(u32, opened, cpu.machine.files.open() orelse return .inval);
    return .success;
}

// ---- Waiting, and the end ----

const event_clock = 0;
const event_read = 1;

/// The first CPU has nothing to do, or looks whether there is input.
export fn w2c_wasi__snapshot__preview1_poll_oneoff(cpu: *Cpu, wanted: u32, events: u32, count: u32, happened: u32) callconv(.c) Errno {
    const machine = cpu.machine;
    cpu.check();
    // What the kernel wants to have back with each.
    var of_input: ?u64 = null;
    var of_clock: ?u64 = null;
    var timeout_ns: ?u64 = null;
    for (0..count) |i| {
        const at = wanted + i * 48;
        const back = machine.read(u64, at);
        switch (machine.read(u8, at + 8)) {
            event_clock => {
                const is_absolute = machine.read(u16, at + 40) & 1 != 0;
                const time = machine.read(u64, at + 24);
                const ns = if (is_absolute) time -| (timeOf(machine, machine.read(u32, at + 16)) orelse return .inval) else time;
                if (timeout_ns == null or ns < timeout_ns.?) {
                    timeout_ns = ns;
                    of_clock = back;
                }
            },
            event_read => if (machine.read(u32, at + 16) == 0 and machine.console.input != null) {
                of_input = back;
            },
            else => {},
        }
    }

    var input_came = false;
    if (@atomicLoad(u32, machine.interrupts, .seq_cst) == 0) {
        if (machine.replay) |replay| {
            _ = replay.wait(machine.interrupts, 0, timeout_ns);
        } else {
            input_came = of_input != null and machine.console.hasInput();
            if (!input_came) {
                // Nothing interrupts it for input.
                const longest: ?u64 = if (of_input != null) 5 * std.time.ns_per_ms else null;
                _ = waits.wait(machine.interrupts, 0, if (timeout_ns) |ns| @min(ns, longest orelse ns) else longest);
                input_came = of_input != null and machine.console.hasInput();
            }
        }
    }

    const event: struct { u64, u8 } = if (input_came) .{ of_input.?, event_read } else if (of_clock) |back| .{ back, event_clock } else {
        machine.write(u32, happened, 0);
        return .success;
    };
    const buffer = machine.slice(events, 32);
    @memset(buffer, 0);
    std.mem.writeInt(u64, buffer[0..8], event.@"0", .little);
    buffer[10] = event.@"1";
    if (input_came) std.mem.writeInt(u64, buffer[16..24], 1, .little);
    machine.write(u32, happened, 1);
    return .success;
}

export fn w2c_wasi__snapshot__preview1_sched_yield(cpu: *Cpu) callconv(.c) Errno {
    cpu.check();
    if (cpu.machine.replay) |replay| replay.yield();
    return .success;
}

export fn w2c_wasi__snapshot__preview1_proc_exit(cpu: *Cpu, status: u32) callconv(.c) noreturn {
    cpu.leave(.{ .exited = @bitCast(status) });
}
