// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the guest's kernel asks of the host for programs with address spaces of their own (programs.zig,
// address_spaces.zig). If those are of the host's MMU (windows.zig), it says by signals what the programs do: a page that
// is not there, the end of a stack, or time for another task. Where one stops a program, it calls the
// guest's kernel, as an interrupt would. Otherwise (page_tables.zig) the programs' code calls the kernel itself for all
// of that.
//
// The CPUs of such a guest are threads of one process (cpu_threads.zig).

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const cfg = @import("uk_cfg");
const abi = @import("abi.zig");
const dax = @import("dax.zig");
const fibers = @import("fibers.zig");
const machine_zig = @import("machine.zig");
const page_tables = @import("page_tables.zig");
const programs_zig = @import("programs.zig");
const report = @import("report.zig");
const signals = @import("signals.zig");
const ticker_zig = @import("ticker.zig");
const wasm2c = @import("wasm2c.zig");
const windows = @import("windows.zig");
const Cpu = machine_zig.Cpu;
const Error = programs_zig.Error;
const Handled = signals.Handled;
const Imports = programs_zig.Imports;
const Machine = machine_zig.Machine;
const OnCpu = programs_zig.OnCpu;
const Program = programs_zig.Program;
const Programs = programs_zig.Programs;
const Signal = signals.Signal;
const Stack = fibers.Stack;
const Task = programs_zig.Task;
const currentCpu = machine_zig.currentCpu;

/// What the programs' address spaces are made of.
const Mmu = if (cfg.has_windows) windows.Windows else page_tables.PageTables;

comptime {
    // What the code of the programs was compiled for.
    if (cfg.has_programs) std.debug.assert(cfg.stack_align_log2 == fibers.span_log2);
}

// ---- uk_programs.c and uk_signals.c ----

