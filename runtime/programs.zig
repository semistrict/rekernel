// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's programs with address spaces of their own. They were compiled ahead of time, with the image: a file
// that the guest executes only names one (host_wire.zig). The kernel has a handle for each address space that a
// program runs in, and calls the program through entries of its own function table, a few for every handle.
//
// A program has an instance in each task that runs it, not just in each address space: while fork() copies the
// call stack of a task, the program's globals say how far it is.
//
// The kernel is not trusted to use any of this as it should: what it says is checked, and what a task may still
// be running stays until the task ends.

const std = @import("std");
const c = std.c;
const Activity = @import("ticker.zig").Activity;
const address_spaces = @import("address_spaces.zig");
const AddressSpace = address_spaces.AddressSpace;
const AddressSpaces = address_spaces.AddressSpaces;
const wire = @import("host_wire.zig");

pub const max_handles = 4096;
/// A file that names a program is shorter than this.
const max_file = 4096;
/// Resource caps so a compromised guest kernel cannot exhaust host memory via program instances.
pub const max_instances_per_task: usize = 16;
pub const max_live_instances: usize = 1024;
pub const max_live_instance_bytes: usize = 64 << 20;
/// Maximum consecutive missed interrupts while a program holds `fork_state != 0` (~200ms at 50us retry).
pub const max_fork_missed: u32 = 4000;

pub const Error = error{ OutOfMemory, BadHandle, BadFile, NoSuchProgram };

/// What a program knows of the CPU that runs it: `struct uk_cpu` in uk_programs.h.
pub const Shared = extern struct {
    /// The CPU's instance of the kernel.
    kernel: *anyopaque,
    /// In that, those of the program that runs.
    stack_pointer: *u64,
    thread_pointer: *u64,
    /// 1 while the CPU runs a program's own code, and 0 in the kernel and the host. A signal handler of this thread
    /// may run the kernel then, and other threads look at it to see whether to send that signal.
    in_program: std.atomic.Value(u32) = .init(0),
    /// Not 0 if the kernel wants other tasks to run before the program goes on, for which it need not stay on this CPU.
    yield: u32 = 0,
    /// What is left for the thread to do until others are to run, if the kernel's code counts that (replay.zig).
    fuel: *i64,
};

/// What the C code of a program imports from: `struct w2c_kernel` in uk_programs.h.
pub const Imports = extern struct {
    /// Another one after the task went to another CPU.
    cpu: *Shared,
    /// Not 0 unless the program runs its own code, and may be stopped there. `Shared.in_program` is for all but the
    /// few instructions between the two, in which the program looks at `cpu`.
    in_kernel: std.atomic.Value(u32) = .init(1),
    stack_pointer: u64 = 0,
    thread_pointer: u64 = 0,
    memories: address_spaces.Memories,
    /// Below this, the stack is the kernel's.
    stack_limit: usize,
    /// Of `Shared.fuel`, what is left to the program, and what it was given. It calls the kernel when nothing is. Null
    /// if it does not count.
    units: ?*u32 = null,
    given: u32 = 0,

    /// It calls the kernel after that, however much there is.
    const most_units = 65536;

    /// As `uk_to_program`, but at once.
    pub fn toProgram(self: *Imports) void {
        const cpu = self.cpu;
        if (self.units) |units| {
            self.given = @intCast(std.math.clamp(cpu.fuel.*, 1, most_units));
            units.* = self.given;
        }
        self.stack_pointer = cpu.stack_pointer.*;
        self.thread_pointer = cpu.thread_pointer.*;
        cpu.in_program.store(1, .release);
        self.in_kernel.store(0, .release);
    }

    /// As `uk_to_kernel`.
    fn toKernel(self: *Imports) void {
        self.in_kernel.store(1, .seq_cst);
        const cpu = self.cpu;
        if (self.units) |units| {
            cpu.fuel.* -= self.given - units.*;
            self.given = units.*;
        }
        cpu.stack_pointer.* = self.stack_pointer;
        cpu.in_program.store(0, .release);
    }
};

/// `struct uk_program` in uk_programs.h.
pub const Program = extern struct {
    name: [*:0]const u8,
    instance_size: usize,
    /// Of its data, which begins at the kernel's UK_MMU_DATA_BASE (src/wasm_static.zig).
    mem_size: u64,
    instantiate: *const fn (*anyopaque, *Imports) callconv(.c) void,
    deinit: *const fn (*anyopaque) callconv(.c) void,
    entry: *const fn (*anyopaque, u64) callconv(.c) u64,
    init_data: *const fn (*anyopaque) callconv(.c) void,
    call_clone: *const fn (*anyopaque, u64, u64) callconv(.c) u32,
    call_sighandler: *const fn (*anyopaque, u64, u32) callconv(.c) void,
    call_sigaction: *const fn (*anyopaque, u64, u32, u64, u64) callconv(.c) void,
    /// Not 0 while fork() copies the call stack: nothing else of the program may run then. Null if it has no fork().
    fork_state: ?*const fn (*anyopaque) callconv(.c) *const u32,
    /// For `Imports.units`: how many times it may go round a loop, or call a function, until it calls the kernel
    /// (src/wasm_task.zig). Null if it does not count.
    units: ?*const fn (*anyopaque) callconv(.c) *u32,
};

