// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the guest's kernel asks of the host for programs that run in windows (programs.zig,
// windows.zig), and the signals by which the host's kernel says what those do: a page that is not
// there, the end of a stack, or time for another task. Where one stops a program, it calls the
// guest's kernel, as an interrupt would.
//
// The CPUs of such a guest are threads of one process (cpu_threads.zig).

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const cfg = @import("uk_cfg");
const fibers = @import("fibers.zig");
const host = @import("rekernel_host.zig");
const programs_zig = @import("programs.zig");
const windows_zig = @import("windows.zig");
const Cpu = host.Cpu;
const Error = programs_zig.Error;
const Instance = programs_zig.Instance;
const KwW2cVm = host.KwW2cVm;
const OnCpu = programs_zig.OnCpu;
const Program = programs_zig.Program;
const Programs = programs_zig.Programs;
const Region = windows_zig.Region;
const ticker_zig = @import("ticker.zig");
const Windows = windows_zig.Windows;

// ---- uk_programs.c ----

const Signal = extern struct { address: usize, pc: usize, sp: usize, write: u32 };

extern "c" fn uk_program_memory(base: usize) ?*anyopaque;
extern "c" fn uk_program_add_entries(
    kernel: *anyopaque,
    functions: *const programs_zig.Functions,
    entries: *anyopaque,
    entry_size: usize,
    count: u32,
) u32;
extern "c" fn uk_program_returns() void;
extern "c" fn uk_program_fault(kernel: *anyopaque, address: u64, write: c_int) void;
extern "c" fn uk_program_preempt(kernel: *anyopaque) void;
extern "c" fn uk_program_trap(kernel: *anyopaque, signal: u32) void;
extern "c" fn uk_signal_read(info: *const c.siginfo_t, context: *const anyopaque, signal: *Signal) void;
extern "c" fn uk_signal_continue(context: *anyopaque, function: *const fn () callconv(.c) noreturn, sp: usize) void;
extern "c" fn uk_signal_call(context: *anyopaque, function: Call, address: u64, write: u32) void;
extern "c" fn uk_signal_called(context: *anyopaque) c_int;

const Call = *const fn (address: u64, write: u32) callconv(.c) void;

/// The programs of this image, from src/program_glue.zig.
fn table() []const Program {
    return @extern([*]const Program, .{ .name = "uk_programs" })[0..@extern(*const usize, .{ .name = "uk_program_count" }).*];
}

// ---- The machine and its CPUs ----

