// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The sandbox of the host's process, which it enters before the guest runs, with all of its threads and for good:
// from then on it can use the descriptors and the memory that it has, and little else of the system. Whoever breaks
// out of the guest is still in here. macOS has profiles for that (Seatbelt), Linux filters of system calls (seccomp).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const c = std.c;

pub const Options = struct {
    /// The host makes other processes of itself, for the guest's CPUs, and signals them.
    processes: bool,
};

pub const Error = error{
    /// errno has the reason.
    Refused,
    /// There is none for this system.
    Unsupported,
};

pub fn enter(options: Options) Error!void {
    if (builtin.os.tag == .macos) return seatbelt.enter(options);
    if (builtin.os.tag == .linux) switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => return seccomp.enter(options),
        else => {},
    };
    return error.Unsupported;
}

const seatbelt = struct {
    extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, message: *?[*:0]u8) c_int;
    extern "c" fn sandbox_free_error(message: [*:0]u8) void;

    const always = "(version 1)\n(deny default)\n(allow process-info* (target self))\n(allow sysctl-read)\n";
    const processes = "(allow process-fork)\n(allow signal (target same-sandbox))\n";

    fn enter(options: Options) Error!void {
        var message: ?[*:0]u8 = null;
        if (sandbox_init(if (options.processes) always ++ processes else always, 0, &message) == 0) return;
        if (message) |text| {
            _ = c.write(2, text, std.mem.len(text));
            _ = c.write(2, "\n", 1);
            sandbox_free_error(text);
        }
        c._errno().* = @backingInt(c.E.PERM);
        return error.Refused;
    }
};

