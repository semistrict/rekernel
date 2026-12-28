// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The machine that the guest's kernel runs on: its memory, its CPUs, which are threads of this
// process (cpu_threads.zig), and its devices, which have modules of their own.
//
// The kernel is not trusted. Host functions get numbers and addresses from it that can be anything,
// on all CPUs at once, and its memory changes while they look at it: they check a copy, and use that.

const std = @import("std");
const c = std.c;
const cfg = @import("uk_cfg");
const abi = @import("abi.zig");
const block = @import("block.zig");
const Cmdline = @import("cmdline.zig").Cmdline;
const cpu_threads = @import("cpu_threads.zig");
const dax = @import("dax.zig");
const Display = @import("display.zig").Display;
const Ethernet = @import("ethernet.zig").Ethernet;
const fibers = @import("fibers.zig");
const ProgramHost = @import("program_host.zig").ProgramHost;
const programs = @import("programs.zig");
const replay = @import("replay.zig");
const report = @import("report.zig");
const signals = @import("signals.zig");
const snapshot = @import("snapshot.zig");
const Tcp = @import("tcp_calls.zig").Tcp;
const ticker_zig = @import("ticker.zig");
const vsock = @import("vsock.zig");
const waits = @import("waits.zig");
const wasi = @import("wasi.zig");
const wasm2c = @import("wasm2c.zig");

const max_cpus = abi.max_cpus;
pub const End = cpu_threads.End;

/// What a machine is made of. All that is not a number has to stay as long as the machine.
pub const Options = struct {
    mem_mib: usize,
    cmdline: []const u8,
    /// Null: the image's.
    initrd: ?[]const u8 = null,
    /// Null: as many as the host has, but not more than 4.
    cpus: ?u32 = null,
    disks: []const block.Disk = &.{},
    dax: []const dax.File = &.{},
    vsock: ?vsock.Peer = null,
    console: wasi.Console = .{},
};