extern "c" fn uk_memory_at(base: usize, pages: u32, is64: bool) ?*anyopaque;
extern "c" fn uk_program_add_entries(
    kernel: *anyopaque,
    functions: *const programs_zig.Functions,
    entries: *anyopaque,
    entry_size: usize,
    count: u32,
) u32;
extern "c" fn uk_program_fault(program: *Imports, address: u64, write: c_int) void;
extern "c" fn uk_program_preempt(program: *Imports) void;
extern "c" fn uk_program_trap(kernel: *anyopaque, signal: u32) void;
extern "c" fn uk_program_try(program: *Imports, function: *const fn (*anyopaque) callconv(.c) void, arg: *anyopaque) c_int;
extern "c" fn uk_kernel_yield(kernel: *anyopaque, movable: c_int) void;
extern "c" fn uk_kernel_program_ended(kernel: *anyopaque, code: u64) void;
extern "c" fn uk_kernel_stack_pointer(kernel: *anyopaque) *u64;
extern "c" fn uk_kernel_thread_pointer(kernel: *anyopaque) *u64;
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
    mmu: Mmu,
    programs: Programs,
    /// Those that run.
    cpus: [abi.max_cpus]std.atomic.Value(?*OnCpu) = @splat(.init(null)),
    /// What windows need beside themselves.
    regions: [1 + dax.max_devices]windows.Region = undefined,
    ticker: ticker_zig.Ticker(OnCpu),
    /// The tasks that any CPU can go on with.
    movable: machine_zig.Tasks.Movable = .{},

    /// Before the sandbox. `ram` is the file with the guest's RAM, for windows only from now on.
    pub fn create(machine: *Machine, ram: c.fd_t) error{ Failed, OutOfMemory }!*ProgramHost {
        const self = try std.heap.c_allocator.create(ProgramHost);
        errdefer std.heap.c_allocator.destroy(self);
        self.* = .{ .mmu = undefined, .programs = .init(table(), &self.mmu.spaces), .ticker = .{ .cpus = &self.cpus } };
        if (!cfg.has_windows) {
            self.mmu = .init(machine.memory, &uk_memory_at);
            return self;
        }
        // The kernel gives pages of its own size to programs, which the host has to map.
        if (cfg.page_size % std.heap.pageSize() != 0) {
            report.say("this image needs a host with pages of {d} KiB", .{cfg.page_size >> 10});
            return error.Failed;
        }
        self.regions[0] = .{ .fd = ram, .start = 0, .len = machine.ram_len, .large = try .init(std.heap.c_allocator, machine.ram()) };
        const devices = machine.dax.slice();
        for (devices, self.regions[1..][0..devices.len]) |device, *region| region.* = .{
            .fd = device.fd,
            .start = device.start,
            .len = device.size,
            .writable = !device.read_only,
        };
        self.mmu = windows.Windows.init(self.regions[0 .. 1 + devices.len], &uk_memory_at) catch return error.OutOfMemory;
        self.ticker.interval_ns = tickInterval();
        return self;
    }

    /// Before the first CPU, for programs in windows. `watch`: for what comes while the CPUs run programs.
    pub fn start(self: *ProgramHost, watch: ?ticker_zig.Watch) error{NoThread}!void {
        signals.handle(.BUS, onBus, stops_program | c.SA.NODEFER);
        signals.handle(.SEGV, onSegv, c.SA.ONSTACK);
        signals.handle(OnCpu.interrupt_signal, onInterrupt, stops_program);
        if (on_other_stack) signals.handle(.TRAP, onCalled, c.SA.ONSTACK);
        self.ticker.watch = watch;
        try self.ticker.start();
    }

    /// This thread runs `cpu` from now on.
    pub fn enterCpu(self: *ProgramHost, cpu: *Cpu) error{OutOfMemory}!void {
        const kernel = cpu.kernel;
        cpu.tasks.movable = &self.movable;
        const on_cpu = &cpu.programs;
        on_cpu.init(&self.programs, .{
            .kernel = kernel,
            .stack_pointer = uk_kernel_stack_pointer(kernel),
            .thread_pointer = uk_kernel_thread_pointer(kernel),
            .fuel = wasm2c.fuel(),
        }, .{ .fail = &failed, .ended = &ended, .start = &started, .call = &callFromKernel, .throw = &wasm2c.wasm_rt_throw });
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
        if (cfg.has_windows and was_idle and stack != null) self.ticker.wake();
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
        if (machine_zig.tls_cpu) |cpu| if (on_cpu == &cpu.programs) return;
        if (on_cpu.activity() == .program) on_cpu.interrupt();
    }
};

/// REKERNEL_TICK_US, for tests: the more often programs are stopped, the more places that they are stopped at.
fn tickInterval() u64 {
    const text = c.getenv("REKERNEL_TICK_US") orelse return ticker_zig.default_interval_ns;
    const us = std.fmt.parseInt(u32, std.mem.span(text), 10) catch return ticker_zig.default_interval_ns;
    return @as(u64, @max(us, 1)) * std.time.ns_per_us;
}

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
    wasm2c.trap(switch (err) {
        error.OutOfMemory => .exhaustion,
        else => .unreachable_code,
    });
}

// ---- Between the kernel and a program ----

/// What the kernel has on the stack above is for this CPU only, and the program may go to another one: no exception goes
/// there, and no `enterProgram`.
fn started() void {
    wasm2c.Catcher.set(null);
    const cpu = currentCpu();
    _ = cpu.tasks.takeProgram();
    if (cpu.programs.task.stopped) setStopped(false);
}

/// The program is done with all that the task was started for.
fn ended(kernel: *anyopaque, code: u64) noreturn {
    uk_kernel_program_ended(kernel, code);
    wasm2c.trap(.unreachable_code);
}

/// The kernel has the task call `function`, and waits: a signal handler of the program, which can be stopped as any code
/// of it, though a signal may have stopped the program already for this. The program may leave `function` for one of its
/// own that it was in before, or a compromised kernel make it: there is no way back then to where it was.
fn callFromKernel(program: *Imports, function: *const fn (*anyopaque) callconv(.c) void, arg: *anyopaque) bool {
    const waiting = currentCpu().tasks.takeProgram();
    const stopped = currentCpu().programs.task.stopped;
    if (stopped) setStopped(false);
    const returned = uk_program_try(program, function, arg) != 0;
    if (!returned) return false;
    if (stopped) setStopped(true);
    currentCpu().tasks.giveProgram(waiting);
    return true;
}