const seccomp = struct {
    const SECCOMP = linux.SECCOMP;

    /// AUDIT_ARCH_*, which says whose numbers the system calls have.
    const Arch = enum(u32) {
        x86_64 = 0xc000_003e,
        aarch64 = 0xc000_00b7,
        _,
    };

    fn enter(options: Options) Error!void {
        const filter: Filter = .init(linux.SYS, @field(Arch, @tagName(builtin.cpu.arch)), options, @intCast(c.getpid()));
        const program: extern struct { len: u16, code: [*]const Instruction } = .{
            .len = @intCast(filter.len),
            .code = &filter.code,
        };
        if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) return refused(.PERM);
        // Also for the threads that there are already, whose memory is this one's. It is one that
        // cannot follow, if this returns a number.
        const result = linux.seccomp(SECCOMP.SET_MODE_FILTER, SECCOMP.FILTER_FLAG.TSYNC, &program);
        if (linux.errno(result) != .SUCCESS) return refused(linux.errno(result));
        if (result != 0) return refused(.BUSY);
    }

    fn refused(why: linux.E) Error {
        c._errno().* = @backingInt(why);
        return error.Refused;
    }

    /// Of classic BPF.
    const Instruction = extern struct {
        code: u16,
        if_true: u8 = 0,
        if_false: u8 = 0,
        k: u32,

        const load = 0x20; // BPF_LD | BPF_W | BPF_ABS
        const jump_equal = 0x15; // BPF_JMP | BPF_JEQ | BPF_K
        const jump_any_bit = 0x45; // BPF_JMP | BPF_JSET | BPF_K
        const @"return" = 0x06; // BPF_RET | BPF_K
    };

    const allow = SECCOMP.RET.ALLOW;
    const refuse = SECCOMP.RET.ERRNO | @as(u32, @backingInt(linux.E.PERM));

    /// What needs no look at its arguments: a descriptor is one that the process has, and none of these makes one
    /// of something else. The kernel itself makes a process call restart_syscall(), when it was stopped in a wait.
    const always_allowed = [_][]const u8{
        "read",            "write",           "pread64",     "pwrite64",     "lseek",           "fsync",         "fdatasync",
        "fallocate",       "close",           "fstat",       "poll",         "ppoll",           "fcntl",         "epoll_create1",
        "epoll_ctl",       "epoll_wait",      "epoll_pwait", "epoll_pwait2", "accept",          "accept4",       "recvfrom",
        "recvmsg",         "getsockname",     "getpeername", "shutdown",     "setsockopt",      "getsockopt",    "munmap",
        "msync",           "mincore",         "madvise",     "brk",          "arch_prctl",      "clock_gettime", "nanosleep",
        "clock_nanosleep", "getrandom",       "futex",       "rt_sigaction", "rt_sigprocmask",  "rt_sigreturn",  "sched_yield",
        "sigaltstack",     "wait4",           "getpid",      "gettid",       "set_robust_list", "rseq",          "exit",
        "exit_group",      "restart_syscall", "rt_sigtimedwait",
    };

    const no_child_of_these = linux.CLONE.PTRACE | linux.CLONE.NEWNS | linux.CLONE.NEWCGROUP | linux.CLONE.NEWUTS |
        linux.CLONE.NEWIPC | linux.CLONE.NEWUSER | linux.CLONE.NEWPID | linux.CLONE.NEWNET;

    const Filter = struct {
        code: [160]Instruction = undefined,
        len: usize = 0,

        /// `Call` are the system calls of `arch`, those that it has.
        fn init(comptime Call: type, arch: Arch, options: Options, pid: u32) Filter {
            @setEvalBranchQuota(100_000);
            var f: Filter = .{};
            f.load(@offsetOf(SECCOMP.data, "arch"));
            f.add(.{ .code = Instruction.jump_equal, .if_true = 1, .k = @backingInt(arch) });
            f.ret(SECCOMP.RET.KILL_PROCESS);
            f.load(@offsetOf(SECCOMP.data, "nr"));

            inline for (always_allowed) |name| {
                if (@hasField(Call, name)) f.call(@field(Call, name), &.{.{ .k = allow, .code = Instruction.@"return" }});
            }
            // Memory is never executable: there is no code but the program's.
            f.callUnlessAny(Call.mmap, 2, @bitCast(linux.PROT{ .EXEC = true }));
            f.callUnlessAny(Call.mprotect, 2, @bitCast(linux.PROT{ .EXEC = true }));
            // Which connects a socket whose connection has failed anew, to anywhere.
            f.callUnlessAny(Call.sendto, 3, linux.MSG.FASTOPEN);
            f.callUnlessAny(Call.sendmsg, 2, linux.MSG.FASTOPEN);
            if (options.processes) {
                f.callUnlessAny(Call.clone, 0, no_child_of_these);
                f.call(Call.kill, &.{.{ .k = allow, .code = Instruction.@"return" }});
                f.call(Call.tgkill, &.{.{ .k = allow, .code = Instruction.@"return" }});
            } else {
                f.callIf(Call.clone, 0, .{ .code = Instruction.jump_any_bit, .if_true = 1, .k = linux.CLONE.THREAD });
                f.callIf(Call.tgkill, 0, .{ .code = Instruction.jump_equal, .if_true = 1, .k = pid });
            }
            // Its arguments are in memory, where a filter cannot look. The C library uses clone() then.
            f.call(Call.clone3, &.{.{
                .k = SECCOMP.RET.ERRNO | @as(u32, @backingInt(linux.E.NOSYS)),
                .code = Instruction.@"return",
            }});
            f.ret(refuse);
            return f;
        }

        fn add(f: *Filter, instruction: Instruction) void {
            f.code[f.len] = instruction;
            f.len += 1;
        }

        fn load(f: *Filter, offset: u32) void {
            f.add(.{ .code = Instruction.load, .k = offset });
        }

        fn ret(f: *Filter, what: u32) void {
            f.add(.{ .code = Instruction.@"return", .k = what });
        }

        /// `then` ends with a verdict. The number of the call is loaded, before this and after it.
        fn call(f: *Filter, number: anytype, then: []const Instruction) void {
            f.add(.{ .code = Instruction.jump_equal, .if_false = @intCast(then.len), .k = @intCast(@backingInt(number)) });
            for (then) |instruction| f.add(instruction);
        }

        /// Allowed if `check` of the lower half of an argument skips an instruction.
        fn callIf(f: *Filter, number: anytype, argument: u32, check: Instruction) void {
            f.call(number, &.{
                .{ .code = Instruction.load, .k = @offsetOf(SECCOMP.data, "arg0") + 8 * argument },
                check,
                .{ .code = Instruction.@"return", .k = refuse },
                .{ .code = Instruction.@"return", .k = allow },
            });
        }

        fn callUnlessAny(f: *Filter, number: anytype, argument: u32, bits: u32) void {
            f.callIf(number, argument, .{ .code = Instruction.jump_any_bit, .if_false = 1, .k = bits });
        }

        /// As the kernel would.
        fn verdict(f: *const Filter, of: SECCOMP.data) u32 {
            const words: *const [@sizeOf(SECCOMP.data) / 4]u32 = @ptrCast(&of);
            var loaded: u32 = 0;
            var at: usize = 0;
            while (true) {
                const i = f.code[0..f.len][at];
                at += 1;
                switch (i.code) {
                    Instruction.load => loaded = words[i.k / 4],
                    Instruction.jump_equal => at += if (loaded == i.k) i.if_true else i.if_false,
                    Instruction.jump_any_bit => at += if (loaded & i.k != 0) i.if_true else i.if_false,
                    Instruction.@"return" => return i.k,
                    else => unreachable,
                }
            }
        }
    };
};