/// What a machine has for its programs, on all CPUs.
pub const ProgramHost = struct {
    regions: [1 + host.KW_W2C_MAX_DAX]Region,
    windows: Windows,
    programs: Programs,
    /// Those that run.
    cpus: [host.KW_MAX_CPUS]std.atomic.Value(?*OnCpu),
    ticker: ticker_zig.Ticker(OnCpu),

    /// Before the sandbox. `ram` is the file with the guest's RAM, for windows only from now on.
    pub fn create(vm: *KwW2cVm, ram: c.fd_t) error{OutOfMemory}!*ProgramHost {
        const self = try std.heap.c_allocator.create(ProgramHost);
        errdefer std.heap.c_allocator.destroy(self);
        self.regions[0] = .{ .fd = ram, .start = 0, .len = vm.ram_bytes };
        for (vm.dax_devs[0..vm.num_dax], self.regions[1..][0..vm.num_dax]) |dev, *region| region.* = .{
            .fd = dev.fd,
            .start = dev.phys_base,
            .len = dev.disk_size,
            .writable = dev.flags & host.KWDAX_F_RO == 0,
        };
        self.windows = Windows.init(self.regions[0 .. 1 + vm.num_dax], &uk_program_memory) catch return error.OutOfMemory;
        self.programs = .init(table(), &self.windows);
        self.cpus = @splat(.init(null));
        self.ticker = .{ .cpus = &self.cpus, .interval_ns = tickInterval() };
        return self;
    }

    /// Before the first CPU.
    pub fn start(self: *ProgramHost) error{NoThread}!void {
        handle(.BUS, onBus, stops_program);
        handle(.SEGV, onSegv, c.SA.ONSTACK);
        handle(OnCpu.interrupt_signal, onInterrupt, stops_program);
        if (on_other_stack) handle(.TRAP, onCalled, c.SA.ONSTACK);
        try self.ticker.start();
    }

    /// This thread runs `cpu` from now on.
    pub fn enterCpu(self: *ProgramHost, cpu: *Cpu) error{OutOfMemory}!void {
        const stack = try std.heap.c_allocator.alignedAlloc(u8, .fromByteUnits(16), signal_stack_size);
        const alternate: c.stack_t = .{ .sp = stack.ptr, .flags = 0, .size = signal_stack_size };
        if (c.sigaltstack(&alternate, null) != 0) return error.OutOfMemory;
        const kernel = cpu.inst.?;
        const on_cpu = &cpu.programs;
        on_cpu.init(&self.programs, kernel, .{ .fail = &failed, .returned = &uk_program_returns });
        on_cpu.thread = c.pthread_self();
        const entries = &on_cpu.entries;
        on_cpu.first_entry = uk_program_add_entries(kernel, &.{}, entries, @sizeOf(OnCpu.Entry), entries.len);
        if (on_cpu.first_entry == 0) return error.OutOfMemory;
        self.cpus[cpu.id].store(on_cpu, .seq_cst);
    }

    /// `cpu` goes on with the task that has `instances`, on this thread.
    pub fn enterTask(self: *ProgramHost, cpu: *Cpu, instances: ?*Instance) void {
        const stack = cpu.tasks.stack();
        const on_cpu = &cpu.programs;
        on_cpu.instances = instances;
        on_cpu.stack_limit = if (stack) |s| @intFromPtr(s.ptr) + fibers.kernel_room else 0;
        // The thread's own stack is that of the task that waits for others.
        const was_idle = on_cpu.idle.swap(stack == null, .seq_cst);
        if (was_idle and stack != null) self.ticker.wake();
    }

    /// Another CPU, or the host, has an interrupt for CPU `id`. The kernel looks for those itself, but programs do not.
    pub fn kick(self: *ProgramHost, id: u32) void {
        if (id >= self.cpus.len) return;
        const on_cpu = self.cpus[id].load(.acquire) orelse return;
        if (host.tls_cpu) |cpu| if (on_cpu == &cpu.programs) return;
        if (on_cpu.activity() == .program) on_cpu.interrupt();
    }
};

/// REKERNEL_TICK_US, for tests: the more often programs are stopped, the more places that they are stopped at.
fn tickInterval() u64 {
    const text = c.getenv("REKERNEL_TICK_US") orelse return ticker_zig.default_interval_ns;
    const us = std.fmt.parseInt(u32, std.mem.span(text), 10) catch return ticker_zig.default_interval_ns;
    return @as(u64, @max(us, 1)) * std.time.ns_per_us;
}

/// Where the host handles a signal if the stack of the task may be at its end.
const signal_stack_size = 64 << 10;

/// macOS ends a process whose stack has no room for a signal, so there it handles all of them on the other stack.
const on_other_stack = builtin.os.tag == .macos;
/// For the signals at which the kernel may go on with another task. That has to happen on the task's own stack.
const stops_program: c_uint = if (on_other_stack) c.SA.ONSTACK else c.SA.NODEFER;

/// The kernel called a program that is none, or the host has no memory for it.
fn failed(err: Error) noreturn {
    host.wasm_rt_trap(switch (err) {
        error.OutOfMemory => host.WASM_RT_TRAP_EXHAUSTION,
        else => host.WASM_RT_TRAP_UNREACHABLE,
    });
}

// ---- Signals ----

const Handler = *const fn (*Cpu, *const Signal, *anyopaque) Handled;
const Handled = enum { done, not_ours };