/// Of one task.
pub const Instance = struct {
    imports: Imports,
    program: *const Program,
    space: *AddressSpace,
    owner: *Programs,
    /// Of the handle that it was made for.
    id: u64,
    /// Others of the same task.
    next: ?*Instance,

    const alignment = 64;
    const header = std.mem.alignForward(usize, @sizeOf(Instance), alignment);

    fn create(given: Instance) error{OutOfMemory}!*Instance {
        const size = std.math.add(usize, header, given.program.instance_size) catch return error.OutOfMemory;
        try given.owner.reserveInstance(size);
        errdefer given.owner.releaseInstance(size);
        const bytes = try std.heap.c_allocator.alignedAlloc(u8, .fromByteUnits(alignment), size);
        @memset(bytes, 0);
        const self: *Instance = @ptrCast(bytes.ptr);
        self.* = given;
        self.program.instantiate(self.wasm(), &self.imports);
        if (self.program.units) |units| self.imports.units = units(self.wasm());
        return self;
    }

    /// With the others of the task, none of which can run any more.
    pub fn destroyAll(first: ?*Instance) void {
        var instance = first;
        while (instance) |self| {
            instance = self.next;
            const size = header + self.program.instance_size;
            const owner = self.owner;
            self.program.deinit(self.wasm());
            std.heap.c_allocator.free(@as([*]align(alignment) u8, @ptrCast(@alignCast(self)))[0..size]);
            owner.releaseInstance(size);
        }
    }

    fn wasm(self: *Instance) *anyopaque {
        return @as([*]u8, @ptrCast(self)) + header;
    }

    /// Whether the kernel may run other code of the program between any two instructions of it.
    fn interruptible(self: *Instance) bool {
        if (self.imports.in_kernel.load(.monotonic) != 0) return false;
        return !self.inForkState();
    }

    fn inForkState(self: *Instance) bool {
        const forkState = self.program.fork_state orelse return false;
        return forkState(self.wasm()).* != 0;
    }
};

const Handle = struct {
    /// Never the same again. 0: not in use.
    id: std.atomic.Value(u64) = .init(0),
    program: ?*const Program = null,
    /// Of `AddressSpaces`. 0: none yet.
    space: u32 = 0,
    /// What the kernel has written of the file, until that is known to name a program.
    file: ?[]u8 = null,
    next_free: u32 = 0,
};

