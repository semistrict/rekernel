// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's CPUs as threads of this process. The thread that runs the machine only waits for its
// end. In an executable, the process ends then, whatever the CPUs do. In a library, they end first,
// each when it next calls the host: nothing can stop them in the middle of what they do.

const std = @import("std");
const c = std.c;
const cfg = @import("uk_cfg");
const abi = @import("abi.zig");
const clock = @import("clock.zig");
const futex = @import("futex.zig");
const machine_zig = @import("machine.zig");
const programs = @import("programs.zig");
const report = @import("report.zig");
const signals = @import("signals.zig");
const wasm2c = @import("wasm2c.zig");
const Cpu = machine_zig.Cpu;
const Machine = machine_zig.Machine;
const Stack = @import("fibers.zig").Stack;

pub const Error = error{ OutOfMemory, NoThread, Started };

/// How a machine ended.
pub const End = union(enum) {
    /// The guest did, with a status.
    exited: c_int,
    /// Something of the host asked for it.
    stopped,
    trapped: struct { cpu: u32, why: wasm2c.Trap },
};

const SlotState = enum(u8) { empty, starting, running };

/// What there is for each CPU that was ever started. Each is only once.
const Slot = struct {
    /// `starting` reserves the slot during setup; `running` publishes `cpu`, `stack`, and `thread`.
    state: std.atomic.Value(SlotState) = .init(.empty),
    /// Its thread does nothing any more.
    gone: std.atomic.Value(bool) = .init(false),
    cpu: *Cpu = undefined,
    /// The task that idles there. Null for the first CPU.
    idle: ?u64 = null,
    stack: Stack = undefined,
    thread: c.pthread_t = undefined,
};

