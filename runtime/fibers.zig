// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's tasks on one of its CPUs, each with a native stack of its own. The guest's scheduler
// says which of them runs next (wasm_switch_to).
//
// What the kernel has on a stack belongs to the CPU whose instance of the kernel it is, so a task stays
// on the CPU where it started. But what a program has below that belongs to the task, and the kernel's
// part can start over: `leaveProgram` is where a task can go on on another CPU, which is another thread.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

/// What a stack takes of addresses, which start at a multiple of it: an address on a stack says where the stack is.
/// Thread-local variables cannot say that to code that goes on in another thread, which may be at any instruction.
pub const span_log2 = 24;
const span = 1 << span_log2;

/// The last bytes of a stack are what wasm2c's runtime knows of its exceptions (WASM_RT_STACK_STATE_SIZE).
const runtime_size = 512;

/// Below a stack are pages that nobody can touch, which stop a task that overflows it, below
/// those is room for what has to run then (the frames above may still be needed), and below that
/// is a second guard so an overflow inside the reserve ends the machine instead of corrupting
/// adjacent mappings.
const reserve_size = kernel_room;
/// More than a frame has where compilers do not touch each page of one (-fstack-clash-protection).
const guard_size = if (builtin.os.tag == .linux) 64 << 10 else 1 << 20;
pub const stack_size = span - reserve_size - 2 * guard_size;

/// Enough of a stack for whatever the guest's kernel does in one go.
pub const kernel_room = 256 << 10;

/// Stacks to keep for the next tasks. They keep the memory that was used of them, too.
const max_spare = 32;

/// Maximum live tasks per machine to prevent unbounded host stack/VMA growth.
pub const max_tasks: usize = 1024;

pub const Error = error{ OutOfMemory, UnknownTask };

