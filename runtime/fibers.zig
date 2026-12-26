// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's tasks on one of its CPUs, each with a native stack of its own. The guest's scheduler
// says which of them runs next (wasm_switch_to), and a task stays on the CPU where it started.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

/// Below a stack are pages that nobody can touch, which stop a task that overflows it, and below
/// those is room for what has to run then: the frames above may still be needed.
pub const stack_size = 16 << 20;
/// More than a frame has where compilers do not touch each page of one (-fstack-clash-protection).
const guard_size = if (builtin.os.tag == .linux) 64 << 10 else 1 << 20;
const reserve_size = kernel_room;

/// Enough of a stack for whatever the guest's kernel does in one go.
pub const kernel_room = 256 << 10;

/// Stacks to keep for the next tasks. They keep the memory that was used of them, too.
const max_spare = 32;

pub const Error = error{ OutOfMemory, UnknownTask };

/// Where a task starts. It has to call `arrived` first, and never returns.
pub const Start = *const fn () callconv(.c) void;

/// The tasks of one CPU. `State` is what a task has besides its stack: `leave` keeps what is in the
/// CPU's hands while another task runs, `enter` puts it back, and `deinit` is for a task that ended.
pub fn Fibers(comptime State: type) type {
    return struct {
        const Self = @This();

        const Fiber = struct {
            task: u64,
            state: State = .{},
            context: Context = .{},
            /// The reserve, the guard and the stack. Null for the stack of the thread itself.
            memory: ?[]align(std.heap.page_size_min) u8 = null,
            next: ?*Fiber = null, // in its bucket, or among the spare ones

            fn stack(self: *const Fiber) ?[]u8 {
                return (self.memory orelse return null)[reserve_size + guard_size ..];
            }

            fn free(self: *Fiber) void {
                if (self.memory) |memory| _ = c.munmap(memory.ptr, memory.len);
                std.heap.c_allocator.destroy(self);
            }
        };

        current: ?*Fiber = null,
        /// The task that ran last, if it never runs again: its stack was still in use then.
        ended: ?*Fiber = null,
        buckets: [256]?*Fiber = @splat(null),
        spare: ?*Fiber = null,
        spare_count: usize = 0,
        /// The last switch.
        from: u64 = 0,
        to: u64 = 0,

        /// Run `next` in place of `prev`, the current task, until something switches back to that,
        /// and return the task that ran right before. `start` is for a task that starts now, or
        /// starts over, as in execve().
        pub fn switchTo(self: *Self, prev: u64, next: u64, start: ?Start, prev_ends: bool) Error!u64 {
            const from = self.current orelse blk: {
                // The thread itself becomes the first task.
                const first = try self.create(prev, .thread);
                self.insert(first);
                self.current = first;
                break :blk first;
            };
            if (from.task != prev) return error.UnknownTask;

            const to = if (start) |entry| blk: {
                const to = try self.create(next, .new);
                to.context = .init(entry, to.stack().?);
                // What had the address of this task before is gone.
                if (next != prev) self.drop(next);
                break :blk to;
            } else self.find(next) orelse return error.UnknownTask;
            if (prev_ends or (start != null and next == prev)) self.ended = self.take(prev);
            if (start != null) self.insert(to);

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
        }

        /// A task ended without running again.
        pub fn drop(self: *Self, task: u64) void {
            if (self.current) |current| if (current.task == task) return;
            if (self.take(task)) |fiber| self.discard(fiber);
        }

        /// All of them, from the stack of the thread.
        pub fn deinit(self: *Self) void {
            for (&self.buckets) |*bucket| while (bucket.*) |fiber| {
                bucket.* = fiber.next;
                fiber.state.deinit();
                fiber.free();
            };
            while (self.spare) |fiber| {
                self.spare = fiber.next;
                fiber.free();
            }
            self.* = .{};
        }

        /// The stack in use, unless that is the thread's.
        pub fn stack(self: *const Self) ?[]u8 {
            return (self.current orelse return null).stack();
        }

        /// Whether the current task overflowed its stack at `address`.
        pub fn overflows(self: *const Self, address: usize) bool {
            const guard = self.reserve() orelse return false;
            return address >= guard and address < guard + guard_size;
        }

        /// The end of the room for a task that overflowed its stack. The thread's own stack has none.
        pub fn reserve(self: *const Self) ?usize {
            const memory = (self.current orelse return null).memory orelse return null;
            return @intFromPtr(memory.ptr) + reserve_size;
        }

        fn create(self: *Self, task: u64, kind: enum { thread, new }) Error!*Fiber {
            if (kind == .new) if (self.spare) |fiber| {
                self.spare = fiber.next;
                self.spare_count -= 1;
                fiber.* = .{ .task = task, .memory = fiber.memory };
                return fiber;
            };
            const fiber = try std.heap.c_allocator.create(Fiber);
            errdefer std.heap.c_allocator.destroy(fiber);
            fiber.* = .{ .task = task };
            if (kind == .new) fiber.memory = try mapStack();
            return fiber;
        }

        fn discard(self: *Self, fiber: *Fiber) void {
            fiber.state.deinit();
            if (fiber.memory == null or self.spare_count == max_spare) return fiber.free();
            fiber.next = self.spare;
            self.spare = fiber;
            self.spare_count += 1;
        }

        fn bucketOf(self: *Self, task: u64) *?*Fiber {
            return &self.buckets[(task >> 8 ^ task >> 16) & 255];
        }

        fn insert(self: *Self, fiber: *Fiber) void {
            const bucket = self.bucketOf(fiber.task);
            fiber.next = bucket.*;
            bucket.* = fiber;
        }

        fn find(self: *Self, task: u64) ?*Fiber {
            var fiber = self.bucketOf(task).*;
            while (fiber) |f| : (fiber = f.next) if (f.task == task) return f;
            return null;
        }

        fn take(self: *Self, task: u64) ?*Fiber {
            var link = self.bucketOf(task);
            while (link.*) |f| : (link = &f.next) if (f.task == task) {
                link.* = f.next;
                return f;
            };
            return null;
        }
    };
}