pub const Programs = struct {
    table: []const Program,
    spaces: *AddressSpaces,
    lock: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    handles: [max_handles]Handle = @splat(.{}),
    /// The first is none, for the kernel takes 0 for no program.
    first_free: u32 = 0,
    end: u32 = 1,
    last_id: u64 = 0,
    published: std.AutoHashMapUnmanaged(u64, *const Program) = .empty,
    live_instances: std.atomic.Value(usize) = .init(0),
    live_instance_bytes: std.atomic.Value(usize) = .init(0),

    pub fn init(table: []const Program, spaces: *AddressSpaces) Programs {
        return .{ .table = table, .spaces = spaces };
    }

    fn reserveInstance(self: *Programs, size: usize) error{OutOfMemory}!void {
        var count = self.live_instances.load(.monotonic);
        while (true) {
            if (count >= max_live_instances) return error.OutOfMemory;
            count = self.live_instances.cmpxchgWeak(count, count + 1, .acq_rel, .monotonic) orelse break;
        }
        errdefer _ = self.live_instances.fetchSub(1, .acq_rel);
        var bytes = self.live_instance_bytes.load(.monotonic);
        while (true) {
            const next = std.math.add(usize, bytes, size) catch return error.OutOfMemory;
            if (next > max_live_instance_bytes) return error.OutOfMemory;
            bytes = self.live_instance_bytes.cmpxchgWeak(bytes, next, .acq_rel, .monotonic) orelse return;
        }
    }

    fn releaseInstance(self: *Programs, size: usize) void {
        _ = self.live_instance_bytes.fetchSub(size, .acq_rel);
        _ = self.live_instances.fetchSub(1, .acq_rel);
    }

    pub fn deinit(self: *Programs) void {
        for (&self.handles) |*handle| if (handle.file) |file| std.heap.c_allocator.free(file);
        self.published.deinit(std.heap.c_allocator);
    }

    fn acquire(self: *Programs) void {
        _ = c.pthread_mutex_lock(&self.lock);
    }
    fn release(self: *Programs) void {
        _ = c.pthread_mutex_unlock(&self.lock);
    }

    /// A handle for the file that `write` gives the contents of.
    pub fn open(self: *Programs, size: u64) Error!u32 {
        if (size > max_file) return error.BadFile;
        const file = try std.heap.c_allocator.alloc(u8, @intCast(size));
        errdefer std.heap.c_allocator.free(file);
        @memset(file, 0);
        self.acquire();
        defer self.release();
        return self.add(.{ .file = file });
    }

    /// `bytes` are in the guest's memory. Reading that can end the CPU, which may not have the lock then.
    pub fn write(self: *Programs, id: u32, offset: u64, bytes: []const u8) Error!void {
        var copy: [max_file]u8 = undefined;
        if (bytes.len > copy.len) return error.BadFile;
        @memcpy(copy[0..bytes.len], bytes);
        self.acquire();
        defer self.release();
        const file = (try self.get(id)).file orelse return error.BadHandle;
        if (offset > file.len or bytes.len > file.len - offset) return error.BadFile;
        @memcpy(file[@intCast(offset)..][0..bytes.len], copy[0..bytes.len]);
    }

    /// The program that the file names.
    pub fn identify(self: *Programs, id: u32) Error!*const Program {
        self.acquire();
        defer self.release();
        const handle = try self.get(id);
        const file = handle.file orelse return handle.program orelse error.BadHandle;
        const name = wire.programFileName(file) orelse return error.BadFile;
        handle.program = for (self.table) |*program| {
            if (std.mem.eql(u8, std.mem.span(program.name), name)) break program;
        } else return error.NoSuchProgram;
        std.heap.c_allocator.free(file);
        handle.file = null;
        return handle.program.?;
    }

    /// Another handle for the program, with an address space of its own.
    pub fn clone(self: *Programs, id: u32) Error!u32 {
        self.acquire();
        defer self.release();
        return self.add(.{ .program = (try self.get(id)).program orelse return error.BadHandle });
    }

    pub fn close(self: *Programs, id: u32) Error!void {
        self.acquire();
        defer self.release();
        const handle = try self.get(id);
        if (handle.file) |file| std.heap.c_allocator.free(file);
        handle.* = .{ .next_free = self.first_free };
        self.first_free = id;
    }

    /// Have `import` find the program by a number of the kernel's.
    pub fn publish(self: *Programs, id: u32, number: u64) Error!void {
        self.acquire();
        defer self.release();
        const program = (try self.get(id)).program orelse return error.BadHandle;
        // The kernel takes each back, unless it is up to no good.
        if (self.published.count() == max_handles and !self.published.contains(number)) return error.OutOfMemory;
        try self.published.put(std.heap.c_allocator, number, program);
    }

    pub fn import(self: *Programs, number: u64) Error!u32 {
        self.acquire();
        defer self.release();
        return self.add(.{ .program = self.published.get(number) orelse return error.NoSuchProgram });
    }

    pub fn unpublish(self: *Programs, number: u64) void {
        self.acquire();
        defer self.release();
        _ = self.published.remove(number);
    }

    /// The address space for the handle's program, once and for all.
    pub fn attach(self: *Programs, id: u32, space: u32) Error!void {
        _ = self.spaces.get(space) catch return error.BadHandle;
        self.acquire();
        defer self.release();
        const handle = try self.get(id);
        if (handle.program == null or handle.space != 0) return error.BadHandle;
        handle.space = space;
    }

    fn get(self: *Programs, id: u32) Error!*Handle {
        if (id >= max_handles or self.handles[id].id.raw == 0) return error.BadHandle;
        return &self.handles[id];
    }

    fn add(self: *Programs, handle: Handle) Error!u32 {
        const id = if (self.first_free != 0) self.first_free else self.end;
        if (id == max_handles) return error.OutOfMemory;
        if (id == self.end) self.end += 1 else self.first_free = self.handles[id].next_free;
        self.last_id += 1;
        self.handles[id] = handle;
        self.handles[id].id.store(self.last_id, .release);
        return id;
    }

    /// What an instance of the handle's program is made of.
    fn describe(self: *Programs, id: u32) Error!struct { id: u64, program: *const Program, space: *AddressSpace } {
        self.acquire();
        defer self.release();
        const handle = try self.get(id);
        return .{
            .id = handle.id.raw,
            .program = handle.program orelse return error.BadHandle,
            .space = self.spaces.get(handle.space) catch return error.BadHandle,
        };
    }
};

/// What a task has of programs.
pub const Task = struct {
    /// The first is the one whose code it is in, or was last.
    instances: ?*Instance = null,
    /// How often the kernel called a program and waits for the end of that, on the task's stack. A CPU's kernel cannot
    /// leave that to another one.
    kernel_waits: u32 = 0,
    /// A signal stopped the program, and the kernel looks after it. `OnCpu.interrupt_signal` waits meanwhile, for the
    /// handler to be done with this thread, but not while other tasks run.
    stopped: bool = false,

    /// The task goes on in the code of `instance`, which is one of its own.
    pub fn goOnIn(self: *Task, instance: *Instance) void {
        var link = &self.instances;
        while (link.*) |found| : (link = &found.next) if (found == instance) {
            link.* = found.next;
            found.next = self.instances;
            self.instances = found;
            return;
        };
    }
};

