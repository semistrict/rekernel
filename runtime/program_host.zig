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
const Imports = programs_zig.Imports;
const KwW2cVm = host.KwW2cVm;
const OnCpu = programs_zig.OnCpu;
const Program = programs_zig.Program;
const Programs = programs_zig.Programs;
const Region = windows_zig.Region;
const Stack = fibers.Stack;
const Task = programs_zig.Task;
const ticker_zig = @import("ticker.zig");
const Windows = windows_zig.Windows;

comptime {
    // What the code of the programs was compiled for.
    if (cfg.has_programs) std.debug.assert(cfg.stack_align_log2 == fibers.span_log2);
}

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
extern "c" fn uk_program_catches(program: *Imports) void;
extern "c" fn uk_program_fault(program: *Imports, address: u64, write: c_int) void;
extern "c" fn uk_program_preempt(program: *Imports) void;
extern "c" fn uk_program_trap(kernel: *anyopaque, signal: u32) void;
extern "c" fn uk_program_try(function: *const fn (*anyopaque) callconv(.c) void, arg: *anyopaque) c_int;
extern "c" fn uk_kernel_yield(kernel: *anyopaque, movable: c_int) void;
extern "c" fn uk_kernel_program_ended(kernel: *anyopaque, code: u64) void;
extern "c" fn uk_kernel_stack_pointer(kernel: *anyopaque) *u64;
extern "c" fn uk_kernel_thread_pointer(kernel: *anyopaque) *u64;
extern "c" fn uk_signal_read(info: *const c.siginfo_t, context: *const anyopaque, signal: *Signal) void;
extern "c" fn uk_signal_continue(context: *anyopaque, function: *const fn () callconv(.c) noreturn, sp: usize) void;
extern "c" fn uk_signal_call(context: *anyopaque, function: Call, address: u64, write: u32, waits: c_int) void;
extern "c" fn uk_signal_called(context: *anyopaque, waits: c_int) c_int;
extern "c" fn uk_signal_moved(context: *anyopaque) void;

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
    /// The tasks that any CPU can go on with.
    movable: host.Tasks.Movable = .{},

    /// Before the sandbox. `ram` is the file with the guest's RAM, for windows only from now on.
    pub fn create(vm: *KwW2cVm, ram: c.fd_t) error{OutOfMemory}!*ProgramHost {
        const self = try std.heap.c_allocator.create(ProgramHost);
        errdefer std.heap.c_allocator.destroy(self);
        const memory: []align(std.heap.page_size_min) u8 = @alignCast(vm.mem_data.?[0..vm.ram_bytes]);
        self.regions[0] = .{ .fd = ram, .start = 0, .len = vm.ram_bytes, .large = try .init(std.heap.c_allocator, memory) };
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
        self.movable = .{};
        return self;
    }

    /// Before the first CPU. `watch`: for what comes while the CPUs run programs.
    pub fn start(self: *ProgramHost, watch: ?ticker_zig.Watch) error{NoThread}!void {
        handle(.BUS, onBus, stops_program | c.SA.NODEFER);
        handle(.SEGV, onSegv, c.SA.ONSTACK);
        handle(OnCpu.interrupt_signal, onInterrupt, stops_program);
        if (on_other_stack) handle(.TRAP, onCalled, c.SA.ONSTACK);
        self.ticker.watch = watch;
        try self.ticker.start();
    }

    /// This thread runs `cpu` from now on.
    pub fn enterCpu(self: *ProgramHost, cpu: *Cpu) error{OutOfMemory}!void {
        const stack = try std.heap.c_allocator.alignedAlloc(u8, .fromByteUnits(16), signal_stack_size);
        const alternate: c.stack_t = .{ .sp = stack.ptr, .flags = 0, .size = signal_stack_size };
        if (c.sigaltstack(&alternate, null) != 0) return error.OutOfMemory;
        const kernel = cpu.inst.?;
        cpu.tasks.movable = &self.movable;
        const on_cpu = &cpu.programs;
        on_cpu.init(&self.programs, .{
            .kernel = kernel,
            .stack_pointer = uk_kernel_stack_pointer(kernel),
            .thread_pointer = uk_kernel_thread_pointer(kernel),
        }, .{ .fail = &failed, .returned = &uk_program_returns, .ended = &ended, .call = &callFromKernel, .throw = &host.wasm_rt_throw });
        on_cpu.thread = c.pthread_self();
        const entries = &on_cpu.entries;
        on_cpu.first_entry = uk_program_add_entries(kernel, &.{}, entries, @sizeOf(OnCpu.Entry), entries.len);
        if (on_cpu.first_entry == 0) return error.OutOfMemory;
        self.cpus[cpu.id].store(on_cpu, .seq_cst);
    }

    /// `cpu` goes on with another task than its last, on this thread.
    pub fn enterTask(self: *ProgramHost, cpu: *Cpu, task: Task) void {
        const stack = cpu.tasks.stack();
        const on_cpu = &cpu.programs;
        on_cpu.enterTask(task, if (stack) |s| s.bottom() + fibers.kernel_room else 0);
        if (task.stopped) blockInterrupts(true);
        // The thread's own stack is that of the task that waits for others.
        const was_idle = on_cpu.idle.swap(stack == null, .seq_cst);
        if (was_idle and stack != null) self.ticker.wake();
    }

    /// The task that `cpu` runs has to wait.
    pub fn leaveTask(_: *ProgramHost, cpu: *Cpu) Task {
        const task = cpu.programs.task;
        if (task.stopped) blockInterrupts(false);
        return task;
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
const stops_program: c_uint = if (on_other_stack) c.SA.ONSTACK else 0;

/// Whether this thread leaves `OnCpu.interrupt_signal` for later.
fn blockInterrupts(block: bool) void {
    var set: c.sigset_t = undefined;
    var before: c.sigset_t = undefined;
    _ = c.sigemptyset(&set);
    _ = c.sigaddset(&set, OnCpu.interrupt_signal);
    _ = c.pthread_sigmask(if (block) c.SIG.BLOCK else c.SIG.UNBLOCK, &set, &before);
}

/// The kernel called a program that is none, or the host has no memory for it.
fn failed(err: Error) noreturn {
    host.wasm_rt_trap(switch (err) {
        error.OutOfMemory => host.WASM_RT_TRAP_EXHAUSTION,
        else => host.WASM_RT_TRAP_UNREACHABLE,
    });
}

// ---- Between the kernel and a program ----

/// The program is done with all that the task was started for.
fn ended(kernel: *anyopaque, code: u64) noreturn {
    uk_kernel_program_ended(kernel, code);
    host.wasm_rt_trap(host.WASM_RT_TRAP_UNREACHABLE);
}

/// The kernel has the task call `function`, and waits: a signal handler of the program, which can be stopped as any code
/// of it, though a signal may have stopped the program already for this. The program may leave `function` for one of its
/// own that it was in before, or a compromised kernel make it: there is no way back then to where it was.
fn callFromKernel(function: *const fn (*anyopaque) callconv(.c) void, arg: *anyopaque) bool {
    const program = host.currentCpu().tasks.takeProgram();
    const stopped = host.currentCpu().programs.task.stopped;
    if (stopped) setStopped(false);
    const returned = uk_program_try(function, arg) != 0;
    if (!returned) return false;
    if (stopped) setStopped(true);
    host.currentCpu().tasks.giveProgram(program);
    return true;
}

fn setStopped(stopped: bool) void {
    if (stopped) blockInterrupts(true);
    host.currentCpu().programs.task.stopped = stopped;
    if (!stopped) blockInterrupts(false);
}

/// `uk_program_yield`: whoever runs `program` next returns from this.
fn yield(program: *Imports) callconv(.c) void {
    while (program.cpu.yield != 0) {
        program.cpu.yield = 0;
        const cpu = host.currentCpu();
        const instance = cpu.programs.current().?;
        if (instance.kernel_waits == 0) cpu.tasks.leaveProgram(&yieldMovable) else uk_kernel_yield(cpu.inst.?, 0);
    }
}

/// Unless the task goes on on another CPU, which does without this one's part.
fn yieldMovable() callconv(.c) void {
    uk_kernel_yield(host.currentCpu().inst.?, 1);
    enterProgram(host.currentCpu());
}

fn enterProgram(cpu: *Cpu) noreturn {
    cpu.tasks.enterProgram() catch host.wasm_rt_trap(host.WASM_RT_TRAP_UNREACHABLE);
}

// ---- Signals ----

const Handler = *const fn (*Cpu, *const Signal, *anyopaque) Handled;
const Handled = enum { done, not_ours };

/// The kernel's part of a handler may go on with another task. `OnCpu.interrupt_signal` waits until the handler is done
/// with this thread, which is that part of it, or the rest: then the program may be in another thread.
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
    _ = c.sigaddset(&action.mask, OnCpu.interrupt_signal);
    // `onSegv` sends it, for when it is done.
    if (signal == .SEGV) _ = c.sigaddset(&action.mask, .BUS);
    _ = c.sigaction(signal, &action, null);
}