pub const Machine = struct {
    memory: *wasm2c.Memory,
    /// From guest address 0 on, as far as the kernel can touch: wasm2c.memory_reach.
    base: [*]u8,
    ram_len: u64,
    cpu_count: u32,
    first: Cpu,
    threads: cpu_threads.CpuThreads = .{},
    /// Those that have started, for the ticker and `kick`.
    cpus: [max_cpus]std.atomic.Value(?*Cpu) = @splat(.init(null)),
    /// Live fiber tasks across all CPUs (bounded by `fibers.max_tasks`).
    live_tasks: std.atomic.Value(usize) = .init(0),
    ticker: ticker_zig.Ticker(Cpu),
    /// The kernel's `wasm_host_irqs`: interrupts, for which the first CPU waits.
    interrupts: *u32,
    cmdline: Cmdline = .{},
    /// How much the guest's monotonic clock is ahead of the host's.
    clock_ahead: u64 = 0,

    console: wasi.Console,
    files: wasi.Files,
    disks: block.Disks,
    dax: dax.Devices,
    vsock: ?vsock.Device,
    program_host: if (cfg.has_programs) *ProgramHost else void,

    // What whoever made the machine adds, before it runs.

    ethernet: ?*Ethernet = null,
    /// Null: the guest has the TCP connections that its own kernel makes.
    tcp: ?*Tcp = null,
    display: ?*Display = null,
    /// The machine runs the same way each time.
    replay: ?*replay.Replay = null,
    /// Where the memory goes, and the machine ends, once the first program is ready.
    snapshot_out: ?c.fd_t = null,

    /// What went wrong was reported.
    pub fn create(options: Options) error{Failed}!*Machine {
        return createOrFail(options) catch |err| {
            if (err == error.OutOfMemory) report.say("no memory for the machine", .{});
            return error.Failed;
        };
    }

    fn createOrFail(options: Options) error{ Failed, OutOfMemory }!*Machine {
        wasm2c.wasm_rt_init();
        signals.prepare();
        const image: ?snapshot.Image = if (cfg.is_snapshot) try snapshot.Image.embedded() else null;
        const mem_mib = @max(options.mem_mib, if (image) |i| i.memMib() else 0);
        const pages = @max(@as(u64, mem_mib) * 16, wasm2c.minMemoryPages());
        const max_pages = @max(pages, wasm2c.maxMemoryPages());

        const self = try std.heap.c_allocator.create(Machine);
        errdefer std.heap.c_allocator.destroy(self);
        // Programs in windows have parts of it at other addresses.
        const file = if (cfg.has_windows) wasm2c.createMemoryFile(pages << 16) else -1;
        if (cfg.has_windows and file < 0) {
            report.failed("memory for the guest", .{});
            return error.Failed;
        }
        const memory = wasm2c.Memory.create(pages, max_pages, file) orelse return error.OutOfMemory;
        errdefer memory.destroy();
        self.* = .{
            .memory = memory,
            .base = memory.data(),
            .ram_len = memory.size(),
            .cpu_count = std.math.clamp(options.cpus orelse defaultCpus(), 1, max_cpus),
            .first = undefined,
            .ticker = .{ .cpus = &self.cpus, .interval_ns = ticker_zig.wantedInterval() },
            .interrupts = undefined,
            .console = options.console,
            .files = .{ .initrd = options.initrd orelse wasm2c.uk_meta_embedded_initrd()[0..wasm2c.uk_meta_embedded_initrd_len()] },
            .disks = .init(options.disks),
            .dax = .{},
            .vsock = if (options.vsock) |peer| .{ .peer = peer } else null,
            .program_host = undefined,
        };
        errdefer if (self.vsock) |*device| device.deinit();

        self.cmdline.append(options.cmdline) catch {
            report.say("{s}", .{Cmdline.TOO_LONG});
            return error.Failed;
        };
        // They are threads, which start soon enough, and programs ask how many CPUs there are.
        self.cmdline.startAllCpus();
        // The kernel would take what is in between for RAM.
        if (options.dax.len > 0) self.cmdline.capMemory(mem_mib);
        try self.dax.attach(memory, options.dax);
        if (image) |i| self.clock_ahead = try i.restore(self.ram());
        if (cfg.has_programs) self.program_host = try .create(self, file);

        try self.first.init(self, 0);
        errdefer self.first.deinit();
        self.interrupts = self.wordAt(self.first.kernel.interruptsAddress()) orelse {
            report.say("the kernel has no interrupts", .{});
            return error.Failed;
        };
        return self;
    }

    /// Once `run` returned, or in place of it. Only of libraries: the CPUs of an executable go on until it ends.
    pub fn destroy(self: *Machine) void {
        comptime std.debug.assert(cfg.is_lib and !cfg.has_programs);
        self.threads.deinit();
        self.first.deinit();
        if (self.vsock) |*device| device.deinit();
        self.memory.destroy();
        std.heap.c_allocator.destroy(self);
    }

    /// Until the machine ends.
    pub fn run(self: *Machine) error{NoThread}!End {
        (if (self.replay != null) replay.hooks else waits.hooks).install();
        if (cfg.has_windows) self.program_host.start();
        signals.install();
        // A machine that runs the same way each time does not hear of what happens when.
        if (cfg.has_windows or (self.tcp != null and self.replay == null)) {
            std.debug.assert(has_ticker);
            if (self.tcp) |tcp| self.ticker.watch = tcp.watch(self);
            try self.ticker.start();
        }
        return self.threads.run(self);
    }

    // ---- Memory ----

    pub fn ram(self: *const Machine) []align(std.heap.page_size_min) u8 {
        return @alignCast(self.base[0..self.ram_len]);
    }

    /// Of the guest's RAM, or of a file that is part of its memory, which may be for reading only.
    /// Nobody may hold a lock while touching it: that can still end the CPU.
    pub fn slice(self: *const Machine, address: u64, len: u64) []u8 {
        if (!isIn(address, len, 0, self.ram_len) and !self.dax.has(address, len)) wasm2c.trap(.out_of_bounds);
        return self.base[address..][0..len];
    }

    pub fn read(self: *const Machine, comptime T: type, address: u64) T {
        return std.mem.readInt(T, self.slice(address, @sizeOf(T))[0..@sizeOf(T)], .little);
    }
    pub fn write(self: *const Machine, comptime T: type, address: u64, value: T) void {
        std.mem.writeInt(T, self.slice(address, @sizeOf(T))[0..@sizeOf(T)], value, .little);
    }

    /// One that CPUs change together.
    pub fn wordAt(self: *const Machine, address: u64) ?*u32 {
        if (address == 0 or address % @alignOf(u32) != 0 or !isIn(address, @sizeOf(u32), 0, self.ram_len)) return null;
        return @ptrCast(@alignCast(self.base + address));
    }

    /// Whether the code of the kernel can touch `address` of the host, which may be beyond its RAM.
    pub fn reaches(self: *const Machine, address: usize) bool {
        return address -% @intFromPtr(self.base) < wasm2c.memory_reach;
    }

    // ---- Interrupts ----

    /// From any thread of the host.
    pub fn interrupt(self: *Machine, irq: abi.Irq) void {
        const before = @atomicRmw(u32, self.interrupts, .Or, @as(u32, 1) << @backingInt(irq), .seq_cst);
        // With others pending, the first CPU does not wait.
        if (before == 0) {
            if (self.replay) |r| _ = r.wake(self.interrupts, 1) else waits.wake(self.interrupts);
        }
        self.kick(0);
    }

    /// CPU `id` has an interrupt, for which it looks when it runs the kernel, or waits for one with a futex.
    pub fn kick(self: *Machine, id: u32) void {
        if (self.tcp) |tcp| tcp.host.kick(id);
        if (!cfg.has_windows or id >= max_cpus) return;
        const cpu = self.cpus[id].load(.acquire) orelse return;
        if (cpu != tls_cpu and cpu.activity() == .program) cpu.interrupt();
    }
};