/// The programs on one of the guest's CPUs, which is a thread of this process.
pub const OnCpu = struct {
    programs: *Programs,
    shared: Shared,
    hooks: Hooks,
    /// The one that runs.
    task: Task = .{},
    /// Below this, its stack is the kernel's. 0: it has the stack of the thread, where no programs run.
    stack_limit: usize = 0,
    /// What the program has just written to though its window (windows.zig) does not let it, until the kernel hears of
    /// that.
    refused: usize = 0,
    /// The program that it runs could not be interrupted at the last try.
    missed: std.atomic.Value(bool) = .init(false),
    /// Consecutive missed interrupts while the program held `fork_state != 0`.
    fork_missed: u32 = 0,
    thread: c.pthread_t = undefined,
    /// In the kernel's function table, those for a handle at `first_entry + Functions.count * handle`.
    first_entry: u32 = 0,
    entries: [max_handles]Entry = undefined,

    pub const Hooks = struct {
        /// The kernel cannot go on: it called what is not a program, or there is no memory for an instance.
        fail: *const fn (Error) noreturn,
        /// The first function of a program, or of a thread of one, returned `code` on the CPU of `kernel`.
        ended: *const fn (kernel: *anyopaque, code: u64) noreturn,
        /// The kernel starts a program in the task, for good: nothing comes back to what the task did before.
        start: *const fn () void,
        /// Call `function`, which is the program of `imports` from its `toProgram` on, and then the kernel's again
        /// (`toKernel`). False if it left with an exception, which is on its way until `throw`.
        call: *const fn (imports: *Imports, function: *const fn (*anyopaque) callconv(.c) void, arg: *anyopaque) bool,
        throw: *const fn () callconv(.c) noreturn,
    };

    /// What the entries of the kernel's function table for one handle are called with.
    pub const Entry = struct { cpu: *OnCpu, handle: u32 };

    /// It stays where it is from now on.
    pub fn init(self: *OnCpu, programs: *Programs, shared: Shared, hooks: Hooks) void {
        self.* = .{ .programs = programs, .shared = shared, .hooks = hooks };
        for (&self.entries, 0..) |*it, handle| it.* = .{ .cpu = self, .handle = @intCast(handle) };
    }

    /// `task` runs from now on, which may have been another CPU's.
    pub fn enterTask(self: *OnCpu, task: Task, stack_limit: usize) void {
        self.task = task;
        self.stack_limit = stack_limit;
        self.fork_missed = 0;
        var next = task.instances;
        while (next) |it| : (next = it.next) {
            if (it.imports.cpu == &self.shared) return;
            it.imports.cpu = &self.shared;
        }
    }

    /// The program whose code runs.
    pub fn current(self: *OnCpu) ?*Instance {
        return self.task.instances;
    }

    pub const InterruptState = enum { not_in_program, yes, retry, stuck_in_fork };

    /// Classify whether the handler of `interrupt_signal` may preempt the program, should retry,
    /// or must terminate a program that has held `fork_state != 0` past `max_fork_missed`.
    pub fn interruptState(self: *OnCpu, sp: usize) InterruptState {
        if (self.shared.in_program.load(.monotonic) == 0) {
            self.fork_missed = 0;
            return .not_in_program;
        }
        const cur = self.current() orelse return .not_in_program;
        if (cur.imports.in_kernel.load(.monotonic) != 0) {
            self.fork_missed = 0;
            self.missed.store(true, .monotonic);
            return .retry;
        }
        if (sp < self.stack_limit) {
            self.missed.store(true, .monotonic);
            return .retry;
        }
        if (cur.inForkState()) {
            self.fork_missed +|= 1;
            if (self.fork_missed >= max_fork_missed) {
                self.fork_missed = 0;
                self.missed.store(false, .monotonic);
                return .stuck_in_fork;
            }
            self.missed.store(true, .monotonic);
            return .retry;
        }
        self.fork_missed = 0;
        self.missed.store(false, .monotonic);
        return .yes;
    }

    /// Whether the handler of `interrupt_signal`, which has stopped the thread, may call the kernel as if the program
    /// had. `sp` is where its stack was.
    pub fn interruptible(self: *OnCpu, sp: usize) bool {
        return self.interruptState(sp) == .yes;
    }

    /// What the task that the CPU has does, for other threads.
    pub fn activity(self: *OnCpu) Activity {
        if (self.shared.in_program.load(.acquire) == 0) return .kernel;
        return if (self.missed.load(.monotonic)) .missed else .program;
    }

    /// Have the thread look at what waits for the CPU.
    pub fn interrupt(self: *OnCpu) void {
        _ = c.pthread_kill(self.thread, interrupt_signal);
    }

    /// Nobody else uses it, and it does nothing where it is not handled.
    pub const interrupt_signal: c.SIG = .URG;

    /// The program that the CPU runs, unless it is in the kernel, or in the host.
    pub fn running(self: *OnCpu) ?*Instance {
        return if (self.shared.in_program.load(.monotonic) != 0) self.current() else null;
    }

    /// The current task's instance, as the first.
    fn instance(self: *OnCpu, handle: u32) Error!*Instance {
        if (self.stack_limit == 0 or @frameAddress() < self.stack_limit) return error.BadHandle;
        const id = self.programs.handles[handle].id.load(.acquire);
        const instances = &self.task.instances;
        var known = instances.*;
        var count: usize = 0;
        while (known) |found| : (known = found.next) {
            if (found.id == id) {
                self.task.goOnIn(found);
                return found;
            }
            count += 1;
        }
        if (count >= max_instances_per_task) return error.OutOfMemory;
        const what = try self.programs.describe(handle);
        instances.* = try .create(.{
            .imports = .{
                .cpu = &self.shared,
                .memories = what.space.memories,
                .stack_limit = self.stack_limit,
            },
            .program = what.program,
            .space = what.space,
            .owner = self.programs,
            .id = what.id,
            .next = instances.*,
        });
        return instances.*.?;
    }
};