/// The program that a signal stopped calls `function`, and then goes on.
fn callFrom(context: *anyopaque, function: Call, address: u64, write: bool) void {
    const cpu = host.currentCpu();
    cpu.programs.task.stopped = true;
    if (on_other_stack) return uk_signal_call(context, function, address, @intFromBool(write), @backingInt(OnCpu.interrupt_signal));
    function(address, @intFromBool(write));
    const now = host.currentCpu();
    now.programs.task.stopped = false;
    if (now != cpu) uk_signal_moved(context);
}

/// `function` returned, for which `uk_signal_call` has a signal of its own.
fn onCalled(cpu: *Cpu, _: *const Signal, context: *anyopaque) Handled {
    if (uk_signal_called(context, @backingInt(OnCpu.interrupt_signal)) == 0) return .not_ours;
    cpu.programs.task.stopped = false;
    return .done;
}

/// The program touched a page that its window does not have, or does not let it write to: macOS has the same signal for
/// that, and elsewhere `onSegv` sends it.
fn onBus(cpu: *Cpu, signal: *const Signal, context: *anyopaque) Handled {
    const on_cpu = &cpu.programs;
    const refused = on_cpu.refused;
    on_cpu.refused = 0;
    const address = if (refused != 0) refused else signal.address;
    const touched = on_cpu.touched(address) orelse return onSegv(cpu, signal, context);
    if (signal.sp < on_cpu.stack_limit) return stackEnded(cpu, context);
    callFrom(context, &allow, touched.@"1", refused != 0 or signal.write != 0);
    return .done;
}