fn setStopped(stopped: bool) void {
    if (stopped) blockInterrupts(true);
    currentCpu().programs.task.stopped = stopped;
    if (!stopped) blockInterrupts(false);
}

/// `uk_program_yield`: whoever runs `program` next returns from this.
fn yield(program: *Imports) callconv(.c) void {
    while (program.cpu.yield != 0) {
        program.cpu.yield = 0;
        const cpu = currentCpu();
        if (cpu.programs.task.kernel_waits == 0) leaveProgram(cpu) else uk_kernel_yield(cpu.kernel, 0);
    }
}

/// The kernel's part may stop anywhere, for good, so what it would put back is kept here.
fn leaveProgram(cpu: *Cpu) void {
    const task = &cpu.programs.task;
    const instance = task.instances.?;
    const stopped = task.stopped;
    const catcher = wasm2c.Catcher.get();
    cpu.tasks.leaveProgram(&yieldMovable);
    wasm2c.Catcher.set(catcher);
    const now = &currentCpu().programs.task;
    now.goOnIn(instance);
    if (now.stopped != stopped) setStopped(stopped);
}

/// Unless the task goes on on another CPU, which does without this one's part.
fn yieldMovable() callconv(.c) void {
    uk_kernel_yield(currentCpu().kernel, 1);
    enterProgram(currentCpu());
}

/// `uk_program_passed_kernel`: what `program` had called does not return to it.
fn passedKernel(program: *Imports) callconv(.c) void {
    const cpu = currentCpu();
    _ = cpu.tasks.takeProgram();
    if (cpu.programs.task.stopped) setStopped(false);
    program.toProgram();
}

fn enterProgram(cpu: *Cpu) noreturn {
    cpu.tasks.enterProgram() catch wasm2c.trap(.unreachable_code);
}

// ---- Signals ----

/// The program that a signal stopped calls `function`, and then goes on.
fn callFrom(context: *anyopaque, function: Call, address: u64, write: bool) void {
    const cpu = currentCpu();
    cpu.programs.task.stopped = true;
    if (on_other_stack) return uk_signal_call(context, function, address, @intFromBool(write), @backingInt(OnCpu.interrupt_signal));
    function(address, @intFromBool(write));
    const now = currentCpu();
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
    const touched = offsetOf(on_cpu, address) orelse return onSegv(cpu, signal, context);
    if (signal.sp < on_cpu.stack_limit) return signals.stackEnded(signal, context);
    callFrom(context, &allow, touched, refused != 0 or signal.write != 0);
    return .done;
}

/// What the program that the CPU runs calls `address`. Null if it cannot have touched that.
fn offsetOf(on_cpu: *OnCpu, address: usize) ?u64 {
    return windows.offsetIn((on_cpu.running() orelse return null).space, address);
}

fn allow(address: u64, write: u32) callconv(.c) void {
    uk_program_fault(&currentCpu().programs.current().?.imports, address, @intCast(write));
}

fn onSegv(cpu: *Cpu, signal: *const Signal, context: *anyopaque) Handled {
    const on_cpu = &cpu.programs;
    if (signal.write != 0 and offsetOf(on_cpu, signal.address) != null) {
        // Its window does not let the program write there. The kernel may, but that is not for this stack.
        on_cpu.refused = signal.address;
        _ = c.pthread_kill(c.pthread_self(), .BUS);
        return .done;
    }
    // The host's kernel, too, may find no room there, for the frame of a signal.
    const is_low = on_cpu.shared.in_program.load(.monotonic) != 0 and signal.sp < on_cpu.stack_limit;
    if (is_low) return signals.stackEnded(signal, context);
    return signals.onFault(cpu, signal, context);
}