/// What the kernel's function table has for each handle, in the order of `struct wasm_program_exports` in the
/// kernel's asm/wasm.h.
pub const Functions = extern struct {
    entry: *const fn (*OnCpu.Entry, u64) callconv(.c) u64 = &entry,
    init_data: *const fn (*OnCpu.Entry) callconv(.c) void = &initData,
    call_clone: *const fn (*OnCpu.Entry, u64, u64) callconv(.c) u32 = &callClone,
    call_sighandler: *const fn (*OnCpu.Entry, u64, u32) callconv(.c) void = &callSighandler,
    call_sigaction: *const fn (*OnCpu.Entry, u64, u32, u64, u64) callconv(.c) void = &callSigaction,

    pub const count = @typeInfo(Functions).@"struct".field_names.len;
};

/// The task's instance, for the CPU to run its code. It may do so on another stack by then, or never come back.
fn enter(to: *OnCpu.Entry) *Instance {
    const instance = to.cpu.instance(to.handle) catch |err| to.cpu.hooks.fail(err);
    // The kernel may have been waiting for another program, one of whose signal handlers called exec(). It gets no
    // answer: nothing goes back to there.
    to.cpu.task.kernel_waits = 0;
    to.cpu.hooks.start();
    instance.imports.toProgram();
    return instance;
}

/// What the task started for has returned. Other CPUs may have run it since, so it does not return to the kernel here.
fn end(instance: *Instance, to: *OnCpu.Entry, code: u64) noreturn {
    instance.imports.toKernel();
    to.cpu.hooks.ended(instance.imports.cpu.kernel, code);
}

fn entry(to: *OnCpu.Entry, sp: u64) callconv(.c) u64 {
    const instance = enter(to);
    end(instance, to, instance.program.entry(instance.wasm(), sp));
}
fn callClone(to: *OnCpu.Entry, function: u64, arg: u64) callconv(.c) u32 {
    const instance = enter(to);
    end(instance, to, instance.program.call_clone(instance.wasm(), function, arg));
}

/// A call that the kernel waits for: `run` with the program and its instance.
fn callAndReturn(to: *OnCpu.Entry, args: anytype, comptime run: fn (*const Program, *anyopaque, @TypeOf(args)) void) void {
    const Call = struct {
        instance: *Instance,
        args: @TypeOf(args),

        fn do(context: *anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.instance.imports.toProgram();
            run(self.instance.program, self.instance.wasm(), self.args);
        }
    };
    const hooks = &to.cpu.hooks;
    // The task stays on this CPU until the end.
    const task = &to.cpu.task;
    const before = task.instances;
    var it: Call = .{ .instance = undefined, .args = args };
    it.instance = to.cpu.instance(to.handle) catch |err| hooks.fail(err);
    task.kernel_waits += 1;
    const returned = hooks.call(&it.instance.imports, &Call.do, &it);
    std.debug.assert(it.instance.imports.in_kernel.raw != 0);
    task.kernel_waits -= 1;
    if (before) |instance| task.goOnIn(instance);
    if (!returned) hooks.throw();
}

fn initData(to: *OnCpu.Entry) callconv(.c) void {
    callAndReturn(to, {}, struct {
        fn run(program: *const Program, wasm: *anyopaque, _: void) void {
            program.init_data(wasm);
        }
    }.run);
}
fn callSighandler(to: *OnCpu.Entry, function: u64, signal: u32) callconv(.c) void {
    callAndReturn(to, .{ function, signal }, struct {
        fn run(program: *const Program, wasm: *anyopaque, args: struct { u64, u32 }) void {
            program.call_sighandler(wasm, args[0], args[1]);
        }
    }.run);
}
fn callSigaction(to: *OnCpu.Entry, function: u64, signal: u32, info: u64, context: u64) callconv(.c) void {
    callAndReturn(to, .{ function, signal, info, context }, struct {
        fn run(program: *const Program, wasm: *anyopaque, args: struct { u64, u32, u64, u64 }) void {
            program.call_sigaction(wasm, args[0], args[1], args[2], args[3]);
        }
    }.run);
}

// ---- Tests ----

const testing = std.testing;

/// A program that keeps what it was called with.
const TestProgram = extern struct {
    imports: *Imports,
    calls: u64,
    sum: u64,
    fork_state: u32,
    units: u32,
    given: u32,

    var live: u32 = 0;

    fn of(raw: *anyopaque) *TestProgram {
        return @ptrCast(@alignCast(raw));
    }
    fn instantiate(raw: *anyopaque, imports: *Imports) callconv(.c) void {
        std.debug.assert(of(raw).calls == 0);
        of(raw).imports = imports;
        live += 1;
    }
    fn deinit(_: *anyopaque) callconv(.c) void {
        live -= 1;
    }
    fn start(_: *anyopaque, _: u64) callconv(.c) u64 {
        unreachable;
    }
    fn nothing(_: *anyopaque) callconv(.c) void {}
    fn cloned(_: *anyopaque, function: u64, arg: u64) callconv(.c) u32 {
        return @intCast(function * arg);
    }
    fn handled(raw: *anyopaque, function: u64, signal: u32) callconv(.c) void {
        const self = of(raw);
        std.debug.assert(self.imports.cpu.in_program.raw == 1 and self.imports.in_kernel.raw == 0);
        std.debug.assert(self.imports.stack_pointer == self.imports.cpu.stack_pointer.*);
        self.imports.stack_pointer += 16;
        self.given = self.units;
        self.units -= @min(self.units, 300);
        self.calls += 1;
        self.sum = function + signal;
    }
    fn acted(raw: *anyopaque, function: u64, signal: u32, info: u64, context: u64) callconv(.c) void {
        of(raw).sum = function + signal + info + context;
    }
    fn forkState(raw: *anyopaque) callconv(.c) *const u32 {
        return &of(raw).fork_state;
    }
    fn unitsOf(raw: *anyopaque) callconv(.c) *u32 {
        return &of(raw).units;
    }

    fn named(name: [*:0]const u8) Program {
        return .{
            .name = name,
            .instance_size = @sizeOf(TestProgram),
            .mem_size = 4096,
            .instantiate = &instantiate,
            .deinit = &deinit,
            .entry = &start,
            .init_data = &nothing,
            .call_clone = &cloned,
            .call_sighandler = &handled,
            .call_sigaction = &acted,
            .fork_state = &forkState,
            .units = &unitsOf,
        };
    }
};