/// The answer to a system call of `arch`, with its first four arguments.
fn verdictOf(filter: *const seccomp.Filter, arch: seccomp.Arch, number: usize, args: [4]u64) u32 {
    return filter.verdict(.{
        .nr = @intCast(number),
        .arch = @backingInt(arch),
        .instruction_pointer = 0,
        .arg0 = args[0],
        .arg1 = args[1],
        .arg2 = args[2],
        .arg3 = args[3],
        .arg4 = 0,
        .arg5 = 0,
    });
}

test "the filter allows what the host does, and looks at arguments" {
    const testing = std.testing;
    const CLONE = linux.CLONE;
    const thread = CLONE.VM | CLONE.FS | CLONE.FILES | CLONE.SIGHAND | CLONE.THREAD | CLONE.SYSVSEM | CLONE.SETTLS;
    const fork = CLONE.CHILD_SETTID | CLONE.CHILD_CLEARTID | 17;
    const read_write: u64 = 3;
    const executable: u64 = 5;
    inline for (.{
        .{ linux.syscalls.X64, seccomp.Arch.x86_64 },
        .{ linux.syscalls.Arm64, seccomp.Arch.aarch64 },
    }) |system| {
        const Call, const arch = system;
        for ([_]bool{ false, true }) |processes| {
            const filter: seccomp.Filter = .init(Call, arch, .{ .processes = processes }, 1234);
            const allow = seccomp.allow;
            const refuse = seccomp.refuse;
            const of_processes = if (processes) allow else refuse;
            const cases = [_]struct { Call, [4]u64, u32 }{
                .{ .read, .{ 0, 0, 0, 0 }, allow },
                .{ .exit_group, .{ 0, 0, 0, 0 }, allow },
                .{ .mmap, .{ 0, 4096, read_write, 0 }, allow },
                .{ .mmap, .{ 0, 4096, executable, 0 }, refuse },
                .{ .mprotect, .{ 0, 4096, read_write, 0 }, allow },
                .{ .mprotect, .{ 0, 4096, executable, 0 }, refuse },
                .{ .clone, .{ thread, 0, 0, 0 }, allow },
                .{ .clone, .{ fork, 0, 0, 0 }, of_processes },
                .{ .clone, .{ fork | CLONE.NEWUSER, 0, 0, 0 }, refuse },
                .{ .clone, .{ fork | CLONE.PTRACE, 0, 0, 0 }, refuse },
                .{ .clone3, .{ 0, 0, 0, 0 }, 0x00050026 }, // ENOSYS
                .{ .tgkill, .{ 1234, 1235, 10, 0 }, allow },
                .{ .tgkill, .{ 1, 1, 9, 0 }, of_processes },
                .{ .kill, .{ 1, 9, 0, 0 }, of_processes },
                .{ .execve, .{ 0, 0, 0, 0 }, refuse },
                .{ .openat, .{ 0, 0, 0, 0 }, refuse },
                // Connections come from listeners and from the broker (host_tcp.zig).
                .{ .accept4, .{ 0, 0, 0, 0 }, allow },
                .{ .epoll_pwait2, .{ 0, 0, 0, 0 }, allow },
                .{ .setsockopt, .{ 0, 0, 0, 0 }, allow },
                .{ .getsockopt, .{ 0, 0, 0, 0 }, allow },
                .{ .shutdown, .{ 0, 0, 0, 0 }, allow },
                .{ .recvmsg, .{ 0, 0, 0, 0 }, allow },
                .{ .sendmsg, .{ 0, 0, linux.MSG.NOSIGNAL, 0 }, allow },
                .{ .sendmsg, .{ 0, 0, linux.MSG.FASTOPEN, 0 }, refuse },
                .{ .sendto, .{ 0, 0, 0, linux.MSG.NOSIGNAL }, allow },
                .{ .sendto, .{ 0, 0, 0, linux.MSG.NOSIGNAL | linux.MSG.FASTOPEN }, refuse },
                .{ .socket, .{ 0, 0, 0, 0 }, refuse },
                .{ .connect, .{ 0, 0, 0, 0 }, refuse },
                .{ .ptrace, .{ 0, 0, 0, 0 }, refuse },
                .{ .ioctl, .{ 0, 0, 0, 0 }, refuse },
            };
            for (cases) |case| {
                testing.expectEqual(case[2], verdictOf(&filter, arch, @backingInt(case[0]), case[1])) catch |err| {
                    std.debug.print("{t} of {t}, processes: {}\n", .{ case[0], arch, processes });
                    return err;
                };
            }
            // Numbers mean something else to another architecture, such as that of 32-bit programs.
            try testing.expectEqual(0x80000000, verdictOf(&filter, @fromBackingInt(@intCast(0x4000_0003)), @backingInt(Call.read), .{ 0, 0, 0, 0 }));
        }
    }
}