pub const CpuThreads = struct {
    slots: [abi.max_cpus]Slot = @splat(.{}),
    state: std.atomic.Value(u32) = .init(running),
    end: End = undefined,

    const running = 0;
    const ending = 1;
    const ended = 2;

    /// Run the machine until it ends.
    pub fn run(self: *CpuThreads, machine: *Machine) error{NoThread}!End {
        self.start(&machine.first, null) catch return error.NoThread;
        while (true) {
            const state = self.state.load(.acquire);
            if (state == ended) break;
            _ = futex.wait(&self.state.raw, state, null, .process);
        }
        // Here, since the process may end as soon as this returns.
        switch (self.end) {
            .trapped => |trap| report.say("cpu {d} wasm trap {d}: {s}", .{ trap.cpu, @backingInt(trap.why), trap.why.text() }),
            .exited, .stopped => {},
        }
        if (cfg.is_lib) self.waitForAll();
        return self.end;
    }

    /// Start CPU `id`, where the kernel's task `idle` waits for others. From a CPU.
    pub fn startOther(self: *CpuThreads, machine: *Machine, id: u32, idle: u64) Error!void {
        const cpu = try std.heap.c_allocator.create(Cpu);
        errdefer std.heap.c_allocator.destroy(cpu);
        try cpu.init(machine, id);
        errdefer cpu.deinit();
        try self.start(cpu, idle);
    }

    fn start(self: *CpuThreads, cpu: *Cpu, idle: ?u64) Error!void {
        if (self.hasEnded()) return error.NoThread;
        const slot = &self.slots[cpu.id];
        if (slot.state.cmpxchgStrong(.empty, .starting, .acq_rel, .monotonic) != null) return error.Started;
        errdefer slot.state.store(.empty, .release);
        if (self.hasEnded()) return error.NoThread;
        slot.cpu = cpu;
        slot.idle = idle;

        var attributes: c.pthread_attr_t = undefined;
        if (c.pthread_attr_init(&attributes) != .SUCCESS) return error.OutOfMemory;
        defer _ = c.pthread_attr_destroy(&attributes);
        // Of the task that idles on a CPU, and boots the kernel on the first one.
        slot.stack = try .map();
        errdefer slot.stack.unmap();
        const bottom = slot.stack.bottom();
        const top = std.mem.alignBackward(usize, slot.stack.top(), std.heap.pageSize());
        _ = c.pthread_attr_setstack(&attributes, @ptrFromInt(bottom), top - bottom);
        // It leaves the signals for the process to other threads.
        var all: c.sigset_t = undefined;
        var before: c.sigset_t = undefined;
        _ = c.sigfillset(&all);
        for (kept_signals) |signal| _ = c.sigdelset(&all, signal);
        _ = c.pthread_sigmask(c.SIG.BLOCK, &all, &before);
        defer _ = c.pthread_sigmask(c.SIG.SETMASK, &before, &all);

        const replay = cpu.machine.replay;
        if (replay) |r| r.add(cpu.id);
        errdefer if (replay) |r| r.remove(cpu.id);
        if (c.pthread_create(&slot.thread, &attributes, runCpu, slot) != .SUCCESS) return error.NoThread;
        slot.state.store(.running, .release);
    }

    /// End the machine, from any thread, unless something else did.
    pub fn stop(self: *CpuThreads, end: End) void {
        if (self.state.cmpxchgStrong(running, ending, .acquire, .monotonic) != null) return;
        self.end = end;
        self.state.store(ended, .release);
        _ = futex.wake(&self.state.raw, 1, .process);
    }

    pub fn hasEnded(self: *const CpuThreads) bool {
        return self.state.load(.acquire) != running;
    }

    /// Until no thread uses anything of the machine.
    fn waitForAll(self: *CpuThreads) void {
        while (true) {
            var some = false;
            for (&self.slots) |*slot| {
                switch (slot.state.load(.acquire)) {
                    .empty => continue,
                    .starting => {
                        some = true;
                        continue;
                    },
                    .running => {},
                }
                if (slot.gone.load(.acquire)) continue;
                some = true;
                // It looks for the end before it waits, and after that.
                if (slot.cpu.waits_for.load(.seq_cst)) |word| _ = futex.wake(word, abi.max_cpus, .process);
            }
            if (!some) return;
            clock.sleep(std.time.ns_per_ms);
        }
    }

    /// After `run`, or in place of it.
    pub fn deinit(self: *CpuThreads) void {
        for (&self.slots, 0..) |*slot, id| {
            if (slot.state.load(.acquire) != .running) continue;
            _ = c.pthread_join(slot.thread, null);
            slot.stack.unmap();
            if (id == 0) continue;
            slot.cpu.deinit();
            std.heap.c_allocator.destroy(slot.cpu);
        }
    }
};

/// Those that say what the thread did itself, or are for that thread.
const kept_signals = [_]c.SIG{ .BUS, .SEGV, .ILL, .FPE, .ABRT, .TRAP, .SYS, programs.OnCpu.interrupt_signal };

fn runCpu(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const slot: *Slot = @ptrCast(@alignCast(arg.?));
    const cpu = slot.cpu;
    if (signals.OtherStack.enter()) |stack| {
        machine_zig.tls_cpu = cpu;
        cpu.base.call(&useCpu);
        machine_zig.tls_cpu = null;
        stack.leave();
    } else |_| {
        report.say("no memory for CPU {d}", .{cpu.id});
        cpu.machine.threads.stop(.{ .trapped = .{ .cpu = cpu.id, .why = .exhaustion } });
    }
    slot.gone.store(true, .release);
    return null;
}

/// Until `Cpu.leave`.
fn useCpu() callconv(.c) void {
    const cpu = machine_zig.currentCpu();
    const machine = cpu.machine;
    if (machine.replay) |replay| replay.begin(cpu);
    if (cfg.has_programs) machine.program_host.enterCpu(cpu) catch wasm2c.trap(.exhaustion);
    machine.cpus[cpu.id].store(cpu, .seq_cst);
    // The first one boots the kernel, and starts the others.
    if (machine.threads.slots[cpu.id].idle) |idle| {
        cpu.kernel.startOther(idle);
        wasm2c.trap(.unreachable_code);
    }
    cpu.kernel.start();
    // The kernel is done with this CPU, and so with everything.
    cpu.leave(.{ .exited = 0 });
}