/// Whether the `len` bytes from `address` on are among the `size` from `start` on.
pub fn isIn(address: u64, len: u64, start: u64, size: u64) bool {
    const offset = address -% start;
    return offset <= size and len <= size - offset;
}

fn defaultCpus() u32 {
    return @intCast(@min(std.Thread.getCpuCount() catch 2, 4));
}

/// One of the guest's CPUs: the kernel's instance that runs there, and the tasks. It is also what that instance gets
/// as its `env`, `unkernel` and `wasi_snapshot_preview1`.
pub const Cpu = struct {
    machine: *Machine,
    id: u32,
    kernel: *wasm2c.Kernel,
    /// Where its thread ends.
    base: fibers.Base = .{},
    tasks: Tasks = .{},
    programs: if (cfg.has_programs) programs.OnCpu else void = undefined,
    /// It has no task to run.
    idle: std.atomic.Value(bool) = .init(true),
    /// The word that it waits for (waits.zig).
    waits_for: std.atomic.Value(?*const u32) = .init(null),

    /// `self` stays where it is.
    pub fn init(self: *Cpu, machine: *Machine, id: u32) error{OutOfMemory}!void {
        const memory = try std.heap.c_allocator.alignedAlloc(u8, .@"16", wasm2c.Kernel.size());
        @memset(memory, 0);
        self.* = .{ .machine = machine, .id = id, .kernel = @ptrCast(memory.ptr) };
        self.tasks.live_tasks = &machine.live_tasks;
        self.kernel.init(self);
    }

    pub fn deinit(self: *Cpu) void {
        self.tasks.deinit();
        self.kernel.deinit();
        const memory: [*]align(16) u8 = @ptrCast(@alignCast(self.kernel));
        std.heap.c_allocator.free(memory[0..wasm2c.Kernel.size()]);
    }

    /// The machine ends, and the CPU does nothing any more.
    pub fn leave(self: *Cpu, end: End) noreturn {
        if (self.machine.replay) |r| r.charge(self);
        self.machine.threads.stop(end);
        self.base.goBack();
    }

    /// In a library, the CPU stops here if the machine has ended. In an executable, the process ends.
    pub fn check(self: *Cpu) void {
        if (cfg.is_lib and self.machine.threads.hasEnded()) self.base.goBack();
    }

    /// It goes on with another task than its last.
    fn enterTask(self: *Cpu) void {
        if (!has_ticker) return;
        // The thread's own stack is that of the task that waits for others.
        const is_idle = self.tasks.stack() == null;
        const was_idle = self.idle.swap(is_idle, .seq_cst);
        if (was_idle and !is_idle) self.machine.ticker.wake();
    }

    /// What it does, for other threads.
    pub fn activity(self: *Cpu) ticker_zig.Activity {
        if (self.idle.load(.seq_cst)) return .idle;
        return if (cfg.has_windows) self.programs.activity() else .kernel;
    }

    /// Have it look at what waits for it, though it runs a program in a window.
    pub fn interrupt(self: *Cpu) void {
        if (cfg.has_windows) self.programs.interrupt();
    }
};

/// Whether a machine can need the ticker, for programs in windows or for connections. A library has neither.
pub const has_ticker = cfg.has_windows or !cfg.is_lib;

