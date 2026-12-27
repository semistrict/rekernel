// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's framebuffer and input devices (drivers/video/fbdev/kwfb.c, drivers/input/kwinput.c).
// The guest draws into its own memory, from which the frames go to memory that the process with the
// window has too, and to a file at the end, if asked for.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const cfg = @import("uk_cfg");
const abi = @import("abi.zig");
const clock = @import("clock.zig");
const descriptors = @import("descriptors.zig");
const Cpu = @import("machine.zig").Cpu;
const Machine = @import("machine.zig").Machine;
const report = @import("report.zig");
const storage = @import("storage.zig");
const wire = @import("display_wire.zig");

pub const Mode = wire.DisplayModeReq;

const Shared = extern struct {
    header: wire.DisplayShmHdr,
    pixels: [wire.DISPLAY_MAX_PIXELS_BYTES]u8,
};

/// What the guest draws, in its memory.
const Picture = struct { address: u64, width: u32, height: u32, stride: u32, format: u32, len: usize };

pub const Display = struct {
    mode: Mode,
    /// All below but this is behind it.
    lock: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    shared: *Shared,
    picture: ?Picture = null,
    screenshot: ?Screenshot = null,
    /// From the window, if there is one.
    input: ?c.fd_t = null,
    events: [512]wire.KwInputEvent = undefined,
    first_event: usize = 0,
    event_count: usize = 0,

    /// `self` stays where it is. What went wrong was reported.
    pub fn init(self: *Display, mode: Mode) error{Failed}!void {
        const memory = c.mmap(null, @sizeOf(Shared), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
        if (memory == c.MAP_FAILED) {
            report.failed("memory for the display", .{});
            return error.Failed;
        }
        const shared: *Shared = @ptrCast(@alignCast(memory));
        shared.header = .{ .req_width = mode.width, .req_height = mode.height, .req_dpi = mode.dpi };
        self.* = .{ .mode = mode, .shared = shared };
    }

    /// Return in another process than this, which shows a window until that one ends, and then ends as that did.
    /// It should not have anything open yet that others wait for the machine to close.
    pub fn openWindow(self: *Display) error{Failed}!void {
        if (builtin.os.tag != .macos or cfg.is_lib) {
            report.say("there are windows on macOS only: use --display-headless", .{});
            return error.Failed;
        }
        var ends: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.DGRAM, 0, &ends) != 0) {
            report.failed("a socket for the window", .{});
            return error.Failed;
        }
        const machine = c.fork();
        if (machine < 0) {
            report.failed("a process for the window", .{});
            return error.Failed;
        }
        if (machine > 0) {
            _ = c.close(ends[1]);
            c._exit(rekernel_display_run_macos(self.shared, ends[0], machine, "rekernel Display"));
        }
        _ = c.close(ends[0]);
        _ = c.fcntl(ends[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        self.input = ends[1];
    }

    /// Have the last frame in the file at `path`, once the machine has ended.
    pub fn saveTo(self: *Display, path: [*:0]const u8) error{Failed}!void {
        self.screenshot = .{ .fd = try storage.createFile(path) };
    }

    // ---- Threads ----

    /// Show what the guest draws, for as long as the machine runs.
    pub fn showFrames(self: *Display, machine: *Machine) void {
        const frames_per_save = 30;
        var frame: usize = 0;
        while (true) : (frame += 1) {
            {
                self.acquire();
                defer self.release();
                self.show(machine);
                // It may not come to a good end.
                if (frame % frames_per_save == 0) self.save();
            }
            clock.sleep(16 * std.time.ns_per_ms);
        }
    }

    /// Give the guest what is typed and clicked in the window, for as long as there is one.
    pub fn takeInput(self: *Display, machine: *Machine) void {
        var events: [16]wire.KwInputEvent = undefined;
        while (true) {
            const n = c.read(self.input.?, std.mem.sliceAsBytes(&events).ptr, @sizeOf(@TypeOf(events)));
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            if (n <= 0) break;
            self.addEvents(events[0 .. @as(usize, @intCast(n)) / @sizeOf(wire.KwInputEvent)]);
            machine.interrupt(.input);
        }
        // Nobody could end the machine there any more.
        machine.interrupt(.power);
    }

    /// The machine has ended.
    pub fn finish(self: *Display, machine: *Machine) void {
        self.acquire();
        defer self.release();
        self.show(machine);
        self.save();
    }

    // ---- With the lock ----

    fn acquire(self: *Display) void {
        _ = c.pthread_mutex_lock(&self.lock);
    }
    fn release(self: *Display) void {
        _ = c.pthread_mutex_unlock(&self.lock);
    }

    /// Copy the picture, if it is another than before. The window knows from `seq`, which is odd meanwhile.
    fn show(self: *Display, machine: *const Machine) void {
        const picture = self.picture orelse return;
        const header = &self.shared.header;
        // RAM, which is always there.
        const drawn = machine.ram()[picture.address..][0..picture.len];
        const shown = self.shared.pixels[0..picture.len];
        const same_size = header.width == picture.width and header.height == picture.height and header.stride == picture.stride;
        if (same_size and std.mem.eql(u8, shown, drawn)) return;

        const odd = header.seq | 1;
        // Nothing of the frame is seen before this.
        _ = @atomicRmw(u32, &header.seq, .Xchg, odd, .acq_rel);
        @memcpy(shown, drawn);
        header.width = picture.width;
        header.height = picture.height;
        header.stride = picture.stride;
        header.format = picture.format;
        @atomicStore(u32, &header.attached, 1, .release);
        @atomicStore(u32, &header.seq, odd +% 1, .release);
        if (self.screenshot) |*screenshot| screenshot.is_old = true;
    }

    fn save(self: *Display) void {
        const screenshot = if (self.screenshot) |*it| it else return;
        const header = &self.shared.header;
        screenshot.save(self.shared.pixels[0 .. @as(usize, header.stride) * header.height], header);
    }

    fn addEvents(self: *Display, events: []const wire.KwInputEvent) void {
        self.acquire();
        defer self.release();
        for (events[0..@min(events.len, self.events.len - self.event_count)]) |event| {
            self.events[(self.first_event + self.event_count) % self.events.len] = event;
            self.event_count += 1;
        }
    }

    fn takeEvents(self: *Display, buffer: []wire.KwInputEvent) usize {
        self.acquire();
        defer self.release();
        const count = @min(buffer.len, self.event_count);
        for (buffer[0..count]) |*event| {
            event.* = self.events[self.first_event];
            self.first_event = (self.first_event + 1) % self.events.len;
        }
        self.event_count -= count;
        return count;
    }

    /// The guest draws there from here on. Null: not any more.
    fn attach(self: *Display, machine: *const Machine, picture: ?Picture) void {
        self.acquire();
        defer self.release();
        self.show(machine);
        self.picture = picture;
        if (picture == null) @atomicStore(u32, &self.shared.header.attached, 0, .release);
        self.show(machine);
    }
};

const Screenshot = struct {
    fd: c.fd_t,
    /// There was a frame since the last one that it has.
    is_old: bool = false,
    has_something: bool = false,

    fn save(self: *Screenshot, pixels: []const u8, header: *const wire.DisplayShmHdr) void {
        if (!self.is_old) return;
        self.is_old = false;
        // The guest clears the screen when it ends, which is not what anybody wants to see.
        if (std.mem.allEqual(u8, pixels, 0)) {
            if (self.has_something) return;
        } else self.has_something = true;
        _ = c.lseek(self.fd, 0, c.SEEK.SET);
        _ = c.ftruncate(self.fd, 0);
        _ = wire.writeFramebufferPngFd(self.fd, pixels, header.width, header.height, header.stride);
    }
};

/// rekernel_display_macos.m
extern "c" fn rekernel_display_run_macos(shared: *anyopaque, input: c.fd_t, machine: c.pid_t, title: [*:0]const u8) c_int;
export fn rk_mac_keycode_to_linux(key: u16) callconv(.c) u16 {
    return wire.macKeyCodeToLinux(key);
}

// ---- Host functions of the kernel ----

export fn w2c_unkernel_wasm_driver_fb_init(cpu: *Cpu) callconv(.c) i64 {
    return if (cpu.machine.display != null) 0 else -abi.errno.NODEV;
}

/// The size that the guest is to have: the width, and the height.
export fn w2c_unkernel_wasm_driver_fb_mode(cpu: *Cpu) callconv(.c) u32 {
    const display = cpu.machine.display orelse return 0;
    return display.mode.width << 16 | display.mode.height;
}

/// The guest draws at `address`, or not any more if that is 0. How large the screen is, in millimetres.
export fn w2c_unkernel_wasm_driver_fb_attach(cpu: *Cpu, address: u64, width: u32, height: u32, stride: u32, format: u32) callconv(.c) u32 {
    const machine = cpu.machine;
    const display = machine.display orelse return 0;
    if (address == 0) {
        display.attach(machine, null);
        return 0;
    }
    const len = wire.validateFbAttach(address, width, height, stride, format, machine.ram_len) orelse return 0;
    display.attach(machine, .{ .address = address, .width = width, .height = height, .stride = stride, .format = format, .len = @intCast(len) });
    return wire.physicalMmPacked(width, height, display.mode.dpi);
}

export fn w2c_unkernel_wasm_driver_input_init(cpu: *Cpu) callconv(.c) i64 {
    return if (cpu.machine.display != null) 0 else -abi.errno.NODEV;
}

export fn w2c_unkernel_wasm_driver_input_read(cpu: *Cpu, buffer: u64, max: u64) callconv(.c) u64 {
    const display = cpu.machine.display orelse return 0;
    var events: [32]wire.KwInputEvent = undefined;
    const count = display.takeEvents(events[0..@min(max, events.len)]);
    const bytes = std.mem.sliceAsBytes(events[0..count]);
    @memcpy(cpu.machine.slice(buffer, bytes.len), bytes);
    return count;
}

/// Which of the input devices programs have open: a bit for each.
export fn w2c_unkernel_wasm_driver_input_state(cpu: *Cpu, open: u32) callconv(.c) void {
    const display = cpu.machine.display orelse return;
    @atomicStore(u32, &display.shared.header.input_mask, open, .release);
}