const TestMachine = struct {
    table: [2]Program = .{ TestProgram.named("sh"), TestProgram.named("ls") },
    spaces: AddressSpaces = .{},
    programs: Programs,
    cpu: OnCpu,
    memory: u64 = 0,
    kernel: TestKernel = .{},

    /// The instances of two CPUs.
    const TestKernel = struct {
        stack_pointer: [2]u64 = .{ 1000, 2000 },
        thread_pointer: [2]u64 = .{ 1, 2 },
        fuel: [2]i64 = @splat(std.math.maxInt(i64)),
    };

    fn create() !*TestMachine {
        const self = try testing.allocator.create(TestMachine);
        self.* = .{ .programs = undefined, .cpu = undefined };
        self.programs = .init(&self.table, &self.spaces);
        self.initCpu(&self.cpu, 0);
        self.cpu.stack_limit = 77;
        return self;
    }
    fn initCpu(self: *TestMachine, cpu: *OnCpu, number: usize) void {
        cpu.init(&self.programs, .{
            .kernel = &self.kernel,
            .stack_pointer = &self.kernel.stack_pointer[number],
            .thread_pointer = &self.kernel.thread_pointer[number],
            .fuel = &self.kernel.fuel[number],
        }, .{ .fail = &failed, .ended = &ended, .start = &started, .call = &call, .throw = &throw });
    }
    fn destroy(self: *TestMachine) void {
        Instance.destroyAll(self.cpu.task.instances);
        self.programs.deinit();
        testing.allocator.destroy(self);
    }
    fn failed(err: Error) noreturn {
        std.debug.panic("{t}", .{err});
    }
    fn ended(_: *anyopaque, _: u64) noreturn {
        unreachable;
    }
    fn throw() callconv(.c) noreturn {
        unreachable;
    }
    fn started() void {}
    /// What the kernel does during the next call of a program.
    var meanwhile: ?*const fn () void = null;
    fn call(imports: *Imports, function: *const fn (*anyopaque) callconv(.c) void, arg: *anyopaque) bool {
        if (meanwhile) |what| {
            meanwhile = null;
            what();
        }
        function(arg);
        imports.toKernel();
        return true;
    }

    fn openFile(self: *TestMachine, name: []const u8) Error!u32 {
        var file: [128]u8 = undefined;
        const bytes = wire.writeProgramFile(&file, name, 4096) catch unreachable;
        const id = try self.programs.open(bytes.len);
        errdefer self.programs.close(id) catch unreachable;
        // In pieces, as the kernel reads it.
        try self.programs.write(id, 0, bytes[0..5]);
        try self.programs.write(id, 5, bytes[5..]);
        _ = try self.programs.identify(id);
        return id;
    }

    /// One that nothing is in, as no program here looks.
    fn space(self: *TestMachine) !u32 {
        return self.spaces.take(self, struct {
            fn make(machine: *TestMachine) address_spaces.Error!struct { usize, address_spaces.Memories } {
                return .{ 1 << 40, .{ .memory = &machine.memory } };
            }
        }.make);
    }
};

test "a file names a program, and handles are for one address space each" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const programs = &machine.programs;
    const sh = try machine.openFile("sh");
    const ls = try machine.openFile("ls");
    try testing.expect(sh != 0 and ls != 0 and sh != ls);
    try testing.expectEqual(&machine.table[0], try programs.identify(sh));
    try testing.expectEqual(&machine.table[1], try programs.identify(ls));
    try testing.expectError(error.NoSuchProgram, machine.openFile("cp"));

    const child = try programs.clone(sh);
    try testing.expectEqual(&machine.table[0], try programs.identify(child));
    try programs.attach(sh, try machine.space());
    try programs.attach(child, try machine.space());
    try testing.expectError(error.BadHandle, programs.attach(child, 1));
    try testing.expectError(error.BadHandle, programs.attach(ls, 3));

    // For another CPU.
    try programs.publish(ls, 1 << 40);
    try programs.close(ls);
    const imported = try programs.import(1 << 40);
    try testing.expectEqual(ls, imported);
    try testing.expectEqual(&machine.table[1], try programs.identify(imported));
    programs.unpublish(1 << 40);
    programs.unpublish(1 << 40);
    try testing.expectError(error.NoSuchProgram, programs.import(1 << 40));
}