fn onInterrupt(cpu: *Cpu, signal: *const Signal, context: *anyopaque) Handled {
    if (cpu.programs.interruptible(signal.sp)) callFrom(context, &interrupt, 0, false);
    return .done;
}

fn interrupt(_: u64, _: u32) callconv(.c) void {
    uk_program_preempt(&currentCpu().programs.current().?.imports);
}

comptime {
    if (cfg.has_programs) {
        @export(&programStackEnded, .{ .name = "uk_program_stack_ended" });
        @export(&yield, .{ .name = "uk_program_yield" });
        @export(&lookUp, .{ .name = "uk_page_table_look_up" });
        @export(&passedKernel, .{ .name = "uk_program_passed_kernel" });
    }
}

/// The CPU is not in its program any more. Returns whether it was that which could not go on.
pub fn stopProgram(why: wasm2c.Trap) bool {
    // The program could go to another CPU still.
    blockInterrupts(true);
    defer blockInterrupts(false);
    const on_cpu = &currentCpu().programs;
    const was_in_program = on_cpu.shared.in_program.swap(0, .acq_rel) != 0;
    // An exception may have passed the kernel to where nobody was left to catch it.
    return was_in_program or (why == .uncaught_exception and on_cpu.current() != null);
}

/// Returns only if the kernel could not go on either.
pub fn endProgram(why: wasm2c.Trap) void {
    uk_program_trap(currentCpu().kernel, guestSignal(why));
}

/// The same as in the browser (trapSignal() in unkernel/js/core/programs.ts).
fn guestSignal(why: wasm2c.Trap) u32 {
    return switch (why) {
        .unreachable_code => 4, // SIGILL
        .uncaught_exception => 6, // SIGABRT
        .integer_overflow, .division_by_zero, .invalid_conversion => 8, // SIGFPE
        else => 11, // SIGSEGV
    };
}

/// `uk_page_table_look_up`
fn lookUp(program: *const Imports, address: u64, write: u32) callconv(.c) u32 {
    const its: *wasm2c.Memory = @ptrCast(program.memories.page_table orelse failed(error.BadHandle));
    return page_tables.lookUp(its.data(), address, write != 0);
}

/// A program that is low on stack calls the kernel, which needs more: end it as `onSegv` does.
fn programStackEnded() callconv(.c) noreturn {
    const end: *volatile u8 = @ptrFromInt(Stack.at(@frameAddress()).bottom() - 1);
    end.* = 0;
    unreachable;
}

// ---- Host functions of the kernel (asm/wasm.h) ----

/// All CPUs may run the program's tasks, and change its address space (WASM_PROG_WINDOW). The code of one without a
/// window keeps the pages that it has found in its page table, until it calls the kernel. So that is only for a machine
/// whose CPUs take turns that end in the kernel (replay.zig).
const flag_any_cpu = 1 << 0;

fn errno(err: Error) i32 {
    return switch (err) {
        error.OutOfMemory => -abi.errno.NOMEM,
        error.BadHandle => -abi.errno.INVAL,
        error.BadFile, error.NoSuchProgram => -abi.errno.NOEXEC,
    };
}
fn handleOr(result: Error!u32) i32 {
    return if (result) |id| @intCast(id) else |err| errno(err);
}
fn zeroOr(result: Error!void) i32 {
    return if (result) 0 else |err| errno(err);
}