test "a thread that was there before is in it as well" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Before = struct {
        go: std.atomic.Value(bool) = .init(false),
        refused: std.atomic.Value(u32) = .init(0),

        fn isRefused(result: usize) bool {
            return linux.errno(result) == .PERM;
        }
        fn run(self: *@This()) void {
            while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
            const is_refused = isRefused(linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0));
            self.refused.store(if (is_refused) 1 else 2, .release);
        }
    };
    // A process of its own, for there is no way back.
    const pid = c.fork();
    if (pid == 0) {
        var before: Before = .{};
        const thread = std.Thread.spawn(.{}, Before.run, .{&before}) catch c._exit(10);
        thread.detach();
        enter(.{ .processes = false }) catch c._exit(11);
        before.go.store(true, .release);
        while (before.refused.load(.acquire) == 0) std.atomic.spinLoopHint();
        if (before.refused.load(.acquire) != 1) c._exit(12);
        const memory = linux.mmap(null, 4096, .{ .READ = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (!Before.isRefused(memory)) c._exit(13);
        if (c.fork() != -1) c._exit(14);
        c._exit(0);
    }
    var status: c_int = undefined;
    try std.testing.expectEqual(pid, c.waitpid(pid, &status, 0));
    try std.testing.expectEqual(0, status);
}