test "what is wrong with a file or a handle is an error" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const programs = &machine.programs;
    try testing.expectError(error.BadFile, programs.open(max_file + 1));
    const id = try programs.open(20);
    try testing.expectError(error.BadFile, programs.write(id, 0, &@as([21]u8, @splat(0))));
    try testing.expectError(error.BadFile, programs.write(id, 20, "x"));
    try testing.expectError(error.BadFile, programs.write(id, std.math.maxInt(u64), "x"));
    try programs.write(id, 20, "");
    try testing.expectError(error.BadFile, programs.identify(id));
    // No program yet.
    try testing.expectError(error.BadHandle, programs.clone(id));
    try testing.expectError(error.BadHandle, programs.publish(id, 1));
    try testing.expectError(error.BadHandle, programs.attach(id, try machine.space()));
    try testing.expectError(error.BadHandle, machine.cpu.instance(id));
    try programs.close(id);
    for ([_]u32{ 0, id, id + 1, max_handles, std.math.maxInt(u32) }) |none| {
        try testing.expectError(error.BadHandle, programs.identify(none));
        try testing.expectError(error.BadHandle, programs.write(none, 0, ""));
        try testing.expectError(error.BadHandle, programs.close(none));
    }
}

test "there are only so many of each, which are used again" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const programs = &machine.programs;
    const first = try machine.openFile("sh");
    for (first + 1..max_handles) |_| _ = try programs.clone(first);
    try testing.expectError(error.OutOfMemory, programs.clone(first));
    const id = programs.handles[7].id.raw;
    try programs.close(7);
    try programs.close(9);
    try testing.expectEqual(9, try programs.clone(first));
    try testing.expectEqual(7, try programs.clone(first));
    try testing.expect(programs.handles[7].id.raw != id);
    try testing.expectError(error.OutOfMemory, programs.clone(first));

    // The same goes for the numbers of the kernel's.
    for (0..max_handles) |number| try programs.publish(first, number);
    try testing.expectError(error.OutOfMemory, programs.publish(first, max_handles));
    try programs.publish(first, 3);
    programs.unpublish(3);
    try programs.publish(first, max_handles);
}

test "the kernel waits for any program of the task, and that goes on with the one before" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const call = struct {
        var cpu: *OnCpu = undefined;
        var other: u32 = undefined;

        fn callOther() void {
            const before = cpu.current().?;
            std.debug.assert(cpu.task.kernel_waits == 1);
            (Functions{}).call_sigaction(&cpu.entries[other], 1, 2, 3, 4);
            std.debug.assert(cpu.task.kernel_waits == 1 and cpu.current().? == before);
        }
    };
    call.cpu = &machine.cpu;
    const sh = try machine.openFile("sh");
    call.other = try machine.openFile("ls");
    try machine.programs.attach(sh, try machine.space());
    try machine.programs.attach(call.other, try machine.space());
    TestMachine.meanwhile = &call.callOther;
    (Functions{}).call_sighandler(&machine.cpu.entries[sh], 100, 2);
    try testing.expectEqual(2, TestProgram.live);
    try testing.expectEqual(0, machine.cpu.task.kernel_waits);
    const current = machine.cpu.current().?;
    try testing.expectEqualStrings("sh", std.mem.span(current.program.name));
    try testing.expectEqual(10, TestProgram.of(current.next.?.wasm()).sum);
}

test "nobody waits for what a task did before it started a program" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const sh = try machine.openFile("sh");
    try machine.programs.attach(sh, try machine.space());
    // As in a handler of a signal.
    machine.cpu.task.kernel_waits = 2;
    const instance = enter(&machine.cpu.entries[sh]);
    try testing.expectEqual(instance, machine.cpu.current().?);
    try testing.expectEqual(0, machine.cpu.task.kernel_waits);
}