export fn w2c_unkernel_wasm_program_open(cpu: *Cpu, _: u64, _: u64, size: u64, _: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -abi.errno.NOSYS;
    return handleOr(cpu.programs.programs.open(size));
}
export fn w2c_unkernel_wasm_program_write(cpu: *Cpu, handle_id: u32, offset: u64, ptr: u64, len: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -abi.errno.NOSYS;
    return zeroOr(cpu.programs.programs.write(handle_id, offset, cpu.machine.slice(ptr, len)));
}
export fn w2c_unkernel_wasm_program_compile(cpu: *Cpu, handle_id: u32, info: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -abi.errno.NOSYS;
    const program = cpu.programs.programs.identify(handle_id) catch |err| return errno(err);
    cpu.machine.write(u64, info, program.mem_size);
    cpu.machine.write(u32, info + 8, 1); // no more to load
    cpu.machine.write(u32, info + 12, if (cfg.has_windows or cpu.machine.replay != null) flag_any_cpu else 0);
    return 0;
}
export fn w2c_unkernel_wasm_program_close(cpu: *Cpu, handle_id: u32) callconv(.c) void {
    if (cfg.has_programs) cpu.programs.programs.close(handle_id) catch {};
}
export fn w2c_unkernel_wasm_program_clone(cpu: *Cpu, handle_id: u32) callconv(.c) i32 {
    if (!cfg.has_programs) return -abi.errno.NOSYS;
    return handleOr(cpu.programs.programs.clone(handle_id));
}
export fn w2c_unkernel_wasm_program_publish(cpu: *Cpu, handle_id: u32, number: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -abi.errno.NOSYS;
    return zeroOr(cpu.programs.programs.publish(handle_id, number));
}
export fn w2c_unkernel_wasm_program_import(cpu: *Cpu, number: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -abi.errno.NOSYS;
    return handleOr(cpu.programs.programs.import(number));
}
export fn w2c_unkernel_wasm_program_unpublish(cpu: *Cpu, number: u64) callconv(.c) void {
    if (cfg.has_programs) cpu.programs.programs.unpublish(number);
}
export fn w2c_unkernel_wasm_program_start(cpu: *Cpu, handle_id: u32, space: u32, exports: u64) callconv(.c) i32 {
    if (!cfg.has_programs) return -abi.errno.NOSYS;
    cpu.programs.programs.attach(handle_id, space) catch |err| return errno(err);
    const first: u64 = cpu.programs.first_entry + handle_id * programs_zig.Functions.count;
    for (0..programs_zig.Functions.count) |i| cpu.machine.write(u64, exports + i * 8, first + i);
    return 0;
}

/// Before the program goes on, `kw_uk_yield` is to be called: from the program, with nothing of the kernel in between
/// but what waits for the program to return (`kernel_waits`).
export fn w2c_unkernel_wasm_program_yield(cpu: *Cpu) callconv(.c) void {
    machine_zig.checkThread(cpu);
    if (cfg.has_programs) cpu.programs.shared.yield = 1;
}
/// In place of the return from `kw_uk_yield`, which another CPU was in. Nothing on the kernel's side is needed again.
export fn w2c_unkernel_wasm_program_resume(cpu: *Cpu) callconv(.c) void {
    machine_zig.checkThread(cpu);
    if (cfg.has_programs) enterProgram(cpu);
}

export fn w2c_unkernel_wasm_mmu_create(cpu: *Cpu) callconv(.c) i32 {
    if (!cfg.has_programs) return -abi.errno.NOSYS;
    return if (cpu.machine.program_host.mmu.create()) |id| @intCast(id) else |_| -abi.errno.NOMEM;
}
export fn w2c_unkernel_wasm_mmu_destroy(cpu: *Cpu, space: u32) callconv(.c) void {
    if (cfg.has_programs) cpu.machine.program_host.mmu.destroy(space) catch {};
}
export fn w2c_unkernel_wasm_mmu_map_range(cpu: *Cpu, space: u32, page: u32, count: u32, frame: u32, write: u32) callconv(.c) void {
    machine_zig.checkThread(cpu);
    if (!cfg.has_programs) return;
    // Without the page, the program would touch it again, and again.
    cpu.machine.program_host.mmu.mapPages(space, page, count, frame, write != 0) catch |err| failed(switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadRange, error.NoSuchSpace => error.BadHandle,
    });
}
export fn w2c_unkernel_wasm_mmu_clear_range(cpu: *Cpu, space: u32, page: u32, count: u32, only_writes: u32) callconv(.c) void {
    if (!cfg.has_programs) return;
    const mmu = &cpu.machine.program_host.mmu;
    (if (only_writes != 0) mmu.protectPages(space, page, count) else mmu.clearPages(space, page, count)) catch {};
}