/// Another signal may stop a handler, but not one that has the thread's one alternate stack.
fn handle(comptime signal: c.SIG, comptime handler: Handler, flags: c_uint) void {
    const Entry = struct {
        fn run(_: c.SIG, info: *const c.siginfo_t, context: ?*anyopaque) callconv(.c) void {
            const cpu = host.tls_cpu;
            var what: Signal = undefined;
            uk_signal_read(info, context.?, &what);
            if (cpu != null and handler(cpu.?, &what, context.?) == .done) return;
            if (signal != OnCpu.interrupt_signal) giveUp(signal, &what);
        }
    };
    var action: c.Sigaction = std.mem.zeroes(c.Sigaction);
    action.handler = .{ .sigaction = @ptrCast(&Entry.run) };
    action.flags = @intCast(c.SA.SIGINFO | c.SA.RESTART | flags);
    if (flags & c.SA.ONSTACK != 0) _ = c.sigaddset(&action.mask, OnCpu.interrupt_signal);
    _ = c.sigaction(signal, &action, null);
}

/// The program that a signal stopped calls `function`, and then goes on.
fn callFrom(context: *anyopaque, function: Call, address: u64, write: bool) void {
    if (on_other_stack) return uk_signal_call(context, function, address, @intFromBool(write));
    function(address, @intFromBool(write));
}

/// `function` returned, for which `uk_signal_call` has a signal of its own.
fn onCalled(_: *Cpu, _: *const Signal, context: *anyopaque) Handled {
    return if (uk_signal_called(context) != 0) .done else .not_ours;
}

/// The program touched a page that its window does not have, or, on macOS, does not let it write to.
fn onBus(cpu: *Cpu, signal: *const Signal, context: *anyopaque) Handled {
    const on_cpu = &cpu.programs;
    const touched = on_cpu.touched(signal.address) orelse return onSegv(cpu, signal, context);
    if (signal.sp < on_cpu.stack_limit) return stackEnded(cpu, context);
    callFrom(context, &allow, touched.@"1", on_cpu.writes(signal.address, signal.write != 0));
    return .done;
}

fn allow(address: u64, write: u32) callconv(.c) void {
    const cpu = host.tls_cpu.?;
    cpu.programs.in_program.store(0, .release);
    uk_program_fault(cpu.inst.?, address, @intCast(write));
    cpu.programs.in_program.store(1, .release);
}

fn onSegv(cpu: *Cpu, signal: *const Signal, context: *anyopaque) Handled {
    const on_cpu = &cpu.programs;
    if (on_cpu.touched(signal.address)) |touched| if (signal.write != 0) {
        on_cpu.refuse(touched.@"0", signal.address);
        return .done;
    };
    // The host's kernel, too, may find no room there, for the frame of a signal.
    const is_low = on_cpu.in_program.load(.monotonic) != 0 and signal.sp < on_cpu.stack_limit;
    if (is_low or cpu.tasks.overflows(signal.address)) return stackEnded(cpu, context);
    if (cpu.vm.reaches(signal.address)) {
        // The guest's kernel, or the host for it, beyond the RAM.
        uk_signal_continue(context, &outOfBounds, signal.sp - red_zone);
        return .done;
    }
    return .not_ours;
}

/// What code may use below its stack pointer.
const red_zone = 128;

/// Go on below the end of the stack, where there is room for the kernel to end the task.
fn stackEnded(cpu: *Cpu, context: *anyopaque) Handled {
    uk_signal_continue(context, &exhausted, cpu.tasks.reserve() orelse return .not_ours);
    return .done;
}

fn exhausted() callconv(.c) noreturn {
    host.wasm_rt_trap(host.WASM_RT_TRAP_EXHAUSTION);
}
fn outOfBounds() callconv(.c) noreturn {
    host.wasm_rt_trap(host.WASM_RT_TRAP_OOB);
}

fn onInterrupt(cpu: *Cpu, signal: *const Signal, context: *anyopaque) Handled {
    if (cpu.programs.interruptible(signal.sp)) callFrom(context, &interrupt, 0, false);
    return .done;
}