/// The CPU that this thread runs.
pub threadlocal var tls_cpu: ?*Cpu = null;

/// The CPU that this thread runs. Never inlined: a task may go on in another thread between two of these, where the
/// compiler would use the address of the first thread's variable again.
pub noinline fn currentCpu() *Cpu {
    return tls_cpu.?;
}
pub noinline fn isCpu() bool {
    return tls_cpu != null;
}
/// The kernel's instance for a CPU runs in the thread of that, and two of them would share what is not for sharing.
/// Whatever the kernel does, it is so. This looks in the images that fuzzers run (test/fuzz), and is nothing in others.
pub fn checkThread(cpu: *Cpu) void {
    if (std.debug.runtime_safety and cpu != currentCpu()) @panic("the kernel's code for a CPU runs in the thread of another one");
}

// ---- Tasks ----

/// What a task of the guest has on this host besides its stack.
const TaskState = struct {
    programs: if (cfg.has_programs) programs.Task else void = if (cfg.has_programs) .{} else {},

    pub fn leave(self: *TaskState) void {
        if (!cfg.has_programs) return;
        const cpu = currentCpu();
        self.programs = cpu.machine.program_host.leaveTask(cpu);
    }
    pub fn enter(self: *TaskState) void {
        if (!cfg.has_programs and !has_ticker) return;
        const cpu = currentCpu();
        if (cfg.has_programs) cpu.machine.program_host.enterTask(cpu, self.programs);
        cpu.enterTask();
    }
    pub fn deinit(self: *TaskState) void {
        if (cfg.has_programs) programs.Instance.destroyAll(self.programs.instances);
    }
};
pub const Tasks = fibers.Fibers(TaskState);

fn startTask() callconv(.c) void {
    const cpu = currentCpu();
    cpu.tasks.arrived();
    cpu.kernel.returnFromFork(cpu.tasks.from, cpu.tasks.to);
    wasm2c.trap(.unreachable_code);
}

// ---- Host functions of the kernel (asm/wasm.h) ----

export fn w2c_env_memory(cpu: *Cpu) callconv(.c) *wasm2c.Memory {
    return cpu.machine.memory;
}

export fn w2c_unkernel_wasm_switch_to(cpu: *Cpu, prev: u64, next: u64, is_new: u32, prev_dead: u32) callconv(.c) u64 {
    checkThread(cpu);
    return cpu.tasks.switchTo(prev, next, if (is_new != 0) &startTask else null, prev_dead != 0) catch |err| wasm2c.trap(switch (err) {
        error.OutOfMemory => .exhaustion,
        error.UnknownTask => .unreachable_code,
    });
}
export fn w2c_unkernel_wasm_stack_drop(cpu: *Cpu, task: u64) callconv(.c) void {
    cpu.tasks.drop(task);
}

export fn w2c_unkernel_wasm_cpu_count(cpu: *Cpu) callconv(.c) u32 {
    return cpu.machine.cpu_count;
}
export fn w2c_unkernel_wasm_cpu_start(cpu: *Cpu, id: u32, idle: u64) callconv(.c) u32 {
    const machine = cpu.machine;
    if (id == 0 or id >= machine.cpu_count) return abi.failure(abi.errno.INVAL);
    machine.threads.startOther(machine, id, idle) catch |err| return abi.failure(switch (err) {
        error.Started => abi.errno.INVAL,
        error.OutOfMemory, error.NoThread => abi.errno.AGAIN,
    });
    return 0;
}
export fn w2c_unkernel_wasm_cpu_kick(cpu: *Cpu, id: u32) callconv(.c) void {
    cpu.machine.kick(id);
}
/// What says that the kernel's data is in the memory: an instance would write it there again.
export fn w2c_unkernel_wasm_init_flag(cpu: *Cpu) callconv(.c) u64 {
    return cpu.kernel.initFlagAddress();
}

test "what is in a range" {
    try std.testing.expect(isIn(0, 10, 0, 10));
    try std.testing.expect(isIn(10, 0, 0, 10));
    try std.testing.expect(!isIn(1, 10, 0, 10));
    try std.testing.expect(!isIn(std.math.maxInt(u64), 2, 0, 10));
    try std.testing.expect(!isIn(2, std.math.maxInt(u64), 0, 10));
    try std.testing.expect(isIn(100, 5, 95, 10));
    try std.testing.expect(!isIn(94, 5, 95, 10));
}