test "a task has its own instance of a program" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const programs = &machine.programs;
    const cpu = &machine.cpu;
    const sh = try machine.openFile("sh");
    try programs.attach(sh, try machine.space());
    const handle = (Functions{}).call_sighandler;

    handle(&cpu.entries[sh], 100, 2);
    handle(&cpu.entries[sh], 100, 3);
    const mine = cpu.current().?;
    try testing.expectEqual(1, TestProgram.live);
    const program = TestProgram.of(mine.wasm());
    try testing.expectEqual(2, program.calls);
    try testing.expectEqual(103, program.sum);
    // The kernel has the program's stack pointer, and the program its thread pointer.
    const imports = program.imports;
    try testing.expectEqual(1032, machine.kernel.stack_pointer[0]);
    try testing.expectEqual(1, imports.thread_pointer);
    try testing.expectEqual(@as(*anyopaque, &machine.memory), imports.memories.memory);
    try testing.expectEqual(@as(*anyopaque, &machine.kernel), imports.cpu.kernel);
    try testing.expectEqual(77, imports.stack_limit);

    // The kernel may only come between a program's own instructions, and needs some of the stack.
    try testing.expect(!cpu.interruptible(100));
    cpu.shared.in_program.raw = 1;
    // Not while it is on its way there.
    try testing.expect(!cpu.interruptible(77));
    imports.in_kernel.raw = 0;
    try testing.expect(cpu.interruptible(77));
    try testing.expect(!cpu.interruptible(76));
    program.fork_state = 1;
    try testing.expect(!cpu.interruptible(100));
    try testing.expectEqual(.missed, cpu.activity());
    program.fork_state = 0;
    try testing.expect(cpu.interruptible(100));
    try testing.expectEqual(.program, cpu.activity());

    try testing.expectEqual(mine, cpu.running().?);
    cpu.shared.in_program.raw = 0;
    try testing.expectEqual(null, cpu.running());
    try testing.expectEqual(.kernel, cpu.activity());

    // The task that waits for others runs no programs.
    cpu.stack_limit = 0;
    try testing.expectError(error.BadHandle, cpu.instance(sh));
    cpu.stack_limit = 77;

    // Another task, another instance.
    const task = cpu.task;
    cpu.task = .{};
    handle(&cpu.entries[sh], 100, 1);
    try testing.expectEqual(2, TestProgram.live);
    Instance.destroyAll(cpu.current());
    cpu.task = task;

    // A handle with the same number is not the same program. What the task ran before stays as long as the task.
    try programs.close(sh);
    const ls = try machine.openFile("ls");
    try testing.expectEqual(sh, ls);
    try programs.attach(ls, try machine.space());
    _ = try cpu.instance(ls);
    try testing.expectEqual(&machine.table[1], cpu.current().?.program);
    try testing.expectEqual(mine, cpu.current().?.next.?);
    try testing.expectEqual(2, TestProgram.live);

    // The first is the one that runs.
    const cp = try machine.programs.clone(ls);
    try programs.attach(cp, try machine.space());
    _ = try cpu.instance(cp);
    try testing.expectEqual(3, TestProgram.live);
    _ = try cpu.instance(ls);
    try testing.expectEqual(3, TestProgram.live);
    try testing.expectEqual(&machine.spaces.list[2], cpu.current().?.space);
    Instance.destroyAll(cpu.current());
    cpu.task = .{};
    try testing.expectEqual(0, TestProgram.live);
}

test "what a program does is taken from what is left to its CPU" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const sh = try machine.openFile("sh");
    try machine.programs.attach(sh, try machine.space());
    const fuel = &machine.kernel.fuel[0];
    for ([_]struct { fuel: i64, given: u32, left: i64 }{
        .{ .fuel = 1000, .given = 1000, .left = 700 },
        .{ .fuel = 100, .given = 100, .left = 0 },
        // Nothing is left: the program calls the kernel at once.
        .{ .fuel = 0, .given = 1, .left = -1 },
        .{ .fuel = -7, .given = 1, .left = -8 },
        .{ .fuel = 1 << 40, .given = 65536, .left = (1 << 40) - 300 },
    }) |case| {
        fuel.* = case.fuel;
        (Functions{}).call_sighandler(&machine.cpu.entries[sh], 100, 2);
        const program = TestProgram.of(machine.cpu.current().?.wasm());
        try testing.expectEqual(case.given, program.given);
        try testing.expectEqual(case.left, fuel.*);
    }
}

test "a task takes its programs to another CPU" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const sh = try machine.openFile("sh");
    try machine.programs.attach(sh, try machine.space());
    const other = try testing.allocator.create(OnCpu);
    defer testing.allocator.destroy(other);
    machine.initCpu(other, 1);
    const handle = (Functions{}).call_sighandler;

    handle(&machine.cpu.entries[sh], 100, 1);
    const task = machine.cpu.task;
    machine.cpu.enterTask(.{}, 0);
    other.enterTask(task, 77);
    handle(&other.entries[sh], 100, 1);
    try testing.expectEqual(1, TestProgram.live);
    const program = TestProgram.of(other.current().?.wasm());
    try testing.expectEqual(2, program.calls);
    try testing.expectEqual(&other.shared, program.imports.cpu);
    try testing.expectEqual(2016, machine.kernel.stack_pointer[1]);
    try testing.expectEqual(2, program.imports.thread_pointer);
    try testing.expectEqual(1016, machine.kernel.stack_pointer[0]);
    Instance.destroyAll(other.current());
}

test "instance count per task and stuck fork_state interrupts are bounded" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const programs = &machine.programs;
    const cpu = &machine.cpu;
    const sh = try machine.openFile("sh");
    try programs.attach(sh, try machine.space());

    // Holding fork_state != 0 past max_fork_missed transitions to stuck_in_fork.
    const inst = try cpu.instance(sh);
    const tp = TestProgram.of(inst.wasm());
    cpu.shared.in_program.raw = 1;
    inst.imports.in_kernel.raw = 0;
    tp.fork_state = 1;
    for (0..max_fork_missed - 1) |_| {
        try testing.expectEqual(OnCpu.InterruptState.retry, cpu.interruptState(100));
    }
    try testing.expectEqual(OnCpu.InterruptState.stuck_in_fork, cpu.interruptState(100));
    cpu.shared.in_program.raw = 0;
    inst.imports.in_kernel.raw = 1;

    // A single task cannot exceed max_instances_per_task instances.
    for (1..max_instances_per_task) |_| {
        const h = try programs.clone(sh);
        try programs.attach(h, try machine.space());
        _ = try cpu.instance(h);
    }
    const extra = try programs.clone(sh);
    try programs.attach(extra, try machine.space());
    try testing.expectError(error.OutOfMemory, cpu.instance(extra));
}