fn interrupt(_: u64, _: u32) callconv(.c) void {
    const cpu = host.tls_cpu.?;
    cpu.programs.in_program.store(0, .release);
    uk_program_preempt(cpu.inst.?);
    cpu.programs.in_program.store(1, .release);
}

/// A bug of the host. The signal ends the process when it comes again.
fn giveUp(signal: c.SIG, what: *const Signal) void {
    var buf: [160]u8 = undefined;
    host.writeStderr(std.fmt.bufPrint(&buf, "rekernel-host: signal {t} at 0x{x}, for address 0x{x}\n", .{ signal, what.pc, what.address }) catch "");
    var action: c.Sigaction = std.mem.zeroes(c.Sigaction);
    action.handler = .{ .handler = c.SIG.DFL };
    _ = c.sigaction(signal, &action, null);
}

comptime {
    if (cfg.has_programs) {
        @export(&trap, .{ .name = "rekernel_program_trap" });
        @export(&programStackEnded, .{ .name = "uk_program_stack_ended" });
    }
}

/// WASM_RT_TRAP_HANDLER of these images. A trap ends the program whose code it was in, but one in the kernel ends
/// the machine: there is no telling what the CPU has left undone.
fn trap(code: c_int) callconv(.c) noreturn {
    if (c.getenv("REKERNEL_TRAP_BT") != null) host.uk_meta_write_trap_backtrace();
    const cpu = host.tls_cpu orelse {
        host.writeStderr("rekernel-host: a helper of the host trapped\n");
        c._exit(254);
    };
    if (cpu.programs.in_program.swap(0, .acq_rel) != 0) uk_program_trap(cpu.inst.?, guestSignal(code));
    host.reportCpuTrap(cpu.id, code);
    cpu.vm.threads.leave(host.RUN_TRAPPED, code);
}

/// The same as in the browser (trapSignal() in unkernel/js/core/programs.ts).
fn guestSignal(code: c_int) u32 {
    return switch (code) {
        host.WASM_RT_TRAP_UNREACHABLE => 4, // SIGILL
        host.WASM_RT_TRAP_INT_OVERFLOW, host.WASM_RT_TRAP_DIV_BY_ZERO, host.WASM_RT_TRAP_INVALID_CONVERSION => 8, // SIGFPE
        else => 11, // SIGSEGV
    };
}

/// A program that is low on stack calls the kernel, which needs more: end it as `onSegv` does.
fn programStackEnded() callconv(.c) noreturn {
    const end: *volatile u8 = @ptrFromInt(@intFromPtr(host.tls_cpu.?.tasks.stack().?.ptr) - 1);
    end.* = 0;
    unreachable;
}

// ---- Host functions of the kernel (asm/wasm.h) ----

const flag_mmu = 1 << 0;
const flag_window = 1 << 1;

fn errno(err: Error) i32 {
    return switch (err) {
        error.OutOfMemory => -host.KW_ENOMEM,
        error.BadHandle => -host.KW_EINVAL,
        error.BadFile, error.NoSuchProgram => -host.KW_ENOEXEC,
    };
}
fn handleOr(result: Error!u32) i32 {
    return if (result) |id| @intCast(id) else |err| errno(err);
}
fn zeroOr(result: Error!void) i32 {
    return if (result) 0 else |err| errno(err);
}

