// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's CPUs as threads of one process, for a machine with programs in windows
// (program_host.zig): the windows are the process's. The thread that runs the machine only waits for
// its end. The CPUs go on until the process ends, for nothing can stop them in the middle of what
// they do.

const std = @import("std");
const c = std.c;
const futex = @import("futex.zig");
const Stack = @import("fibers.zig").Stack;
const host = @import("rekernel_host.zig");
const Cpu = host.Cpu;
const KwW2cVm = host.KwW2cVm;

pub const Error = error{ OutOfMemory, NoThread, Started };

/// How a machine ended: `how` is one of RUN_*, and `code` goes with it.
pub const End = struct { how: c_int, code: c_int };

pub const CpuThreads = struct {
    /// The CPUs that were ever started. Each is only once.
    started: [host.KW_MAX_CPUS]std.atomic.Value(bool) = @splat(.init(false)),
    state: std.atomic.Value(u32) = .init(running),
    end: End = undefined,

    const running = 0;
    const ending = 1;
    const ended = 2;

    /// Run the machine, whose first CPU has its instance of the kernel, until it ends.
    pub fn run(self: *CpuThreads, vm: *KwW2cVm) Error!End {
        try self.start(&vm.cpu, null);
        while (true) {
            const state = self.state.load(.acquire);
            if (state == ended) return self.end;
            _ = futex.wait(&self.state.raw, state, null, .process);
        }
    }

    /// Start CPU `id`, where the kernel's task `idle` waits for others.
    pub fn startOther(self: *CpuThreads, vm: *KwW2cVm, id: u32, idle: u64) Error!void {
        const cpu = try std.heap.c_allocator.create(Cpu);
        errdefer std.heap.c_allocator.destroy(cpu);
        cpu.* = .{ .vm = vm, .id = id };
        try self.start(cpu, idle);
    }

    fn start(self: *CpuThreads, cpu: *Cpu, idle: ?u64) Error!void {
        if (self.started[cpu.id].swap(true, .acq_rel)) return error.Started;
        errdefer self.started[cpu.id].store(false, .release);
        const what = try std.heap.c_allocator.create(host.CpuStart);
        errdefer std.heap.c_allocator.destroy(what);
        what.* = .{ .cpu = cpu, .idle = idle };

        var attributes: c.pthread_attr_t = undefined;
        if (c.pthread_attr_init(&attributes) != .SUCCESS) return error.OutOfMemory;
        defer _ = c.pthread_attr_destroy(&attributes);
        // Of the task that idles on a CPU, and boots the kernel on the first one.
        const stack: Stack = try .map();
        errdefer stack.unmap();
        const bottom = stack.bottom();
        const top = std.mem.alignBackward(usize, stack.top(), std.heap.pageSize());
        _ = c.pthread_attr_setstack(&attributes, @ptrFromInt(bottom), top - bottom);
        var thread: c.pthread_t = undefined;
        // It leaves the signals for the process to other threads.
        var all: c.sigset_t = undefined;
        var before: c.sigset_t = undefined;
        _ = c.sigfillset(&all);
        for (kept_signals) |signal| _ = c.sigdelset(&all, signal);
        _ = c.pthread_sigmask(c.SIG.BLOCK, &all, &before);
        defer _ = c.pthread_sigmask(c.SIG.SETMASK, &before, &all);
        if (c.pthread_create(&thread, &attributes, runCpu, what) != .SUCCESS) return error.NoThread;
        _ = c.pthread_detach(thread);
    }

    /// End the machine, unless something else did. A signal handler may do so.
    pub fn stop(self: *CpuThreads, how: c_int, code: c_int) void {
        if (self.state.cmpxchgStrong(running, ending, .acquire, .monotonic) != null) return;
        self.end = .{ .how = how, .code = code };
        self.state.store(ended, .release);
        _ = futex.wake(&self.state.raw, 1, .process);
    }

    /// `stop`, from a CPU, which does nothing any more.
    pub fn leave(self: *CpuThreads, how: c_int, code: c_int) noreturn {
        self.stop(how, code);
        waitForever();
    }
};

fn waitForever() noreturn {
    const never: u32 = 0;
    while (true) _ = futex.wait(&never, 0, null, .process);
}

/// Those that say what the thread did itself, or are for that thread.
const kept_signals = [_]c.SIG{ .BUS, .SEGV, .ILL, .FPE, .ABRT, .TRAP, .SYS, @import("programs.zig").OnCpu.interrupt_signal };

fn runCpu(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const what: *host.CpuStart = @ptrCast(@alignCast(arg.?));
    const start = what.*;
    std.heap.c_allocator.destroy(what);
    const cpu = start.cpu;
    const vm = cpu.vm;
    host.tls_cpu = cpu;
    host.wasm_rt_init_thread();
    prepare(cpu) catch {
        host.writeStderr("rekernel-host: no memory for a CPU\n");
        vm.threads.leave(host.RUN_TRAPPED, host.WASM_RT_TRAP_EXHAUSTION);
    };
    start.run();
    // The kernel is done with the CPU, and with the first one, with everything.
    if (cpu.isFirst()) vm.threads.stop(host.RUN_EXITED, 0);
    waitForever();
}

fn prepare(cpu: *Cpu) error{OutOfMemory}!void {
    if (cpu.inst == null) try cpu.instantiate();
    try cpu.vm.program_host.enterCpu(cpu);
}
