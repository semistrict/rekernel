// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The signals by which the host's kernel says that the guest touched memory that it does not have,
// or the end of its stack. A trap ends the machine then, or with programs that have address spaces of
// their own, maybe only one of those (program_host.zig).

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const cfg = @import("uk_cfg");
const fibers = @import("fibers.zig");
const machine = @import("machine.zig");
const program_host = @import("program_host.zig");
const programs = @import("programs.zig");
const report = @import("report.zig");
const wasm2c = @import("wasm2c.zig");
const Cpu = machine.Cpu;
const Stack = fibers.Stack;

/// What one says about the thread that it stopped.
pub const Signal = extern struct { address: usize, pc: usize, sp: usize, write: u32 };

extern "c" fn uk_signal_read(info: *const c.siginfo_t, context: *const anyopaque, signal: *Signal) void;
extern "c" fn uk_signal_continue(context: *anyopaque, function: *const fn () callconv(.c) noreturn, sp: usize) void;

pub const Handler = *const fn (cpu: *Cpu, signal: *const Signal, context: *anyopaque) Handled;
pub const Handled = enum { done, not_ours };

/// Before the sandbox.
pub fn prepare() void {
    shows_calls = c.getenv("REKERNEL_TRAP_BT") != null;
    if (shows_calls) wasm2c.uk_meta_prepare_trap_backtrace();
}

/// Before the first CPU. Programs in windows have handlers of their own.
pub fn install() void {
    if (cfg.has_windows) return;
    handle(.SEGV, onFault, c.SA.ONSTACK);
    handle(.BUS, onFault, c.SA.ONSTACK);
}

/// REKERNEL_TRAP_BT, to find errors: with each trap, the calls that led there.
var shows_calls = false;

/// `handler` gets those of the threads that run CPUs. The kernel's part of it may go on with another task:
/// `interrupt_signal` waits until the handler is done with this thread, which is that part of it, or the rest. Then the
/// program may be in another thread.
pub fn handle(comptime signal: c.SIG, comptime handler: Handler, flags: c_uint) void {
    const Entry = struct {
        /// Who had the signal before: in a library, the program that it is part of.
        var before: ?c.Sigaction = null;

        fn run(_: c.SIG, info: *const c.siginfo_t, context: ?*anyopaque) callconv(.c) void {
            const cpu = machine.tls_cpu;
            var what: Signal = undefined;
            uk_signal_read(info, context.?, &what);
            if (cpu != null and handler(cpu.?, &what, context.?) == .done) return;
            if (signal != interrupt_signal) passOn(signal, &before.?, &what, info, context);
        }
    };
    var action: c.Sigaction = std.mem.zeroes(c.Sigaction);
    action.handler = .{ .sigaction = @ptrCast(&Entry.run) };
    action.flags = @intCast(c.SA.SIGINFO | c.SA.RESTART | flags);
    _ = c.sigaddset(&action.mask, interrupt_signal);
    // program_host.zig sends it, for when it is done.
    if (signal == .SEGV) _ = c.sigaddset(&action.mask, .BUS);
    var before: c.Sigaction = undefined;
    _ = c.sigaction(signal, &action, &before);
    // Not if this is for another machine.
    if (Entry.before == null) Entry.before = before;
}
const interrupt_signal = programs.OnCpu.interrupt_signal;

/// It is not from the code of the guest.
fn passOn(signal: c.SIG, to: *const c.Sigaction, what: *const Signal, info: *const c.siginfo_t, context: ?*anyopaque) void {
    if (to.flags & c.SA.SIGINFO != 0) return to.handler.sigaction.?(signal, info, context);
    const handler = to.handler.handler;
    if (handler != c.SIG.DFL and handler != c.SIG.IGN) return handler.?(signal);
    // A bug of the host. It ends the process when it comes again.
    report.say("signal {t} at 0x{x}, for address 0x{x}", .{ signal, what.pc, what.address });
    _ = c.sigaction(signal, to, null);
}