fn mapStack() error{OutOfMemory}![]align(std.heap.page_size_min) u8 {
    const len = reserve_size + guard_size + stack_size;
    const memory = c.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    if (memory == c.MAP_FAILED) return error.OutOfMemory;
    const bytes: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(memory));
    if (c.mprotect(@ptrCast(@alignCast(bytes + reserve_size)), guard_size, .{}) != 0) {
        _ = c.munmap(bytes, len);
        return error.OutOfMemory;
    }
    return bytes[0..len];
}

/// What a call preserves, and where it returns to.
const Context = switch (builtin.cpu.arch) {
    .aarch64 => extern struct {
        x19_x28: [10]u64 = @splat(0),
        fp: u64 = 0,
        lr: u64 = 0,
        sp: u64 = 0,
        d8_d15: [8]u64 = @splat(0),

        fn init(entry: Start, stack: []u8) Context {
            return .{ .lr = @intFromPtr(entry), .sp = @intFromPtr(stack.ptr) + stack.len };
        }
    },
    .x86_64 => extern struct {
        rbx: u64 = 0,
        rbp: u64 = 0,
        r12_r15: [4]u64 = @splat(0),
        rsp: u64 = 0,
        rip: u64 = 0,

        fn init(entry: Start, stack: []u8) Context {
            // As after a call, from nowhere.
            std.mem.writeInt(u64, stack[stack.len - 8 ..][0..8], 0, .native);
            return .{ .rip = @intFromPtr(entry), .rsp = @intFromPtr(stack.ptr) + stack.len - 8 };
        }
    },
    else => @compileError("no context switch for this architecture"),
};

/// Keep the context of the caller in `from`, and go on with the one in `to`.
extern fn rekernel_fiber_swap(from: *Context, to: *const Context) callconv(.c) void;

comptime {
    @export(&swap, .{ .name = "rekernel_fiber_swap" });
}

fn swap() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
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
        .x86_64 => asm volatile (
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
    tasks.insert(fiber);
    tasks.current = fiber;
    defer tasks.deinit();
    const stack = tasks.stack().?;
    try testing.expectEqual(stack_size, stack.len);
    stack[0] = 1;
    const bottom = @intFromPtr(stack.ptr);
    try testing.expectEqual(bottom - guard_size, tasks.reserve());
    try testing.expect(!tasks.overflows(bottom));
    try testing.expect(tasks.overflows(bottom - 1));
    try testing.expect(tasks.overflows(bottom - guard_size));
    try testing.expect(!tasks.overflows(bottom - guard_size - 1));
}