pub const Stack = struct {
    /// Of the bottom guard, which the reserve, the main guard, and the stack follow.
    base: usize,

    /// The one that `address` is on. Only for those that `map` made, as are all that a CPU runs on.
    pub fn at(address: usize) Stack {
        return .{ .base = std.mem.alignBackward(usize, address, span) };
    }

    pub fn map() error{OutOfMemory}!Stack {
        const any = std.heap.page_size_min;
        const memory = c.mmap(null, 2 * span, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
        if (memory == c.MAP_FAILED) return error.OutOfMemory;
        const start = @intFromPtr(memory);
        const self: Stack = .{ .base = std.mem.alignForward(usize, start, span) };
        const end = self.base + span;
        if (self.base != start) _ = c.munmap(@ptrFromInt(start), self.base - start);
        if (end != start + 2 * span) _ = c.munmap(@as(*align(any) anyopaque, @ptrFromInt(end)), start + 2 * span - end);
        errdefer self.unmap();
        if (c.mprotect(@ptrFromInt(self.base), guard_size, .{}) != 0) return error.OutOfMemory;
        if (c.mprotect(@ptrFromInt(self.guard()), guard_size, .{}) != 0) return error.OutOfMemory;
        return self;
    }

    pub fn unmap(self: Stack) void {
        _ = c.munmap(@ptrFromInt(self.base), span);
    }

    /// The lowest address of the reserve used while handling a stack overflow.
    pub fn reserve(self: Stack) usize {
        return self.base + guard_size;
    }

    /// The lowest address that a task may touch.
    pub fn bottom(self: Stack) usize {
        return self.guard() + guard_size;
    }

    /// Where a task starts, at the highest.
    pub fn top(self: Stack) usize {
        return self.base + span - runtime_size;
    }

    /// Of the pages that nobody can touch, and the end of the room for a task that did.
    pub fn guard(self: Stack) usize {
        return self.reserve() + reserve_size;
    }

    /// Whether code that touched `address` overflowed the main stack.
    pub fn overflowsAt(self: Stack, address: usize) bool {
        return address >= self.guard() and address < self.bottom();
    }

    /// Whether code that touched `address` overflowed the overflow reserve into the bottom guard.
    pub fn reserveOverflowsAt(self: Stack, address: usize) bool {
        return address >= self.base and address < self.reserve();
    }

    /// Whether `sp` is already running inside the overflow reserve.
    pub fn inReserve(self: Stack, sp: usize) bool {
        return sp >= self.reserve() and sp <= self.guard();
    }

    fn reset(self: Stack) void {
        @memset(@as([*]u8, @ptrFromInt(self.top()))[0..runtime_size], 0);
    }
};

/// Where a task starts. It has to call `arrived` first, and never returns.
pub const Start = *const fn () callconv(.c) void;

/// The tasks of one CPU. `State` is what a task has besides its stack: `leave` keeps what is in the
/// CPU's hands while another task runs, `enter` puts it back, and `deinit` is for a task that ended.
pub fn Fibers(comptime State: type) type {
    return struct {
        const Self = @This();

        const Fiber = struct {
            task: u64,
            /// The one that ran it last. Only that has any use for what the kernel has on the stack.
            cpu: *Self,
            state: State = .{},
            context: Context = .{},
            /// Where its program goes on, while nothing that the kernel has on the stack above that is needed again.
            program: ?Context = null,
            /// Null for the stack of the thread itself.
            stack: ?Stack = null,
            next: ?*Fiber = null, // in its table, or among the spare ones

            fn free(self: *Fiber) void {
                if (self.stack) |own| own.unmap();
                std.heap.c_allocator.destroy(self);
            }
        };

        const Table = struct {
            buckets: [256]?*Fiber = @splat(null),

            fn bucketOf(self: *Table, task: u64) *?*Fiber {
                return &self.buckets[(task >> 8 ^ task >> 16) & 255];
            }

            fn insert(self: *Table, fiber: *Fiber) void {
                const bucket = self.bucketOf(fiber.task);
                fiber.next = bucket.*;
                bucket.* = fiber;
            }

            fn find(self: *Table, task: u64) ?*Fiber {
                var fiber = self.bucketOf(task).*;
                while (fiber) |f| : (fiber = f.next) if (f.task == task) return f;
                return null;
            }

            fn take(self: *Table, task: u64) ?*Fiber {
                var link = self.bucketOf(task);
                while (link.*) |f| : (link = &f.next) if (f.task == task) {
                    link.* = f.next;
                    return f;
                };
                return null;
            }
        };

        /// The tasks that wait where any CPU can go on with them, for all CPUs of a machine.
        pub const Movable = struct {
            lock: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
            tasks: Table = .{},

            fn insert(self: *Movable, fiber: *Fiber) void {
                _ = c.pthread_mutex_lock(&self.lock);
                defer _ = c.pthread_mutex_unlock(&self.lock);
                self.tasks.insert(fiber);
            }

            fn take(self: *Movable, task: u64) ?*Fiber {
                _ = c.pthread_mutex_lock(&self.lock);
                defer _ = c.pthread_mutex_unlock(&self.lock);
                return self.tasks.take(task);
            }
        };

        current: ?*Fiber = null,
        /// The task that ran last, if it never runs again: its stack was still in use then.
        ended: ?*Fiber = null,
        /// The same for one that any CPU can go on with now.
        left: ?*Fiber = null,
        tasks: Table = .{},
        /// Null if tasks cannot change CPUs.
        movable: ?*Movable = null,
        /// Shared live task count across CPUs when set; falls back to `local_live_tasks`.
        live_tasks: ?*std.atomic.Value(usize) = null,
        local_live_tasks: std.atomic.Value(usize) = .init(0),
        max_live_tasks: usize = max_tasks,
        spare: ?*Fiber = null,
        spare_count: usize = 0,
        /// The last switch.
        from: u64 = 0,
        to: u64 = 0,

        /// Run `next` in place of `prev`, the current task, until something switches back to that,
        /// and return the task that ran right before. `start` is for a task that starts now, or
        /// starts over, as in execve(). For one that waits in its program, the kernel's part starts over.
        /// `prev_ends`: it never runs again.
        pub fn switchTo(self: *Self, prev: u64, next: u64, start: ?Start, prev_ends: bool) Error!u64 {
            const from = self.current orelse blk: {
                // The thread itself becomes the first task.
                const first = try self.create(prev, .thread);
                self.tasks.insert(first);
                self.current = first;
                break :blk first;
            };
            if (from.task != prev) return error.UnknownTask;
            if (next == prev and start == null) {
                // It can neither end nor wait for another CPU, as it goes on here.
                return if (prev_ends) error.UnknownTask else prev;
            }

            const to = if (start) |entry| blk: {
                // What had the address of this task here before is gone.
                if (next != prev) self.drop(next);
                if (self.takeMovable(next)) |to| {
                    to.context = .init(entry, to.program.?.stackPointer());
                    break :blk to;
                }
                const to = try self.create(next, .new);
                to.context = .init(entry, to.stack.?.top());
                break :blk to;
            } else self.tasks.find(next) orelse blk: {
                const to = self.takeMovable(next) orelse return error.UnknownTask;
                // What the kernel has on this stack is another CPU's.
                if (to.cpu != self) return error.UnknownTask;
                self.tasks.insert(to);
                break :blk to;
            };
            if (prev_ends or (start != null and next == prev)) {
                self.ended = self.tasks.take(prev);
            } else if (from.program != null and self.movable != null) {
                self.left = self.tasks.take(prev);
            }
            if (start != null) {
                to.cpu = self;
                self.tasks.insert(to);
            }

            from.state.leave();
            self.from = prev;
            self.to = next;
            self.current = to;
            rekernel_fiber_swap(&from.context, &to.context);
            self.arrived();
            return self.from;
        }

        /// The current task runs again, or for the first time.
        pub fn arrived(self: *Self) void {
            self.current.?.state.enter();
            if (self.ended) |fiber| self.discard(fiber);
            self.ended = null;
            if (self.left) |fiber| self.movable.?.insert(fiber);
            self.left = null;
        }

        /// The current task is in its program, with nothing of the kernel below, and calls `part`, which never returns.
        /// This returns once something calls `enterProgram` for the task: on any CPU, so in any thread. The task has a stack
        /// of its own.
        pub fn leaveProgram(self: *Self, part: Start) void {
            const fiber = self.current.?;
            // A task that could still go on where it was in its program before would be in two places. This looks in the
            // images that fuzzers run (test/fuzz), and is nothing in others.
            if (std.debug.runtime_safety and fiber.program != null) @panic("a task leaves its program, which it has left");
            fiber.program = @as(Context, .{});
            rekernel_fiber_call(&fiber.program.?, part);
        }

        /// Go on where the current task called `leaveProgram`, and forget what is above that in the stack.
        pub fn enterProgram(self: *Self) error{NotInProgram}!noreturn {
            const fiber = self.current orelse return error.NotInProgram;
            const program = fiber.program orelse return error.NotInProgram;
            fiber.program = null;
            var gone: Context = undefined;
            rekernel_fiber_swap(&gone, &program);
            unreachable;
        }

        /// Forget where the current task left its program, until `giveProgram`.
        pub fn takeProgram(self: *Self) ?Context {
            const fiber = self.current.?;
            defer fiber.program = null;
            return fiber.program;
        }
        pub fn giveProgram(self: *Self, program: ?Context) void {
            self.current.?.program = program;
        }

        /// A task ended without running again.
        pub fn drop(self: *Self, task: u64) void {
            if (self.current) |current| if (current.task == task) return;
            if (self.tasks.take(task)) |fiber| self.discard(fiber);
        }

        /// All of them, from the stack of the thread.
        pub fn deinit(self: *Self) void {
            for (&self.tasks.buckets) |*bucket| while (bucket.*) |fiber| {
                bucket.* = fiber.next;
                self.releaseTask();
                fiber.state.deinit();
                fiber.free();
            };
            while (self.spare) |fiber| {
                self.spare = fiber.next;
                fiber.free();
            }
            self.* = .{ .movable = self.movable, .live_tasks = self.live_tasks, .max_live_tasks = self.max_live_tasks };
        }

        /// The stack in use, unless that is the thread's.
        pub fn stack(self: *const Self) ?Stack {
            return (self.current orelse return null).stack;
        }

        fn takeMovable(self: *Self, task: u64) ?*Fiber {
            return (self.movable orelse return null).take(task);
        }

        fn taskCount(self: *Self) *std.atomic.Value(usize) {
            return self.live_tasks orelse &self.local_live_tasks;
        }

        fn reserveTask(self: *Self) Error!void {
            const counter = self.taskCount();
            var cur = counter.load(.monotonic);
            while (true) {
                if (cur >= self.max_live_tasks) return error.OutOfMemory;
                cur = counter.cmpxchgWeak(cur, cur + 1, .acq_rel, .monotonic) orelse return;
            }
        }

        fn releaseTask(self: *Self) void {
            _ = self.taskCount().fetchSub(1, .acq_rel);
        }

        fn create(self: *Self, task: u64, kind: enum { thread, new }) Error!*Fiber {
            try self.reserveTask();
            errdefer self.releaseTask();
            if (kind == .new) if (self.spare) |fiber| {
                self.spare = fiber.next;
                self.spare_count -= 1;
                fiber.* = .{ .task = task, .cpu = self, .stack = fiber.stack };
                fiber.stack.?.reset();
                return fiber;
            };
            const fiber = try std.heap.c_allocator.create(Fiber);
            errdefer std.heap.c_allocator.destroy(fiber);
            fiber.* = .{ .task = task, .cpu = self, .stack = if (kind == .new) try .map() else null };
            return fiber;
        }

        fn discard(self: *Self, fiber: *Fiber) void {
            self.releaseTask();
            fiber.state.deinit();
            if (fiber.stack == null or self.spare_count == max_spare) return fiber.free();
            fiber.next = self.spare;
            self.spare = fiber;
            self.spare_count += 1;
        }
    };
}

/// What a call preserves, and where it returns to.
const Context = switch (builtin.cpu.arch) {
    .aarch64 => extern struct {
        x19_x28: [10]u64 = @splat(0),
        fp: u64 = 0,
        lr: u64 = 0,
        sp: u64 = 0,
        d8_d15: [8]u64 = @splat(0),

        /// `entry` starts below `top`.
        fn init(entry: Start, top: usize) Context {
            return .{ .lr = @intFromPtr(entry), .sp = std.mem.alignBackward(usize, top, 16) };
        }
        fn stackPointer(self: *const Context) usize {
            return self.sp;
        }
    },
    .x86_64 => extern struct {
        rbx: u64 = 0,
        rbp: u64 = 0,
        r12_r15: [4]u64 = @splat(0),
        rsp: u64 = 0,
        rip: u64 = 0,

        /// `entry` starts below `top`.
        fn init(entry: Start, top: usize) Context {
            // As after a call, from nowhere.
            const sp = std.mem.alignBackward(usize, top, 16) - 8;
            @as(*u64, @ptrFromInt(sp)).* = 0;
            return .{ .rip = @intFromPtr(entry), .rsp = sp };
        }
        fn stackPointer(self: *const Context) usize {
            return self.rsp;
        }
    },
    else => @compileError("no context switch for this architecture"),
};

/// Where a thread can go back to from any of its stacks.
pub const Base = struct {
    context: Context = .{},

    /// Call `function`, which does not return, but goes back here.
    pub fn call(self: *Base, function: Start) void {
        rekernel_fiber_call(&self.context, function);
    }

    /// Return from `call`. Nothing of what the thread has on its stacks since then is needed again.
    pub fn goBack(self: *const Base) noreturn {
        var gone: Context = undefined;
        rekernel_fiber_swap(&gone, &self.context);
        unreachable;
    }
};

/// Keep the context of the caller in `from`, and go on with the one in `to`.
extern fn rekernel_fiber_swap(from: *Context, to: *const Context) callconv(.c) void;
/// Keep the context of the caller in `from`, and call `function`, which never returns.
extern fn rekernel_fiber_call(from: *Context, function: Start) callconv(.c) void;

comptime {
    @export(&swap, .{ .name = "rekernel_fiber_swap" });
    @export(&call, .{ .name = "rekernel_fiber_call" });
}

const keep = switch (builtin.cpu.arch) {
    .aarch64 =>
    \\stp x19, x20, [x0, #0]
    \\stp x21, x22, [x0, #16]
    \\stp x23, x24, [x0, #32]
    \\stp x25, x26, [x0, #48]
    \\stp x27, x28, [x0, #64]
    \\stp x29, x30, [x0, #80]
    \\mov x9, sp
    \\str x9, [x0, #96]
    \\stp d8,  d9,  [x0, #104]
    \\stp d10, d11, [x0, #120]
    \\stp d12, d13, [x0, #136]
    \\stp d14, d15, [x0, #152]
    \\
    ,
    .x86_64 =>
    \\movq %%rbx,  0(%%rdi)
    \\movq %%rbp,  8(%%rdi)
    \\movq %%r12, 16(%%rdi)
    \\movq %%r13, 24(%%rdi)
    \\movq %%r14, 32(%%rdi)
    \\movq %%r15, 40(%%rdi)
    \\leaq 8(%%rsp), %%rax
    \\movq %%rax, 48(%%rdi)
    \\movq (%%rsp), %%rax
    \\movq %%rax, 56(%%rdi)
    \\
    ,
    else => unreachable,
};

fn swap() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (keep ++
                \\ldp x19, x20, [x1, #0]
                \\ldp x21, x22, [x1, #16]
                \\ldp x23, x24, [x1, #32]
                \\ldp x25, x26, [x1, #48]
                \\ldp x27, x28, [x1, #64]
                \\ldp x29, x30, [x1, #80]
                \\ldr x9, [x1, #96]
                \\mov sp, x9
                \\ldp d8,  d9,  [x1, #104]
                \\ldp d10, d11, [x1, #120]
                \\ldp d12, d13, [x1, #136]
                \\ldp d14, d15, [x1, #152]
                \\ret
        ),
        .x86_64 => asm volatile (keep ++
                \\movq  0(%%rsi), %%rbx
                \\movq  8(%%rsi), %%rbp
                \\movq 16(%%rsi), %%r12
                \\movq 24(%%rsi), %%r13
                \\movq 32(%%rsi), %%r14
                \\movq 40(%%rsi), %%r15
                \\movq 48(%%rsi), %%rsp
                \\jmpq *56(%%rsi)
        ),
        else => comptime unreachable,
    }
}

/// The function has the stack pointer of this one, below which nothing is in use.
fn call() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (keep ++
                \\br x1
        ),
        .x86_64 => asm volatile (keep ++
                \\jmpq *%%rsi
        ),
        else => comptime unreachable,
    }
}

// ---- Tests ----

const testing = std.testing;

const TestState = struct {
    value: u32 = 0,

    var in_use: u32 = 0;
    var ended: u32 = 0;

    fn leave(self: *TestState) void {
        self.value = in_use;
    }
    fn enter(self: *TestState) void {
        in_use = self.value;
    }
    fn deinit(_: *TestState) void {
        ended += 1;
    }
};

const TestCpu = struct {
    var tasks: Fibers(TestState) = .{};
    var log: [64]u64 = undefined;
    var len: usize = 0;

    fn note(what: u64) void {
        log[len] = what;
        len += 1;
    }

    /// Goes back and forth with whoever switched here first, `task` / 100 times, and ends.
    fn run() callconv(.c) void {
        tasks.arrived();
        const me = tasks.to;
        for (0..me / 100) |i| {
            TestState.in_use = @intCast(me + i);
            note(me + i);
            _ = tasks.switchTo(me, 1, null, false) catch unreachable;
            std.debug.assert(TestState.in_use == me + i);
        }
        _ = tasks.switchTo(me, 1, null, true) catch unreachable;
        unreachable;
    }

    /// Starts over, as another program does.
    fn restart() callconv(.c) void {
        tasks.arrived();
        note(tasks.to + 50);
        _ = tasks.switchTo(tasks.to, tasks.to, &run, false) catch unreachable;
        unreachable;
    }

    fn reset() void {
        tasks.deinit();
        len = 0;
        TestState.in_use = 0;
        TestState.ended = 0;
    }
};

test "tasks take turns, with the state that they had" {
    const cpu = TestCpu;
    defer cpu.reset();
    TestState.in_use = 7;
    try testing.expectEqual(200, try cpu.tasks.switchTo(1, 200, &cpu.run, false));
    try testing.expectEqual(300, try cpu.tasks.switchTo(1, 300, &cpu.run, false));
    try testing.expectEqual(200, try cpu.tasks.switchTo(1, 200, null, false));
    try testing.expectEqual(7, TestState.in_use);
    try testing.expectEqualSlices(u64, &.{ 200, 300, 201 }, cpu.log[0..cpu.len]);

    // The end of one, which cannot run again.
    try testing.expectEqual(200, try cpu.tasks.switchTo(1, 200, null, false));
    try testing.expectEqual(1, TestState.ended);
    try testing.expectError(error.UnknownTask, cpu.tasks.switchTo(1, 200, null, false));
    try testing.expectEqual(1, cpu.tasks.spare_count);

    // And of one that waits.
    cpu.tasks.drop(300);
    try testing.expectEqual(2, TestState.ended);
    try testing.expectError(error.UnknownTask, cpu.tasks.switchTo(1, 300, null, false));
}

test "a task starts over on another stack" {
    const cpu = TestCpu;
    defer cpu.reset();
    try testing.expectEqual(100, try cpu.tasks.switchTo(1, 100, &cpu.restart, false));
    try testing.expectEqualSlices(u64, &.{ 150, 100 }, cpu.log[0..cpu.len]);
    try testing.expectEqual(1, TestState.ended);
    // A new task at the address of one that is gone.
    try testing.expectEqual(100, try cpu.tasks.switchTo(1, 100, &cpu.run, false));
    try testing.expectEqual(2, TestState.ended);
}

test "the stacks of many tasks are not kept" {
    const cpu = TestCpu;
    defer cpu.reset();
    for (1..2 * max_spare + 1) |i| _ = try cpu.tasks.switchTo(1, i << 8 | 99, &cpu.run, false);
    for (1..2 * max_spare + 1) |i| cpu.tasks.drop(i << 8 | 99);
    try testing.expectEqual(2 * max_spare, TestState.ended);
    try testing.expectEqual(max_spare, cpu.tasks.spare_count);
}

test "an address below the stack is an overflow" {
    var tasks: Fibers(TestState) = .{};
    const fiber = try tasks.create(1, .new);
    tasks.tasks.insert(fiber);
    tasks.current = fiber;
    defer tasks.deinit();
    const stack = tasks.stack().?;
    try testing.expectEqual(stack_size, stack.top() + runtime_size - stack.bottom());
    @as(*volatile u8, @ptrFromInt(stack.bottom())).* = 1;
    try testing.expectEqual(stack, Stack.at(stack.bottom()));
    try testing.expectEqual(stack, Stack.at(stack.top()));
    try testing.expect(!stack.overflowsAt(stack.bottom()));
    try testing.expect(stack.overflowsAt(stack.bottom() - 1));
    try testing.expect(stack.overflowsAt(stack.guard()));
    try testing.expect(!stack.overflowsAt(stack.guard() - 1));
}

test "a thread is back where it was, whatever it did since then" {
    const cpu = TestCpu;
    const Thread = struct {
        var base: Base = .{};
        var done: u32 = 0;

        fn run() callconv(.c) void {
            done += 1;
            _ = cpu.tasks.switchTo(1, 100, &task, false) catch unreachable;
            unreachable;
        }
        fn task() callconv(.c) void {
            cpu.tasks.arrived();
            done += 1;
            base.goBack();
        }
    };
    Thread.base.call(&Thread.run);
    try testing.expectEqual(2, Thread.done);
    cpu.reset();
}

/// Two CPUs, which hand a task to each other.
const TestMachine = struct {
    const Tasks = Fibers(TestState);
    const task = 500;
    const rounds = 1000;

    var movable: Tasks.Movable = .{};
    var cpus: [2]Tasks = .{ .{ .movable = &movable }, .{ .movable = &movable } };
    threadlocal var this: *Tasks = undefined;
    /// The turn of cpus[turn % 2].
    var turn: std.atomic.Value(u32) = .init(0);
    var visits: [2]u32 = .{ 0, 0 };
    var ended: bool = false;

    /// Not inlined, as code that goes on in another thread cannot keep the address of a thread-local variable.
    noinline fn current() *Tasks {
        return this;
    }

    fn start() callconv(.c) void {
        current().arrived();
        var sum: u32 = 0;
        for (0..rounds) |i| {
            const before = current();
            before.leaveProgram(&kernelPart);
            std.debug.assert(current() != before);
            visits[if (current() == &cpus[0]) 0 else 1] += 1;
            sum += @intCast(i);
        }
        std.debug.assert(sum == rounds * (rounds - 1) / 2);
        ended = true;
        _ = current().switchTo(task, 1, null, true) catch unreachable;
        unreachable;
    }

    /// Lets the other CPU go on. Nothing of this is needed again.
    fn kernelPart() callconv(.c) void {
        _ = current().switchTo(task, 1, null, false) catch unreachable;
        unreachable;
    }

    /// What the kernel does with a task from another CPU.
    fn goOn() callconv(.c) void {
        current().arrived();
        current().enterProgram() catch unreachable;
    }

    fn run(number: u32) void {
        this = &cpus[number];
        // Of this thread itself, on each CPU.
        while (true) {
            const now = turn.load(.acquire);
            if (now % 2 != number) {
                std.atomic.spinLoopHint();
                continue;
            }
            if (!ended) _ = this.switchTo(1, task, if (now == 0) &start else &goOn, false) catch unreachable;
            _ = turn.fetchAdd(1, .release);
            if (ended) return;
        }
    }
};

test "a program goes on on another CPU" {
    const other = try std.Thread.spawn(.{}, TestMachine.run, .{1});
    TestMachine.run(0);
    other.join();
    try testing.expectEqualSlices(u32, &.{ TestMachine.rounds / 2, TestMachine.rounds / 2 }, &TestMachine.visits);
    for (&TestMachine.cpus) |*cpu| cpu.deinit();
}

test "only the CPU that has the kernel's part of a task goes on with that" {
    const Tasks = Fibers(TestState);
    var movable: Tasks.Movable = .{};
    var cpus: [2]Tasks = .{ .{ .movable = &movable }, .{ .movable = &movable } };
    defer for (&cpus) |*cpu| cpu.deinit();
    const fiber = try cpus[0].create(5, .new);
    fiber.program = @as(Context, .{});
    movable.insert(fiber);
    try testing.expectError(error.UnknownTask, cpus[1].switchTo(1, 5, null, false));
    fiber.free();
}

test "a task that switches to itself goes on" {
    const cpu = TestCpu;
    defer cpu.reset();
    try testing.expectEqual(1, try cpu.tasks.switchTo(1, 1, null, false));
    // Its stack would be gone.
    try testing.expectError(error.UnknownTask, cpu.tasks.switchTo(1, 1, null, true));
    try testing.expectEqual(100, try cpu.tasks.switchTo(1, 100, &cpu.run, false));
}

/// One CPU, whose task looks for itself among those that others could go on with.
const TestPrograms = struct {
    var movable: Fibers(TestState).Movable = .{};
    var tasks: Fibers(TestState) = .{ .movable = &movable };
    var goes_on: bool = false;

    fn start() callconv(.c) void {
        tasks.arrived();
        tasks.leaveProgram(&kernelPart);
        goes_on = true;
        _ = tasks.switchTo(2, 1, null, true) catch unreachable;
        unreachable;
    }
    fn kernelPart() callconv(.c) void {
        std.debug.assert(2 == tasks.switchTo(2, 2, null, false) catch unreachable);
        std.debug.assert(movable.take(2) == null);
        tasks.enterProgram() catch unreachable;
    }
};

test "no other CPU goes on with a task that runs" {
    const cpu = TestPrograms;
    defer cpu.tasks.deinit();
    try testing.expectError(error.NotInProgram, cpu.tasks.enterProgram());
    _ = try cpu.tasks.switchTo(1, 2, &cpu.start, false);
    try testing.expect(cpu.goes_on);
    try testing.expectError(error.NotInProgram, cpu.tasks.enterProgram());
}

test "stack has a guard below the reserve and live task count is bounded" {
    const stack = try Stack.map();
    defer stack.unmap();
    try testing.expect(stack.base < stack.reserve());
    try testing.expect(stack.reserve() < stack.guard());
    try testing.expect(stack.guard() < stack.bottom());
    try testing.expect(stack.bottom() < stack.top());
    try testing.expect(stack.reserveOverflowsAt(stack.base));
    try testing.expect(stack.reserveOverflowsAt(stack.reserve() - 1));
    try testing.expect(!stack.reserveOverflowsAt(stack.reserve()));
    try testing.expect(stack.inReserve(stack.reserve()));
    try testing.expect(stack.inReserve(stack.guard()));
    try testing.expect(!stack.inReserve(stack.bottom()));
    try testing.expect(stack.overflowsAt(stack.guard()));
    try testing.expect(!stack.overflowsAt(stack.bottom()));

    const Tasks = Fibers(TestState);
    var tasks: Tasks = .{ .max_live_tasks = 2 };
    defer tasks.deinit();
    const f1 = try tasks.create(1, .thread);
    tasks.tasks.insert(f1);
    const f2 = try tasks.create(2, .new);
    tasks.tasks.insert(f2);
    try testing.expectError(error.OutOfMemory, tasks.create(3, .new));
    tasks.drop(2);
    const f3 = try tasks.create(3, .new);
    tasks.tasks.insert(f3);
}