pub fn onFault(cpu: *Cpu, signal: *const Signal, context: *anyopaque) Handled {
    const stack = Stack.at(signal.sp);
    if (stack.reserveOverflowsAt(signal.address)) return fatalStackEnded(signal, context);
    if (stack.overflowsAt(signal.address)) return stackEnded(signal, context);
    if (cpu.machine.reaches(signal.address)) return outOfBounds(signal, context);
    return .not_ours;
}

/// Go on below the end of the stack, where there is room to end the task, or the machine.
/// If already running inside the reserve, end the machine immediately.
pub fn stackEnded(signal: *const Signal, context: *anyopaque) Handled {
    const stack = Stack.at(signal.sp);
    if (stack.inReserve(signal.sp)) return fatalStackEnded(signal, context);
    uk_signal_continue(context, &trapWith(.exhaustion), stack.guard());
    return .done;
}

/// Overflow inside the trap reserve itself: end the machine without re-entering the guest kernel.
pub fn fatalStackEnded(signal: *const Signal, context: *anyopaque) Handled {
    uk_signal_continue(context, &fatalExhaustion, Stack.at(signal.sp).guard());
    return .done;
}

/// The guest's kernel, or the host for it, beyond the RAM.
pub fn outOfBounds(signal: *const Signal, context: *anyopaque) Handled {
    return trapFromSignal(signal, context, .out_of_bounds);
}

/// Redirect a stopped thread to trap with `why` on its current stack.
pub fn trapFromSignal(signal: *const Signal, context: *anyopaque, comptime why: wasm2c.Trap) Handled {
    uk_signal_continue(context, &trapWith(why), signal.sp - red_zone);
    return .done;
}
/// What code may use below its stack pointer.
const red_zone = 128;

fn fatalExhaustion() callconv(.c) noreturn {
    if (!machine.isCpu()) {
        report.say("reserve stack overflow outside of a CPU", .{});
        c._exit(254);
    }
    const cpu = machine.currentCpu();
    cpu.leave(.{ .trapped = .{ .cpu = cpu.id, .why = .exhaustion } });
}

fn trapWith(comptime why: wasm2c.Trap) fn () callconv(.c) noreturn {
    return struct {
        fn run() callconv(.c) noreturn {
            wasm2c.trap(why);
        }
    }.run;
}

/// Where a thread handles signals if the stack of the task may be at its end.
pub const OtherStack = struct {
    memory: []align(16) u8,

    const size = 64 << 10;

    /// Of this thread, from now on.
    pub fn enter() error{OutOfMemory}!OtherStack {
        const memory = try std.heap.c_allocator.alignedAlloc(u8, .@"16", size);
        const stack: c.stack_t = .{ .sp = memory.ptr, .flags = 0, .size = size };
        if (c.sigaltstack(&stack, null) != 0) return error.OutOfMemory;
        return .{ .memory = memory };
    }

    pub fn leave(self: OtherStack) void {
        const none: c.stack_t = .{ .sp = self.memory.ptr, .flags = c.SS.DISABLE, .size = size };
        _ = c.sigaltstack(&none, null);
        std.heap.c_allocator.free(self.memory);
    }
};

/// WASM_RT_TRAP_HANDLER (src/native.zig): the code cannot go on. A trap in the kernel ends the machine: there is no
/// telling what the CPU has left undone.
export fn rekernel_trap(code: c_int) callconv(.c) noreturn {
    if (!machine.isCpu()) {
        report.say("trap {d} outside of a CPU", .{code});
        c._exit(254);
    }
    const why: wasm2c.Trap = @fromBackingInt(code);
    // First of all: while this CPU is in a program, others can run in the middle of whatever the host does.
    const ends_program = cfg.has_programs and program_host.stopProgram(why);
    if (shows_calls) wasm2c.uk_meta_write_trap_backtrace();
    if (ends_program) program_host.endProgram(why);
    const cpu = machine.currentCpu();
    cpu.leave(.{ .trapped = .{ .cpu = cpu.id, .why = why } });
}