export fn w2c_unkernel_wasm_program_open(cpu: *Cpu, _: u64, _: u64, size: u64, _: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -host.KW_ENOSYS;
    return handleOr(cpu.programs.programs.open(size));
}
export fn w2c_unkernel_wasm_program_write(cpu: *Cpu, handle_id: u32, offset: u64, ptr: u64, len: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -host.KW_ENOSYS;
    return zeroOr(cpu.programs.programs.write(handle_id, offset, host.memPtr(cpu.vm, ptr, len)[0..len]));
}
export fn w2c_unkernel_wasm_program_compile(cpu: *Cpu, handle_id: u32, info: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -host.KW_ENOSYS;
    const program = cpu.programs.programs.identify(handle_id) catch |err| return errno(err);
    host.memWriteU64(cpu.vm, info, program.mem_size);
    host.memWriteU64(cpu.vm, info + 8, program.mem_align);
    host.memWriteU32(cpu.vm, info + 16, 1); // no more to load
    host.memWriteU32(cpu.vm, info + 20, flag_mmu | flag_window);
    return 0;
}
/// Of a program in the kernel's own memory.
export fn w2c_unkernel_wasm_program_start(_: *Cpu, _: u32, _: u64) callconv(.c) i64 {
    return if (cfg.has_programs) -host.KW_ENOEXEC else -host.KW_ENOSYS;
}
export fn w2c_unkernel_wasm_program_close(cpu: *Cpu, handle_id: u32) callconv(.c) void {
    if (cfg.has_programs) cpu.programs.programs.close(handle_id) catch {};
}
export fn w2c_unkernel_wasm_program_clone(cpu: *Cpu, handle_id: u32) callconv(.c) i32 {
    if (!cfg.has_programs) return -host.KW_ENOSYS;
    return handleOr(cpu.programs.programs.clone(handle_id));
}
export fn w2c_unkernel_wasm_program_publish(cpu: *Cpu, handle_id: u32, number: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -host.KW_ENOSYS;
    return zeroOr(cpu.programs.programs.publish(handle_id, number));
}
export fn w2c_unkernel_wasm_program_import(cpu: *Cpu, number: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -host.KW_ENOSYS;
    return handleOr(cpu.programs.programs.import(number));
}
export fn w2c_unkernel_wasm_program_unpublish(cpu: *Cpu, number: u64) callconv(.c) void {
    if (cfg.has_programs) cpu.programs.programs.unpublish(number);
}
export fn w2c_unkernel_wasm_program_start_mmu(cpu: *Cpu, handle_id: u32, window: u32, memory_base: u64, exports: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -host.KW_ENOSYS;
    if (memory_base != programs_zig.memory_base) return -host.KW_EINVAL;
    cpu.programs.programs.attach(handle_id, window) catch |err| return errno(err);
    const first: u64 = cpu.programs.first_entry + handle_id * programs_zig.Functions.count;
    for (0..programs_zig.Functions.count) |i| host.memWriteU64(cpu.vm, exports + i * 8, first + i);
    return 0;
}

export fn w2c_unkernel_wasm_mmu_create(cpu: *Cpu) callconv(.c) i32 {
    if (!cfg.has_programs) return -host.KW_ENOSYS;
    return if (cpu.vm.program_host.windows.create()) |id| @intCast(id) else |_| -host.KW_ENOMEM;
}
export fn w2c_unkernel_wasm_mmu_destroy(cpu: *Cpu, window: u32) callconv(.c) void {
    if (cfg.has_programs) cpu.vm.program_host.windows.destroy(window) catch {};
}
export fn w2c_unkernel_wasm_mmu_map_range(cpu: *Cpu, window: u32, page: u32, count: u32, frame: u32, write: u32) callconv(.c) void {
    if (!cfg.has_programs) return;
    // Without the page, the program would touch it again, and again.
    cpu.vm.program_host.windows.mapPages(window, page, count, frame, write != 0) catch |err| failed(switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadRange, error.NoSuchWindow => error.BadHandle,
    });
}
/// All that the pages allow goes, even where the kernel would only take back that a program may write to them.
export fn w2c_unkernel_wasm_mmu_clear_range(cpu: *Cpu, window: u32, page: u32, count: u32, _: u32) callconv(.c) void {
    if (cfg.has_programs) cpu.vm.program_host.windows.clearPages(window, page, count) catch {};
}
export fn w2c_unkernel_wasm_cpu_kick(cpu: *Cpu, id: u32) callconv(.c) void {
    if (cfg.has_programs) cpu.vm.program_host.kick(id);
}