fn allow(address: u64, write: u32) callconv(.c) void {
    uk_program_fault(&host.currentCpu().programs.current().?.imports, address, @intCast(write));
}

fn onSegv(cpu: *Cpu, signal: *const Signal, context: *anyopaque) Handled {
    const on_cpu = &cpu.programs;
    if (signal.write != 0 and on_cpu.touched(signal.address) != null) {
        // Its window does not let the program write there. The kernel may, but that is not for this stack.
        on_cpu.refused = signal.address;
        _ = c.pthread_kill(c.pthread_self(), .BUS);
        return .done;
    }
    // The host's kernel, too, may find no room there, for the frame of a signal.
    const is_low = on_cpu.shared.in_program.load(.monotonic) != 0 and signal.sp < on_cpu.stack_limit;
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
    uk_signal_continue(context, &exhausted, (cpu.tasks.stack() orelse return .not_ours).guard());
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
    uk_program_preempt(&host.currentCpu().programs.current().?.imports);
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
        @export(&yield, .{ .name = "uk_program_yield" });
    }
}

/// WASM_RT_TRAP_HANDLER of these images. A trap ends the program whose code it was in, but one in the kernel ends
/// the machine: there is no telling what the CPU has left undone.
fn trap(code: c_int) callconv(.c) noreturn {
    if (c.getenv("REKERNEL_TRAP_BT") != null) host.uk_meta_write_trap_backtrace();
    // The program could go to another CPU still.
    blockInterrupts(true);
    if (!host.isCpu()) {
        host.writeStderr("rekernel-host: a helper of the host trapped\n");
        c._exit(254);
    }
    const cpu = host.currentCpu();
    const in_program = cpu.programs.shared.in_program.swap(0, .acq_rel) != 0;
    blockInterrupts(false);
    if (in_program) uk_program_trap(cpu.inst.?, guestSignal(code));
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
    const end: *volatile u8 = @ptrFromInt(Stack.at(@frameAddress()).bottom() - 1);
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

/// Before the program goes on, `kw_uk_yield` is to be called: from the program, with nothing of the kernel in between
/// but what waits for the program to return (`kernel_waits`).
export fn w2c_unkernel_wasm_program_yield(cpu: *Cpu) callconv(.c) void {
    if (cfg.has_programs) cpu.programs.shared.yield = 1;
}
/// In place of the return from `kw_uk_yield`, which another CPU was in. Nothing on the kernel's side is needed again.
export fn w2c_unkernel_wasm_program_resume(cpu: *Cpu) callconv(.c) void {
    if (cfg.has_programs) enterProgram(cpu);
}
/// An exception of the program, which the kernel had caught, goes on to one of the program's functions.
export fn w2c_unkernel_wasm_program_rethrow(cpu: *Cpu) callconv(.c) void {
    if (!cfg.has_programs) return;
    const instance = cpu.programs.current() orelse return;
    instance.imports.toProgram();
    uk_program_catches(&instance.imports);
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
