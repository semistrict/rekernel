// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Native Zig host runtime for wasm2c-compiled Linux 7.3 unikernels & containers.
// Implements the single-model security architecture documented in SECURITY.md:
//   - WebAssembly AOT SFI + Typed CFI (wasm2c)
//   - Process-Split Wasm SFI SMP: one host OS process per vCPU via fork() over
//     MAP_SHARED Wasm64 linear memory (+ optional MAP_PRIVATE COW user region)
//   - Host-private SMP control plane (PIDs, FDs, shutdown) OUTSIDE Wasm memory
//   - Capability-only kwblk (/dev/wda..) and kwvsock (AF_VSOCK) I/O
//   - Unconditional host OS sandbox: macOS Seatbelt / Linux seccomp-bpf (always enforced)
//   - Both standalone CLI executable mode and --lib static C library ABI (unkernel_w2c.h)

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const cfg = @import("uk_cfg");
const wire = @import("host_wire.zig");
const Cmdline = @import("cmdline.zig").Cmdline;
const exec_broker = @import("exec_broker.zig");
const disp = @import("display_wire.zig");
const kwnet = @import("kwnet_broker.zig");
const jit_canon = @import("jit_canon.zig");

const is_macos = builtin.os.tag == .macos;
const is_linux = builtin.os.tag == .linux;
const is_arm64 = builtin.cpu.arch == .aarch64;
const is_x64 = builtin.cpu.arch == .x86_64;

// ---- WASI preview1 & Linux ABI constants ----

const WASI_ESUCCESS: u32 = 0;
const WASI_EAGAIN: u32 = 6;
const WASI_EBADF: u32 = 8;
const WASI_EINVAL: u32 = 28;
const WASI_ENOENT: u32 = 44;
const WASI_ENOTDIR: u32 = 54;
const WASI_EROFS: u32 = 69;

const WASI_CLOCK_REALTIME: u32 = 0;
const WASI_EVENTTYPE_CLOCK: u8 = 0;
const WASI_EVENTTYPE_FD_READ: u8 = 1;
const WASI_SUBCLOCKFLAGS_ABSTIME: u16 = 1;

const WASI_FILETYPE_CHARACTER_DEVICE: u8 = 2;
const WASI_FILETYPE_DIRECTORY: u8 = 3;
const WASI_FILETYPE_REGULAR_FILE: u8 = 4;

const WASI_OFLAGS_CREAT: u32 = 1;
const WASI_OFLAGS_DIRECTORY: u32 = 2;
const WASI_OFLAGS_TRUNC: u32 = 8;

const KW_ENOENT: i32 = 2;
const KW_EINTR: i32 = 4;
const KW_EIO: i32 = 5;
const KW_EBADF: i32 = 9;
const KW_EAGAIN: i32 = 11;
const KW_EACCES: i32 = 13;
const KW_ENODEV: i32 = 19;
const KW_EINVAL: i32 = 22;
const KW_EMFILE: i32 = 24;
const KW_EROFS: i32 = 30;
const KW_EPIPE: i32 = 32;
const KW_ENOSYS: i32 = 38;
const KW_EOPNOTSUPP: i32 = 95;
const KW_EADDRINUSE: i32 = 98;
const KW_ENETUNREACH: i32 = 101;
const KW_ECONNRESET: i32 = 104;
const KW_ENOTCONN: i32 = 107;
const KW_ECONNREFUSED: i32 = 111;

const KWBLK_OP_READ: u32 = 0;
const KWBLK_OP_WRITE: u32 = 1;
const KWBLK_OP_FLUSH: u32 = 2;
const KWBLK_OP_DISCARD: u32 = 3;
const KWBLK_OP_WRITE_ZEROES: u32 = 4;
const KWBLK_MAX_SEGS: u32 = 256;

const KW_W2C_MAX_DISKS: usize = 16;
const KW_W2C_MAX_DAX: usize = 16;
const KW_W2C_BLK_F_RO: u32 = 1 << 0;
const KW_W2C_BLK_F_FLUSH: u32 = 1 << 1;
const KWBLK_F_ANY_CPU: u32 = 1 << 4;
const KWDAX_F_RO: u32 = 1 << 0;
const KWDAX_BASE_MIN: u64 = 4 * 1024 * 1024 * 1024;
const KWDAX_SECTION_SIZE: u64 = 128 * 1024 * 1024;
const KWDAX_SUBSECTION_SIZE: u64 = 2 * 1024 * 1024;
const KWDAX_VA_LIMIT: u64 = 16 * 1024 * 1024 * 1024;
const MS_SYNC_FLAG: c_int = if (is_macos) 0x0010 else 4;
const KW_W2C_IRQ_NET: u32 = 2;
const KW_W2C_IRQ_INPUT: u32 = 5;
const KW_W2C_IRQ_VSOCK: u32 = 6;

const KW_W2C_ERR_INVALID: c_int = -1;
const KW_W2C_ERR_TRAP: c_int = -2;
const KW_W2C_ERR_STOPPED: c_int = -3;

const WASM_RT_TRAP_OOB: c_int = 1;
const WASM_RT_TRAP_UNREACHABLE: c_int = 5;
const WASM_RT_TRAP_EXHAUSTION: c_int = 10;

const MAX_OPEN_FILES: usize = 16;
const MAX_FIBERS: usize = 1024;
const FIBER_STACK_SIZE: usize = 4 * 1024 * 1024;
const VSOCK_RX_MAX_PACKETS: usize = 4096;
const VSOCK_RX_MAX_BYTES: usize = 32 * 1024 * 1024;
const KW_MAX_CPUS: usize = 64;

const SC_PAGESIZE: c_int = if (is_macos) 29 else 30;
const SC_NPROCESSORS_ONLN: c_int = if (is_macos) 58 else 84;
const TIOCGWINSZ: c_ulong = if (is_macos) 0x40087468 else 0x5413;

// ---- C runtime & generated uk_embedded_meta.c bridge externs ----

extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn calloc(nmemb: usize, size: usize) ?*anyopaque;
extern "c" fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;
extern "c" fn free(ptr: ?*anyopaque) void;
extern "c" fn perror(s: [*:0]const u8) void;
extern "c" fn sysconf(name: c_int) c_long;
extern "c" fn strtoul(nptr: [*:0]const u8, endptr: ?*?[*:0]u8, base: c_int) c_ulong;
extern "c" fn strtol(nptr: [*:0]const u8, endptr: ?*?[*:0]u8, base: c_int) c_long;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn pthread_mutex_init(m: *c.pthread_mutex_t, attr: ?*const anyopaque) c_int;
extern "c" fn pthread_mutex_destroy(m: *c.pthread_mutex_t) c_int;
extern "c" fn pthread_mutex_lock(m: *c.pthread_mutex_t) c_int;
extern "c" fn pthread_mutex_unlock(m: *c.pthread_mutex_t) c_int;
extern "c" fn pthread_create(
    thread: *c.pthread_t,
    attr: ?*const anyopaque,
    start: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    arg: ?*anyopaque,
) c_int;
extern "c" fn pthread_join(thread: c.pthread_t, retval: ?*?*anyopaque) c_int;
extern "c" fn waitpid(pid: c.pid_t, status: ?*c_int, options: c_int) c.pid_t;
extern "c" fn shutdown(fd: c_int, how: c_int) c_int;
extern "c" fn pread(fd: c_int, buf: [*]u8, count: usize, offset: i64) isize;
extern "c" fn pwrite(fd: c_int, buf: [*]const u8, count: usize, offset: i64) isize;
extern "c" fn fsync(fd: c_int) c_int;
extern "c" fn fdatasync(fd: c_int) c_int;
extern "c" fn msync(addr: *anyopaque, len: usize, flags: c_int) c_int;
extern "c" fn fallocate(fd: c_int, mode: c_int, offset: i64, len: i64) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: c.mode_t) c_int;
extern "c" fn faccessat(dirfd: c_int, pathname: [*:0]const u8, mode: c_int, flags: c_int) c_int;
extern "c" fn renameat(olddirfd: c_int, oldpath: [*:0]const u8, newdirfd: c_int, newpath: [*:0]const u8) c_int;

// Platform-specific externs
extern "c" fn arc4random_buf(buf: *anyopaque, nbytes: usize) void;
extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, errorbuf: *?[*:0]u8) c_int;
extern "c" fn sandbox_free_error(errorbuf: [*:0]u8) void;
extern "c" fn getrandom(buf: *anyopaque, buflen: usize, flags: c_uint) isize;
extern "c" fn prctl(option: c_int, ...) c_int;

// wasm-rt runtime functions
extern "c" fn wasm_rt_init() void;
extern "c" fn wasm_rt_init_thread() void;
extern "c" fn wasm_rt_trap(code: c_int) noreturn;

// Generated uk_embedded_meta.c C-ABI bridge (hides w2c_uk layout, sigsetjmp, and
// C11 _Atomic volatile wasm_rt_shared_memory_t)
extern "c" fn uk_meta_sizeof_inst() usize;
extern "c" fn uk_meta_create_shared_mem_fd(size: u64) c_int;
extern "c" fn uk_meta_alloc_mem(pages: u64, max_pages: u64) ?*anyopaque;
extern "c" fn uk_meta_alloc_mem_fd(pages: u64, max_pages: u64, mem_fd: c_int) ?*anyopaque;
extern "c" fn uk_meta_free_mem(mem: *anyopaque) void;
extern "c" fn uk_meta_mem_data(mem: *anyopaque) [*]u8;
extern "c" fn uk_meta_mem_size(mem: *anyopaque) u64;
extern "c" fn uk_meta_min_mem_pages() u64;
extern "c" fn uk_meta_max_mem_pages() u64;
extern "c" fn uk_meta_atomic_wait32(mem: *anyopaque, addr: u64, expected: u32, timeout_ns: i64) u32;
extern "c" fn uk_meta_atomic_notify(mem: *anyopaque, addr: u64, count: u32) u32;
extern "c" fn uk_meta_set_fuel(fuel: i64) void;
extern "c" fn uk_meta_get_fuel() i64;
extern "c" fn uk_meta_set_fuel_handler(handler: ?*const fn () callconv(.c) void) void;
extern "c" fn uk_meta_set_icount_handlers(
    on_enter: ?*const fn (u64) callconv(.c) void,
    on_exit: ?*const fn (u64) callconv(.c) void,
) void;
extern "c" fn uk_meta_set_det_atomic_hooks(
    w32: ?*const fn (?*anyopaque, u64, u32, i64) callconv(.c) u32,
    w64: ?*const fn (?*anyopaque, u64, u64, i64) callconv(.c) u32,
    notify: ?*const fn (?*anyopaque, u64, u32) callconv(.c) u32,
) void;
extern "c" fn uk_meta_futex_wait32(addr: *anyopaque, expected: u32, timeout_ns: i64) u32;
extern "c" fn uk_meta_futex_wake32(addr: *anyopaque, count: u32) u32;
extern "c" fn uk_meta_hugepage_text() void;
extern "c" fn uk_meta_open_cow() c_int;
extern "c" fn uk_meta_close_cow() void;
extern "c" fn uk_meta_configure_cow(mem: *anyopaque, cow_offset: u64, cow_size: u64) c_int;
extern "c" fn uk_meta_reset_cow(reset_offset: u64, reset_size: u64) c_int;
extern "c" fn uk_meta_map_dax(mem: *anyopaque, phys_base: u64, map_len: u64, window_len: u64, fd: c_int, ro: c_int) c_int;
extern "c" fn uk_meta_format_backtrace(buf: [*]u8, cap: usize, stack_lo: usize, stack_hi: usize) usize;
extern "c" fn uk_meta_instantiate(inst: *anyopaque, env: *anyopaque, uk: *anyopaque, wasi: *anyopaque) void;
extern "c" fn uk_meta_free_inst(inst: *anyopaque) void;
extern "c" fn uk_meta_start(inst: *anyopaque) void;
extern "c" fn uk_meta_resume(inst: *anyopaque) void;
extern "c" fn uk_meta_secondary_entry(inst: *anyopaque, idle: u64) void;
extern "c" fn uk_meta_secondary_resume(inst: *anyopaque, idle: u64) void;
extern "c" fn uk_meta_ret_from_fork(inst: *anyopaque, prev: u64, next: u64) void;
extern "c" fn uk_meta_irq_word_addr(inst: *anyopaque) u64;
extern "c" fn uk_meta_init_flag_addr(inst: *anyopaque) u64;
extern "c" fn uk_meta_run_guarded(
    fn_ptr: *const fn (?*anyopaque) callconv(.c) void,
    arg: ?*anyopaque,
    trap_out: *c_int,
    exit_code_out: *c_int,
) c_int;
extern "c" fn uk_meta_exit_longjmp(kind: c_int, code: c_int) noreturn;
extern "c" fn uk_meta_get_unwind_target() ?*anyopaque;
extern "c" fn uk_meta_set_unwind_target(t: ?*anyopaque) void;
extern "c" fn uk_meta_embedded_initrd() [*]const u8;
extern "c" fn uk_meta_embedded_initrd_len() usize;
extern "c" fn uk_meta_embedded_snapshot() [*]const u8;
extern "c" fn uk_meta_embedded_snapshot_len() usize;
extern "c" fn uk_meta_embedded_cmdline() [*:0]const u8;
extern "c" fn uk_meta_embedded_ports() [*:0]const u8;
extern "c" fn uk_meta_embedded_mem_mib() usize;
extern "c" fn uk_meta_pgo_init() void;
extern "c" fn uk_meta_pgo_flush() void;
extern "c" fn uk_meta_mem_is64() u8;
extern "c" fn uk_meta_has_jit_table() u8;
extern "c" fn uk_meta_jit_table_ptr(inst: *anyopaque) ?*anyopaque;
extern "c" fn uk_meta_jit_baked_count() u32;
extern "c" fn uk_meta_jit_install(
    inst: *anyopaque,
    env: *anyopaque,
    slot: u32,
    sha256: *const [32]u8,
    flags: u32,
    num_params: u32,
    ats: [*]const u64,
    ops: [*]const u32,
) c_int;
extern "c" fn uk_meta_jit_free(inst: *anyopaque, slot: u32) c_int;
extern "c" fn uk_meta_jit_cleanup() void;
extern "c" fn uk_meta_send_fd(sock: c_int, buf: *const anyopaque, len: usize, fd: c_int) c_int;
extern "c" fn uk_meta_recv_fd(sock: c_int, buf: *anyopaque, len: usize, fd_out: *c_int) c_int;
extern "c" fn uk_meta_get_so_error(fd: c_int) c_int;
extern "c" fn uk_meta_broker_connect(linux_af: c_int, sock_type: c_int, addr16: [*]const u8, port_be: u16, nonblock: c_int, out_fd: *c_int) c_int;
extern "c" fn uk_meta_resolve_host(host: [*:0]const u8, out_af: [*]u8, out_addrs16: [*]u8, max_addrs: c_int) c_int;
extern "c" fn uk_meta_has_a64_app() u8;
extern "c" fn uk_meta_a64_arena_base() u64;
extern "c" fn uk_meta_a64_arena_size() u64;
extern "c" fn uk_meta_a64_configure_cow(mem: *anyopaque) c_int;
extern "c" fn uk_meta_uk_syscall(uk_inst: *anyopaque, nr: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) u64;
extern "c" fn uk_meta_a64_install_sig_trampoline(uk_inst: *anyopaque, fn_ptr: *const fn (?*anyopaque, u32) callconv(.c) void) u32;
extern "c" fn uk_meta_a64_enter(env: *anyopaque, argc: u32, argv: u64, envp: u64) u32;
extern "c" fn uk_meta_a64_signal_call(handler_pc: u64, sig: u32) void;

// ---- Public unkernel_w2c.h ABI structs ----

pub const KwW2cBlkInfo = extern struct {
    size: u64,
    flags: u32,
    block_size: u32,
};

pub const KwW2cBlkOps = extern struct {
    ctx: ?*anyopaque = null,
    info: KwW2cBlkInfo = .{ .size = 0, .flags = 0, .block_size = 512 },
    read: ?*const fn (?*anyopaque, u64, [*]u8, usize) callconv(.c) c_int = null,
    write: ?*const fn (?*anyopaque, u64, [*]const u8, usize) callconv(.c) c_int = null,
    flush: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    discard: ?*const fn (?*anyopaque, u64, usize) callconv(.c) c_int = null,
    write_zeroes: ?*const fn (?*anyopaque, u64, usize) callconv(.c) c_int = null,
};

pub const KwW2cVsockOps = extern struct {
    ctx: ?*anyopaque = null,
    on_init: ?*const fn (?*anyopaque, u32, u32) callconv(.c) void = null,
    on_send: ?*const fn (?*anyopaque, [*]const u8, ?[*]const u8, u32) callconv(.c) c_int = null,
};

pub const KwW2cDaxSpec = extern struct {
    fd: c_int = -1,
    ro: c_int = 0,
};

pub const KwW2cConfig = extern struct {
    mem_mib: usize = 0,
    cmdline: ?[*:0]const u8 = null,
    initrd: ?[*]const u8 = null,
    initrd_len: usize = 0,
    disks: ?[*]const KwW2cBlkOps = null,
    num_disks: usize = 0,
    vsock: ?*const KwW2cVsockOps = null,
    console_write: ?*const fn (?*anyopaque, [*]const u8, usize) callconv(.c) void = null,
    console_ctx: ?*anyopaque = null,
    stdin_fd: c_int = -1,
    dax_devs: ?[*]const KwW2cDaxSpec = null,
    num_dax: usize = 0,
};

// ---- Native fibers for arch/wasm task switching ----

const FiberCtx = if (is_arm64) extern struct {
    x19: u64 = 0,
    x20: u64 = 0,
    x21: u64 = 0,
    x22: u64 = 0,
    x23: u64 = 0,
    x24: u64 = 0,
    x25: u64 = 0,
    x26: u64 = 0,
    x27: u64 = 0,
    x28: u64 = 0,
    fp: u64 = 0,
    lr: u64 = 0,
    sp: u64 = 0,
    d8: u64 = 0,
    d9: u64 = 0,
    d10: u64 = 0,
    d11: u64 = 0,
    d12: u64 = 0,
    d13: u64 = 0,
    d14: u64 = 0,
    d15: u64 = 0,
} else extern struct {
    rbx: u64 = 0,
    rbp: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,
    rsp: u64 = 0,
    rip: u64 = 0,
};

fn fiberSwapNaked() callconv(.naked) void {
    if (is_arm64) {
        asm volatile (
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
        );
    } else if (is_x64) {
        asm volatile (
            \\movq %rbx,  0(%rdi)
            \\movq %rbp,  8(%rdi)
            \\movq %r12, 16(%rdi)
            \\movq %r13, 24(%rdi)
            \\movq %r14, 32(%rdi)
            \\movq %r15, 40(%rdi)
            \\leaq 8(%rsp), %rax
            \\movq %rax, 48(%rdi)
            \\movq (%rsp), %rax
            \\movq %rax, 56(%rdi)
            \\movq  0(%rsi), %rbx
            \\movq  8(%rsi), %rbp
            \\movq 16(%rsi), %r12
            \\movq 24(%rsi), %r13
            \\movq 32(%rsi), %r14
            \\movq 40(%rsi), %r15
            \\movq 48(%rsi), %rsp
            \\jmpq *56(%rsi)
        );
    }
}

comptime {
    @export(&fiberSwapNaked, .{ .name = "rekernel_fiber_swap", .linkage = .strong });
}

extern fn rekernel_fiber_swap(prev: *FiberCtx, next: *FiberCtx) callconv(.c) void;

inline fn fiberSwap(prev: *FiberCtx, next: *FiberCtx) void {
    rekernel_fiber_swap(prev, next);
}

const Fiber = struct {
    task: u64 = 0,
    ctx: FiberCtx = .{},
    stack: ?*anyopaque = null,
    stack_len: usize = 0,
    unwind: ?*anyopaque = null,
    used: bool = false,
    dead: bool = false,
};

const OpenFile = struct {
    used: bool = false,
    pos: usize = 0,
};

const VsockPkt = struct {
    next: ?*VsockPkt,
    len: u32,
};

fn vsockPktData(pkt: *VsockPkt) [*]u8 {
    return @as([*]u8, @ptrCast(pkt)) + @sizeOf(VsockPkt);
}

const DET_CPU_DEAD: u32 = 0;
const DET_CPU_RUNNABLE: u32 = 1;
const DET_CPU_SLEEPING: u32 = 2;
const DET_CPU_ATOMIC_WAIT: u32 = 3;
const DET_CPU_SOCK_WAIT: u32 = 4;

/// Deterministic execution control state. Shared across parent + forked SMP
/// host processes inside `SmpCtrl` (or stored locally on `KwW2cVm` in UP mode).
/// Invariant: at any instant, ONLY the process with `vm.cpu_id == det.turn_cpu`
/// executes Wasm or mutates `DetState`, so baton handoffs are race-free.
const DetState = extern struct {
    enabled: u32 = 0,
    verify_hash: u32 = 0,
    seed: u64 = 1,
    schedule: u64 = 0,
    epoch_ns: u64 = 1_704_067_200 * 1_000_000_000,
    vtime_ns: u64 = 0,
    steps: u64 = 0,
    fuel_quantum: u64 = 100_000,
    fuel_ns_per_unit: u64 = 10,
    keyframe_every: u64 = 0,
    prng_state: u64 = 1,
    sched_rng: u64 = 1,
    turn_cpu: u32 = 0,
    _pad0: u32 = 0,
    active_mask: u64 = 1,
    cpu_state: [KW_MAX_CPUS]u32 = @splat(DET_CPU_DEAD),
    cpu_wake_ns: [KW_MAX_CPUS]u64 = @splat(std.math.maxInt(u64)),
    cpu_wait_addr: [KW_MAX_CPUS]u64 = @splat(0),
    cpu_wait_expected: [KW_MAX_CPUS]u64 = @splat(0),
    cpu_wait_width: [KW_MAX_CPUS]u32 = @splat(0),
    cpu_wait_result: [KW_MAX_CPUS]u32 = @splat(0),
    cpu_last_quantum: [KW_MAX_CPUS]u64 = @splat(100_000),
    cpu_armed_fuel: [KW_MAX_CPUS]u64 = @splat(100_000),
    cpu_icount_depth: [KW_MAX_CPUS]u32 = @splat(0),
    cpu_icount_saved_fuel: [KW_MAX_CPUS]u64 = @splat(0),
    cpu_icount_start: [KW_MAX_CPUS]u64 = @splat(0),
    cpu_wait_hfd: [KW_MAX_CPUS]i32 = @splat(-1),
    cpu_wait_hev: [KW_MAX_CPUS]u32 = @splat(0),
};

const CSOCK_FREE: u8 = 0;
const CSOCK_LISTENING: u8 = 1;
const CSOCK_CONNECTING: u8 = 2;
const CSOCK_CONNECTED: u8 = 3;
const CSOCK_CLOSED_ERROR: u8 = 4;

const CLUSTER_MAX_SOCKS: usize = 64;
const CLUSTER_RX_CAP: usize = 65536;
const CLUSTER_BACKLOG_CAP: usize = 32;
const CLUSTER_Q_CAP: usize = wire.CLUSTER_MAX_BATCH_EVENTS;

const ClusterSock = extern struct {
    state: u8 = CSOCK_FREE,
    is_client: u8 = 0,
    peer_eof: u8 = 0,
    peer_rst: u8 = 0,
    local_shut_wr: u8 = 0,
    _pad0: [3]u8 = @splat(0),
    local_port: u16 = 0,
    peer_port: u16 = 0,
    peer_node: u32 = 0,
    so_error: i32 = 0,
    refcount: u32 = 0,
    conn_id: u64 = 0,
    backlog: [CLUSTER_BACKLOG_CAP]i32 = @splat(-1),
    backlog_head: u32 = 0,
    backlog_len: u32 = 0,
    rx_head: u32 = 0,
    rx_len: u32 = 0,
    rx_buf: [CLUSTER_RX_CAP]u8 = undefined,
};

const ClusterEvSlot = extern struct {
    hdr: wire.ClusterNetEvent = .{},
    payload: [wire.CLUSTER_MAX_PAYLOAD]u8 = undefined,
};

const ClusterNetState = extern struct {
    enabled: u32 = 0,
    node_id: u32 = 0,
    num_nodes: u32 = 1,
    exited_notified: u32 = 0,
    lookahead_ns: u64 = 1_000_000,
    horizon_ns: u64 = 0,
    next_conn_seq: u32 = 1,
    next_ephemeral_port: u16 = 40000,
    _pad0: u16 = 0,
    tx_seq: u64 = 1,
    rx_delivered_seq: u64 = 0,
    tx_len: u32 = 0,
    rx_len: u32 = 0,
    socks: [CLUSTER_MAX_SOCKS]ClusterSock = @splat(.{}),
    tx_q: [CLUSTER_Q_CAP]ClusterEvSlot = undefined,
    rx_q: [CLUSTER_Q_CAP]ClusterEvSlot = undefined,
};

var g_cluster_fd: c_int = -1;
/// Per-host-process open handle bitmask for MAP_SHARED ClusterNetState.socks[0..64].
/// Inherited across fork() so close() in a child only frees the shared socket when refcount hits 0.
var g_cluster_local_socks: u64 = 0;

/// Host-private SMP control plane allocated via MAP_SHARED completely OUTSIDE
/// Wasm linear memory (see SECURITY.md). Wasm code cannot read or forge PIDs.
// What uk_meta_run_guarded() returns, but for 0 (the guest came back) and -1 (this process trapped):
// how uk_meta_exit_longjmp() ended it.
const RUN_EXITED: c_int = 1; // with an exit code
const RUN_STOPPED: c_int = 2; // kw_w2c_request_stop()
const RUN_TRAPPED: c_int = 3; // another CPU's process did, with a trap code

const SmpCtrl = extern struct {
    cpu_pids: [KW_MAX_CPUS]c.pid_t = @splat(0),
    cpu_dead: [KW_MAX_CPUS]i32 = @splat(0),
    shutdown: i32 = 0,
    // The machine ends: by a trap if there is a trap_code, else with exit_code.
    exit_requested: i32 = 0,
    exit_code: i32 = 0,
    trap_code: i32 = 0,
    vsock_tx_lock: i32 = 0,
    egress_lock: i32 = 0,
    exec_lock: i32 = 0,
    jit_lock: i32 = 0,
    jit_hits: u64 = 0,
    jit_misses: u64 = 0,
    jit_recorded: u64 = 0,
    jit_freed: u64 = 0,
    jit_bytes: u64 = 0,
    det: DetState = .{},
};

const W2cEnv = extern struct {
    mem: ?*anyopaque = null,
    vm: ?*KwW2cVm = null,
    table: ?*anyopaque = null,
};

const W2cUnkernel = extern struct {
    vm: ?*KwW2cVm = null,
};

const W2cWasi = extern struct {
    vm: ?*KwW2cVm = null,
};

const DaxDev = struct {
    fd: c_int = -1,
    phys_base: u64 = 0,
    window_len: u64 = 0,
    disk_size: u64 = 0,
    page_size: u32 = 4096,
    flags: u32 = 0,
    active: bool = false,
    flush_failed: bool = false,
};

pub const KwW2cVm = struct {
    env: W2cEnv = .{},
    uk_env: W2cUnkernel = .{},
    wasi_env: W2cWasi = .{},
    inst: ?*anyopaque = null,

    num_cpus: u32 = 1,
    cpu_id: u32 = 0,
    is_secondary: bool = false,
    smp_ctrl: ?*SmpCtrl = null,
    det: ?*DetState = null,
    det_local: DetState = .{},
    cluster: ?*ClusterNetState = null,
    jit_hits: u64 = 0,
    jit_misses: u64 = 0,
    jit_recorded: u64 = 0,
    jit_freed: u64 = 0,
    jit_bytes: u64 = 0,

    mem_mib: usize = 128,
    mem_data: ?[*]u8 = null,
    mem_size: u64 = 0,
    ram_bytes: u64 = 0,
    page_size: usize = 4096,
    irq_word_addr: u64 = 0,
    mono_base_host_ns: u64 = 0,
    mono_snap_ns: u64 = 0,
    snapshot_out_fd: c_int = -1,
    in_snapshot_resume: bool = false,

    cmdline: Cmdline = .{},
    initrd: ?[*]const u8 = null,
    initrd_len: usize = 0,
    files: [MAX_OPEN_FILES]OpenFile = @splat(.{}),

    disks: [KW_W2C_MAX_DISKS]KwW2cBlkOps = @splat(.{}),
    num_disks: usize = 0,

    dax_devs: [KW_W2C_MAX_DAX]DaxDev = @splat(.{}),
    num_dax: usize = 0,

    vsock_enabled: bool = false,
    vsock_ops: KwW2cVsockOps = .{},
    vsock_guest_cid: u32 = 0,
    vsock_rx_max: u32 = 0,
    vsock_mu: c.pthread_mutex_t = undefined,
    vsock_rx_head: ?*VsockPkt = null,
    vsock_rx_tail: ?*VsockPkt = null,
    vsock_rx_count: usize = 0,
    vsock_rx_bytes: usize = 0,

    console_write: ?*const fn (?*anyopaque, [*]const u8, usize) callconv(.c) void = null,
    console_ctx: ?*anyopaque = null,
    stdin_fd: c_int = -1,

    wake_pipe: [2]c_int = .{ -1, -1 },

    fibers: [MAX_FIBERS]Fiber = @splat(.{}),
    fiber_hi: usize = 0,
    has_dead_fibers: bool = false,
    cur_fiber: i32 = -1,
    switch_prev_result: u64 = 0,
    boot_prev: u64 = 0,
    boot_next: u64 = 0,

    exit_code: c_int = 0,
    trap_code: c_int = 0,
    trap_reported: bool = false, // by the process that trapped
    stop_requested: i32 = 0,
    instantiated: bool = false,
};

threadlocal var tls_vm: ?*KwW2cVm = null;
var g_wasm_rt_inited: u32 = 0;

fn ensureWasmRtInit() void {
    if (@cmpxchgStrong(u32, &g_wasm_rt_inited, 0, 1, .acq_rel, .acquire) == null) {
        wasm_rt_init();
        @atomicStore(u32, &g_wasm_rt_inited, 2, .release);
    } else {
        while (@atomicLoad(u32, &g_wasm_rt_inited, .acquire) != 2) {}
    }
}

fn writeStderr(msg: []const u8) void {
    var off: usize = 0;
    while (off < msg.len) {
        const n = c.write(2, msg.ptr + off, msg.len - off);
        if (n <= 0) break;
        off += @intCast(n);
    }
}

fn cSpan(p: [*:0]const u8) []const u8 {
    return std.mem.span(p);
}

// ---- Linear memory helpers (strict overflow-safe Wasm SFI bounds checks) ----

inline fn memPtr(vm: *KwW2cVm, addr: u64, len: usize) [*]u8 {
    const base = vm.mem_data orelse wasm_rt_trap(WASM_RT_TRAP_OOB);
    const sz = vm.mem_size;
    if (len > sz or addr > sz - len) wasm_rt_trap(WASM_RT_TRAP_OOB);
    return base + @as(usize, @intCast(addr));
}

inline fn memWriteU16(vm: *KwW2cVm, addr: u64, v: u16) void {
    var tmp: [2]u8 = undefined;
    std.mem.writeInt(u16, &tmp, v, .little);
    @memcpy(memPtr(vm, addr, 2)[0..2], &tmp);
}

inline fn memWriteU32(vm: *KwW2cVm, addr: u64, v: u32) void {
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, v, .little);
    @memcpy(memPtr(vm, addr, 4)[0..4], &tmp);
}

inline fn memWriteU64(vm: *KwW2cVm, addr: u64, v: u64) void {
    var tmp: [8]u8 = undefined;
    std.mem.writeInt(u64, &tmp, v, .little);
    @memcpy(memPtr(vm, addr, 8)[0..8], &tmp);
}

inline fn memReadU16(vm: *KwW2cVm, addr: u64) u16 {
    var tmp: [2]u8 = undefined;
    @memcpy(&tmp, memPtr(vm, addr, 2)[0..2]);
    return std.mem.readInt(u16, &tmp, .little);
}

inline fn memReadU32(vm: *KwW2cVm, addr: u64) u32 {
    var tmp: [4]u8 = undefined;
    @memcpy(&tmp, memPtr(vm, addr, 4)[0..4]);
    return std.mem.readInt(u32, &tmp, .little);
}

inline fn memReadU64(vm: *KwW2cVm, addr: u64) u64 {
    var tmp: [8]u8 = undefined;
    @memcpy(&tmp, memPtr(vm, addr, 8)[0..8]);
    return std.mem.readInt(u64, &tmp, .little);
}

export fn w2c_env_memory(env: *W2cEnv) callconv(.c) ?*anyopaque {
    return env.mem;
}

export fn w2c_env_table(env: *W2cEnv) callconv(.c) ?*anyopaque {
    return env.table;
}

// ---- Whole-function static ARM64 -> Wasm64 AOT app bridge (--arm64-app) ----

var g_a64_arena_mapped: bool = false;
var g_a64_sig_handlers: [65]u64 = @splat(0);
var g_a64_sig_trampoline_idx: u32 = 0;

fn a64SignalTrampoline(_: ?*anyopaque, sig: u32) callconv(.c) void {
    if (sig >= 1 and sig <= 64) {
        const pc = g_a64_sig_handlers[sig];
        if (pc > 1) {
            uk_meta_a64_signal_call(pc, sig);
        }
    }
}

export fn w2c_env_kw_uk_syscall(
    env: *W2cEnv,
    nr: u64,
    a0: u64,
    a1: u64,
    a2: u64,
    a3: u64,
    a4: u64,
    a5: u64,
) callconv(.c) u64 {
    const vm = env.vm orelse tls_vm orelse return @bitCast(@as(i64, -38));
    const uk_inst = vm.inst orelse return @bitCast(@as(i64, -38));

    // Translate ARM64 signal handler PC <-> Wasm table 0 trampoline slot on rt_sigaction (134).
    if (nr == 134) {
        const sig = a0;
        const act_ptr = a1;
        const oact_ptr = a2;
        if (sig >= 1 and sig <= 64) {
            const sidx: usize = @intCast(sig);
            const prev_pc = g_a64_sig_handlers[sidx];
            if (act_ptr != 0) {
                const orig_handler = memReadU64(vm, act_ptr);
                const scratch_act = uk_meta_a64_arena_base() + 0x1800;
                const src = memPtr(vm, act_ptr, 32);
                const dst = memPtr(vm, scratch_act, 32);
                @memcpy(dst[0..32], src[0..32]);
                if (orig_handler > 1 and g_a64_sig_trampoline_idx != 0) {
                    memWriteU64(vm, scratch_act, @as(u64, g_a64_sig_trampoline_idx));
                }
                const rc = uk_meta_uk_syscall(uk_inst, nr, sig, scratch_act, oact_ptr, a3, a4, a5);
                if (rc == 0) {
                    g_a64_sig_handlers[sidx] = orig_handler;
                    if (oact_ptr != 0) {
                        memWriteU64(vm, oact_ptr, prev_pc);
                    }
                }
                return rc;
            } else if (oact_ptr != 0) {
                const rc = uk_meta_uk_syscall(uk_inst, nr, sig, 0, oact_ptr, a3, a4, a5);
                if (rc == 0) {
                    memWriteU64(vm, oact_ptr, prev_pc);
                }
                return rc;
            }
        }
    }

    return uk_meta_uk_syscall(uk_inst, nr, a0, a1, a2, a3, a4, a5);
}

export fn rekernel_a64_enter_main(uk_inst: ?*anyopaque, orig_argc: u32, orig_argv: u64) callconv(.c) u32 {
    const vm = tls_vm orelse return 1;
    const inst = uk_inst orelse vm.inst orelse return 1;
    const mem = vm.env.mem orelse return 1;

    if (!g_a64_arena_mapped) {
        if (uk_meta_a64_configure_cow(mem) != 0) {
            writeStderr("rekernel-host: failed to map a64app COW arena\n");
            return 1;
        }
        vm.mem_data = uk_meta_mem_data(mem);
        vm.mem_size = uk_meta_mem_size(mem);
        g_a64_arena_mapped = true;
    }

    g_a64_sig_trampoline_idx = uk_meta_a64_install_sig_trampoline(inst, &a64SignalTrampoline);

    // Build argv and envp cleanly in COW scratch [a64_base + 0x2000 .. a64_base + 0x8000).
    const base = uk_meta_a64_arena_base();
    const scratch_start: u64 = base + 0x2000;
    const scratch_end: u64 = base + 0x8000;
    const argv_table: u64 = scratch_start; // up to 128 ptrs = 1024 bytes
    const envp_table: u64 = scratch_start + 0x400; // up to 128 ptrs = 1024 bytes
    var str_cursor: u64 = scratch_start + 0x800;

    const writeStr = struct {
        fn w(v: *KwW2cVm, cursor: *u64, limit: u64, bytes: []const u8) u64 {
            const need: u64 = @intCast(bytes.len + 1);
            if (cursor.* + need > limit) return 0;
            const addr = cursor.*;
            const dst = memPtr(v, addr, bytes.len + 1);
            @memcpy(dst[0..bytes.len], bytes);
            dst[bytes.len] = 0;
            cursor.* += need;
            return addr;
        }
    }.w;

    var argv_ptrs: [127]u64 = @splat(0);
    var envp_ptrs: [127]u64 = @splat(0);
    var argc: u32 = 0;
    var envc: u32 = 0;

    // Default environment
    const def_envs = [_][]const u8{
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "HOME=/root",
        "TERM=xterm-256color",
    };
    for (def_envs) |ev| {
        const p = writeStr(vm, &str_cursor, scratch_end, ev);
        if (p != 0 and envc < envp_ptrs.len) {
            envp_ptrs[envc] = p;
            envc += 1;
        }
    }

    var argv0_override: [256]u8 = undefined;
    var argv0_len: usize = 0;
    var saw_sep = false;
    var words = vm.cmdline.words();
    var tok_buf: [2048]u8 = undefined;
    while (words.next(&tok_buf)) |tok| {
        if (std.mem.startsWith(u8, tok, "kw.env.")) {
            const kv = tok["kw.env.".len..];
            const p = writeStr(vm, &str_cursor, scratch_end, kv);
            if (p != 0 and envc < envp_ptrs.len) {
                envp_ptrs[envc] = p;
                envc += 1;
            }
            continue;
        }
        if (std.mem.startsWith(u8, tok, "kw.dns=") or std.mem.startsWith(u8, tok, "kw.net=")) {
            continue;
        }
        if (!saw_sep) {
            if (std.mem.eql(u8, tok, "--")) {
                saw_sep = true;
                // Reserve argv[0] slot once we see `--`
                const a0_slice: []const u8 = if (argv0_len > 0) argv0_override[0..argv0_len] else "/usr/bin/app";
                const a0_ptr = writeStr(vm, &str_cursor, scratch_end, a0_slice);
                if (a0_ptr != 0) {
                    argv_ptrs[0] = a0_ptr;
                    argc = 1;
                }
            } else if (std.mem.startsWith(u8, tok, "kw.argv0=")) {
                const v = tok["kw.argv0=".len..];
                const cn = @min(v.len, argv0_override.len);
                @memcpy(argv0_override[0..cn], v[0..cn]);
                argv0_len = cn;
            }
        } else {
            if (argc < argv_ptrs.len) {
                const p = writeStr(vm, &str_cursor, scratch_end, tok);
                if (p != 0) {
                    argv_ptrs[argc] = p;
                    argc += 1;
                }
            }
        }
    }

    for (0..envc) |ei| {
        memWriteU64(vm, envp_table + @as(u64, @intCast(ei)) * 8, envp_ptrs[ei]);
    }
    memWriteU64(vm, envp_table + @as(u64, envc) * 8, 0);

    var final_argc = orig_argc;
    var final_argv = orig_argv;
    if (saw_sep and argc > 0) {
        for (0..argc) |ai| {
            memWriteU64(vm, argv_table + @as(u64, @intCast(ai)) * 8, argv_ptrs[ai]);
        }
        memWriteU64(vm, argv_table + @as(u64, argc) * 8, 0);
        final_argc = argc;
        final_argv = argv_table;
    } else if (argv0_len > 0) {
        const a0_ptr = writeStr(vm, &str_cursor, scratch_end, argv0_override[0..argv0_len]);
        memWriteU64(vm, argv_table, a0_ptr);
        memWriteU64(vm, argv_table + 8, 0);
        final_argc = 1;
        final_argv = argv_table;
    }

    return uk_meta_a64_enter(&vm.env, final_argc, final_argv, envp_table);
}

// ---- Fiber scheduler ----

fn findFiber(vm: *KwW2cVm, task: u64) i32 {
    for (0..vm.fiber_hi) |i| {
        if (vm.fibers[i].used and !vm.fibers[i].dead and vm.fibers[i].task == task) {
            return @intCast(i);
        }
    }
    return -1;
}

fn reapDeadFibers(vm: *KwW2cVm) void {
    if (!vm.has_dead_fibers) return;
    var still_dead = false;
    var new_hi: usize = 0;
    for (0..vm.fiber_hi) |i| {
        if (vm.fibers[i].used) {
            if (@as(i32, @intCast(i)) == vm.cur_fiber) {
                if (vm.fibers[i].dead) still_dead = true;
                new_hi = i + 1;
            } else if (vm.fibers[i].dead) {
                if (vm.fibers[i].stack) |stk| {
                    _ = c.munmap(@alignCast(stk), vm.fibers[i].stack_len);
                }
                vm.fibers[i] = .{};
            } else {
                new_hi = i + 1;
            }
        }
    }
    vm.fiber_hi = new_hi;
    vm.has_dead_fibers = still_dead;
}

fn freeAllFibers(vm: *KwW2cVm) void {
    for (0..vm.fiber_hi) |i| {
        if (vm.fibers[i].used) {
            if (vm.fibers[i].stack) |stk| {
                _ = c.munmap(@alignCast(stk), vm.fibers[i].stack_len);
            }
            vm.fibers[i] = .{};
        }
    }
    vm.fiber_hi = 0;
    vm.has_dead_fibers = false;
    vm.cur_fiber = -1;
}

fn allocFiber(vm: *KwW2cVm, task: u64, need_stack: bool) i32 {
    reapDeadFibers(vm);
    for (0..MAX_FIBERS) |i| {
        if (!vm.fibers[i].used) {
            vm.fibers[i] = .{ .used = true, .task = task };
            if (i + 1 > vm.fiber_hi) vm.fiber_hi = i + 1;
            if (need_stack) {
                const total = FIBER_STACK_SIZE + vm.page_size;
                const mem = c.mmap(null, total, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
                if (mem == c.MAP_FAILED) wasm_rt_trap(WASM_RT_TRAP_EXHAUSTION);
                _ = c.mprotect(@alignCast(mem), vm.page_size, .{});
                vm.fibers[i].stack = mem;
                vm.fibers[i].stack_len = total;
            }
            return @intCast(i);
        }
    }
    wasm_rt_trap(WASM_RT_TRAP_EXHAUSTION);
}

fn fiberTrampoline() callconv(.c) void {
    const vm = tls_vm orelse wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE);
    const prev = vm.boot_prev;
    const next = vm.boot_next;
    uk_meta_set_unwind_target(null);
    reapDeadFibers(vm);
    uk_meta_ret_from_fork(vm.inst.?, prev, next);
    wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE);
}

export fn w2c_unkernel_wasm_switch_to(
    uk: *W2cUnkernel,
    prev: u64,
    next: u64,
    is_new: u32,
    prev_dead: u32,
) callconv(.c) u64 {
    const vm = uk.vm.?;
    if (vm.cur_fiber < 0) {
        vm.cur_fiber = allocFiber(vm, prev, false);
    } else {
        vm.fibers[@intCast(vm.cur_fiber)].task = prev;
    }

    const prev_idx: usize = @intCast(vm.cur_fiber);
    vm.fibers[prev_idx].unwind = uk_meta_get_unwind_target();
    if (prev_dead != 0) {
        vm.fibers[prev_idx].dead = true;
        vm.has_dead_fibers = true;
    }

    var next_idx: usize = 0;
    if (is_new != 0) {
        const existing = findFiber(vm, next);
        if (existing >= 0) {
            vm.fibers[@intCast(existing)].dead = true;
            vm.has_dead_fibers = true;
        }
        const ni = allocFiber(vm, next, true);
        next_idx = @intCast(ni);
        vm.boot_prev = prev;
        vm.boot_next = next;

        var top: usize = (@intFromPtr(vm.fibers[next_idx].stack.?) + vm.fibers[next_idx].stack_len) & ~@as(usize, 15);
        vm.fibers[next_idx].ctx = .{};
        if (is_arm64) {
            vm.fibers[next_idx].ctx.sp = @intCast(top);
            vm.fibers[next_idx].ctx.lr = @intFromPtr(&fiberTrampoline);
        } else if (is_x64) {
            top -= 8;
            @as(*u64, @ptrFromInt(top)).* = 0;
            vm.fibers[next_idx].ctx.rsp = @intCast(top);
            vm.fibers[next_idx].ctx.rip = @intFromPtr(&fiberTrampoline);
        }
    } else {
        const found = findFiber(vm, next);
        if (found < 0) wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE);
        next_idx = @intCast(found);
    }

    vm.switch_prev_result = prev;
    vm.cur_fiber = @intCast(next_idx);

    if (prev_dead != 0) {
        var dead_ctx: FiberCtx = .{};
        fiberSwap(&dead_ctx, &vm.fibers[next_idx].ctx);
        wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE);
    }
    fiberSwap(&vm.fibers[prev_idx].ctx, &vm.fibers[next_idx].ctx);

    uk_meta_set_unwind_target(vm.fibers[@intCast(vm.cur_fiber)].unwind);
    reapDeadFibers(vm);
    return vm.switch_prev_result;
}

// ---- Deterministic execution engine (--deterministic / --deterministic-fuel) ----

inline fn detEnabled(vm: *const KwW2cVm) ?*DetState {
    const det = vm.det orelse return null;
    if (det.enabled == 0) return null;
    return det;
}

inline fn clusterEnabled(vm: *const KwW2cVm) ?*ClusterNetState {
    const cl = vm.cluster orelse return null;
    if (cl.enabled == 0) return null;
    return cl;
}

fn clusterNextRxTime(cl: *const ClusterNetState) u64 {
    if (cl.rx_len == 0) return std.math.maxInt(u64);
    return cl.rx_q[0].hdr.deliver_vtime_ns;
}

fn clusterCapFuelQuantum(det: *const DetState, cl: *const ClusterNetState, base_q: u64) u64 {
    const next_ev = @min(cl.horizon_ns, clusterNextRxTime(cl));
    const rem_ns = if (next_ev > det.vtime_ns) next_ev - det.vtime_ns else 0;
    const ns_per = @max(@as(u64, 1), det.fuel_ns_per_unit);
    const max_units = @max(@as(u64, 1), rem_ns / ns_per);
    return @min(base_q, max_units);
}

fn clusterAllocSock(cl: *ClusterNetState) ?usize {
    for (0..CLUSTER_MAX_SOCKS) |i| {
        if (cl.socks[i].state == CSOCK_FREE) {
            cl.socks[i] = .{};
            cl.socks[i].refcount = 1;
            return i;
        }
    }
    return null;
}

fn clusterSockRxPush(s: *ClusterSock, data: []const u8) void {
    const avail = CLUSTER_RX_CAP - s.rx_len;
    const take = @min(data.len, avail);
    if (take == 0) return;
    const tail: usize = (@as(usize, s.rx_head) + @as(usize, s.rx_len)) % CLUSTER_RX_CAP;
    const first = @min(take, CLUSTER_RX_CAP - tail);
    @memcpy(s.rx_buf[tail .. tail + first], data[0..first]);
    if (take > first) {
        @memcpy(s.rx_buf[0 .. take - first], data[first..take]);
    }
    s.rx_len += @intCast(take);
}

fn clusterSockRxRead(s: *ClusterSock, dst: []u8, peek: bool) usize {
    const take = @min(dst.len, @as(usize, s.rx_len));
    if (take == 0) return 0;
    const head: usize = s.rx_head;
    const first = @min(take, CLUSTER_RX_CAP - head);
    @memcpy(dst[0..first], s.rx_buf[head .. head + first]);
    if (take > first) {
        @memcpy(dst[first..take], s.rx_buf[0 .. take - first]);
    }
    if (!peek) {
        s.rx_head = @intCast((head + take) % CLUSTER_RX_CAP);
        s.rx_len -= @intCast(take);
    }
    return take;
}

fn clusterInsertRxSorted(cl: *ClusterNetState, hdr: wire.ClusterNetEvent, payload: []const u8) void {
    if (cl.rx_len >= CLUSTER_Q_CAP) return;
    var pos: usize = cl.rx_len;
    while (pos > 0 and wire.clusterEventLessThan(&hdr, &cl.rx_q[pos - 1].hdr)) {
        cl.rx_q[pos] = cl.rx_q[pos - 1];
        pos -= 1;
    }
    cl.rx_q[pos].hdr = hdr;
    if (payload.len > 0) {
        @memcpy(cl.rx_q[pos].payload[0..payload.len], payload);
    }
    cl.rx_len += 1;
}

fn clusterEnqueueTxAt(
    vm: *KwW2cVm,
    det: *DetState,
    cl: *ClusterNetState,
    emit_vtime_ns: u64,
    kind: u8,
    dir: u8,
    dst_node: u32,
    conn_id: u64,
    src_port: u16,
    dst_port: u16,
    status: i16,
    payload: []const u8,
) void {
    if (cl.tx_len >= CLUSTER_Q_CAP) {
        clusterSync(vm, det, cl, false, det.vtime_ns, false, 0);
    }
    if (cl.tx_len >= CLUSTER_Q_CAP) return;
    const idx: usize = cl.tx_len;
    cl.tx_q[idx].hdr = .{
        .emit_vtime_ns = emit_vtime_ns,
        .deliver_vtime_ns = 0,
        .conn_id = conn_id,
        .src_node = cl.node_id,
        .dst_node = dst_node,
        .src_seq = cl.tx_seq,
        .src_port = src_port,
        .dst_port = dst_port,
        .kind = kind,
        .dir = dir,
        .status = status,
        .payload_len = @intCast(payload.len),
    };
    cl.tx_seq += 1;
    if (payload.len > 0) {
        @memcpy(cl.tx_q[idx].payload[0..payload.len], payload);
    }
    cl.tx_len += 1;
}

fn clusterEnqueueTx(
    vm: *KwW2cVm,
    det: *DetState,
    cl: *ClusterNetState,
    kind: u8,
    dir: u8,
    dst_node: u32,
    conn_id: u64,
    src_port: u16,
    dst_port: u16,
    status: i16,
    payload: []const u8,
) void {
    clusterEnqueueTxAt(vm, det, cl, det.vtime_ns, kind, dir, dst_node, conn_id, src_port, dst_port, status, payload);
}

fn clusterApplyRxEvent(vm: *KwW2cVm, det: *DetState, cl: *ClusterNetState, slot: *const ClusterEvSlot) void {
    cl.rx_delivered_seq +%= 1;
    const ev = slot.hdr;
    switch (ev.kind) {
        wire.CLUSTER_EV_CONNECT => {
            var listener_idx: ?usize = null;
            for (0..CLUSTER_MAX_SOCKS) |i| {
                if (cl.socks[i].state == CSOCK_LISTENING and cl.socks[i].local_port == ev.dst_port) {
                    listener_idx = i;
                    break;
                }
            }
            if (listener_idx) |lidx| {
                if (cl.socks[lidx].backlog_len < CLUSTER_BACKLOG_CAP) {
                    if (clusterAllocSock(cl)) |cidx| {
                        cl.socks[cidx].state = CSOCK_CONNECTED;
                        cl.socks[cidx].is_client = 0;
                        cl.socks[cidx].local_port = ev.dst_port;
                        cl.socks[cidx].peer_port = ev.src_port;
                        cl.socks[cidx].peer_node = ev.src_node;
                        cl.socks[cidx].conn_id = ev.conn_id;
                        const btail: usize = (@as(usize, cl.socks[lidx].backlog_head) + @as(usize, cl.socks[lidx].backlog_len)) % CLUSTER_BACKLOG_CAP;
                        cl.socks[lidx].backlog[btail] = @intCast(cidx);
                        cl.socks[lidx].backlog_len += 1;
                        clusterEnqueueTxAt(vm, det, cl, ev.deliver_vtime_ns, wire.CLUSTER_EV_CONN_ACK, 1, ev.src_node, ev.conn_id, ev.dst_port, ev.src_port, 0, &.{});
                        return;
                    }
                }
            }
            clusterEnqueueTxAt(vm, det, cl, ev.deliver_vtime_ns, wire.CLUSTER_EV_CONN_ACK, 1, ev.src_node, ev.conn_id, ev.dst_port, ev.src_port, @intCast(KW_ECONNREFUSED), &.{});
        },
        wire.CLUSTER_EV_CONN_ACK => {
            for (0..CLUSTER_MAX_SOCKS) |i| {
                const s = &cl.socks[i];
                if (s.state == CSOCK_CONNECTING and s.is_client == 1 and s.conn_id == ev.conn_id) {
                    if (ev.status == 0) {
                        s.state = CSOCK_CONNECTED;
                        s.so_error = 0;
                    } else {
                        s.state = CSOCK_CLOSED_ERROR;
                        s.so_error = ev.status;
                        s.peer_rst = 1;
                    }
                    return;
                }
            }
        },
        wire.CLUSTER_EV_DATA => {
            const want_client: u8 = ev.dir; // dir==0 -> server (is_client==0), dir==1 -> client (is_client==1)
            for (0..CLUSTER_MAX_SOCKS) |i| {
                const s = &cl.socks[i];
                if ((s.state == CSOCK_CONNECTED or s.state == CSOCK_CONNECTING) and s.is_client == want_client and s.conn_id == ev.conn_id) {
                    if (ev.payload_len > 0 and ev.payload_len <= wire.CLUSTER_MAX_PAYLOAD) {
                        clusterSockRxPush(s, slot.payload[0..ev.payload_len]);
                    }
                    return;
                }
            }
        },
        wire.CLUSTER_EV_FIN => {
            const want_client: u8 = ev.dir;
            for (0..CLUSTER_MAX_SOCKS) |i| {
                const s = &cl.socks[i];
                if ((s.state == CSOCK_CONNECTED or s.state == CSOCK_CONNECTING) and s.is_client == want_client and s.conn_id == ev.conn_id) {
                    s.peer_eof = 1;
                    return;
                }
            }
        },
        wire.CLUSTER_EV_RST => {
            const want_client: u8 = ev.dir;
            for (0..CLUSTER_MAX_SOCKS) |i| {
                const s = &cl.socks[i];
                if ((s.state == CSOCK_CONNECTED or s.state == CSOCK_CONNECTING) and s.is_client == want_client and s.conn_id == ev.conn_id) {
                    s.peer_rst = 1;
                    if (s.so_error == 0) s.so_error = KW_ECONNRESET;
                    if (s.state == CSOCK_CONNECTING) s.state = CSOCK_CLOSED_ERROR;
                    return;
                }
            }
        },
        else => {},
    }
}

fn clusterMaterializeDue(vm: *KwW2cVm, det: *DetState, cl: *ClusterNetState) void {
    while (cl.rx_len > 0 and cl.rx_q[0].hdr.deliver_vtime_ns <= det.vtime_ns) {
        var slot: ClusterEvSlot = cl.rx_q[0];
        var j: usize = 1;
        while (j < cl.rx_len) : (j += 1) {
            cl.rx_q[j - 1] = cl.rx_q[j];
        }
        cl.rx_len -= 1;
        clusterApplyRxEvent(vm, det, cl, &slot);
    }
}

fn clusterSync(
    vm: *KwW2cVm,
    det: *DetState,
    cl: *ClusterNetState,
    is_blocked: bool,
    want_vtime_ns: u64,
    exiting: bool,
    exit_code: c_int,
) void {
    if (g_cluster_fd < 0) return;
    var flags: u32 = 0;
    if (is_blocked) flags |= wire.CLUSTER_SYNC_FLAG_BLOCKED;
    if (exiting) flags |= wire.CLUSTER_SYNC_FLAG_EXITING;

    var req: wire.ClusterSyncReq = .{
        .vtime_ns = det.vtime_ns,
        .want_vtime_ns = want_vtime_ns,
        .flags = flags,
        .exit_code = @intCast(exit_code),
        .num_tx = cl.tx_len,
    };
    if (!writeAllFd(g_cluster_fd, @ptrCast(&req), @sizeOf(wire.ClusterSyncReq))) {
        if (!exiting) {
            vm.exit_code = 253;
            uk_meta_exit_longjmp(RUN_EXITED, 253);
        }
        return;
    }
    for (0..cl.tx_len) |i| {
        const hdr = &cl.tx_q[i].hdr;
        if (!writeAllFd(g_cluster_fd, @ptrCast(hdr), @sizeOf(wire.ClusterNetEvent))) break;
        if (hdr.payload_len > 0) {
            if (!writeAllFd(g_cluster_fd, &cl.tx_q[i].payload, hdr.payload_len)) break;
        }
    }
    cl.tx_len = 0;

    var resp: wire.ClusterSyncResp = .{};
    if (!readAllFd(g_cluster_fd, @ptrCast(&resp), @sizeOf(wire.ClusterSyncResp))) {
        if (!exiting) {
            vm.exit_code = 253;
            uk_meta_exit_longjmp(RUN_EXITED, 253);
        }
        return;
    }
    for (0..resp.num_rx) |_| {
        var ev: wire.ClusterNetEvent = .{};
        if (!readAllFd(g_cluster_fd, @ptrCast(&ev), @sizeOf(wire.ClusterNetEvent))) break;
        var tmp_pay: [wire.CLUSTER_MAX_PAYLOAD]u8 = undefined;
        const plen = @min(@as(usize, ev.payload_len), wire.CLUSTER_MAX_PAYLOAD);
        if (plen > 0) {
            if (!readAllFd(g_cluster_fd, &tmp_pay, plen)) break;
        }
        clusterInsertRxSorted(cl, ev, tmp_pay[0..plen]);
    }

    if (exiting) {
        cl.exited_notified = 1;
        return;
    }
    if ((resp.flags & wire.CLUSTER_RESP_FLAG_SHUTDOWN) != 0) {
        vm.exit_code = 253;
        uk_meta_exit_longjmp(RUN_EXITED, 253);
    }
    if (resp.jump_vtime_ns > det.vtime_ns) {
        det.vtime_ns = resp.jump_vtime_ns;
    }
    cl.horizon_ns = resp.horizon_ns;
    clusterMaterializeDue(vm, det, cl);
    detArmFuel(vm, det, vm.cpu_id);
}

fn clusterSockPollRevents(s: *const ClusterSock, gev: u32) u32 {
    var gr: u32 = 0;
    switch (s.state) {
        CSOCK_LISTENING => {
            if ((gev & 0x0001) != 0 and s.backlog_len > 0) gr |= 0x0001; // POLLIN
        },
        CSOCK_CONNECTING => {
            // Still waiting for EV_CONN_ACK; not ready yet.
        },
        CSOCK_CONNECTED => {
            if ((gev & 0x0001) != 0 and (s.rx_len > 0 or s.peer_eof != 0 or s.peer_rst != 0)) {
                gr |= 0x0001; // POLLIN
            }
            if ((gev & 0x0004) != 0 and s.local_shut_wr == 0 and s.peer_rst == 0) {
                gr |= 0x0004; // POLLOUT
            }
            if (s.peer_rst != 0) gr |= 0x0008 | 0x0010; // POLLERR | POLLHUP
            if (s.peer_eof != 0) gr |= 0x2000; // POLLRDHUP
        },
        CSOCK_CLOSED_ERROR => {
            if ((gev & 0x0001) != 0) gr |= 0x0001;
            if ((gev & 0x0004) != 0) gr |= 0x0004;
            gr |= 0x0008 | 0x0010; // POLLERR | POLLHUP
        },
        else => gr |= 0x0020, // POLLNVAL
    }
    return gr;
}

fn clusterWaitForSockReady(
    vm: *KwW2cVm,
    det: *DetState,
    cl: *ClusterNetState,
    hfd: usize,
    want_events: u32,
    deadline_ns: u64,
) u32 {
    const cpu = vm.cpu_id;
    while (true) {
        checkExitRequested(vm);
        _ = detChargePartialFuel(cpu, det);
        clusterMaterializeDue(vm, det, cl);
        const rev = clusterSockPollRevents(&cl.socks[hfd], want_events);
        if (rev != 0 or det.vtime_ns >= deadline_ns) return rev;
        if (cl.exited_notified != 0) return 0;

        // Park this CPU in DET_CPU_SOCK_WAIT so other local vCPUs (and the
        // coordinator CMB sync when all local vCPUs are parked) can make progress
        // without two socket-waiting CPUs livelocking against each other.
        det.cpu_state[cpu] = DET_CPU_SOCK_WAIT;
        det.cpu_wait_hfd[cpu] = @intCast(hfd);
        det.cpu_wait_hev[cpu] = want_events;
        det.cpu_wake_ns[cpu] = deadline_ns;
        detScheduleNext(vm, det, false);
    }
}

fn splitMix64(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

fn detNextQuantum(det: *DetState) u64 {
    const base = if (det.fuel_quantum > 0) det.fuel_quantum else 100_000;
    if (det.schedule == 0) return base;
    const half = @max(@as(u64, 1), base / 2);
    const span = half * 2 + 1;
    return half + (splitMix64(&det.sched_rng) % span);
}

fn detArmFuel(vm: *const KwW2cVm, det: *DetState, cpu_id: u32) void {
    if (cpu_id >= KW_MAX_CPUS) return;
    var arm = det.cpu_last_quantum[cpu_id];
    if (arm == 0) {
        arm = detNextQuantum(det);
        det.cpu_last_quantum[cpu_id] = arm;
    }
    if (clusterEnabled(vm)) |cl| {
        arm = clusterCapFuelQuantum(det, cl, arm);
    }
    det.cpu_armed_fuel[cpu_id] = arm;
    uk_meta_set_fuel(@intCast(arm));
}

fn detChargePartialFuel(cpu_id: u32, det: *DetState) u64 {
    if (cpu_id >= KW_MAX_CPUS) return 0;
    if (det.cpu_icount_depth[cpu_id] > 0) return 0;
    const rem_raw = uk_meta_get_fuel();
    const armed = det.cpu_armed_fuel[cpu_id];
    if (rem_raw >= 0) {
        const rem: u64 = @intCast(rem_raw);
        if (rem < armed) {
            const used = armed - rem;
            det.vtime_ns +|= used *| det.fuel_ns_per_unit;
            det.cpu_armed_fuel[cpu_id] = rem;
            det.cpu_last_quantum[cpu_id] -|= used;
            return used;
        }
    }
    return 0;
}

/// Safe read of `struct kw_cpu::icount` (offset 32 on both wasm32 and wasm64).
fn detReadKwCpuIcount(vm: *KwW2cVm, cpu_addr: u64) u64 {
    const mem = vm.env.mem orelse return 0;
    const msz = uk_meta_mem_size(mem);
    if (cpu_addr > msz or msz - cpu_addr < 40) return 0;
    return memReadU64(vm, cpu_addr + 32);
}

fn detIcountEnter(cpu_addr: u64) callconv(.c) void {
    const vm = tls_vm orelse return;
    const det = detEnabled(vm) orelse return;
    const cpu = vm.cpu_id;
    if (cpu >= KW_MAX_CPUS) return;
    const depth = det.cpu_icount_depth[cpu];
    if (depth == 0) {
        _ = detChargePartialFuel(cpu, det);
        det.cpu_icount_saved_fuel[cpu] = det.cpu_armed_fuel[cpu];
        det.cpu_armed_fuel[cpu] = 0;
        uk_meta_set_fuel(std.math.maxInt(i64));
        det.cpu_icount_start[cpu] = if (cpu_addr != 0) detReadKwCpuIcount(vm, cpu_addr) else 0;
    }
    det.cpu_icount_depth[cpu] = depth + 1;
}

fn detIcountExit(cpu_addr: u64) callconv(.c) void {
    const vm = tls_vm orelse return;
    const det = detEnabled(vm) orelse return;
    const cpu = vm.cpu_id;
    if (cpu >= KW_MAX_CPUS) return;
    if (det.cpu_icount_depth[cpu] == 0) return;
    det.cpu_icount_depth[cpu] -= 1;
    if (det.cpu_icount_depth[cpu] > 0) return;

    const saved = det.cpu_icount_saved_fuel[cpu];
    var retired: u64 = 0;
    if (cpu_addr != 0) {
        const ic1 = detReadKwCpuIcount(vm, cpu_addr);
        retired = ic1 -% det.cpu_icount_start[cpu];
    }

    if (retired == 0) {
        det.cpu_armed_fuel[cpu] = saved;
        uk_meta_set_fuel(@intCast(saved));
        return;
    }

    det.vtime_ns +|= retired *| det.fuel_ns_per_unit;
    det.cpu_last_quantum[cpu] -|= retired;
    if (retired < saved) {
        const left = saved - retired;
        det.cpu_armed_fuel[cpu] = left;
        uk_meta_set_fuel(@intCast(left));
    } else {
        det.cpu_armed_fuel[cpu] = 0;
        detFuelExhausted();
    }
}

fn detWakeCpu0IfIrqPending(vm: *const KwW2cVm, det: *DetState) void {
    if (det.cpu_state[0] != DET_CPU_SLEEPING) return;
    if (vm.irq_word_addr == 0) return;
    const mem = vm.env.mem orelse return;
    const msz = uk_meta_mem_size(mem);
    if (vm.irq_word_addr + 4 > msz) return;
    const irq_p: *const u32 = @ptrCast(@alignCast(uk_meta_mem_data(mem) + @as(usize, @intCast(vm.irq_word_addr))));
    if (@atomicLoad(u32, irq_p, .acquire) != 0) {
        det.cpu_state[0] = DET_CPU_RUNNABLE;
        det.cpu_wake_ns[0] = std.math.maxInt(u64);
    }
}

fn detWaitForTurn(vm: *KwW2cVm, det: *DetState) void {
    while (true) {
        checkExitRequested(vm);
        const cur = @atomicLoad(u32, &det.turn_cpu, .acquire);
        if (cur == vm.cpu_id) return;
        _ = uk_meta_futex_wait32(@ptrCast(&det.turn_cpu), cur, 50_000_000);
    }
}

fn detPickNextCpu(det: *DetState, from_cpu: u32, runnable: []const u32) u32 {
    if (runnable.len == 1) return runnable[0];
    if (det.schedule != 0) {
        const idx = splitMix64(&det.sched_rng) % runnable.len;
        return runnable[idx];
    }
    // Deterministic round-robin: first runnable CPU strictly after from_cpu, wrapping around.
    for (runnable) |c_id| {
        if (c_id > from_cpu) return c_id;
    }
    return runnable[0];
}

fn detScheduleNext(vm: *KwW2cVm, det: *DetState, handoff_on_death: bool) void {
    const self_cpu = vm.cpu_id;

    // 1. Wake CPU 0 if an IPI / host IRQ is already pending in wasm_host_irqs.
    detWakeCpu0IfIrqPending(vm, det);

    // 2. Wake any sleeping/waiting CPU whose virtual timer or cluster socket is ready.
    if (clusterEnabled(vm)) |cl| {
        clusterMaterializeDue(vm, det, cl);
    }
    for (0..KW_MAX_CPUS) |ci| {
        if ((det.active_mask & (@as(u64, 1) << @as(u6, @intCast(ci)))) == 0) continue;
        const st = det.cpu_state[ci];
        if ((st == DET_CPU_SLEEPING or st == DET_CPU_ATOMIC_WAIT) and det.cpu_wake_ns[ci] <= det.vtime_ns) {
            if (st == DET_CPU_ATOMIC_WAIT) det.cpu_wait_result[ci] = 2; // timed-out
            det.cpu_state[ci] = DET_CPU_RUNNABLE;
            det.cpu_wake_ns[ci] = std.math.maxInt(u64);
        } else if (st == DET_CPU_SOCK_WAIT) {
            var ready = det.cpu_wake_ns[ci] <= det.vtime_ns;
            if (!ready) {
                if (clusterEnabled(vm)) |cl| {
                    const hfd = det.cpu_wait_hfd[ci];
                    if (hfd == -2) {
                        ready = @as(u32, @truncate(cl.rx_delivered_seq)) != det.cpu_wait_hev[ci];
                    } else if (hfd >= 0 and hfd < @as(i32, CLUSTER_MAX_SOCKS)) {
                        ready = clusterSockPollRevents(&cl.socks[@intCast(hfd)], det.cpu_wait_hev[ci]) != 0;
                    }
                }
            }
            if (ready) {
                det.cpu_state[ci] = DET_CPU_RUNNABLE;
                det.cpu_wake_ns[ci] = std.math.maxInt(u64);
                det.cpu_wait_hfd[ci] = -1;
            }
        }
    }

    // 3. Collect all runnable active CPUs.
    var runnable_buf: [KW_MAX_CPUS]u32 = undefined;
    var n_runnable: usize = 0;
    for (0..KW_MAX_CPUS) |ci| {
        if ((det.active_mask & (@as(u64, 1) << @as(u6, @intCast(ci)))) == 0) continue;
        if (det.cpu_state[ci] == DET_CPU_RUNNABLE) {
            runnable_buf[n_runnable] = @intCast(ci);
            n_runnable += 1;
        }
    }

    // 4. If nobody is runnable, fast-forward virtual time to the earliest timer deadline
    //    (in cluster mode, respecting the CMB safe horizon via clusterSync).
    while (n_runnable == 0) {
        var min_wake: u64 = std.math.maxInt(u64);
        var any_sock_wait = false;
        for (0..KW_MAX_CPUS) |ci| {
            if ((det.active_mask & (@as(u64, 1) << @as(u6, @intCast(ci)))) == 0) continue;
            const st = det.cpu_state[ci];
            if ((st == DET_CPU_SLEEPING or st == DET_CPU_ATOMIC_WAIT or st == DET_CPU_SOCK_WAIT) and det.cpu_wake_ns[ci] < min_wake) {
                min_wake = det.cpu_wake_ns[ci];
            }
            if (st == DET_CPU_SOCK_WAIT) any_sock_wait = true;
        }
        if (clusterEnabled(vm)) |cl| {
            const next_rx = clusterNextRxTime(cl);
            const target = @min(min_wake, next_rx);
            if (target == std.math.maxInt(u64) and !any_sock_wait) break;
            if (target > cl.horizon_ns or (any_sock_wait and target == std.math.maxInt(u64))) {
                clusterSync(vm, det, cl, true, target, false, 0);
                if (cl.exited_notified != 0) break;
                clusterMaterializeDue(vm, det, cl);
            } else {
                if (target > det.vtime_ns) det.vtime_ns = target;
                clusterMaterializeDue(vm, det, cl);
            }
            for (0..KW_MAX_CPUS) |ci| {
                if ((det.active_mask & (@as(u64, 1) << @as(u6, @intCast(ci)))) == 0) continue;
                const st = det.cpu_state[ci];
                if ((st == DET_CPU_SLEEPING or st == DET_CPU_ATOMIC_WAIT) and det.cpu_wake_ns[ci] <= det.vtime_ns) {
                    if (st == DET_CPU_ATOMIC_WAIT) det.cpu_wait_result[ci] = 2;
                    det.cpu_state[ci] = DET_CPU_RUNNABLE;
                    det.cpu_wake_ns[ci] = std.math.maxInt(u64);
                    runnable_buf[n_runnable] = @intCast(ci);
                    n_runnable += 1;
                } else if (st == DET_CPU_SOCK_WAIT) {
                    var ready = det.cpu_wake_ns[ci] <= det.vtime_ns;
                    if (!ready) {
                        const hfd = det.cpu_wait_hfd[ci];
                        if (hfd == -2) {
                            ready = @as(u32, @truncate(cl.rx_delivered_seq)) != det.cpu_wait_hev[ci];
                        } else if (hfd >= 0 and hfd < @as(i32, CLUSTER_MAX_SOCKS)) {
                            ready = clusterSockPollRevents(&cl.socks[@intCast(hfd)], det.cpu_wait_hev[ci]) != 0;
                        }
                    }
                    if (ready) {
                        det.cpu_state[ci] = DET_CPU_RUNNABLE;
                        det.cpu_wake_ns[ci] = std.math.maxInt(u64);
                        det.cpu_wait_hfd[ci] = -1;
                        runnable_buf[n_runnable] = @intCast(ci);
                        n_runnable += 1;
                    }
                }
            }
            continue;
        } else {
            if (min_wake == std.math.maxInt(u64)) break;
            if (min_wake > det.vtime_ns) det.vtime_ns = min_wake;
        }
        for (0..KW_MAX_CPUS) |ci| {
            if ((det.active_mask & (@as(u64, 1) << @as(u6, @intCast(ci)))) == 0) continue;
            const st = det.cpu_state[ci];
            if ((st == DET_CPU_SLEEPING or st == DET_CPU_ATOMIC_WAIT) and det.cpu_wake_ns[ci] <= det.vtime_ns) {
                if (st == DET_CPU_ATOMIC_WAIT) det.cpu_wait_result[ci] = 2;
                det.cpu_state[ci] = DET_CPU_RUNNABLE;
                det.cpu_wake_ns[ci] = std.math.maxInt(u64);
                runnable_buf[n_runnable] = @intCast(ci);
                n_runnable += 1;
            }
        }
        break;
    }

    if (n_runnable == 0) {
        if (handoff_on_death) {
            @atomicStore(u32, &det.turn_cpu, 0, .release);
            _ = uk_meta_futex_wake32(@ptrCast(&det.turn_cpu), KW_MAX_CPUS);
            return;
        }
        writeStderr("rekernel-det: deadlock detected (all active CPUs blocked with no timers)\n");
        if (vm.smp_ctrl) |sc| {
            sc.exit_code = 253;
            @atomicStore(i32, &sc.exit_requested, 1, .release);
        }
        @atomicStore(u32, &det.turn_cpu, 0, .release);
        _ = uk_meta_futex_wake32(@ptrCast(&det.turn_cpu), KW_MAX_CPUS);
        if (vm.is_secondary) c._exit(253);
        vm.exit_code = 253;
        uk_meta_exit_longjmp(RUN_EXITED, 253);
    }

    const next_cpu = detPickNextCpu(det, self_cpu, runnable_buf[0..n_runnable]);
    if (!handoff_on_death and next_cpu == self_cpu) {
        return;
    }

    @atomicStore(u32, &det.turn_cpu, next_cpu, .release);
    _ = uk_meta_futex_wake32(@ptrCast(&det.turn_cpu), KW_MAX_CPUS);

    if (!handoff_on_death) {
        detWaitForTurn(vm, det);
    }
}

fn detComputeStateHash(vm: *const KwW2cVm, det: *const DetState, exit_code: c_int) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var meta_buf: [36]u8 = undefined;
    std.mem.writeInt(u64, meta_buf[0..8], det.vtime_ns, .little);
    std.mem.writeInt(u64, meta_buf[8..16], det.steps, .little);
    std.mem.writeInt(u64, meta_buf[16..24], det.prng_state, .little);
    std.mem.writeInt(u64, meta_buf[24..32], det.sched_rng, .little);
    std.mem.writeInt(i32, meta_buf[32..36], @intCast(exit_code), .little);
    hasher.update(&meta_buf);

    // Hash all non-zero 4 KiB pages in guest RAM [0, vm.ram_bytes).
    // Skipping all-zero 4 KiB pages guarantees identical hashes across macOS
    // (16 KiB host pages) and Linux (4 KiB host pages)!
    if (vm.mem_data) |base| {
        const ram_bytes: usize = @intCast(@min(vm.ram_bytes, vm.mem_size));
        var off: usize = 0;
        while (off + 4096 <= ram_bytes) : (off += 4096) {
            const page = base[off .. off + 4096];
            const words: [*]const u64 = @ptrCast(@alignCast(page.ptr));
            var acc: u64 = 0;
            for (0..512) |wi| {
                acc |= words[wi];
            }
            if (acc != 0) {
                var off_le: [8]u8 = undefined;
                std.mem.writeInt(u64, &off_le, @intCast(off), .little);
                hasher.update(&off_le);
                hasher.update(page);
            }
        }
        if (g_a64_arena_mapped and uk_meta_has_a64_app() != 0) {
            const a_base = uk_meta_a64_arena_base();
            const a_size = uk_meta_a64_arena_size();
            if (a_base + a_size <= vm.mem_size) {
                var aoff: usize = @intCast(a_base);
                const aend: usize = @intCast(a_base + a_size);
                while (aoff + 4096 <= aend) : (aoff += 4096) {
                    const page = base[aoff .. aoff + 4096];
                    const words: [*]const u64 = @ptrCast(@alignCast(page.ptr));
                    var acc: u64 = 0;
                    for (0..512) |wi| acc |= words[wi];
                    if (acc != 0) {
                        var off_le: [8]u8 = undefined;
                        std.mem.writeInt(u64, &off_le, @intCast(aoff), .little);
                        hasher.update(&off_le);
                        hasher.update(page);
                    }
                }
            }
        }
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn detPrintHash(tag: []const u8, digest: [32]u8, det: *const DetState, exit_code: c_int) void {
    const hex = std.fmt.bytesToHex(digest, .lower);
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s}={s} steps={d} vtime_ns={d} exit={d}\n", .{
        tag,
        hex,
        det.steps,
        det.vtime_ns,
        exit_code,
    }) catch return;
    writeStderr(line);
}

fn detFuelExhausted() callconv(.c) void {
    const vm = tls_vm orelse {
        uk_meta_set_fuel(std.math.maxInt(i64));
        return;
    };
    const det = detEnabled(vm) orelse {
        uk_meta_set_fuel(std.math.maxInt(i64));
        return;
    };
    checkExitRequested(vm);
    const cpu = vm.cpu_id;
    const used = det.cpu_armed_fuel[cpu];
    det.vtime_ns +|= used *| det.fuel_ns_per_unit;
    det.cpu_armed_fuel[cpu] = 0;
    det.cpu_last_quantum[cpu] -|= used;

    const full_step = (det.cpu_last_quantum[cpu] == 0);
    if (full_step) {
        det.steps += 1;
        det.cpu_last_quantum[cpu] = detNextQuantum(det);
    }

    if (clusterEnabled(vm)) |cl| {
        clusterMaterializeDue(vm, det, cl);
        const ns_per = @max(@as(u64, 1), det.fuel_ns_per_unit);
        if (det.vtime_ns +| ns_per > cl.horizon_ns) {
            clusterSync(vm, det, cl, false, det.vtime_ns, false, 0);
        }
    }

    detArmFuel(vm, det, cpu);

    if (full_step) {
        if (det.keyframe_every > 0 and (det.steps % det.keyframe_every) == 0) {
            const digest = detComputeStateHash(vm, det, 0);
            detPrintHash("REKERNEL_DET_KEYFRAME", digest, det, 0);
        }
        detScheduleNext(vm, det, false);
    }
}

fn detAtomicWait32(_: ?*anyopaque, addr: u64, expected: u32, timeout_ns: i64) callconv(.c) u32 {
    const vm = tls_vm orelse return 2;
    const det = detEnabled(vm) orelse return 2;
    const base = vm.mem_data orelse return 2;
    const ptr: *const u32 = @ptrCast(@alignCast(base + @as(usize, @intCast(addr))));
    if (@atomicLoad(u32, ptr, .acquire) != expected) return 1;
    if (timeout_ns == 0) return 2;

    const cpu = vm.cpu_id;
    _ = detChargePartialFuel(cpu, det);
    det.cpu_state[cpu] = DET_CPU_ATOMIC_WAIT;
    det.cpu_wait_addr[cpu] = addr;
    det.cpu_wait_expected[cpu] = expected;
    det.cpu_wait_width[cpu] = 4;
    det.cpu_wake_ns[cpu] = if (timeout_ns > 0) det.vtime_ns +| @as(u64, @intCast(timeout_ns)) else std.math.maxInt(u64);
    det.cpu_wait_result[cpu] = 0;

    detScheduleNext(vm, det, false);
    return det.cpu_wait_result[cpu];
}

fn detAtomicWait64(_: ?*anyopaque, addr: u64, expected: u64, timeout_ns: i64) callconv(.c) u32 {
    const vm = tls_vm orelse return 2;
    const det = detEnabled(vm) orelse return 2;
    const base = vm.mem_data orelse return 2;
    const ptr: *const u64 = @ptrCast(@alignCast(base + @as(usize, @intCast(addr))));
    if (@atomicLoad(u64, ptr, .acquire) != expected) return 1;
    if (timeout_ns == 0) return 2;

    const cpu = vm.cpu_id;
    _ = detChargePartialFuel(cpu, det);
    det.cpu_state[cpu] = DET_CPU_ATOMIC_WAIT;
    det.cpu_wait_addr[cpu] = addr;
    det.cpu_wait_expected[cpu] = expected;
    det.cpu_wait_width[cpu] = 8;
    det.cpu_wake_ns[cpu] = if (timeout_ns > 0) det.vtime_ns +| @as(u64, @intCast(timeout_ns)) else std.math.maxInt(u64);
    det.cpu_wait_result[cpu] = 0;

    detScheduleNext(vm, det, false);
    return det.cpu_wait_result[cpu];
}

fn detAtomicNotify(_: ?*anyopaque, addr: u64, count: u32) callconv(.c) u32 {
    const vm = tls_vm orelse return 0;
    const det = detEnabled(vm) orelse return 0;
    if (count == 0) return 0;
    var woken: u32 = 0;
    // Also wake CPU 0 if it is sleeping in poll_oneoff on wasm_host_irqs!
    if (vm.irq_word_addr != 0 and addr == vm.irq_word_addr and det.cpu_state[0] == DET_CPU_SLEEPING) {
        det.cpu_state[0] = DET_CPU_RUNNABLE;
        det.cpu_wake_ns[0] = std.math.maxInt(u64);
        woken += 1;
        if (woken >= count) return woken;
    }
    for (0..KW_MAX_CPUS) |ci| {
        if ((det.active_mask & (@as(u64, 1) << @as(u6, @intCast(ci)))) == 0) continue;
        if (det.cpu_state[ci] == DET_CPU_ATOMIC_WAIT and det.cpu_wait_addr[ci] == addr) {
            det.cpu_state[ci] = DET_CPU_RUNNABLE;
            det.cpu_wake_ns[ci] = std.math.maxInt(u64);
            det.cpu_wait_result[ci] = 0; // ok (notified)
            woken += 1;
            if (woken >= count) break;
        }
    }
    return woken;
}

// ---- WASI preview1 imports ----

fn hostClockNs(clk: c.clockid_t) u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(clk, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn guestMonoNs(vm: *const KwW2cVm) u64 {
    if (detEnabled(vm)) |det| {
        const used = detChargePartialFuel(vm.cpu_id, det);
        if (used == 0) det.vtime_ns +|= 10;
        return det.vtime_ns;
    }
    const now = hostClockNs(c.CLOCK.MONOTONIC);
    if (vm.mono_snap_ns == 0) return now;
    const delta = if (now >= vm.mono_base_host_ns) now - vm.mono_base_host_ns else 0;
    return vm.mono_snap_ns + delta;
}

fn checkExitRequested(vm: *KwW2cVm) void {
    if (@atomicLoad(i32, &vm.stop_requested, .acquire) != 0) {
        uk_meta_exit_longjmp(RUN_STOPPED, 0);
    }
    if (cfg.is_smp) {
        if (vm.smp_ctrl) |sc| {
            if (@atomicLoad(i32, &sc.exit_requested, .acquire) != 0) {
                if (sc.trap_code != 0) uk_meta_exit_longjmp(RUN_TRAPPED, sc.trap_code);
                uk_meta_exit_longjmp(RUN_EXITED, sc.exit_code);
            }
        }
    }
}

fn wakeVm(vm: *KwW2cVm) void {
    if (vm.wake_pipe[1] >= 0) {
        var b: [1]u8 = .{1};
        _ = c.write(vm.wake_pipe[1], &b, 1);
    }
}

/// Have the first process look at checkExitRequested(), wherever it waits.
fn wakeToExit(vm: *KwW2cVm) void {
    if (cfg.is_smp) {
        if (vm.env.mem) |mem| {
            if (vm.irq_word_addr != 0 and vm.irq_word_addr + 4 <= uk_meta_mem_size(mem)) {
                const irq_p: *u32 = @ptrCast(@alignCast(uk_meta_mem_data(mem) + @as(usize, @intCast(vm.irq_word_addr))));
                _ = @atomicRmw(u32, irq_p, .Or, 1 << 7, .release);
                _ = uk_meta_atomic_notify(mem, vm.irq_word_addr, 1);
            }
        }
    }
    wakeVm(vm);
}

fn drainWakePipe(vm: *KwW2cVm) void {
    if (vm.wake_pipe[0] < 0) return;
    var tmp: [64]u8 = undefined;
    while (c.read(vm.wake_pipe[0], &tmp, tmp.len) > 0) {}
}

export fn w2c_wasi__snapshot__preview1_args_sizes_get(w: *W2cWasi, argc_out: u32, buf_size_out: u32) callconv(.c) u32 {
    const vm = w.vm.?;
    const cmd = vm.cmdline.slice();
    const sz: u32 = @intCast("vmlinux".len + 1 + cmd.len + 1);
    memWriteU32(vm, argc_out, 2);
    memWriteU32(vm, buf_size_out, sz);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_args_get(w: *W2cWasi, argv_ptr: u32, buf_ptr: u32) callconv(.c) u32 {
    const vm = w.vm.?;
    const a0 = "vmlinux\x00";
    const cmd = vm.cmdline.slice();
    memWriteU32(vm, argv_ptr, buf_ptr);
    @memcpy(memPtr(vm, buf_ptr, a0.len)[0..a0.len], a0);
    const p1: u32 = buf_ptr + @as(u32, @intCast(a0.len));
    memWriteU32(vm, argv_ptr + 4, p1);
    const dst = memPtr(vm, p1, cmd.len + 1);
    @memcpy(dst[0..cmd.len], cmd);
    dst[cmd.len] = 0;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_clock_time_get(w: *W2cWasi, id: u32, _: u64, out_ptr: u32) callconv(.c) u32 {
    const vm = w.vm.?;
    checkExitRequested(vm);
    const ns: u64 = if (detEnabled(vm)) |det| blk: {
        const used = detChargePartialFuel(vm.cpu_id, det);
        if (used == 0) det.vtime_ns +|= 10;
        if (id == WASI_CLOCK_REALTIME) {
            break :blk det.epoch_ns +| det.vtime_ns;
        } else if (id <= 3) {
            break :blk det.vtime_ns;
        } else {
            return WASI_EINVAL;
        }
    } else if (id == WASI_CLOCK_REALTIME)
        hostClockNs(c.CLOCK.REALTIME)
    else if (id <= 3)
        guestMonoNs(vm)
    else
        return WASI_EINVAL;
    memWriteU64(vm, out_ptr, ns);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_random_get(w: *W2cWasi, buf_ptr: u32, buf_len: u32) callconv(.c) u32 {
    const vm = w.vm.?;
    const dst = memPtr(vm, buf_ptr, buf_len);
    if (detEnabled(vm)) |det| {
        var off: usize = 0;
        while (off < buf_len) {
            var v = splitMix64(&det.prng_state);
            const rem = buf_len - off;
            const take = @min(rem, 8);
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes, v, .little);
            _ = &v;
            @memcpy(dst[off .. off + take], bytes[0..take]);
            off += take;
        }
        return WASI_ESUCCESS;
    }
    if (is_linux) {
        var off: usize = 0;
        while (off < buf_len) {
            const n = getrandom(dst + off, buf_len - off, 0);
            if (n < 0) {
                if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
                return WASI_EINVAL;
            }
            off += @intCast(n);
        }
    } else {
        arc4random_buf(dst, buf_len);
    }
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_write(
    w: *W2cWasi,
    fd: u32,
    iovs_ptr: u32,
    iovs_len: u32,
    nwritten_ptr: u32,
) callconv(.c) u32 {
    const vm = w.vm.?;
    if (fd != 1 and fd != 2) return WASI_EBADF;
    const host_fd: c_int = if (fd == 1) 1 else 2;
    var total: u32 = 0;
    for (0..iovs_len) |i| {
        const p = memReadU32(vm, iovs_ptr + @as(u64, i) * 8);
        const len = memReadU32(vm, iovs_ptr + @as(u64, i) * 8 + 4);
        if (len == 0) continue;
        const src = memPtr(vm, p, len);
        if (vm.console_write) |cb| {
            cb(vm.console_ctx, src, len);
            total += len;
        } else {
            var off: usize = 0;
            while (off < len) {
                const n = c.write(host_fd, src + off, len - off);
                if (n < 0) {
                    if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
                    break;
                }
                off += @intCast(n);
            }
            total += @intCast(off);
        }
    }
    memWriteU32(vm, nwritten_ptr, total);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_read(
    w: *W2cWasi,
    fd: u32,
    iovs_ptr: u32,
    iovs_len: u32,
    nread_ptr: u32,
) callconv(.c) u32 {
    const vm = w.vm.?;
    var total: u32 = 0;
    if (fd == 0) {
        if (vm.stdin_fd < 0) {
            memWriteU32(vm, nread_ptr, 0);
            return WASI_EAGAIN;
        }
        var pfd = [_]c.pollfd{.{ .fd = vm.stdin_fd, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&pfd, 1, 0) <= 0 or (pfd[0].revents & c.POLL.IN) == 0) {
            memWriteU32(vm, nread_ptr, 0);
            return WASI_EAGAIN;
        }
        for (0..iovs_len) |i| {
            const p = memReadU32(vm, iovs_ptr + @as(u64, i) * 8);
            const len = memReadU32(vm, iovs_ptr + @as(u64, i) * 8 + 4);
            if (len == 0) continue;
            const n = c.read(vm.stdin_fd, memPtr(vm, p, len), len);
            if (n <= 0) break;
            total += @intCast(n);
            if (@as(u32, @intCast(n)) < len) break;
        }
        memWriteU32(vm, nread_ptr, total);
        return if (total > 0) WASI_ESUCCESS else WASI_EAGAIN;
    }

    if (fd < 4 or fd >= 4 + MAX_OPEN_FILES or !vm.files[fd - 4].used) return WASI_EBADF;
    const f = &vm.files[fd - 4];
    const initrd = vm.initrd orelse return WASI_EBADF;
    for (0..iovs_len) |i| {
        const p = memReadU32(vm, iovs_ptr + @as(u64, i) * 8);
        const len = memReadU32(vm, iovs_ptr + @as(u64, i) * 8 + 4);
        const avail = vm.initrd_len - f.pos;
        const take: usize = @min(@as(usize, len), avail);
        if (take > 0) {
            @memcpy(memPtr(vm, p, take)[0..take], initrd[f.pos .. f.pos + take]);
            f.pos += take;
            total += @intCast(take);
        }
        if (take < len) break;
    }
    memWriteU32(vm, nread_ptr, total);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_close(w: *W2cWasi, fd: u32) callconv(.c) u32 {
    const vm = w.vm.?;
    if (fd < 4 or fd >= 4 + MAX_OPEN_FILES or !vm.files[fd - 4].used) return WASI_EBADF;
    vm.files[fd - 4].used = false;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_filestat_get(w: *W2cWasi, fd: u32, buf_ptr: u32) callconv(.c) u32 {
    const vm = w.vm.?;
    const buf = memPtr(vm, buf_ptr, 64);
    @memset(buf[0..64], 0);
    if (fd <= 2) {
        buf[16] = WASI_FILETYPE_CHARACTER_DEVICE;
        memWriteU64(vm, buf_ptr + 24, 1);
        return WASI_ESUCCESS;
    }
    if (fd == 3) {
        buf[16] = WASI_FILETYPE_DIRECTORY;
        memWriteU64(vm, buf_ptr + 24, 1);
        return WASI_ESUCCESS;
    }
    if (fd >= 4 and fd < 4 + MAX_OPEN_FILES and vm.files[fd - 4].used) {
        buf[16] = WASI_FILETYPE_REGULAR_FILE;
        memWriteU64(vm, buf_ptr + 24, 1);
        memWriteU64(vm, buf_ptr + 32, vm.initrd_len);
        return WASI_ESUCCESS;
    }
    return WASI_EBADF;
}

export fn w2c_wasi__snapshot__preview1_fd_prestat_get(w: *W2cWasi, fd: u32, buf_ptr: u32) callconv(.c) u32 {
    const vm = w.vm.?;
    if (fd != 3) return WASI_EBADF;
    memWriteU32(vm, buf_ptr, 0);
    memWriteU32(vm, buf_ptr + 4, 1);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_prestat_dir_name(
    w: *W2cWasi,
    fd: u32,
    path_ptr: u32,
    path_len: u32,
) callconv(.c) u32 {
    const vm = w.vm.?;
    if (fd != 3) return WASI_EBADF;
    if (path_len >= 1) memPtr(vm, path_ptr, 1)[0] = '/';
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_path_open(
    w: *W2cWasi,
    dirfd: u32,
    _: u32,
    path_ptr: u32,
    path_len: u32,
    oflags: u32,
    _: u64,
    _: u64,
    _: u32,
    opened_fd_ptr: u32,
) callconv(.c) u32 {
    const vm = w.vm.?;
    if (dirfd != 3) return WASI_EBADF;
    if ((oflags & (WASI_OFLAGS_CREAT | WASI_OFLAGS_TRUNC)) != 0) return WASI_EROFS;
    if ((oflags & WASI_OFLAGS_DIRECTORY) != 0) return WASI_ENOTDIR;

    const raw = memPtr(vm, path_ptr, path_len)[0..path_len];
    var p = raw;
    while (p.len > 0) {
        if (p[0] == '/') {
            p = p[1..];
        } else if (p.len > 1 and p[0] == '.' and p[1] == '/') {
            p = p[2..];
        } else break;
    }
    if (vm.initrd == null or vm.initrd_len == 0 or !std.mem.eql(u8, p, "initrd")) return WASI_ENOENT;

    for (0..MAX_OPEN_FILES) |i| {
        if (!vm.files[i].used) {
            vm.files[i] = .{ .used = true, .pos = 0 };
            memWriteU32(vm, opened_fd_ptr, @intCast(4 + i));
            return WASI_ESUCCESS;
        }
    }
    return WASI_EINVAL;
}

export fn w2c_wasi__snapshot__preview1_poll_oneoff(
    w: *W2cWasi,
    in_ptr: u32,
    out_ptr: u32,
    nsubs: u32,
    nevents_ptr: u32,
) callconv(.c) u32 {
    const vm = w.vm.?;
    checkExitRequested(vm);

    var has_clock = false;
    var wait_ns: u64 = std.math.maxInt(u64);
    var clock_ud: u64 = 0;
    var has_stdin = false;
    var stdin_ud: u64 = 0;

    for (0..nsubs) |i| {
        const b: u64 = in_ptr + @as(u64, i) * 48;
        const ud = memReadU64(vm, b);
        const tag = memPtr(vm, b + 8, 1)[0];
        if (tag == WASI_EVENTTYPE_CLOCK) {
            const clk_id = memReadU32(vm, b + 16);
            const timeout = memReadU64(vm, b + 24);
            const flags = memReadU16(vm, b + 40);
            var rel = timeout;
            if ((flags & WASI_SUBCLOCKFLAGS_ABSTIME) != 0) {
                const now = if (detEnabled(vm)) |det|
                    (if (clk_id == WASI_CLOCK_REALTIME) det.epoch_ns +| det.vtime_ns else det.vtime_ns)
                else if (clk_id == WASI_CLOCK_REALTIME)
                    hostClockNs(c.CLOCK.REALTIME)
                else
                    guestMonoNs(vm);
                rel = if (timeout <= now) 0 else timeout - now;
            }
            if (!has_clock or rel < wait_ns) {
                has_clock = true;
                wait_ns = rel;
                clock_ud = ud;
            }
        } else if (tag == WASI_EVENTTYPE_FD_READ) {
            const fd = memReadU32(vm, b + 16);
            if (fd == 0 and vm.stdin_fd >= 0) {
                has_stdin = true;
                stdin_ud = ud;
            }
        }
    }

    var pending_irq = false;
    if (vm.env.mem) |mem| {
        const msz = uk_meta_mem_size(mem);
        if (vm.irq_word_addr != 0 and vm.irq_word_addr + 4 <= msz) {
            const irq_p: *u32 = @ptrCast(@alignCast(uk_meta_mem_data(mem) + @as(usize, @intCast(vm.irq_word_addr))));
            if (@atomicLoad(u32, irq_p, .acquire) != 0) pending_irq = true;
        }
    }

    var stdin_ready = false;
    if (detEnabled(vm)) |det| {
        if (!pending_irq) {
            const cpu = vm.cpu_id;
            _ = detChargePartialFuel(cpu, det);
            if (has_clock and wait_ns > 0) {
                det.cpu_state[cpu] = DET_CPU_SLEEPING;
                det.cpu_wake_ns[cpu] = det.vtime_ns +| wait_ns;
                detScheduleNext(vm, det, false);
            } else if (!has_clock) {
                det.cpu_state[cpu] = DET_CPU_SLEEPING;
                det.cpu_wake_ns[cpu] = std.math.maxInt(u64);
                detScheduleNext(vm, det, false);
            }
        }
    } else if (!pending_irq and (has_stdin or (has_clock and wait_ns > 0) or !has_clock)) {
        if (cfg.is_smp) {
            if (has_stdin) {
                var spfd = [_]c.pollfd{.{ .fd = vm.stdin_fd, .events = c.POLL.IN, .revents = 0 }};
                if (c.poll(&spfd, 1, 0) > 0 and (spfd[0].revents & c.POLL.IN) != 0) stdin_ready = true;
            }
            if (!stdin_ready) {
                if (vm.env.mem) |mem| {
                    const msz = uk_meta_mem_size(mem);
                    if (vm.irq_word_addr != 0 and vm.irq_word_addr + 4 <= msz) {
                        var tmo: i64 = -1;
                        if (has_clock) {
                            var capped = @min(wait_ns, 60_000_000_000);
                            if (has_stdin and capped > 5_000_000) capped = 5_000_000;
                            tmo = @intCast(capped);
                        } else if (has_stdin) {
                            tmo = 5_000_000;
                        }
                        _ = uk_meta_atomic_wait32(mem, vm.irq_word_addr, 0, tmo);
                        if (has_stdin) {
                            var spfd = [_]c.pollfd{.{ .fd = vm.stdin_fd, .events = c.POLL.IN, .revents = 0 }};
                            if (c.poll(&spfd, 1, 0) > 0 and (spfd[0].revents & c.POLL.IN) != 0) stdin_ready = true;
                        }
                    }
                }
            }
        } else {
            var pfds: [2]c.pollfd = undefined;
            var npfds: c.nfds_t = 0;
            pfds[npfds] = .{ .fd = vm.wake_pipe[0], .events = c.POLL.IN, .revents = 0 };
            npfds += 1;
            if (has_stdin) {
                pfds[npfds] = .{ .fd = vm.stdin_fd, .events = c.POLL.IN, .revents = 0 };
                npfds += 1;
            }
            const ms: c_int = if (!has_clock)
                -1
            else if (wait_ns == 0)
                0
            else blk: {
                const m = (wait_ns + 999_999) / 1_000_000;
                break :blk if (m > 60_000) 60_000 else @intCast(m);
            };
            const rc = c.poll(&pfds, npfds, ms);
            if (rc > 0) {
                if ((pfds[0].revents & c.POLL.IN) != 0) drainWakePipe(vm);
                if (has_stdin and (pfds[1].revents & c.POLL.IN) != 0) stdin_ready = true;
            }
        }
    }

    checkExitRequested(vm);

    var nev: u32 = 0;
    if (stdin_ready) {
        const b: u64 = out_ptr + @as(u64, nev) * 32;
        @memset(memPtr(vm, b, 32)[0..32], 0);
        memWriteU64(vm, b, stdin_ud);
        memPtr(vm, b + 10, 1)[0] = WASI_EVENTTYPE_FD_READ;
        memWriteU64(vm, b + 16, 1);
        nev += 1;
    }
    if (nev == 0 and has_clock) {
        const b: u64 = out_ptr + @as(u64, nev) * 32;
        @memset(memPtr(vm, b, 32)[0..32], 0);
        memWriteU64(vm, b, clock_ud);
        memPtr(vm, b + 10, 1)[0] = WASI_EVENTTYPE_CLOCK;
        nev += 1;
    }
    memWriteU32(vm, nevents_ptr, nev);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_sched_yield(w: *W2cWasi) callconv(.c) u32 {
    const vm = w.vm.?;
    checkExitRequested(vm);
    if (detEnabled(vm)) |det| {
        _ = detChargePartialFuel(vm.cpu_id, det);
        detScheduleNext(vm, det, false);
    }
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_proc_exit(w: *W2cWasi, code: u32) callconv(.c) void {
    const vm = w.vm.?;
    if (cfg.is_smp and vm.is_secondary) exitMachineFromCpuProcess(vm, @intCast(code));
    vm.exit_code = @intCast(code);
    uk_meta_exit_longjmp(RUN_EXITED, @intCast(code));
}

// ---- unkernel host imports ----

const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
};

export fn w2c_unkernel_wasm_driver_console_size(uk: *W2cUnkernel) callconv(.c) u32 {
    if (uk.vm) |vm| {
        if (detEnabled(vm) != null) return (24 << 16) | 80;
    }
    var ws: Winsize = undefined;
    if (ioctl(1, TIOCGWINSZ, &ws) == 0 and ws.ws_row > 0 and ws.ws_col > 0) {
        return (@as(u32, ws.ws_row) << 16) | @as(u32, ws.ws_col);
    }
    return (24 << 16) | 80;
}

export fn w2c_unkernel_wasm_dump_stacktrace(uk: *W2cUnkernel, buf_ptr: u64, max_size: u64) callconv(.c) void {
    const vm = uk.vm orelse return;
    if (buf_ptr == 0 or max_size == 0) return;
    const cap: usize = @intCast(@min(max_size, 65536));
    const dst = memPtr(vm, buf_ptr, cap);
    var stack_lo: usize = 0;
    var stack_hi: usize = 0;
    if (vm.cur_fiber >= 0 and vm.cur_fiber < MAX_FIBERS) {
        const f = &vm.fibers[@intCast(vm.cur_fiber)];
        if (f.used and f.stack != null and f.stack_len > vm.page_size) {
            stack_lo = @intFromPtr(f.stack.?) + vm.page_size;
            stack_hi = @intFromPtr(f.stack.?) + f.stack_len;
        }
    }
    _ = uk_meta_format_backtrace(dst, cap, stack_lo, stack_hi);
}

fn snapWriteAll(fd: c_int, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

const SnapHeader = wire.SnapHeader;

fn restoreRksnap01(vm: *KwW2cVm, blob: []const u8) bool {
    const base = vm.mem_data orelse return false;
    const ram_limit: u64 = @min(@as(u64, vm.mem_mib) * 1024 * 1024, vm.mem_size);
    const hdr = wire.applyRksnap01ToBuf(blob, base[0..@intCast(ram_limit)]) orelse return false;

    vm.mono_snap_ns = hdr.mono_ns;
    vm.mono_base_host_ns = hostClockNs(c.CLOCK.MONOTONIC);
    vm.in_snapshot_resume = true;
    return true;
}

export fn w2c_unkernel_wasm_snapshot_point(
    uk: *W2cUnkernel,
    err_code: u32,
    blocker_ptr: u64,
    free_map_ptr: u64,
    free_bits: u64,
) callconv(.c) u32 {
    const vm = uk.vm.?;
    if (vm.snapshot_out_fd < 0) return 0;

    if (err_code != 0) {
        writeStderr("rekernel-host: snapshot park failed (blocker=");
        if (blocker_ptr != 0 and vm.mem_size >= 64 and blocker_ptr <= vm.mem_size - 64) {
            const p = memPtr(vm, blocker_ptr, 64);
            var n: usize = 0;
            while (n < 64 and p[n] != 0) : (n += 1) {}
            writeStderr(p[0..n]);
        } else {
            writeStderr("?");
        }
        writeStderr(")\n");
        vm.exit_code = 1;
        uk_meta_exit_longjmp(RUN_EXITED, 1);
    }

    const base = vm.mem_data orelse {
        vm.exit_code = 1;
        uk_meta_exit_longjmp(RUN_EXITED, 1);
    };
    // Strictly capture guest RAM [0, mem_mib*1MiB), never >= 4 GiB DAX windows.
    const ram_bytes: u64 = @min(@as(u64, vm.mem_mib) * 1024 * 1024, vm.mem_size);
    const total_pages: u64 = ram_bytes / 4096;

    var free_pages: u64 = 0;
    const has_free_map = (free_map_ptr != 0 and free_bits > 0 and
        free_map_ptr + ((free_bits + 63) / 64) * 8 <= vm.mem_size);
    if (has_free_map) {
        const cap_bits = @min(free_bits, total_pages);
        var pfn: u64 = 0;
        while (pfn < cap_bits) : (pfn += 1) {
            const word = memReadU64(vm, free_map_ptr + (pfn >> 6) * 8);
            if ((word & (@as(u64, 1) << @intCast(pfn & 63))) != 0) free_pages += 1;
        }
    }

    var hdr: [32]u8 = undefined;
    @memcpy(hdr[0..8], "RKRAW001");
    std.mem.writeInt(u64, hdr[8..16], ram_bytes, .little);
    std.mem.writeInt(u64, hdr[16..24], guestMonoNs(vm), .little);
    std.mem.writeInt(u64, hdr[24..32], free_pages * 4096, .little);
    if (!snapWriteAll(vm.snapshot_out_fd, &hdr)) {
        vm.exit_code = 1;
        uk_meta_exit_longjmp(RUN_EXITED, 1);
    }

    const zero_page: [4096]u8 = @splat(0);
    var pfn: u64 = 0;
    while (pfn < total_pages) {
        var is_free = false;
        if (has_free_map and pfn < free_bits) {
            const word = memReadU64(vm, free_map_ptr + (pfn >> 6) * 8);
            if ((word & (@as(u64, 1) << @intCast(pfn & 63))) != 0) is_free = true;
        }
        if (is_free) {
            if (!snapWriteAll(vm.snapshot_out_fd, &zero_page)) {
                vm.exit_code = 1;
                uk_meta_exit_longjmp(RUN_EXITED, 1);
            }
            pfn += 1;
        } else {
            // Coalesce contiguous live pages (up to 64 KiB) to minimize write() syscalls.
            const start_pfn = pfn;
            pfn += 1;
            while (pfn < total_pages and pfn - start_pfn < 16) {
                if (has_free_map and pfn < free_bits) {
                    const word = memReadU64(vm, free_map_ptr + (pfn >> 6) * 8);
                    if ((word & (@as(u64, 1) << @intCast(pfn & 63))) != 0) break;
                }
                pfn += 1;
            }
            const off: usize = @intCast(start_pfn * 4096);
            const len: usize = @intCast((pfn - start_pfn) * 4096);
            if (!snapWriteAll(vm.snapshot_out_fd, base[off .. off + len])) {
                vm.exit_code = 1;
                uk_meta_exit_longjmp(RUN_EXITED, 1);
            }
        }
    }

    _ = fsync(vm.snapshot_out_fd);
    _ = c.close(vm.snapshot_out_fd);
    vm.snapshot_out_fd = -1;
    vm.exit_code = 0;
    uk_meta_exit_longjmp(RUN_EXITED, 0);
}

// ---- kwblk: host-backed block devices (/dev/wda .. /dev/wdp) ----

export fn w2c_unkernel_wasm_driver_block_info(uk: *W2cUnkernel, dev: u32, info_ptr: u64) callconv(.c) u32 {
    const vm = uk.vm.?;
    if (dev >= vm.num_disks) return @bitCast(-KW_ENODEV);
    const info = &vm.disks[dev].info;
    const dst = memPtr(vm, info_ptr, 16);
    std.mem.writeInt(u64, dst[0..8], info.size, .little);
    std.mem.writeInt(u32, dst[8..12], info.flags, .little);
    std.mem.writeInt(u32, dst[12..16], if (info.block_size != 0) info.block_size else 512, .little);
    return 0;
}

export fn w2c_unkernel_wasm_driver_block_submit(uk: *W2cUnkernel, req_ptr: u64) callconv(.c) u32 {
    const vm = uk.vm.?;
    _ = memPtr(vm, req_ptr, 32);
    const dev = memReadU32(vm, req_ptr + 0);
    const op = memReadU32(vm, req_ptr + 4);
    const sector = memReadU64(vm, req_ptr + 8);
    const bytes = memReadU64(vm, req_ptr + 16);
    const nr_segs = memReadU32(vm, req_ptr + 24);

    if (dev >= vm.num_disks) {
        const rc: u32 = @bitCast(-KW_ENODEV);
        memWriteU32(vm, req_ptr + 28, rc);
        return rc;
    }
    const d = &vm.disks[dev];

    if ((d.info.flags & KW_W2C_BLK_F_RO) != 0 and
        (op == KWBLK_OP_WRITE or op == KWBLK_OP_DISCARD or op == KWBLK_OP_WRITE_ZEROES))
    {
        const rc: u32 = @bitCast(-KW_EROFS);
        memWriteU32(vm, req_ptr + 28, rc);
        return rc;
    }

    if (op == KWBLK_OP_FLUSH) {
        const rc: i32 = if (d.flush) |f| f(d.ctx) else 0;
        const urc: u32 = @bitCast(rc);
        memWriteU32(vm, req_ptr + 28, urc);
        return urc;
    }

    if (sector > std.math.maxInt(u64) / 512) {
        const rc: u32 = @bitCast(-KW_EIO);
        memWriteU32(vm, req_ptr + 28, rc);
        return rc;
    }
    const off = sector * 512;
    if (off > d.info.size or bytes > d.info.size - off) {
        const rc: u32 = @bitCast(-KW_EIO);
        memWriteU32(vm, req_ptr + 28, rc);
        return rc;
    }

    if (op == KWBLK_OP_DISCARD) {
        const rc: i32 = if (d.discard) |f| f(d.ctx, off, @intCast(bytes)) else -KW_EOPNOTSUPP;
        const urc: u32 = @bitCast(rc);
        memWriteU32(vm, req_ptr + 28, urc);
        return urc;
    }
    if (op == KWBLK_OP_WRITE_ZEROES) {
        const rc: i32 = if (d.write_zeroes) |f| f(d.ctx, off, @intCast(bytes)) else -KW_EOPNOTSUPP;
        const urc: u32 = @bitCast(rc);
        memWriteU32(vm, req_ptr + 28, urc);
        return urc;
    }

    if (op != KWBLK_OP_READ and op != KWBLK_OP_WRITE) {
        const rc: u32 = @bitCast(-KW_EOPNOTSUPP);
        memWriteU32(vm, req_ptr + 28, rc);
        return rc;
    }
    if (nr_segs > KWBLK_MAX_SEGS) {
        const rc: u32 = @bitCast(-KW_EINVAL);
        memWriteU32(vm, req_ptr + 28, rc);
        return rc;
    }
    _ = memPtr(vm, req_ptr, 32 + @as(usize, nr_segs) * 16);

    var cur_off = off;
    var done: u64 = 0;
    for (0..nr_segs) |i| {
        const seg_addr = memReadU64(vm, req_ptr + 32 + @as(u64, i) * 16);
        const seg_len = memReadU64(vm, req_ptr + 32 + @as(u64, i) * 16 + 8);
        if (seg_len == 0) continue;
        if (seg_len > bytes - done) {
            const rc: u32 = @bitCast(-KW_EINVAL);
            memWriteU32(vm, req_ptr + 28, rc);
            return rc;
        }
        const buf = memPtr(vm, seg_addr, @intCast(seg_len));
        const rc: i32 = if (op == KWBLK_OP_READ)
            (if (d.read) |f| f(d.ctx, cur_off, buf, @intCast(seg_len)) else -KW_EIO)
        else
            (if (d.write) |f| f(d.ctx, cur_off, buf, @intCast(seg_len)) else -KW_EROFS);
        if (rc < 0) {
            const urc: u32 = @bitCast(rc);
            memWriteU32(vm, req_ptr + 28, urc);
            return urc;
        }
        cur_off += seg_len;
        done += seg_len;
    }

    memWriteU32(vm, req_ptr + 28, 0);
    return 0;
}

export fn w2c_unkernel_wasm_driver_block_reap(_: *W2cUnkernel) callconv(.c) u64 {
    return 0;
}

// ---- kwvsock: AF_VSOCK transport ----

export fn w2c_unkernel_wasm_driver_vsock_init(uk: *W2cUnkernel, guest_cid: u32, rx_max: u32) callconv(.c) u32 {
    const vm = uk.vm.?;
    if (!vm.vsock_enabled) return @bitCast(-KW_ENODEV);
    vm.vsock_guest_cid = guest_cid;
    vm.vsock_rx_max = rx_max;
    if (vm.vsock_ops.on_init) |cb| cb(vm.vsock_ops.ctx, guest_cid, rx_max);
    return 0;
}

export fn w2c_unkernel_wasm_driver_vsock_send(uk: *W2cUnkernel, hdr_ptr: u64, data_ptr: u64, len: u32) callconv(.c) u32 {
    const vm = uk.vm.?;
    if (!vm.vsock_enabled) return @bitCast(-KW_ENODEV);
    const on_send = vm.vsock_ops.on_send orelse return @bitCast(-KW_ENODEV);
    const hdr = memPtr(vm, hdr_ptr, 44);
    const data: ?[*]const u8 = if (len > 0) memPtr(vm, data_ptr, len) else null;
    const rc = on_send(vm.vsock_ops.ctx, hdr, data, len);
    return @bitCast(rc);
}

export fn w2c_unkernel_wasm_driver_vsock_keep(_: *W2cUnkernel, _: u32, _: u32) callconv(.c) u32 {
    return 0;
}

export fn w2c_unkernel_wasm_driver_vsock_rx_len(uk: *W2cUnkernel) callconv(.c) u32 {
    const vm = uk.vm.?;
    if (!vm.vsock_enabled) return 0;
    _ = pthread_mutex_lock(&vm.vsock_mu);
    const len: u32 = if (vm.vsock_rx_head) |h| h.len else 0;
    _ = pthread_mutex_unlock(&vm.vsock_mu);
    return len;
}

export fn w2c_unkernel_wasm_driver_vsock_recv(uk: *W2cUnkernel, buf_ptr: u64, max: u32) callconv(.c) u32 {
    const vm = uk.vm.?;
    if (!vm.vsock_enabled) return 0;
    _ = pthread_mutex_lock(&vm.vsock_mu);
    const maybe_pkt = vm.vsock_rx_head;
    if (maybe_pkt) |pkt| {
        vm.vsock_rx_head = pkt.next;
        if (vm.vsock_rx_head == null) vm.vsock_rx_tail = null;
        vm.vsock_rx_count -= 1;
        vm.vsock_rx_bytes -= pkt.len;
    }
    _ = pthread_mutex_unlock(&vm.vsock_mu);

    const pkt = maybe_pkt orelse return 0;
    defer free(pkt);
    var n: u32 = 0;
    if (buf_ptr != 0 and max > 0) {
        n = @min(pkt.len, max);
        @memcpy(memPtr(vm, buf_ptr, n)[0..n], vsockPktData(pkt)[0..n]);
    }
    return n;
}

// ---- Process-Split Wasm SFI SMP ----

fn reapSmpChildren(vm: *KwW2cVm) void {
    if (!cfg.is_smp or vm.is_secondary) return;
    const sc = vm.smp_ctrl orelse return;
    @atomicStore(i32, &sc.shutdown, 1, .release);
    for (1..KW_MAX_CPUS) |i| {
        const pid = sc.cpu_pids[i];
        if (pid > 0) {
            _ = c.kill(pid, c.SIG.KILL);
            _ = waitpid(pid, null, 0);
            sc.cpu_pids[i] = 0;
        }
    }
}

/// In a child of fork(): this host process runs `cpu` from now on, and nothing of its parent's.
fn becomeCpuProcess(vm: *KwW2cVm, cpu: u32) void {
    closeHostOnlyFdsInChild();
    hnetResetKqueueAfterFork();
    // The first process waits for the CPUs that go down (wasm_uk_cpu_is_dead), but only for its
    // own children: nobody would wait for this one's.
    var ignore: c.Sigaction = std.mem.zeroes(c.Sigaction);
    ignore.handler = .{ .handler = c.SIG.IGN };
    _ = c.sigemptyset(&ignore.mask);
    _ = c.sigaction(c.SIG.CHLD, &ignore, null);
    vm.is_secondary = true;
    vm.cpu_id = cpu;
    tls_vm = vm;

    // The parent's stacks stay mapped.
    vm.fibers = @splat(.{});
    vm.fiber_hi = 0;
    vm.has_dead_fibers = false;
    vm.cur_fiber = -1;

    // fork() leaves no alternate stack for signals.
    wasm_rt_init_thread();
}

const SecondaryRunArg = struct {
    vm: *KwW2cVm,
    idle: u64,
};

fn secondaryEntryTrampoline(arg: ?*anyopaque) callconv(.c) void {
    const a: *SecondaryRunArg = @ptrCast(@alignCast(arg.?));
    if (cfg.is_snapshot and a.vm.in_snapshot_resume) {
        uk_meta_secondary_resume(a.vm.inst.?, a.idle);
    } else {
        uk_meta_secondary_entry(a.vm.inst.?, a.idle);
    }
}

export fn w2c_unkernel_wasm_init_flag(uk: *W2cUnkernel) callconv(.c) u64 {
    if (!cfg.is_smp) return 0;
    return uk_meta_init_flag_addr(uk.vm.?.inst.?);
}

export fn w2c_unkernel_wasm_cpu_count(uk: *W2cUnkernel) callconv(.c) u32 {
    if (!cfg.is_smp) return 1;
    const n = uk.vm.?.num_cpus;
    return if (n > 0) n else 1;
}

export fn w2c_unkernel_wasm_cpu_start(uk: *W2cUnkernel, cpu: u32, idle: u64) callconv(.c) u32 {
    if (!cfg.is_smp) return @bitCast(-KW_ENODEV);
    const vm = uk.vm.?;
    const sc = vm.smp_ctrl orelse return @bitCast(-KW_EINVAL);
    if (vm.is_secondary) return @bitCast(-KW_EINVAL);
    if (cpu == 0 or cpu >= vm.num_cpus or cpu >= KW_MAX_CPUS) return @bitCast(-KW_EINVAL);
    if (sc.cpu_pids[cpu] != 0) return @bitCast(-KW_EINVAL);

    if (detEnabled(vm)) |det| {
        _ = detChargePartialFuel(vm.cpu_id, det);
        det.cpu_state[cpu] = DET_CPU_RUNNABLE;
        det.cpu_wake_ns[cpu] = std.math.maxInt(u64);
        det.cpu_wait_addr[cpu] = 0;
        det.cpu_wait_result[cpu] = 0;
        det.cpu_last_quantum[cpu] = detNextQuantum(det);
        det.active_mask |= (@as(u64, 1) << @as(u6, @intCast(cpu)));
    }

    const pid = c.fork();
    if (pid < 0) {
        if (detEnabled(vm)) |det| {
            det.cpu_state[cpu] = DET_CPU_DEAD;
            det.active_mask &= ~(@as(u64, 1) << @as(u6, @intCast(cpu)));
        }
        return @bitCast(-KW_EAGAIN);
    }
    if (pid > 0) {
        sc.cpu_pids[cpu] = pid;
        return 0;
    }

    // Secondary vCPU host process (inherits MAP_SHARED Wasm memory + OS sandbox)
    if (is_linux) {
        const PR_SET_PDEATHSIG: c_int = 1;
        _ = prctl(PR_SET_PDEATHSIG, @as(c_long, @intFromEnum(c.SIG.KILL)), @as(c_long, 0), @as(c_long, 0), @as(c_long, 0));
    }
    becomeCpuProcess(vm, cpu);

    if (detEnabled(vm)) |det| {
        uk_meta_set_fuel_handler(&detFuelExhausted);
        uk_meta_set_icount_handlers(&detIcountEnter, &detIcountExit);
        uk_meta_set_det_atomic_hooks(&detAtomicWait32, &detAtomicWait64, &detAtomicNotify);
        detArmFuel(vm, det, cpu);
        detWaitForTurn(vm, det);
    }

    const child_inst = calloc(1, uk_meta_sizeof_inst()) orelse c._exit(254);
    vm.inst = child_inst;
    uk_meta_instantiate(child_inst, &vm.env, &vm.uk_env, &vm.wasi_env);

    var rarg: SecondaryRunArg = .{ .vm = vm, .idle = idle };
    var trap_code: c_int = 0;
    var exit_code: c_int = 0;
    const status = uk_meta_run_guarded(secondaryEntryTrampoline, &rarg, &trap_code, &exit_code);
    endCpuProcess(vm, status, trap_code, exit_code);
}

/// The host process of a CPU ends with what uk_meta_run_guarded() returned in it. A trap ends the
/// whole machine: the CPU went away with its locks, and with whatever others wait for.
fn endCpuProcess(vm: *KwW2cVm, status: c_int, trap_code: c_int, exit_code: c_int) noreturn {
    switch (status) {
        -1 => {
            var buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "rekernel-host: cpu {d} wasm trap {d}\n", .{ vm.cpu_id, trap_code }) catch "rekernel-host: cpu wasm trap\n";
            writeStderr(msg);
            if (vm.smp_ctrl) |sc| sc.trap_code = trap_code;
            exitMachineFromCpuProcess(vm, 254);
        },
        RUN_EXITED => c._exit(exit_code),
        RUN_TRAPPED => c._exit(254),
        else => c._exit(0),
    }
}

/// End the machine with `code`, from the host process of another CPU than the first, which returns
/// that from kw_w2c_run() where it waits next.
fn exitMachineFromCpuProcess(vm: *KwW2cVm, code: c_int) noreturn {
    if (vm.smp_ctrl) |sc| {
        sc.exit_code = code;
        @atomicStore(i32, &sc.exit_requested, 1, .release);
    }
    if (detEnabled(vm)) |det| {
        @atomicStore(u32, &det.turn_cpu, 0, .release);
        _ = uk_meta_futex_wake32(@ptrCast(&det.turn_cpu), KW_MAX_CPUS);
    }
    wakeToExit(vm);
    c._exit(code);
}

// ---- Process-Split Wasm64 COW fork() host imports (CONFIG_KW_UNIKERNEL + SMP) ----

const ForkIdleStart = struct {
    vm: *KwW2cVm,
    idle_task: u64,
};

var g_fork_idle_start: ForkIdleStart = .{ .vm = undefined, .idle_task = 0 };

fn forkIdleTrampoline() callconv(.c) void {
    const vm = g_fork_idle_start.vm;
    const idle_task = g_fork_idle_start.idle_task;
    uk_meta_secondary_entry(vm.inst.?, idle_task);
    c._exit(0);
}

fn prepareIdleFiber(f: *Fiber, task: u64) bool {
    const raw = c.mmap(null, FIBER_STACK_SIZE, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (raw == c.MAP_FAILED) return false;
    f.* = .{
        .task = task,
        .stack = raw,
        .stack_len = FIBER_STACK_SIZE,
        .used = true,
    };
    const top: usize = (@intFromPtr(raw) + FIBER_STACK_SIZE) & ~@as(usize, 15);
    if (is_arm64) {
        f.ctx.sp = top;
        f.ctx.lr = @intFromPtr(&forkIdleTrampoline);
    } else if (is_x64) {
        const sp = top - 8;
        @as(*u64, @ptrFromInt(sp)).* = 0;
        f.ctx.rsp = sp;
        f.ctx.rip = @intFromPtr(&forkIdleTrampoline);
    }
    return true;
}

export fn w2c_unkernel_wasm_uk_cow_init(uk: *W2cUnkernel, cow_start: u64, cow_size: u64) callconv(.c) u32 {
    if (!cfg.is_smp) return 0;
    const vm = uk.vm.?;
    const mem = vm.env.mem orelse return @bitCast(-KW_EINVAL);
    const rc = uk_meta_configure_cow(mem, cow_start, cow_size);
    if (c.getenv("REKERNEL_FORK_TRACE") != null) {
        var b: [128]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "[fork-trace] cow_init start=0x{x} size=0x{x} rc={d}\n", .{ cow_start, cow_size, rc }) catch "";
        writeStderr(s);
    }
    return if (rc == 0) 0 else @bitCast(-KW_EINVAL);
}

export fn w2c_unkernel_wasm_uk_cow_reset(uk: *W2cUnkernel, reset_offset: u64, reset_size: u64) callconv(.c) u32 {
    _ = uk;
    if (!cfg.is_smp) return 0;
    if (uk_meta_reset_cow(reset_offset, reset_size) == 0) return 0;
    perror("rekernel-host: cannot give a program its private memory");
    return @bitCast(-KW_EINVAL);
}

export fn w2c_unkernel_wasm_uk_fork(
    uk: *W2cUnkernel,
    child_cpu: u32,
    idle_task: u64,
    child_task: u64,
    is_child_out_ptr: u64,
) callconv(.c) u64 {
    if (!cfg.is_smp) return @bitCast(@as(i64, -KW_ENODEV));
    const vm = uk.vm.?;
    const sc = vm.smp_ctrl orelse return @bitCast(@as(i64, -KW_EINVAL));
    if (child_cpu == 0 or child_cpu >= KW_MAX_CPUS) return @bitCast(@as(i64, -KW_EINVAL));

    @atomicStore(i32, &sc.cpu_dead[child_cpu], 0, .release);

    if (detEnabled(vm)) |det| {
        _ = detChargePartialFuel(vm.cpu_id, det);
        det.cpu_state[child_cpu] = DET_CPU_RUNNABLE;
        det.cpu_wake_ns[child_cpu] = std.math.maxInt(u64);
        det.cpu_wait_addr[child_cpu] = 0;
        det.cpu_wait_result[child_cpu] = 0;
        det.cpu_last_quantum[child_cpu] = detNextQuantum(det);
        det.active_mask |= (@as(u64, 1) << @as(u6, @intCast(child_cpu)));
    }

    const pid = c.fork();
    if (pid < 0) {
        if (detEnabled(vm)) |det| {
            det.cpu_state[child_cpu] = DET_CPU_DEAD;
            det.active_mask &= ~(@as(u64, 1) << @as(u6, @intCast(child_cpu)));
        }
        return @bitCast(@as(i64, -KW_EAGAIN));
    }
    if (pid > 0) {
        // Parent & child both hold open references to every locally-open cluster socket.
        if (clusterEnabled(vm)) |cl| {
            var mask = g_cluster_local_socks;
            while (mask != 0) {
                const bit: u6 = @intCast(@ctz(mask));
                mask &= mask - 1;
                if (cl.socks[bit].state != CSOCK_FREE) {
                    cl.socks[bit].refcount +|= 1;
                }
            }
        }
        sc.cpu_pids[child_cpu] = pid;
        if (c.getenv("REKERNEL_FORK_TRACE") != null) {
            var b: [128]u8 = undefined;
            const s = std.fmt.bufPrint(&b, "[fork-trace] parent forked cpu={d} pid={d}\n", .{ child_cpu, pid }) catch "";
            writeStderr(s);
        }
        if (is_child_out_ptr != 0) memWriteU32(vm, is_child_out_ptr, 0);
        return 0;
    }

    // Forked child host process: inherits MAP_SHARED kernel/shm + MAP_PRIVATE COW user
    // globals/heap/shadow-stack + native C call stack + OS sandbox! It may outlive the process
    // that forked it, as the guest's processes do.
    becomeCpuProcess(vm, child_cpu);
    vm.fiber_hi = 2;
    vm.cur_fiber = 0;

    if (detEnabled(vm)) |det| {
        uk_meta_set_fuel_handler(&detFuelExhausted);
        uk_meta_set_icount_handlers(&detIcountEnter, &detIcountExit);
        uk_meta_set_det_atomic_hooks(&detAtomicWait32, &detAtomicWait64, &detAtomicNotify);
        detArmFuel(vm, det, child_cpu);
        detWaitForTurn(vm, det);
    }

    // Fiber 0 represents this forked child's live C stack (for child_task).
    vm.fibers[0] = .{
        .task = child_task,
        .unwind = uk_meta_get_unwind_target(),
        .used = true,
    };

    // Fiber 1 runs Linux's standard kw_secondary_entry(idle_task) -> kw_secondary_start()
    // -> cpu_startup_entry(CPUHP_AP_ONLINE_IDLE), which schedules child_task and fiberSwaps
    // directly back to fiber 0 below!
    if (!prepareIdleFiber(&vm.fibers[1], idle_task)) {
        reportCpuDead(vm, child_cpu);
        c._exit(254);
    }
    g_fork_idle_start = .{ .vm = vm, .idle_task = idle_task };
    vm.cur_fiber = 1;
    fiberSwap(&vm.fibers[0].ctx, &vm.fibers[1].ctx);

    // Resumed here when idle_task switched to child_task via wasm_arch_switch!
    vm.cur_fiber = 0;
    uk_meta_set_unwind_target(vm.fibers[0].unwind);
    if (c.getenv("REKERNEL_FORK_TRACE") != null) {
        var b: [128]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "[fork-trace] child resumed cpu={d}\n", .{child_cpu}) catch "";
        writeStderr(s);
    }
    if (is_child_out_ptr != 0) memWriteU32(vm, is_child_out_ptr, 1);
    return vm.switch_prev_result;
}

/// This process, which runs `cpu`, is about to end: others may wait for that, or for their turn.
fn reportCpuDead(vm: *KwW2cVm, cpu: u32) void {
    if (vm.smp_ctrl) |sc| {
        if (cpu > 0 and cpu < KW_MAX_CPUS) {
            @atomicStore(i32, &sc.cpu_dead[cpu], 1, .release);
        }
    }
    if (detEnabled(vm)) |det| {
        if (cpu < KW_MAX_CPUS) {
            _ = detChargePartialFuel(cpu, det);
            det.cpu_state[cpu] = DET_CPU_DEAD;
            det.cpu_wake_ns[cpu] = std.math.maxInt(u64);
            det.active_mask &= ~(@as(u64, 1) << @as(u6, @intCast(cpu)));
        }
        detScheduleNext(vm, det, true);
    }
}

export fn w2c_unkernel_wasm_uk_cpu_dead(uk: *W2cUnkernel, cpu: u32) callconv(.c) void {
    const vm = uk.vm.?;
    if (c.getenv("REKERNEL_FORK_TRACE") != null) {
        var b: [128]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "[fork-trace] cpu_dead cpu={d}\n", .{cpu}) catch "";
        writeStderr(s);
    }
    reportCpuDead(vm, cpu);
    uk_meta_pgo_flush();
    c._exit(0);
}

export fn w2c_unkernel_wasm_uk_cpu_is_dead(uk: *W2cUnkernel, cpu: u32) callconv(.c) u32 {
    const vm = uk.vm.?;
    const sc = vm.smp_ctrl orelse return 1;
    if (cpu == 0 or cpu >= KW_MAX_CPUS) return 1;
    if (@atomicLoad(i32, &sc.cpu_dead[cpu], .acquire) == 0) return 0;
    const pid = sc.cpu_pids[cpu];
    if (pid > 0) {
        _ = waitpid(pid, null, 0);
        sc.cpu_pids[cpu] = 0;
    }
    return 1;
}

export fn w2c_unkernel_wasm_stack_drop(uk: *W2cUnkernel, task: u64) callconv(.c) void {
    const vm = uk.vm.?;
    const idx = findFiber(vm, task);
    if (idx >= 0 and idx != vm.cur_fiber) {
        vm.fibers[@intCast(idx)].dead = true;
        vm.has_dead_fibers = true;
    }
}

// ---- kwdax: Zero-copy FS-DAX host imports (direct MAP_SHARED window at >= 4 GiB) ----

export fn w2c_unkernel_wasm_driver_dax_info(uk: *W2cUnkernel, idx: u32, info_ptr: u64) callconv(.c) i32 {
    const vm = uk.vm.?;
    if (idx >= vm.num_dax or !vm.dax_devs[idx].active) return -KW_ENODEV;
    const d = &vm.dax_devs[idx];
    const dst = memPtr(vm, info_ptr, 32);
    std.mem.writeInt(u64, dst[0..8], d.phys_base, .little);
    std.mem.writeInt(u64, dst[8..16], d.window_len, .little);
    std.mem.writeInt(u64, dst[16..24], d.disk_size, .little);
    std.mem.writeInt(u32, dst[24..28], d.page_size, .little);
    std.mem.writeInt(u32, dst[28..32], d.flags, .little);
    return 0;
}

fn fullFsyncFd(fd: c_int) bool {
    // Darwin fsync alone does not drain the drive's volatile cache.
    const F_FULLFSYNC: c_int = 51;
    while (true) {
        const rc: c_int = if (comptime is_macos)
            c.fcntl(fd, F_FULLFSYNC, @as(c_int, 0))
        else
            fsync(fd);
        if (rc == 0) return true;
        if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
        return false;
    }
}

export fn w2c_unkernel_wasm_driver_dax_commit(uk: *W2cUnkernel, idx: u32, tag: u64) callconv(.c) i32 {
    _ = tag;
    const vm = uk.vm.?;
    if (idx >= vm.num_dax or !vm.dax_devs[idx].active) return -KW_ENODEV;
    const d = &vm.dax_devs[idx];
    if ((d.flags & KWDAX_F_RO) != 0) return 0;
    if (d.flush_failed) return -KW_EIO;
    if (comptime is_linux) {
        // On Linux, fdatasync(fd) flushes all dirty pages of a MAP_SHARED file mapping
        // directly from the inode radix tree in O(dirty pages), avoiding a full-disk
        // msync(MS_SYNC) VMA page-table walk on every WAL commit.
        if (d.fd >= 0) {
            while (true) {
                if (fdatasync(d.fd) == 0) break;
                if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
                d.flush_failed = true;
                return -KW_EIO;
            }
        }
        return 0;
    }
    const base = vm.mem_data orelse return -KW_EIO;
    if (d.disk_size > 0) {
        while (true) {
            if (msync(@ptrCast(base + @as(usize, @intCast(d.phys_base))), @intCast(d.disk_size), MS_SYNC_FLAG) == 0) break;
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            d.flush_failed = true;
            return -KW_EIO;
        }
    }
    if (d.fd >= 0 and !fullFsyncFd(d.fd)) {
        d.flush_failed = true;
        return -KW_EIO;
    }
    return 0;
}

export fn w2c_unkernel_wasm_driver_dax_unmap(uk: *W2cUnkernel, idx: u32, off: u64, len: u64, tag: u64) callconv(.c) i32 {
    _ = tag;
    const vm = uk.vm.?;
    if (idx >= vm.num_dax or !vm.dax_devs[idx].active) return -KW_ENODEV;
    const d = &vm.dax_devs[idx];
    if ((d.flags & KWDAX_F_RO) != 0) return -KW_EROFS;
    if (off > d.disk_size or len > d.disk_size - off) return -KW_EINVAL;
    if (comptime is_linux) {
        if (len > 0 and d.fd >= 0) {
            const FALLOC_FL_KEEP_SIZE: c_int = 0x01;
            const FALLOC_FL_PUNCH_HOLE: c_int = 0x02;
            _ = fallocate(d.fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, @intCast(off), @intCast(len));
        }
    }
    return 0;
}

export fn w2c_unkernel_wasm_driver_dax_reap(_: *W2cUnkernel, _: u64) callconv(.c) i32 {
    return 0;
}

export fn w2c_unkernel_wasm_driver_dax_changed(_: *W2cUnkernel) callconv(.c) u32 {
    return 0;
}

export fn w2c_unkernel_wasm_sync_begin(_: *W2cUnkernel) callconv(.c) void {}

export fn w2c_unkernel_wasm_sync_end(_: *W2cUnkernel) callconv(.c) void {}

// ---- kw_host_jit AOT cache & pre-sandbox recorder ----

const KW_JIT_CAP_AVAILABLE: u32 = 1 << 0;
const KW_JIT_CAP_MEM32: u32 = 1 << 1;
const KW_JIT_CAP_SHARED: u32 = 1 << 3;
const KW_JIT_CAP_TABLE: u32 = 1 << 4;
const KW_JIT_CAP_SIMD: u32 = 1 << 5;
const KW_JIT_CAP_NO_GROW: u32 = 1 << 11;
const KW_JIT_MAX_MODULE_BYTES: usize = 80 * 1024;
const KW_JIT_WASM_MAGIC = [_]u8{ 0x00, 'a', 's', 'm', 0x01, 0x00, 0x00, 0x00 };

var g_jit_rec_fd: c_int = -1;
var g_jit_rec_pid: c.pid_t = 0;
var g_jit_disabled: bool = false;
var g_jit_canon_buf: [160 * 1024]u8 = undefined;

fn mkdirRecursiveZ(path: []const u8) bool {
    if (path.len == 0 or path.len >= 4000) return false;
    var buf: [4096]u8 = @splat(0);
    @memcpy(buf[0..path.len], path);
    var pos: usize = 1;
    while (pos <= path.len) : (pos += 1) {
        if (pos == path.len or buf[pos] == '/') {
            const saved = buf[pos];
            buf[pos] = 0;
            const rc = mkdir(@ptrCast(&buf), 0o755);
            if (rc != 0) {
                const e = c._errno().*;
                if (e != @intFromEnum(c.E.EXIST)) return false;
            }
            buf[pos] = saved;
        }
    }
    return true;
}

fn jitRecorderLoop(sock_fd: c_int, dir_fd: c_int) noreturn {
    var hdr: [36]u8 = undefined;
    var mod_buf: [KW_JIT_MAX_MODULE_BYTES]u8 = undefined;
    var name_buf: [80]u8 = @splat(0);
    var tmp_buf: [96]u8 = @splat(0);
    const pid = c.getpid();

    while (true) {
        if (!readAllFd(sock_fd, &hdr, hdr.len)) break;
        const expected_sha = hdr[0..32];
        const mod_len = std.mem.readInt(u32, hdr[32..36], .little);
        if (mod_len < KW_JIT_WASM_MAGIC.len or mod_len > KW_JIT_MAX_MODULE_BYTES) {
            const rej: [1]u8 = .{255};
            _ = writeAllFd(sock_fd, &rej, 1);
            break;
        }
        if (!readAllFd(sock_fd, &mod_buf, mod_len)) break;
        const payload = mod_buf[0..mod_len];
        var actual_sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(payload, &actual_sha, .{});
        if (!std.mem.eql(u8, payload[0..KW_JIT_WASM_MAGIC.len], &KW_JIT_WASM_MAGIC) or
            !std.mem.eql(u8, &actual_sha, expected_sha))
        {
            const rej: [1]u8 = .{255};
            _ = writeAllFd(sock_fd, &rej, 1);
            continue;
        }

        const hex = std.fmt.bytesToHex(actual_sha, .lower);
        const name_slice = std.fmt.bufPrint(&name_buf, "{s}.wasm\x00", .{hex}) catch {
            const rej: [1]u8 = .{255};
            _ = writeAllFd(sock_fd, &rej, 1);
            continue;
        };
        const name_z: [*:0]const u8 = @ptrCast(name_slice.ptr);
        if (faccessat(dir_fd, name_z, 0, 0) == 0) {
            const dup_ack: [1]u8 = .{0};
            if (!writeAllFd(sock_fd, &dup_ack, 1)) break;
            continue;
        }

        const tmp_slice = std.fmt.bufPrint(&tmp_buf, "{s}.wasm.tmp.{d}\x00", .{ hex, pid }) catch {
            const rej: [1]u8 = .{255};
            _ = writeAllFd(sock_fd, &rej, 1);
            continue;
        };
        const tmp_z: [*:0]const u8 = @ptrCast(tmp_slice.ptr);
        const fd = c.openat(dir_fd, tmp_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o644));
        if (fd < 0) {
            const rej: [1]u8 = .{255};
            if (!writeAllFd(sock_fd, &rej, 1)) break;
            continue;
        }
        const wrote_ok = writeAllFd(fd, payload.ptr, payload.len);
        _ = c.close(fd);
        var ack: [1]u8 = .{255};
        if (wrote_ok and renameat(dir_fd, tmp_z, dir_fd, name_z) == 0) {
            ack[0] = 1;
        }
        if (!writeAllFd(sock_fd, &ack, 1)) break;
    }
    _ = c.close(dir_fd);
    _ = c.close(sock_fd);
    c._exit(0);
}

fn spawnJitRecorder(cache_dir: []const u8) bool {
    var mod_dir_buf: [4096]u8 = @splat(0);
    const mod_dir = std.fmt.bufPrint(&mod_dir_buf, "{s}/modules", .{cache_dir}) catch return false;
    if (!mkdirRecursiveZ(mod_dir)) return false;
    mod_dir_buf[mod_dir.len] = 0;
    const dir_fd = c.open(@ptrCast(&mod_dir_buf), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (dir_fd < 0) return false;

    var pair: [2]c_int = .{ -1, -1 };
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) {
        _ = c.close(dir_fd);
        return false;
    }
    _ = c.fcntl(pair[0], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    _ = c.fcntl(pair[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(pair[0]);
        _ = c.close(pair[1]);
        _ = c.close(dir_fd);
        return false;
    }
    if (pid == 0) {
        _ = c.close(pair[0]);
        jitRecorderLoop(pair[1], dir_fd);
    }
    _ = c.close(pair[1]);
    _ = c.close(dir_fd);
    g_jit_rec_fd = pair[0];
    g_jit_rec_pid = pid;
    return true;
}

fn stopJitRecorder() void {
    if (g_jit_rec_fd >= 0) {
        _ = c.close(g_jit_rec_fd);
        g_jit_rec_fd = -1;
    }
    if (g_jit_rec_pid > 0) {
        _ = waitpid(g_jit_rec_pid, null, 0);
        g_jit_rec_pid = 0;
    }
}

fn jitCountAdd(vm: *KwW2cVm, comptime field: []const u8, delta: u64) void {
    if (cfg.is_smp) {
        if (vm.smp_ctrl) |sc| {
            _ = @atomicRmw(u64, &@field(sc, field), .Add, delta, .monotonic);
            return;
        }
    }
    @field(vm, field) += delta;
}

export fn w2c_unkernel_kw_host_jit_caps(_: *W2cUnkernel) callconv(.c) u32 {
    if (g_jit_disabled or uk_meta_has_jit_table() == 0) return 0;
    if (uk_meta_jit_baked_count() == 0 and g_jit_rec_fd < 0) return 0;
    var caps: u32 = KW_JIT_CAP_AVAILABLE | KW_JIT_CAP_TABLE | KW_JIT_CAP_SIMD | KW_JIT_CAP_NO_GROW;
    if (uk_meta_mem_is64() == 0) caps |= KW_JIT_CAP_MEM32;
    if (cfg.is_smp) caps |= KW_JIT_CAP_SHARED;
    return caps;
}

export fn w2c_unkernel_kw_host_jit_compile(uk: *W2cUnkernel, ptr: u64, len: u64, slot: u32, flags: u32) callconv(.c) u32 {
    const vm = uk.vm orelse return @bitCast(@as(i32, -1));
    if (g_jit_disabled or uk_meta_has_jit_table() == 0) return @bitCast(@as(i32, -1));
    if (len < KW_JIT_WASM_MAGIC.len or len > KW_JIT_MAX_MODULE_BYTES) {
        jitCountAdd(vm, "jit_misses", 1);
        return @bitCast(@as(i32, -1));
    }
    const end_ov = @addWithOverflow(ptr, len);
    if (end_ov[1] != 0 or end_ov[0] > vm.mem_size) {
        jitCountAdd(vm, "jit_misses", 1);
        return @bitCast(@as(i32, -1));
    }
    const base = vm.mem_data orelse return @bitCast(@as(i32, -1));
    const mod_bytes = base[@intCast(ptr)..][0..@intCast(len)];

    const canon = jit_canon.canonicalize(mod_bytes, &g_jit_canon_buf);

    const rc = uk_meta_jit_install(
        vm.inst.?,
        &vm.env,
        slot,
        &canon.sha256,
        flags,
        canon.num_params,
        &canon.at_vals,
        &canon.op_vals,
    );
    if (rc == 0) {
        jitCountAdd(vm, "jit_hits", 1);
        jitCountAdd(vm, "jit_bytes", canon.wasm.len);
        return 0;
    }

    jitCountAdd(vm, "jit_misses", 1);
    if (rc == -2 and g_jit_rec_fd >= 0 and canon.wasm.len <= KW_JIT_MAX_MODULE_BYTES) {
        var hdr: [36]u8 = undefined;
        @memcpy(hdr[0..32], &canon.sha256);
        std.mem.writeInt(u32, hdr[32..36], @intCast(canon.wasm.len), .little);
        if (cfg.is_smp) {
            if (vm.smp_ctrl) |sc| {
                while (@cmpxchgWeak(i32, &sc.jit_lock, 0, 1, .acquire, .monotonic) != null) {
                    std.atomic.spinLoopHint();
                }
            }
        }
        defer if (cfg.is_smp) {
            if (vm.smp_ctrl) |sc| @atomicStore(i32, &sc.jit_lock, 0, .release);
        };
        if (writeAllFd(g_jit_rec_fd, &hdr, hdr.len) and writeAllFd(g_jit_rec_fd, canon.wasm.ptr, canon.wasm.len)) {
            var ack: [1]u8 = .{255};
            if (readAllFd(g_jit_rec_fd, &ack, 1) and ack[0] == 1) {
                jitCountAdd(vm, "jit_recorded", 1);
            }
        }
    }
    return @bitCast(@as(i32, -1));
}

export fn w2c_unkernel_kw_host_jit_free(uk: *W2cUnkernel, slot: u32) callconv(.c) void {
    const vm = uk.vm orelse return;
    if (uk_meta_jit_free(vm.inst.?, slot) == 0) {
        jitCountAdd(vm, "jit_freed", 1);
    }
}

// ---- Optional host device stubs (disabled in pure AOT builds) ----

export fn w2c_unkernel_wasm_driver_wasm_init(_: *W2cUnkernel) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_wasm_kill(_: *W2cUnkernel, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_wasm_load(_: *W2cUnkernel, _: u64, _: u32, _: u64, _: u32, _: u32) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_wasm_poll(_: *W2cUnkernel, _: u32, _: u64, _: u32, _: u64, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_wasm_probe(_: *W2cUnkernel, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_wasm_ready(_: *W2cUnkernel) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_wasm_reply(_: *W2cUnkernel, _: u32, _: u64, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_wasm_start(_: *W2cUnkernel, _: u32, _: u32, _: u64, _: u32, _: u64) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }

// ---- kwfb (framebuffer), kwinput (evdev), and kwnet (Ethernet) host drivers ----

const macos_display_extern = struct {
    extern "c" fn rekernel_display_run_macos(shm_base: *anyopaque, ev_fd: c_int, child_pid: c.pid_t, title: [*:0]const u8) c_int;
};

export fn rk_mac_keycode_to_linux(vk: u16) callconv(.c) u16 {
    return disp.macKeyCodeToLinux(vk);
}

const INPUT_RING_CAP: usize = 512;
const NET_RX_MAX_PACKETS: usize = 1024;
const NET_RX_MAX_BYTES: usize = 16 * 1024 * 1024;

const NetRxPkt = struct {
    next: ?*NetRxPkt = null,
    len: u32 = 0,
};

fn netRxPktData(pkt: *NetRxPkt) [*]u8 {
    return @as([*]u8, @ptrCast(pkt)) + @sizeOf(NetRxPkt);
}

var g_display_enabled: bool = false;
var g_display_req: disp.DisplayModeReq = .{};
var g_display_shm: ?[*]u8 = null;
var g_display_ev_fd: c_int = -1;
var g_screenshot_fd: c_int = -1;
var g_display_mu: c.pthread_mutex_t = std.mem.zeroes(c.pthread_mutex_t);
var g_display_mu_init: bool = false;
var g_display_vm: ?*KwW2cVm = null;
var g_display_stop: i32 = 0;
var g_display_pump_thread: c.pthread_t = undefined;
var g_display_pump_started: bool = false;
var g_display_ev_thread: c.pthread_t = undefined;
var g_display_ev_started: bool = false;

var g_fb_attached: bool = false;
var g_fb_addr: u64 = 0;
var g_fb_w: u32 = 0;
var g_fb_h: u32 = 0;
var g_fb_stride: u32 = 0;
var g_fb_format: u32 = disp.FOURCC_XRGB8888;
var g_fb_has_frame: bool = false;
var g_screenshot_has_nonblank: bool = false;

var g_input_ring: [INPUT_RING_CAP]disp.KwInputEvent = undefined;
var g_input_head: usize = 0;
var g_input_tail: usize = 0;
var g_input_count: usize = 0;
var g_input_mask: u32 = 0;

var g_kwnet_fd: c_int = -1;
var g_kwnet_broker_pid: c.pid_t = 0;
var g_kwnet_rx_mu: c.pthread_mutex_t = std.mem.zeroes(c.pthread_mutex_t);
var g_kwnet_tx_mu: c.pthread_mutex_t = std.mem.zeroes(c.pthread_mutex_t);
var g_kwnet_mu_init: bool = false;
var g_kwnet_rx_head: ?*NetRxPkt = null;
var g_kwnet_rx_tail: ?*NetRxPkt = null;
var g_kwnet_rx_count: usize = 0;
var g_kwnet_rx_bytes: usize = 0;
var g_kwnet_rx_thread: c.pthread_t = undefined;
var g_kwnet_rx_started: bool = false;
var g_kwnet_vm: ?*KwW2cVm = null;

fn displayCopyFrameLocked(vm: *KwW2cVm, force: bool) bool {
    if (!g_fb_attached) return false;
    const shm = g_display_shm orelse return false;
    const mem = vm.env.mem orelse return false;
    const mem_sz = uk_meta_mem_size(mem);
    const total = disp.validateFbAttach(g_fb_addr, g_fb_w, g_fb_h, g_fb_stride, g_fb_format, mem_sz) orelse return false;
    const src = uk_meta_mem_data(mem) + @as(usize, @intCast(g_fb_addr));
    const dst = shm + disp.DISPLAY_SHM_HDR_BYTES;
    const n: usize = @intCast(total);
    if (!force and std.mem.eql(u8, dst[0..n], src[0..n])) return false;
    const hdr: *disp.DisplayShmHdr = @ptrCast(@alignCast(shm));
    // Seqlock write: acquire-release RMW prevents later pixel/header stores from
    // reordering before odd_seq on ARM64; final release store publishes the even seq.
    const cur_seq = @atomicLoad(u32, &hdr.seq, .monotonic);
    const odd_seq = (cur_seq + 1) | 1;
    _ = @atomicRmw(u32, &hdr.seq, .Xchg, odd_seq, .acq_rel);
    @memcpy(dst[0..n], src[0..n]);
    hdr.width = g_fb_w;
    hdr.height = g_fb_h;
    hdr.stride = g_fb_stride;
    hdr.format = g_fb_format;
    @atomicStore(u32, &hdr.attached, 1, .release);
    @atomicStore(u32, &hdr.seq, odd_seq +% 1, .release);
    g_fb_has_frame = true;
    return true;
}

fn frameHasNonZeroPixels(pixels: []const u8) bool {
    for (pixels) |b| {
        if (b != 0) return true;
    }
    return false;
}

fn flushScreenshotFromShmLocked() void {
    if (g_screenshot_fd < 0 or !g_fb_has_frame) return;
    const shm = g_display_shm orelse return;
    const hdr: *const disp.DisplayShmHdr = @ptrCast(@alignCast(shm));
    const w = hdr.width;
    const h = hdr.height;
    const stride = hdr.stride;
    if (w == 0 or h == 0 or @as(u64, stride) * @as(u64, h) > disp.DISPLAY_MAX_PIXELS_BYTES) return;
    const pixels = (shm + disp.DISPLAY_SHM_HDR_BYTES)[0..@intCast(@as(u64, stride) * @as(u64, h))];
    const nonblank = frameHasNonZeroPixels(pixels);
    // Avoid overwriting an already-captured rendered desktop frame with a cleared black frame on shutdown/detach.
    if (!nonblank and g_screenshot_has_nonblank) return;
    _ = c.lseek(g_screenshot_fd, 0, c.SEEK.SET);
    if (disp.writeFramebufferPngFd(g_screenshot_fd, pixels, w, h, stride) and nonblank) {
        g_screenshot_has_nonblank = true;
    }
}

fn displayPumpLoop(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    var ticks: u32 = 0;
    var dirty_for_shot = false;
    while (@atomicLoad(i32, &g_display_stop, .acquire) == 0) {
        if (g_display_vm) |vm| {
            _ = pthread_mutex_lock(&g_display_mu);
            if (displayCopyFrameLocked(vm, false)) {
                dirty_for_shot = true;
            }
            if (dirty_for_shot and g_screenshot_fd >= 0 and (ticks % 30) == 0) {
                flushScreenshotFromShmLocked();
                dirty_for_shot = false;
            }
            const want_close = if (g_display_shm) |shm| blk: {
                const hdr: *disp.DisplayShmHdr = @ptrCast(@alignCast(shm));
                break :blk @atomicLoad(u32, &hdr.want_close, .acquire) != 0;
            } else false;
            _ = pthread_mutex_unlock(&g_display_mu);
            if (want_close) {
                kw_w2c_request_stop(vm);
                break;
            }
        }
        ticks +%= 1;
        var ts: c.timespec = .{ .sec = 0, .nsec = 16_000_000 }; // ~60 Hz
        _ = c.nanosleep(&ts, null);
    }
    if (g_screenshot_fd >= 0) {
        _ = pthread_mutex_lock(&g_display_mu);
        if (g_display_vm) |vm| _ = displayCopyFrameLocked(vm, false);
        flushScreenshotFromShmLocked();
        _ = pthread_mutex_unlock(&g_display_mu);
    }
    return null;
}

fn displayInputLoop(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    var ev_buf: [16]disp.KwInputEvent = undefined;
    while (@atomicLoad(i32, &g_display_stop, .acquire) == 0 and g_display_ev_fd >= 0) {
        var pfd = [_]c.pollfd{.{ .fd = g_display_ev_fd, .events = c.POLL.IN, .revents = 0 }};
        const pr = c.poll(&pfd, 1, 50);
        if (pr == 0) continue;
        if (pr < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            break;
        }
        if ((pfd[0].revents & (c.POLL.ERR | c.POLL.NVAL | c.POLL.HUP)) != 0 and (pfd[0].revents & c.POLL.IN) == 0) break;
        const n = c.read(g_display_ev_fd, @ptrCast(&ev_buf), @sizeOf(@TypeOf(ev_buf)));
        if (n <= 0) {
            if (n < 0 and (c._errno().* == @intFromEnum(c.E.INTR) or c._errno().* == @intFromEnum(c.E.AGAIN))) continue;
            break;
        }
        const nbytes: usize = @intCast(n);
        if (nbytes % @sizeOf(disp.KwInputEvent) != 0) continue;
        const count = nbytes / @sizeOf(disp.KwInputEvent);

        _ = pthread_mutex_lock(&g_display_mu);
        for (0..count) |ei| {
            if (g_input_count < INPUT_RING_CAP) {
                g_input_ring[g_input_tail] = ev_buf[ei];
                g_input_tail = (g_input_tail + 1) % INPUT_RING_CAP;
                g_input_count += 1;
            }
        }
        _ = pthread_mutex_unlock(&g_display_mu);
        if (g_display_vm) |vm| kw_w2c_raise_irq(vm, KW_W2C_IRQ_INPUT);
    }
    return null;
}

fn kwnetRxLoop(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    var len_buf: [4]u8 = undefined;
    while (g_kwnet_fd >= 0) {
        if (!readAllFd(g_kwnet_fd, &len_buf, 4)) break;
        const flen = std.mem.readInt(u32, &len_buf, .little);
        if (flen == 0 or flen > kwnet.MAX_FRAME_LEN) break;
        const raw = malloc(@sizeOf(NetRxPkt) + flen) orelse break;
        const pkt: *NetRxPkt = @ptrCast(@alignCast(raw));
        pkt.* = .{ .next = null, .len = flen };
        if (!readAllFd(g_kwnet_fd, netRxPktData(pkt), flen)) {
            free(raw);
            break;
        }
        _ = pthread_mutex_lock(&g_kwnet_rx_mu);
        if (g_kwnet_rx_count >= NET_RX_MAX_PACKETS or g_kwnet_rx_bytes + flen > NET_RX_MAX_BYTES) {
            _ = pthread_mutex_unlock(&g_kwnet_rx_mu);
            free(raw);
            continue;
        }
        if (g_kwnet_rx_tail) |tail| {
            tail.next = pkt;
        } else {
            g_kwnet_rx_head = pkt;
        }
        g_kwnet_rx_tail = pkt;
        g_kwnet_rx_count += 1;
        g_kwnet_rx_bytes += flen;
        _ = pthread_mutex_unlock(&g_kwnet_rx_mu);
        if (g_kwnet_vm) |vm| kw_w2c_raise_irq(vm, KW_W2C_IRQ_NET);
    }
    return null;
}

fn spawnKwnetBroker(allow_specs: []const [*:0]const u8) bool {
    var pair: [2]c_int = .{ -1, -1 };
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return false;
    const sock_buf_sz: c_int = 1024 * 1024;
    _ = c.setsockopt(pair[0], c.SOL.SOCKET, c.SO.SNDBUF, &sock_buf_sz, @sizeOf(c_int));
    _ = c.setsockopt(pair[0], c.SOL.SOCKET, c.SO.RCVBUF, &sock_buf_sz, @sizeOf(c_int));
    _ = c.setsockopt(pair[1], c.SOL.SOCKET, c.SO.SNDBUF, &sock_buf_sz, @sizeOf(c_int));
    _ = c.setsockopt(pair[1], c.SOL.SOCKET, c.SO.RCVBUF, &sock_buf_sz, @sizeOf(c_int));
    _ = c.fcntl(pair[0], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    _ = c.fcntl(pair[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(pair[0]);
        _ = c.close(pair[1]);
        return false;
    }
    if (pid == 0) {
        if (is_linux) {
            const PR_SET_PDEATHSIG: c_int = 1;
            _ = prctl(PR_SET_PDEATHSIG, @as(c_long, @intFromEnum(c.SIG.KILL)), @as(c_long, 0), @as(c_long, 0), @as(c_long, 0));
        }
        _ = c.close(pair[1]);
        if (g_exec_mem_fd >= 0) _ = c.close(g_exec_mem_fd);
        if (g_egress_fd >= 0) _ = c.close(g_egress_fd);
        if (g_display_shm) |shm| {
            _ = c.munmap(@ptrCast(@alignCast(shm)), disp.DISPLAY_SHM_TOTAL_BYTES);
            g_display_shm = null;
        }
        closeHostOnlyFdsInChild();
        kwnet.brokerLoop(pair[0], allow_specs);
    }
    _ = c.close(pair[0]);
    g_kwnet_fd = pair[1];
    g_kwnet_broker_pid = pid;
    registerHostOnlyFd(g_kwnet_fd);
    return true;
}

fn stopDisplay() void {
    if (!g_display_enabled) return;
    @atomicStore(i32, &g_display_stop, 1, .release);
    if (g_display_ev_fd >= 0) _ = shutdown(g_display_ev_fd, c.SHUT.RDWR);
    if (g_display_pump_started) {
        _ = pthread_join(g_display_pump_thread, null);
        g_display_pump_started = false;
    }
    if (g_display_ev_started) {
        _ = pthread_join(g_display_ev_thread, null);
        g_display_ev_started = false;
    }
    if (g_display_ev_fd >= 0) {
        _ = c.close(g_display_ev_fd);
        g_display_ev_fd = -1;
    }
    if (g_screenshot_fd >= 0) {
        _ = c.close(g_screenshot_fd);
        g_screenshot_fd = -1;
    }
    if (g_display_shm) |shm| {
        _ = c.munmap(@ptrCast(@alignCast(shm)), disp.DISPLAY_SHM_TOTAL_BYTES);
        g_display_shm = null;
    }
    if (g_display_mu_init) {
        _ = pthread_mutex_destroy(&g_display_mu);
        g_display_mu_init = false;
    }
    g_display_enabled = false;
}

fn stopKwnetBroker() void {
    if (g_kwnet_rx_started) {
        if (g_kwnet_fd >= 0) _ = shutdown(g_kwnet_fd, c.SHUT.RDWR);
        _ = pthread_join(g_kwnet_rx_thread, null);
        g_kwnet_rx_started = false;
    }
    if (g_kwnet_fd >= 0) {
        _ = c.close(g_kwnet_fd);
        g_kwnet_fd = -1;
    }
    if (g_kwnet_broker_pid > 0) {
        _ = waitpid(g_kwnet_broker_pid, null, 0);
        g_kwnet_broker_pid = 0;
    }
    if (g_kwnet_mu_init) {
        _ = pthread_mutex_lock(&g_kwnet_rx_mu);
        var cur = g_kwnet_rx_head;
        while (cur) |p| {
            const nxt = p.next;
            free(p);
            cur = nxt;
        }
        g_kwnet_rx_head = null;
        g_kwnet_rx_tail = null;
        g_kwnet_rx_count = 0;
        g_kwnet_rx_bytes = 0;
        _ = pthread_mutex_unlock(&g_kwnet_rx_mu);
        _ = pthread_mutex_destroy(&g_kwnet_rx_mu);
        _ = pthread_mutex_destroy(&g_kwnet_tx_mu);
        g_kwnet_mu_init = false;
    }
}

export fn w2c_unkernel_wasm_driver_net_init(uk: *W2cUnkernel, mac_ptr: u64) callconv(.c) u64 {
    if (g_kwnet_fd < 0) return @bitCast(@as(i64, -KW_ENODEV));
    const vm = uk.vm orelse return @bitCast(@as(i64, -KW_ENODEV));
    const mem = vm.env.mem orelse return @bitCast(@as(i64, -KW_ENODEV));
    const mem_sz = uk_meta_mem_size(mem);
    if (mac_ptr > mem_sz or 6 > mem_sz - mac_ptr) return @bitCast(@as(i64, -KW_EINVAL));
    const dst = uk_meta_mem_data(mem) + @as(usize, @intCast(mac_ptr));
    @memcpy(dst[0..6], &kwnet.GUEST_MAC);
    return 0;
}

export fn w2c_unkernel_wasm_driver_net_send(uk: *W2cUnkernel, buf_ptr: u64, len: u64) callconv(.c) u64 {
    if (!g_kwnet_mu_init or g_kwnet_fd < 0 or len < 14 or len > kwnet.MAX_FRAME_LEN) return 0;
    const vm = uk.vm orelse return 0;
    const mem = vm.env.mem orelse return 0;
    const mem_sz = uk_meta_mem_size(mem);
    if (buf_ptr > mem_sz or len > mem_sz - buf_ptr) return 0;
    const src = uk_meta_mem_data(mem) + @as(usize, @intCast(buf_ptr));
    var hdr: [4]u8 = undefined;
    std.mem.writeInt(u32, &hdr, @intCast(len), .little);
    _ = pthread_mutex_lock(&g_kwnet_tx_mu);
    const ok = writeAllFd(g_kwnet_fd, &hdr, 4) and writeAllFd(g_kwnet_fd, src, @intCast(len));
    _ = pthread_mutex_unlock(&g_kwnet_tx_mu);
    return if (ok) len else 0;
}

export fn w2c_unkernel_wasm_driver_net_rx_len(_: *W2cUnkernel) callconv(.c) u64 {
    if (!g_kwnet_mu_init) return 0;
    _ = pthread_mutex_lock(&g_kwnet_rx_mu);
    const n: u64 = if (g_kwnet_rx_head) |h| h.len else 0;
    _ = pthread_mutex_unlock(&g_kwnet_rx_mu);
    return n;
}

export fn w2c_unkernel_wasm_driver_net_recv(uk: *W2cUnkernel, buf_ptr: u64, max_len: u64) callconv(.c) u64 {
    if (!g_kwnet_mu_init) return 0;
    const vm = uk.vm orelse return 0;
    const mem = vm.env.mem orelse return 0;
    const mem_sz = uk_meta_mem_size(mem);
    _ = pthread_mutex_lock(&g_kwnet_rx_mu);
    const pkt = g_kwnet_rx_head orelse {
        _ = pthread_mutex_unlock(&g_kwnet_rx_mu);
        return 0;
    };
    g_kwnet_rx_head = pkt.next;
    if (g_kwnet_rx_head == null) g_kwnet_rx_tail = null;
    if (g_kwnet_rx_count > 0) g_kwnet_rx_count -= 1;
    if (g_kwnet_rx_bytes >= pkt.len) g_kwnet_rx_bytes -= pkt.len;
    _ = pthread_mutex_unlock(&g_kwnet_rx_mu);
    defer free(pkt);

    const copy_len: u64 = @min(@as(u64, pkt.len), max_len);
    if (copy_len == 0 or buf_ptr > mem_sz or copy_len > mem_sz - buf_ptr) return 0;
    const dst = uk_meta_mem_data(mem) + @as(usize, @intCast(buf_ptr));
    @memcpy(dst[0..@intCast(copy_len)], netRxPktData(pkt)[0..@intCast(copy_len)]);
    return copy_len;
}

export fn w2c_unkernel_wasm_driver_shm_init(_: *W2cUnkernel, _: u32) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_shm_request(_: *W2cUnkernel, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_shm_attach(_: *W2cUnkernel, _: u32, _: u32, _: u32, _: u64, _: u64, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_shm_detach(_: *W2cUnkernel, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_shm_reply(_: *W2cUnkernel, _: u32, _: u32) callconv(.c) void {}

export fn w2c_unkernel_wasm_driver_fb_init(_: *W2cUnkernel) callconv(.c) u64 {
    return if (g_display_enabled) 0 else @bitCast(@as(i64, -KW_ENODEV));
}

export fn w2c_unkernel_wasm_driver_fb_mode(_: *W2cUnkernel) callconv(.c) u32 {
    if (!g_display_enabled) return 0;
    return (g_display_req.width << 16) | g_display_req.height;
}

export fn w2c_unkernel_wasm_driver_fb_attach(uk: *W2cUnkernel, pixels: u64, width: u32, height: u32, stride: u32, format: u32) callconv(.c) u32 {
    if (!g_display_enabled or !g_display_mu_init) return 0;
    const vm = uk.vm orelse return 0;
    const mem = vm.env.mem orelse return 0;
    const mem_sz = uk_meta_mem_size(mem);

    _ = pthread_mutex_lock(&g_display_mu);
    defer _ = pthread_mutex_unlock(&g_display_mu);

    if (pixels == 0) {
        if (g_fb_attached) {
            _ = displayCopyFrameLocked(vm, false);
            flushScreenshotFromShmLocked();
        }
        g_fb_attached = false;
        g_fb_addr = 0;
        if (g_display_shm) |shm| {
            const hdr: *disp.DisplayShmHdr = @ptrCast(@alignCast(shm));
            @atomicStore(u32, &hdr.attached, 0, .release);
        }
        return 0;
    }

    if (disp.validateFbAttach(pixels, width, height, stride, format, mem_sz) == null) return 0;
    g_fb_addr = pixels;
    g_fb_w = width;
    g_fb_h = height;
    g_fb_stride = stride;
    g_fb_format = format;
    g_fb_attached = true;
    _ = displayCopyFrameLocked(vm, true);
    return disp.physicalMmPacked(width, height, g_display_req.dpi);
}

export fn w2c_unkernel_wasm_driver_input_init(_: *W2cUnkernel) callconv(.c) u64 {
    return if (g_display_enabled) 0 else @bitCast(@as(i64, -KW_ENODEV));
}

export fn w2c_unkernel_wasm_driver_input_read(uk: *W2cUnkernel, buf_ptr: u64, max_events: u64) callconv(.c) u64 {
    if (!g_display_enabled or !g_display_mu_init or max_events == 0) return 0;
    const vm = uk.vm orelse return 0;
    const mem = vm.env.mem orelse return 0;
    const mem_sz = uk_meta_mem_size(mem);

    _ = pthread_mutex_lock(&g_display_mu);
    defer _ = pthread_mutex_unlock(&g_display_mu);

    const n: usize = @intCast(@min(max_events, @as(u64, g_input_count)));
    if (n == 0) return 0;
    const need_bytes: u64 = @as(u64, n) * @sizeOf(disp.KwInputEvent);
    if (buf_ptr > mem_sz or need_bytes > mem_sz - buf_ptr) return 0;
    const dst = uk_meta_mem_data(mem) + @as(usize, @intCast(buf_ptr));
    for (0..n) |i| {
        const ev = g_input_ring[g_input_head];
        g_input_head = (g_input_head + 1) % INPUT_RING_CAP;
        g_input_count -= 1;
        @memcpy(dst[i * 12 ..][0..12], std.mem.asBytes(&ev));
    }
    return n;
}

export fn w2c_unkernel_wasm_driver_input_state(_: *W2cUnkernel, mask: u32) callconv(.c) void {
    if (!g_display_enabled or !g_display_mu_init) return;
    _ = pthread_mutex_lock(&g_display_mu);
    g_input_mask = mask;
    if (g_display_shm) |shm| {
        const hdr: *disp.DisplayShmHdr = @ptrCast(@alignCast(shm));
        @atomicStore(u32, &hdr.input_mask, mask, .release);
    }
    _ = pthread_mutex_unlock(&g_display_mu);
}

export fn w2c_unkernel_wasm_driver_sound_init(_: *W2cUnkernel) callconv(.c) u64 { return @bitCast(@as(i64, -KW_ENODEV)); }
export fn w2c_unkernel_wasm_driver_sound_event(_: *W2cUnkernel, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_sound_capture_event(_: *W2cUnkernel, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_sound_read(_: *W2cUnkernel, _: u64, _: u64) callconv(.c) u64 { return 0; }
export fn w2c_unkernel_wasm_driver_sound_write(_: *W2cUnkernel, _: u64, _: u64) callconv(.c) u64 { return 0; }

export fn w2c_unkernel_wasm_driver_camera_init(_: *W2cUnkernel) callconv(.c) u64 { return @bitCast(@as(i64, -KW_ENODEV)); }
export fn w2c_unkernel_wasm_driver_camera_stream(_: *W2cUnkernel, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_camera_frame(_: *W2cUnkernel, _: u64, _: u64, _: u64, _: u64) callconv(.c) u64 { return 0; }

export fn w2c_unkernel_wasm_driver_serial_init(_: *W2cUnkernel) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_serial_open(_: *W2cUnkernel, _: u32) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_serial_close(_: *W2cUnkernel, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_serial_config(_: *W2cUnkernel, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_serial_write(_: *W2cUnkernel, _: u32, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_serial_read(_: *W2cUnkernel, _: u32, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_serial_set_signals(_: *W2cUnkernel, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_serial_status(_: *W2cUnkernel, _: u32) callconv(.c) u32 { return 0; }

export fn w2c_unkernel_wasm_driver_usb_init(_: *W2cUnkernel) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_usb_changed(_: *W2cUnkernel) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_usb_port(_: *W2cUnkernel, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_usb_port_op(_: *W2cUnkernel, _: u32, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_usb_submit(_: *W2cUnkernel, _: u64) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_usb_reap(_: *W2cUnkernel, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_usb_cancel(_: *W2cUnkernel, _: u32) callconv(.c) void {}

export fn w2c_unkernel_wasm_driver_bt_init(_: *W2cUnkernel) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_bt_status(_: *W2cUnkernel) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_bt_info(_: *W2cUnkernel, _: u32) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_bt_open(_: *W2cUnkernel, _: u32) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_bt_close(_: *W2cUnkernel, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_bt_send(_: *W2cUnkernel, _: u32, _: u64, _: u32) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_bt_rx_len(_: *W2cUnkernel, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_bt_recv(_: *W2cUnkernel, _: u32, _: u64, _: u32) callconv(.c) u32 { return 0; }

export fn w2c_unkernel_wasm_driver_virtio_init(_: *W2cUnkernel, _: u32) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_virtio_features(_: *W2cUnkernel, _: u32) callconv(.c) u64 { return 0; }
export fn w2c_unkernel_wasm_driver_virtio_set_features(_: *W2cUnkernel, _: u32, _: u64) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_virtio_config(_: *W2cUnkernel, _: u32, _: u32, _: u64, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_virtio_status(_: *W2cUnkernel, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_virtio_queue_max(_: *W2cUnkernel, _: u32, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_virtio_queue_set(_: *W2cUnkernel, _: u32, _: u32, _: u32, _: u64, _: u64, _: u64) callconv(.c) u32 { return @bitCast(-KW_ENODEV); }
export fn w2c_unkernel_wasm_driver_virtio_notify(_: *W2cUnkernel, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_virtio_interrupt(_: *W2cUnkernel, _: u32) callconv(.c) u32 { return 0; }

// ---- Public unkernel_w2c.h C API ----

export fn kw_w2c_raise_irq(vm_opt: ?*KwW2cVm, irq_bit: u32) callconv(.c) void {
    const vm = vm_opt orelse return;
    if (!vm.instantiated or irq_bit >= 24) return;
    if (vm.env.mem) |mem| {
        if (vm.irq_word_addr != 0 and vm.irq_word_addr + 4 <= uk_meta_mem_size(mem)) {
            const irq_p: *u32 = @ptrCast(@alignCast(uk_meta_mem_data(mem) + @as(usize, @intCast(vm.irq_word_addr))));
            const prev = @atomicRmw(u32, irq_p, .Or, @as(u32, 1) << @intCast(irq_bit), .acq_rel);
            if (cfg.is_smp) {
                if (prev == 0) _ = uk_meta_atomic_notify(mem, vm.irq_word_addr, 1);
                return;
            }
        }
    }
    wakeVm(vm);
}

fn vsockDeliverParts(vm: *KwW2cVm, hdr: []const u8, payload: []const u8) c_int {
    const len: u32 = @intCast(hdr.len + payload.len);
    if (!vm.vsock_enabled or len < 44) return -1;
    const raw = malloc(@sizeOf(VsockPkt) + len) orelse return -1;
    const node: *VsockPkt = @ptrCast(@alignCast(raw));
    node.* = .{ .next = null, .len = len };
    const dst = vsockPktData(node);
    @memcpy(dst[0..hdr.len], hdr);
    if (payload.len > 0) @memcpy(dst[hdr.len .. hdr.len + payload.len], payload);

    _ = pthread_mutex_lock(&vm.vsock_mu);
    if (vm.vsock_rx_count >= VSOCK_RX_MAX_PACKETS or vm.vsock_rx_bytes + len > VSOCK_RX_MAX_BYTES) {
        _ = pthread_mutex_unlock(&vm.vsock_mu);
        free(raw);
        return -1;
    }
    if (vm.vsock_rx_tail) |tail| {
        tail.next = node;
    } else {
        vm.vsock_rx_head = node;
    }
    vm.vsock_rx_tail = node;
    vm.vsock_rx_count += 1;
    vm.vsock_rx_bytes += len;
    _ = pthread_mutex_unlock(&vm.vsock_mu);

    kw_w2c_raise_irq(vm, KW_W2C_IRQ_VSOCK);
    return 0;
}

export fn kw_w2c_vsock_deliver(vm_opt: ?*KwW2cVm, pkt_opt: ?[*]const u8, len: u32) callconv(.c) c_int {
    const vm = vm_opt orelse return -1;
    const pkt = pkt_opt orelse return -1;
    return vsockDeliverParts(vm, pkt[0..len], &.{});
}

export fn kw_w2c_vsock_notify(vm_opt: ?*KwW2cVm) callconv(.c) void {
    const vm = vm_opt orelse return;
    if (!vm.vsock_enabled) return;
    kw_w2c_raise_irq(vm, KW_W2C_IRQ_VSOCK);
}

export fn kw_w2c_request_stop(vm_opt: ?*KwW2cVm) callconv(.c) void {
    const vm = vm_opt orelse return;
    @atomicStore(i32, &vm.stop_requested, 1, .release);
    wakeToExit(vm);
}

export fn kw_w2c_last_trap(vm_opt: ?*const KwW2cVm) callconv(.c) c_int {
    const vm = vm_opt orelse return 0;
    return vm.trap_code;
}

export fn kw_w2c_set_cpus(vm_opt: ?*KwW2cVm, cpus: u32) callconv(.c) void {
    const vm = vm_opt orelse return;
    if (cfg.is_smp) {
        vm.num_cpus = std.math.clamp(cpus, 1, @as(u32, KW_MAX_CPUS));
    } else {
        vm.num_cpus = 1;
    }
}

export fn kw_w2c_create(cfg_opt: ?*const KwW2cConfig) callconv(.c) ?*KwW2cVm {
    ensureWasmRtInit();
    if (!cfg.is_smp) return createVm(cfg_opt);
    // The host processes of a VM's CPUs have its memory at one address: one VM at a time.
    if (uk_meta_open_cow() != 0) {
        perror("rekernel-host: no file for the guest's private memory");
        return null;
    }
    return createVm(cfg_opt) orelse {
        uk_meta_close_cow();
        return null;
    };
}

fn createVm(cfg_opt: ?*const KwW2cConfig) ?*KwW2cVm {
    const raw = calloc(1, @sizeOf(KwW2cVm)) orelse return null;
    const vm: *KwW2cVm = @ptrCast(@alignCast(raw));
    vm.* = .{};

    const ps = sysconf(SC_PAGESIZE);
    vm.page_size = if (ps > 0) @intCast(ps) else 4096;
    vm.stdin_fd = if (cfg_opt) |co| co.stdin_fd else -1;
    _ = pthread_mutex_init(&vm.vsock_mu, null);

    if (c.pipe(&vm.wake_pipe) != 0) {
        _ = pthread_mutex_destroy(&vm.vsock_mu);
        free(raw);
        return null;
    }
    for (0..2) |i| {
        const fl = c.fcntl(vm.wake_pipe[i], c.F.GETFL, @as(c_int, 0));
        if (fl >= 0) {
            const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
            _ = c.fcntl(vm.wake_pipe[i], c.F.SETFL, fl | nonblock);
        }
        _ = c.fcntl(vm.wake_pipe[i], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    }

    const emb_mem = uk_meta_embedded_mem_mib();
    vm.mem_mib = if (cfg_opt != null and cfg_opt.?.mem_mib != 0)
        cfg_opt.?.mem_mib
    else if (emb_mem != 0)
        emb_mem
    else
        128;

    if (cfg.is_snapshot) {
        const snap_len = uk_meta_embedded_snapshot_len();
        const snap_blob = uk_meta_embedded_snapshot()[0..snap_len];
        if (wire.parseRksnap01Header(snap_blob)) |sh| {
            const snap_mib: usize = @intCast((sh.mem_bytes + (1024 * 1024 - 1)) / (1024 * 1024));
            if (vm.mem_mib < snap_mib) vm.mem_mib = snap_mib;
        }
    }

    const cmd_z: [*:0]const u8 = if (cfg_opt != null and cfg_opt.?.cmdline != null and cfg_opt.?.cmdline.?[0] != 0)
        cfg_opt.?.cmdline.?
    else blk: {
        const emb = uk_meta_embedded_cmdline();
        break :blk if (emb[0] != 0) emb else "console=hvc0 quiet";
    };
    vm.cmdline.append(cSpan(cmd_z)) catch {
        _ = cmdlineTooLong();
        destroyVm(vm);
        return null;
    };

    if (cfg_opt != null and cfg_opt.?.initrd != null) {
        vm.initrd = cfg_opt.?.initrd;
        vm.initrd_len = cfg_opt.?.initrd_len;
    } else {
        vm.initrd = uk_meta_embedded_initrd();
        vm.initrd_len = uk_meta_embedded_initrd_len();
    }

    if (cfg_opt) |co| {
        if (co.disks != null and co.num_disks > 0) {
            const n = @min(co.num_disks, KW_W2C_MAX_DISKS);
            for (0..n) |i| vm.disks[i] = co.disks.?[i];
            vm.num_disks = n;
        }
        if (co.vsock) |vs| {
            vm.vsock_enabled = true;
            vm.vsock_ops = vs.*;
        }
        vm.console_write = co.console_write;
        vm.console_ctx = co.console_ctx;
    }

    vm.env.vm = vm;
    vm.uk_env.vm = vm;
    vm.wasi_env.vm = vm;

    if (cfg.is_smp) {
        const ncpu = sysconf(SC_NPROCESSORS_ONLN);
        const def_cpus: u32 = if (ncpu > 0) @min(@as(u32, @intCast(ncpu)), 4) else 2;
        vm.num_cpus = def_cpus;
        const sc_raw = c.mmap(null, @sizeOf(SmpCtrl), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
        if (sc_raw == c.MAP_FAILED) {
            stopDisplay();
    stopKwnetBroker();
    stopExecBroker();
    stopEgressBroker();
    destroyVm(vm);
            return null;
        }
        const sc: *SmpCtrl = @ptrCast(@alignCast(sc_raw));
        sc.* = .{};
        vm.smp_ctrl = sc;
        vm.det = &sc.det;
    } else {
        vm.num_cpus = 1;
        vm.det = &vm.det_local;
    }

    var pages: u64 = @as(u64, vm.mem_mib) * 16;
    const min_p = uk_meta_min_mem_pages();
    const max_p = uk_meta_max_mem_pages();
    if (pages < min_p) pages = min_p;
    const alloc_max = if (cfg.is_smp and max_p >= pages) max_p else pages;
    if (g_want_shared_mem_fd) {
        const mfd = uk_meta_create_shared_mem_fd(pages * 65536);
        if (mfd < 0) {
            stopEgressBroker();
            destroyVm(vm);
            return null;
        }
        vm.env.mem = uk_meta_alloc_mem_fd(pages, alloc_max, mfd) orelse {
            _ = c.close(mfd);
            stopEgressBroker();
            destroyVm(vm);
            return null;
        };
        g_exec_mem_fd = mfd;
    } else {
        vm.env.mem = uk_meta_alloc_mem(pages, alloc_max) orelse {
            stopEgressBroker();
            destroyVm(vm);
            return null;
        };
    }
    vm.mem_data = uk_meta_mem_data(vm.env.mem.?);
    vm.mem_size = uk_meta_mem_size(vm.env.mem.?);
    vm.ram_bytes = vm.mem_size;

    if (cfg_opt) |co| {
        if (co.dax_devs != null and co.num_dax > 0) {
            const n = @min(co.num_dax, KW_W2C_MAX_DAX);
            const dax_ps: u64 = @intCast(vm.page_size);
            var next_base: u64 = KWDAX_BASE_MIN;
            for (0..n) |di| {
                const spec = co.dax_devs.?[di];
                if (spec.fd < 0) {
                    writeStderr("rekernel-host: invalid dax fd\n");
                    stopDisplay();
    stopKwnetBroker();
    stopExecBroker();
    stopEgressBroker();
    destroyVm(vm);
                    return null;
                }
                const raw_size = fdFileSize(spec.fd) orelse {
                    perror("rekernel-host: lseek dax");
                    stopDisplay();
    stopKwnetBroker();
    stopExecBroker();
    stopEgressBroker();
    destroyVm(vm);
                    return null;
                };
                const disk_size: u64 = raw_size & ~(dax_ps - 1);
                if (disk_size == 0) {
                    writeStderr("rekernel-host: dax image smaller than host page size\n");
                    stopDisplay();
    stopKwnetBroker();
    stopExecBroker();
    stopEgressBroker();
    destroyVm(vm);
                    return null;
                }
                const window_len: u64 = (disk_size + KWDAX_SUBSECTION_SIZE - 1) & ~(KWDAX_SUBSECTION_SIZE - 1);
                const section_span: u64 = (window_len + KWDAX_SECTION_SIZE - 1) & ~(KWDAX_SECTION_SIZE - 1);
                if (next_base > KWDAX_VA_LIMIT or section_span > KWDAX_VA_LIMIT - next_base) {
                    writeStderr("rekernel-host: dax windows exceed 16 GiB linear VA limit\n");
                    stopDisplay();
    stopKwnetBroker();
    stopExecBroker();
    stopEgressBroker();
    destroyVm(vm);
                    return null;
                }
                if (uk_meta_map_dax(vm.env.mem.?, next_base, disk_size, window_len, spec.fd, spec.ro) != 0) {
                    perror("rekernel-host: mmap dax window");
                    stopDisplay();
    stopKwnetBroker();
    stopExecBroker();
    stopEgressBroker();
    destroyVm(vm);
                    return null;
                }
                vm.dax_devs[di] = .{
                    .fd = spec.fd,
                    .phys_base = next_base,
                    .window_len = window_len,
                    .disk_size = disk_size,
                    .page_size = @intCast(dax_ps),
                    .flags = if (spec.ro != 0) KWDAX_F_RO else 0,
                    .active = true,
                };
                vm.num_dax = di + 1;
                next_base += section_span;
            }
            vm.mem_data = uk_meta_mem_data(vm.env.mem.?);
            vm.mem_size = uk_meta_mem_size(vm.env.mem.?);

            // Cap Linux guest RAM to vm.mem_mib so [ram_bytes, 4 GiB) stays PROT_NONE
            // while wasm_linear_end covers all mapped DAX windows at >= 4 GiB.
            vm.cmdline.capMemory(vm.mem_mib);
        }
    }

    if (uk_meta_has_a64_app() != 0) {
        if (uk_meta_a64_configure_cow(vm.env.mem.?) != 0) {
            writeStderr("rekernel-host: failed to map a64app COW arena before boot\n");
            stopDisplay();
            stopKwnetBroker();
            stopExecBroker();
            stopEgressBroker();
            destroyVm(vm);
            return null;
        }
        vm.mem_data = uk_meta_mem_data(vm.env.mem.?);
        vm.mem_size = uk_meta_mem_size(vm.env.mem.?);
        g_a64_arena_mapped = true;

        // Cap Linux guest RAM to vm.mem_mib so Linux keeps memory_end == ram_bytes
        // while wasm_linear_end covers the a64app COW arena at >= 4 GiB.
        vm.cmdline.capMemory(vm.mem_mib);
    }

    if (cfg.is_snapshot) {
        const snap_len = uk_meta_embedded_snapshot_len();
        const snap_blob = uk_meta_embedded_snapshot()[0..snap_len];
        if (!restoreRksnap01(vm, snap_blob)) {
            writeStderr("rekernel-host: failed to restore RKSNAP01 snapshot\n");
            stopDisplay();
    stopKwnetBroker();
    stopExecBroker();
    stopEgressBroker();
    destroyVm(vm);
            return null;
        }
    }

    vm.inst = calloc(1, uk_meta_sizeof_inst()) orelse {
        stopDisplay();
    stopKwnetBroker();
    stopExecBroker();
    stopEgressBroker();
    destroyVm(vm);
        return null;
    };
    uk_meta_instantiate(vm.inst.?, &vm.env, &vm.uk_env, &vm.wasi_env);
    vm.instantiated = true;
    vm.env.table = uk_meta_jit_table_ptr(vm.inst.?);
    vm.irq_word_addr = uk_meta_irq_word_addr(vm.inst.?);
    return vm;
}

fn primaryStartTrampoline(arg: ?*anyopaque) callconv(.c) void {
    const vm: *KwW2cVm = @ptrCast(@alignCast(arg.?));
    if (cfg.is_snapshot) {
        uk_meta_resume(vm.inst.?);
    } else {
        uk_meta_start(vm.inst.?);
    }
}

fn kw_w2c_configure_det(
    vm: *KwW2cVm,
    seed: u64,
    epoch_sec: u64,
    schedule: u64,
    fuel_quantum: u64,
    fuel_ns_per_unit: u64,
    keyframe_every: u64,
    verify_hash: bool,
) void {
    const det = vm.det orelse return;
    det.* = .{};
    det.enabled = 1;
    det.verify_hash = if (verify_hash) 1 else 0;
    det.seed = seed;
    det.schedule = schedule;
    det.epoch_ns = epoch_sec *| 1_000_000_000;
    det.vtime_ns = 0;
    det.steps = 0;
    det.fuel_quantum = if (fuel_quantum > 0) fuel_quantum else 100_000;
    det.fuel_ns_per_unit = if (fuel_ns_per_unit > 0) fuel_ns_per_unit else 10;
    det.keyframe_every = keyframe_every;
    var s0: u64 = seed ^ 0x243f6a8885a308d3;
    det.prng_state = splitMix64(&s0);
    var s1: u64 = seed ^ (schedule *% 0x9e3779b97f4a7c15) ^ 0x13198a2e03707344;
    det.sched_rng = splitMix64(&s1);
    det.turn_cpu = 0;
    det.active_mask = 1;
    det.cpu_state[0] = DET_CPU_RUNNABLE;
    det.cpu_wake_ns[0] = std.math.maxInt(u64);
    det.cpu_last_quantum[0] = detNextQuantum(det);
    det.cpu_armed_fuel[0] = det.cpu_last_quantum[0];
}

export fn kw_w2c_run(vm_opt: ?*KwW2cVm) callconv(.c) c_int {
    const vm = vm_opt orelse return KW_W2C_ERR_INVALID;
    if (!vm.instantiated) return KW_W2C_ERR_INVALID;

    const prev_tls = tls_vm;
    tls_vm = vm;
    vm.trap_code = 0;

    if (detEnabled(vm)) |det| {
        uk_meta_set_fuel_handler(&detFuelExhausted);
        uk_meta_set_icount_handlers(&detIcountEnter, &detIcountExit);
        uk_meta_set_det_atomic_hooks(&detAtomicWait32, &detAtomicWait64, &detAtomicNotify);
        if (clusterEnabled(vm)) |cl| {
            // Initial barrier at vtime = 0 so all cluster nodes receive initial horizon = lookahead_ns.
            clusterSync(vm, det, cl, false, 0, false, 0);
        }
        detArmFuel(vm, det, 0);
    }

    var trap_code: c_int = 0;
    var exit_code: c_int = 0;
    const status = uk_meta_run_guarded(primaryStartTrampoline, vm, &trap_code, &exit_code);
    // The process of a guest's fork() is a copy of this one, and what ends it comes here too. The
    // rest is the first process's to do, and nobody called this one.
    if (cfg.is_smp and vm.is_secondary) endCpuProcess(vm, status, trap_code, exit_code);
    const ret: c_int = switch (status) {
        0 => 0,
        RUN_EXITED => exit_code,
        RUN_STOPPED => KW_W2C_ERR_STOPPED,
        RUN_TRAPPED => blk: {
            vm.trap_code = exit_code;
            vm.trap_reported = true;
            break :blk KW_W2C_ERR_TRAP;
        },
        else => blk: {
            vm.trap_code = trap_code;
            break :blk KW_W2C_ERR_TRAP;
        },
    };

    if (detEnabled(vm)) |det| {
        _ = detChargePartialFuel(0, det);
        if (clusterEnabled(vm)) |cl| {
            if (cl.exited_notified == 0) {
                clusterSync(vm, det, cl, false, det.vtime_ns, true, ret);
            }
        }
        uk_meta_set_fuel_handler(null);
        uk_meta_set_icount_handlers(null, null);
        uk_meta_set_det_atomic_hooks(null, null, null);
        uk_meta_set_fuel(std.math.maxInt(i64));
    }

    reapSmpChildren(vm);
    freeAllFibers(vm);
    uk_meta_jit_cleanup();
    tls_vm = prev_tls;
    return ret;
}

export fn kw_w2c_destroy(vm_opt: ?*KwW2cVm) callconv(.c) void {
    destroyVm(vm_opt orelse return);
    if (cfg.is_smp) uk_meta_close_cow();
}

fn destroyVm(vm: *KwW2cVm) void {
    reapSmpChildren(vm);
    freeAllFibers(vm);
    uk_meta_jit_cleanup();
    if (vm.instantiated) {
        if (vm.inst) |inst| uk_meta_free_inst(inst);
        vm.instantiated = false;
    }
    if (vm.inst) |inst| {
        free(inst);
        vm.inst = null;
    }
    if (vm.env.mem) |mem| {
        uk_meta_free_mem(mem);
        vm.env.mem = null;
    }
    if (vm.cluster) |cl| {
        _ = c.munmap(@ptrCast(@alignCast(cl)), @sizeOf(ClusterNetState));
        vm.cluster = null;
    }
    if (vm.smp_ctrl) |sc| {
        _ = c.munmap(@ptrCast(@alignCast(sc)), @sizeOf(SmpCtrl));
        vm.smp_ctrl = null;
    }
    _ = pthread_mutex_lock(&vm.vsock_mu);
    var p = vm.vsock_rx_head;
    while (p) |node| {
        const next = node.next;
        free(node);
        p = next;
    }
    vm.vsock_rx_head = null;
    vm.vsock_rx_tail = null;
    _ = pthread_mutex_unlock(&vm.vsock_mu);
    _ = pthread_mutex_destroy(&vm.vsock_mu);
    if (vm.wake_pipe[0] >= 0) _ = c.close(vm.wake_pipe[0]);
    if (vm.wake_pipe[1] >= 0) _ = c.close(vm.wake_pipe[1]);
    free(vm);
}

// ---- Host OS default-deny sandbox (macOS Seatbelt / Linux seccomp-bpf) ----

export fn kw_w2c_apply_sandbox() callconv(.c) c_int {
    if (is_macos) {
        const profile: [*:0]const u8 = if (cfg.is_smp)
            "(version 1)\n(deny default)\n(allow process-info* (target self))\n(allow process-fork)\n(allow signal (target same-sandbox))\n(allow sysctl-read)\n"
        else
            "(version 1)\n(deny default)\n(allow process-info* (target self))\n(allow sysctl-read)\n";
        var errbuf: ?[*:0]u8 = null;
        const rc = sandbox_init(profile, 0, &errbuf);
        if (rc != 0) {
            if (errbuf) |eb| {
                writeStderr("kw_w2c_apply_sandbox: sandbox_init failed: ");
                writeStderr(cSpan(eb));
                writeStderr("\n");
                sandbox_free_error(eb);
            }
            c._errno().* = @intFromEnum(c.E.PERM);
            return -1;
        }
        return 0;
    } else if (is_linux and (is_arm64 or is_x64)) {
        const PR_SET_NO_NEW_PRIVS: c_int = 38;
        const PR_SET_SECCOMP: c_int = 22;
        const SECCOMP_MODE_FILTER: c_long = 2;
        const SECCOMP_RET_KILL_PROCESS: u32 = 0x80000000;
        const SECCOMP_RET_ALLOW: u32 = 0x7fff0000;
        const SECCOMP_RET_ERRNO: u32 = 0x00050000;
        const BPF_LD: u16 = 0x00;
        const BPF_W: u16 = 0x00;
        const BPF_ABS: u16 = 0x20;
        const BPF_JMP: u16 = 0x05;
        const BPF_JEQ: u16 = 0x10;
        const BPF_K: u16 = 0x00;
        const BPF_RET: u16 = 0x06;
        const expected_arch: u32 = if (is_arm64) 0xc00000b7 else 0xc000003e;

        const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
        const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };
        const syscalls = if (is_arm64) [_]u32{
            63, 64, 67, 68, 62, 82, 83, 47, 57, 80, 73, 25, // read/write/pread64/pwrite64/lseek/fsync/fdatasync/fallocate/close/fstat/ppoll/fcntl
            20, 21, 22, // epoll_create1/epoll_ctl/epoll_pwait
            202, 242, 206, 207, 211, 212, 204, 205, 210, 208, 209, // accept/accept4/sendto/recvfrom/sendmsg/recvmsg/getsockname/getpeername/shutdown/setsockopt/getsockopt (pre-opened FDs only; socket/bind/connect denied)
            222, 215, 226, 227, 232, 233, 214, // mmap/munmap/mprotect/msync/mincore/madvise/brk
            113, 101, 115, 278, 98, 134, 135, 139, 124, // clock_gettime/nanosleep/clock_nanosleep/getrandom/futex/rt_sigaction/rt_sigprocmask/rt_sigreturn/sched_yield
            220, 132, 260, 129, 131, 172, 178, 99, 293, // clone/sigaltstack/wait4/kill/tgkill/getpid/gettid/set_robust_list/rseq
            93, 94, // exit/exit_group
        } else [_]u32{
            0, 1, 17, 18, 8, 74, 75, 285, 3, 5, 7, 271, 72, // read/write/pread64/pwrite64/lseek/fsync/fdatasync/fallocate/close/fstat/poll/ppoll/fcntl
            291, 233, 232, 281, // epoll_create1/epoll_ctl/epoll_wait/epoll_pwait
            43, 288, 44, 45, 46, 47, 51, 52, 48, 54, 55, // accept/accept4/sendto/recvfrom/sendmsg/recvmsg/getsockname/getpeername/shutdown/setsockopt/getsockopt (pre-opened FDs only; socket/bind/connect denied)
            9, 11, 10, 26, 27, 28, 12, // mmap/munmap/mprotect/msync/mincore/madvise/brk
            228, 35, 230, 318, 202, 13, 14, 15, 24, 158, // clock_gettime/nanosleep/clock_nanosleep/getrandom/futex/rt_sigaction/rt_sigprocmask/rt_sigreturn/sched_yield/arch_prctl
            56, 131, 61, 62, 234, 39, 186, 273, 334, // clone/sigaltstack/wait4/kill/tgkill/getpid/gettid/set_robust_list/rseq
            60, 231, // exit/exit_group
        };

        var filter: [4 + syscalls.len * 2 + 3]SockFilter = undefined;
        var idx: usize = 0;
        filter[idx] = .{ .code = BPF_LD | BPF_W | BPF_ABS, .jt = 0, .jf = 0, .k = 4 }; // offsetof(seccomp_data, arch)
        idx += 1;
        filter[idx] = .{ .code = BPF_JMP | BPF_JEQ | BPF_K, .jt = 1, .jf = 0, .k = expected_arch };
        idx += 1;
        filter[idx] = .{ .code = BPF_RET | BPF_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_KILL_PROCESS };
        idx += 1;
        filter[idx] = .{ .code = BPF_LD | BPF_W | BPF_ABS, .jt = 0, .jf = 0, .k = 0 }; // offsetof(seccomp_data, nr)
        idx += 1;
        for (syscalls) |nr| {
            filter[idx] = .{ .code = BPF_JMP | BPF_JEQ | BPF_K, .jt = 0, .jf = 1, .k = nr };
            idx += 1;
            filter[idx] = .{ .code = BPF_RET | BPF_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ALLOW };
            idx += 1;
        }
        // Return ENOSYS (38) for clone3 (435) so glibc cleanly falls back to clone().
        filter[idx] = .{ .code = BPF_JMP | BPF_JEQ | BPF_K, .jt = 0, .jf = 1, .k = 435 };
        idx += 1;
        filter[idx] = .{ .code = BPF_RET | BPF_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO | 38 };
        idx += 1;
        filter[idx] = .{ .code = BPF_RET | BPF_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO | 1 }; // EPERM
        idx += 1;

        if (prctl(PR_SET_NO_NEW_PRIVS, @as(c_long, 1), @as(c_long, 0), @as(c_long, 0), @as(c_long, 0)) != 0) return -1;
        var prog: SockFprog = .{ .len = @intCast(idx), .filter = &filter };
        if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, @intFromPtr(&prog), @as(c_long, 0), @as(c_long, 0)) != 0) return -1;
        return 0;
    } else {
        c._errno().* = @intFromEnum(c.E.NOSYS);
        return -1;
    }
}

// ---- Standalone CLI executable wrapper (omitted when --lib) ----

const FdDisk = struct {
    fd: c_int = -1,
    close_on_exit: bool = false,
    ro: bool = false,
    // Writeback may have discarded dirty pages after a failed barrier; no
    // subsequent flush can prove the lost writes reached disk.
    flush_failed: bool = false,
};

fn fdDiskRead(ctx: ?*anyopaque, offset: u64, buf: [*]u8, len: usize) callconv(.c) c_int {
    const d: *FdDisk = @ptrCast(@alignCast(ctx.?));
    var off: usize = 0;
    while (off < len) {
        const n = pread(d.fd, buf + off, len - off, @intCast(offset + off));
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return -KW_EIO;
        }
        if (n == 0) {
            @memset(buf[off..len], 0);
            break;
        }
        off += @intCast(n);
    }
    return 0;
}

fn fdDiskWrite(ctx: ?*anyopaque, offset: u64, buf: [*]const u8, len: usize) callconv(.c) c_int {
    const d: *FdDisk = @ptrCast(@alignCast(ctx.?));
    if (d.ro) return -KW_EROFS;
    if (d.flush_failed) return -KW_EIO;
    var off: usize = 0;
    while (off < len) {
        const n = pwrite(d.fd, buf + off, len - off, @intCast(offset + off));
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return -KW_EIO;
        }
        off += @intCast(n);
    }
    return 0;
}

fn fdDiskFlush(ctx: ?*anyopaque) callconv(.c) c_int {
    const d: *FdDisk = @ptrCast(@alignCast(ctx.?));
    if (d.ro) return 0;
    if (d.flush_failed) return -KW_EIO;
    if (fullFsyncFd(d.fd)) return 0;
    d.flush_failed = true;
    return -KW_EIO;
}

// Host-only FDs (TCP listeners & PortForwardMux host end) closed immediately in
// forked SMP secondary vCPU processes so children never hold listener sockets.
var g_host_only_fds: [32]c_int = @splat(-1);
var g_host_only_fd_count: usize = 0;
var g_signal_vm: ?*KwW2cVm = null;

fn hostTermSignalHandler(sig: c.SIG) callconv(.c) void {
    if (g_signal_vm) |vm| {
        if (!vm.is_secondary) {
            if (vm.smp_ctrl) |sc| {
                @atomicStore(i32, &sc.shutdown, 1, .release);
                for (1..KW_MAX_CPUS) |k| {
                    const pid = sc.cpu_pids[k];
                    if (pid > 0) _ = c.kill(pid, c.SIG.KILL);
                }
            }
        }
    }
    uk_meta_pgo_flush();
    c._exit(128 + @as(c_int, @intCast(@intFromEnum(sig))));
}

fn registerHostOnlyFd(fd: c_int) void {
    if (fd >= 0 and g_host_only_fd_count < g_host_only_fds.len) {
        g_host_only_fds[g_host_only_fd_count] = fd;
        g_host_only_fd_count += 1;
    }
}

fn unregisterHostOnlyFd(fd: c_int) void {
    for (0..g_host_only_fd_count) |idx| {
        if (g_host_only_fds[idx] == fd) {
            g_host_only_fds[idx] = -1;
        }
    }
}

fn closeHostOnlyFdsInChild() void {
    for (0..g_host_only_fd_count) |idx| {
        if (g_host_only_fds[idx] >= 0) {
            _ = c.close(g_host_only_fds[idx]);
            g_host_only_fds[idx] = -1;
        }
    }
    g_host_only_fd_count = 0;
}

const VsockFdBridge = struct {
    fd: c_int = -1,
    vm: ?*KwW2cVm = null,
    smp_ctrl: ?*SmpCtrl = null,
    tx_mu: c.pthread_mutex_t = undefined,
    rx_thread: c.pthread_t = undefined,
    rx_started: bool = false,
};

fn writeAllFd(fd: c_int, buf: [*]const u8, len: usize) bool {
    var off: usize = 0;
    while (off < len) {
        const n = c.write(fd, buf + off, len - off);
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn readAllFd(fd: c_int, buf: [*]u8, len: usize) bool {
    var off: usize = 0;
    while (off < len) {
        const n = c.read(fd, buf + off, len - off);
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn vsockFdOnSend(ctx: ?*anyopaque, hdr44: [*]const u8, data: ?[*]const u8, len: u32) callconv(.c) c_int {
    const b: *VsockFdBridge = @ptrCast(@alignCast(ctx.?));
    const total: u32 = 44 + len;
    // Coalesce [len:4][hdr:44][payload:len] into one single write() syscall for <= 32 KiB packets.
    var coalesced: [4 + 44 + 32768]u8 = undefined;
    const use_coalesced = (len <= 32768);
    if (use_coalesced) {
        std.mem.writeInt(u32, coalesced[0..4], total, .little);
        @memcpy(coalesced[4..48], hdr44[0..44]);
        if (len > 0) @memcpy(coalesced[48 .. 48 + len], data.?[0..len]);
    }
    var le: [4]u8 = undefined;
    if (!use_coalesced) std.mem.writeInt(u32, &le, total, .little);

    if (cfg.is_smp) {
        if (b.smp_ctrl) |sc| {
            while (@cmpxchgWeak(i32, &sc.vsock_tx_lock, 0, 1, .acquire, .monotonic) != null) {
                _ = c.sched_yield();
            }
            defer @atomicStore(i32, &sc.vsock_tx_lock, 0, .release);
            if (use_coalesced) {
                return if (writeAllFd(b.fd, &coalesced, 48 + len)) 0 else -KW_EIO;
            }
            var ok = writeAllFd(b.fd, &le, 4);
            if (ok) ok = writeAllFd(b.fd, hdr44, 44);
            if (ok and len > 0) ok = writeAllFd(b.fd, data.?, len);
            return if (ok) 0 else -KW_EIO;
        }
    }
    _ = pthread_mutex_lock(&b.tx_mu);
    defer _ = pthread_mutex_unlock(&b.tx_mu);
    if (use_coalesced) {
        return if (writeAllFd(b.fd, &coalesced, 48 + len)) 0 else -KW_EIO;
    }
    var ok = writeAllFd(b.fd, &le, 4);
    if (ok) ok = writeAllFd(b.fd, hdr44, 44);
    if (ok and len > 0) ok = writeAllFd(b.fd, data.?, len);
    return if (ok) 0 else -KW_EIO;
}

fn vsockFdRxLoop(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const b: *VsockFdBridge = @ptrCast(@alignCast(arg.?));
    var pkt: ?[*]u8 = null;
    var pkt_cap: usize = 0;
    defer if (pkt) |p| free(p);

    while (true) {
        var le: [4]u8 = undefined;
        if (!readAllFd(b.fd, &le, 4)) break;
        const total = std.mem.readInt(u32, &le, .little);
        if (total < 44 or total > 512 * 1024) break;
        if (total > pkt_cap) {
            const nb = realloc(pkt, total) orelse break;
            pkt = @ptrCast(nb);
            pkt_cap = total;
        }
        if (!readAllFd(b.fd, pkt.?, total)) break;
        if (!wire.validateVsockFrame(pkt.?[0..total])) continue;
        if (kw_w2c_vsock_deliver(b.vm, pkt, total) != 0) break;
    }
    return null;
}

// ---- Built-in host TCP -> kwvsock port forwarder (PORT / -p HOST:GUEST) ----

const VSOCK_HOST_CID: u64 = 2;
const VSOCK_GUEST_CID: u64 = 3;
const VSOCK_HEADER_SIZE: usize = 44;
const VSOCK_TCP_BASE: u32 = 100000;
const VSOCK_TYPE_STREAM: u16 = 1;
const VSOCK_OP_REQUEST: u16 = 1;
const VSOCK_OP_RESPONSE: u16 = 2;
const VSOCK_OP_RST: u16 = 3;
const VSOCK_OP_SHUTDOWN: u16 = 4;
const VSOCK_OP_RW: u16 = 5;
const VSOCK_OP_CREDIT_UPDATE: u16 = 6;
const VSOCK_OP_CREDIT_REQUEST: u16 = 7;
const VSOCK_SHUTDOWN_RCV: u32 = 1;
const VSOCK_SHUTDOWN_SEND: u32 = 2;
const FWD_HOST_BUF_ALLOC: u32 = 256 * 1024;
const FWD_MAX_RW_CHUNK: usize = 24 * 1024; // must keep (44 + chunk) <= KWVSOCK_RX_MAX (~32448)
const MAX_PORT_MAPPINGS: usize = wire.MAX_PORT_MAPPINGS;
const MAX_FWD_STREAMS: usize = 128;

const PortMapping = wire.PortMapping;

const PortListener = struct {
    fd: c_int = -1,
    host_port: u16 = 0,
    guest_port: u16 = 0,
    claimed: i32 = 0,
};

const ByteQueue = struct {
    ptr: ?[*]u8 = null,
    cap: usize = 0,
    head: usize = 0,
    tail: usize = 0,

    fn len(self: *const ByteQueue) usize {
        return self.tail - self.head;
    }

    fn readable(self: *const ByteQueue) []const u8 {
        if (self.ptr == null or self.tail <= self.head) return &.{};
        return self.ptr.?[self.head..self.tail];
    }

    fn consume(self: *ByteQueue, n: usize) void {
        self.head += n;
        if (self.head >= self.tail) {
            self.head = 0;
            self.tail = 0;
        } else if (self.head >= 65536 and self.head >= self.cap / 2) {
            const rem = self.tail - self.head;
            if (self.ptr) |p| std.mem.copyForwards(u8, p[0..rem], p[self.head..self.tail]);
            self.head = 0;
            self.tail = rem;
        }
    }

    fn append(self: *ByteQueue, data: []const u8, max_cap: usize) bool {
        if (data.len == 0) return true;
        if (self.head > 0 and self.tail + data.len > self.cap) {
            const rem = self.tail - self.head;
            if (self.ptr) |p| std.mem.copyForwards(u8, p[0..rem], p[self.head..self.tail]);
            self.head = 0;
            self.tail = rem;
        }
        const needed = self.tail + data.len;
        if (needed > self.cap) {
            if (needed > max_cap) return false;
            var new_cap: usize = if (self.cap == 0) 65536 else self.cap * 2;
            while (new_cap < needed) new_cap *= 2;
            if (new_cap > max_cap) new_cap = max_cap;
            const raw = realloc(self.ptr, new_cap) orelse return false;
            self.ptr = @ptrCast(raw);
            self.cap = new_cap;
        }
        @memcpy(self.ptr.?[self.tail .. self.tail + data.len], data);
        self.tail += data.len;
        return true;
    }

    fn deinit(self: *ByteQueue) void {
        if (self.ptr) |p| free(p);
        self.* = .{};
    }
};

const FwdStream = struct {
    used: bool = false,
    tcp_fd: c_int = -1,
    host_port: u32 = 0,
    guest_vsock_port: u32 = 0,
    connected: bool = false,
    reset: bool = false,
    peer_eof: bool = false,
    tcp_eof: bool = false,
    tcp_shut: bool = false,
    credit_req_sent: bool = false,
    tx_cnt: u32 = 0,
    peer_buf_alloc: u32 = 65536,
    peer_fwd_cnt: u32 = 0,
    rx_fwd_cnt: u32 = 0,
    rx_advertised: u32 = 0,
    v2t: ByteQueue = .{},
};

const PortForwardMux = struct {
    vsock_fd: c_int = -1,
    direct_vm: ?*KwW2cVm = null,
    ctrl_pipe: [2]c_int = .{ -1, -1 },
    ctrl_ack: u32 = 0,
    listeners: [MAX_PORT_MAPPINGS]PortListener = @splat(.{}),
    num_listeners: usize = 0,
    next_ephemeral: u32 = 40000,
    streams: [MAX_FWD_STREAMS]FwdStream = @splat(.{}),
    tx_q: ByteQueue = .{},
    thread: c.pthread_t = undefined,
    started: bool = false,
};

// ---- Capability-only direct host sockets (wasm_hnet_*) for declared PORTs ----
// Pre-bound listening FDs are created BEFORE entering Seatbelt/seccomp;
// accepted client FDs are inherited directly by forked guest worker processes,
// giving 1-hop native TCP latency with zero socket()/bind()/connect() authority
// and strict Wasm linear-memory SFI bounds checks on every buffer.

const HNET_MAX_FDS: usize = 1024;
var g_hnet_fds: [HNET_MAX_FDS]c_int = @splat(-1);
var g_hnet_wake_pipes: [KW_MAX_CPUS][2]c_int = @splat(.{ -1, -1 }); // but for CPU 0's: hnetWakePipe()
var g_hnet_port_mux: ?*PortForwardMux = null;

// Per-process persistent multi-FD kqueue (macOS) / epoll (Linux) cache (reset across fork()).
// Keeps all polled host sockets permanently registered in the host epoll/kqueue instance
// so multi-client servers (e.g. Redis -c 50) execute O(ready) epoll_pwait/kevent with
// zero per-tick poll() fd-table walks or socket waitqueue lock thrashing.
const HNET_WAKE_TAG: u64 = 0xFFFF_FFFF_FFFF_FFFF;
var g_hnet_kq: c_int = -1;
var g_hnet_kq_wake_fd: c_int = -1;
var g_hnet_ep_fd: [HNET_MAX_FDS]c_int = @splat(-1);
var g_hnet_ep_mask: [HNET_MAX_FDS]u8 = @splat(0); // bit 0 = POLLIN, bit 1 = POLLOUT
var g_hnet_ep_seen: [HNET_MAX_FDS]u64 = @splat(0);
var g_hnet_ep_req_idx: [HNET_MAX_FDS]u16 = @splat(0);
var g_hnet_ep_active: [HNET_MAX_FDS]u16 = undefined;
var g_hnet_ep_active_len: usize = 0;
var g_hnet_ep_gen: u64 = 0;

/// What ends the wait of `cpu` for host sockets. The first CPU's is the VM's own, so that an
/// interrupt from the host, or the end of the machine, does too.
fn hnetWakePipe(vm: *const KwW2cVm, cpu: u32) [2]c_int {
    if (cpu == 0) return vm.wake_pipe;
    return if (cpu < KW_MAX_CPUS) g_hnet_wake_pipes[cpu] else .{ -1, -1 };
}

fn hnetResetKqueueAfterFork() void {
    if (comptime is_linux) {
        if (g_hnet_kq >= 0) _ = c.close(g_hnet_kq);
    }
    g_hnet_kq = -1;
    g_hnet_kq_wake_fd = -1;
    g_hnet_ep_active_len = 0;
    g_hnet_ep_gen = 0;
    @memset(&g_hnet_ep_fd, -1);
    @memset(&g_hnet_ep_mask, 0);
    @memset(&g_hnet_ep_seen, 0);
}

fn hnetEpRemoveActiveSlot(hfd_u: usize) void {
    var i: usize = 0;
    while (i < g_hnet_ep_active_len) : (i += 1) {
        if (g_hnet_ep_active[i] == @as(u16, @intCast(hfd_u))) {
            g_hnet_ep_active_len -= 1;
            g_hnet_ep_active[i] = g_hnet_ep_active[g_hnet_ep_active_len];
            return;
        }
    }
}

fn hostErrnoToLinux(e: c_int) i32 {
    if (e == @intFromEnum(c.E.AGAIN)) return KW_EAGAIN;
    if (e == @intFromEnum(c.E.INTR)) return KW_EINTR;
    if (e == @intFromEnum(c.E.PIPE)) return KW_EPIPE;
    if (e == @intFromEnum(c.E.CONNRESET)) return KW_ECONNRESET;
    if (e == @intFromEnum(c.E.NOTCONN)) return KW_ENOTCONN;
    if (e == @intFromEnum(c.E.BADF)) return KW_EBADF;
    if (e == @intFromEnum(c.E.INVAL)) return KW_EINVAL;
    if (e == @intFromEnum(c.E.MFILE) or e == @intFromEnum(c.E.NFILE)) return KW_EMFILE;
    if (e == @intFromEnum(c.E.NOENT)) return KW_ENOENT;
    return KW_EIO;
}

fn hnetAllocSlot(fd: c_int) i32 {
    for (0..HNET_MAX_FDS) |i| {
        if (g_hnet_fds[i] < 0) {
            g_hnet_fds[i] = fd;
            return @intCast(i);
        }
    }
    return -KW_EMFILE;
}

inline fn hnetGetFd(hfd: i32) ?c_int {
    if (hfd < 0 or hfd >= @as(i32, HNET_MAX_FDS)) return null;
    const fd = g_hnet_fds[@intCast(hfd)];
    if (fd < 0) return null;
    return fd;
}

export fn w2c_unkernel_wasm_hnet_claim_port(uk: *W2cUnkernel, guest_port: u32) callconv(.c) i32 {
    if (uk.vm) |vm| {
        if (clusterEnabled(vm)) |cl| {
            if (guest_port == 0 or guest_port > 65535) return -KW_EINVAL;
            const port: u16 = @intCast(guest_port);
            for (0..CLUSTER_MAX_SOCKS) |i| {
                if (cl.socks[i].state == CSOCK_LISTENING and cl.socks[i].local_port == port) {
                    return -KW_EADDRINUSE;
                }
            }
            const idx = clusterAllocSock(cl) orelse return -KW_EMFILE;
            cl.socks[idx].state = CSOCK_LISTENING;
            cl.socks[idx].local_port = port;
            g_cluster_local_socks |= (@as(u64, 1) << @as(u6, @intCast(idx)));
            return @intCast(idx);
        }
    }
    const mux = g_hnet_port_mux orelse return -KW_ENOENT;
    for (0..mux.num_listeners) |i| {
        if (mux.listeners[i].guest_port == guest_port and mux.listeners[i].fd >= 0) {
            if (@cmpxchgStrong(i32, &mux.listeners[i].claimed, 0, 1, .acq_rel, .acquire) != null) {
                return -KW_ENOENT;
            }
            const lfd = mux.listeners[i].fd;
            unregisterHostOnlyFd(lfd);
            // Synchronize with portForwardLoop so it stops polling lfd before we accept on it.
            if (mux.started and mux.ctrl_pipe[1] >= 0) {
                const prev_ack = @atomicLoad(u32, &mux.ctrl_ack, .acquire);
                const b: [1]u8 = .{1};
                _ = c.write(mux.ctrl_pipe[1], &b, 1);
                var spins: usize = 0;
                while (@atomicLoad(u32, &mux.ctrl_ack, .acquire) == prev_ack and spins < 100000) : (spins += 1) {
                    std.atomic.spinLoopHint();
                }
            }
            return hnetAllocSlot(lfd);
        }
    }
    return -KW_ENOENT;
}

export fn w2c_unkernel_wasm_hnet_accept(uk: *W2cUnkernel, listen_hfd: i32, peer_out_ptr: u64, nonblock: u32) callconv(.c) i32 {
    _ = nonblock;
    const vm = uk.vm.?;
    if (clusterEnabled(vm)) |cl| {
        const det = detEnabled(vm) orelse return -KW_EINVAL;
        _ = detChargePartialFuel(vm.cpu_id, det);
        clusterMaterializeDue(vm, det, cl);
        if (listen_hfd < 0 or listen_hfd >= @as(i32, CLUSTER_MAX_SOCKS)) return -KW_EBADF;
        const ls = &cl.socks[@intCast(listen_hfd)];
        if (ls.state != CSOCK_LISTENING) return -KW_EINVAL;
        if (ls.backlog_len == 0) return -KW_EAGAIN;
        const child_idx = ls.backlog[ls.backlog_head];
        ls.backlog[ls.backlog_head] = -1;
        ls.backlog_head = @intCast((@as(usize, ls.backlog_head) + 1) % CLUSTER_BACKLOG_CAP);
        ls.backlog_len -= 1;
        if (child_idx < 0 or child_idx >= @as(i32, CLUSTER_MAX_SOCKS)) return -KW_EIO;
        const cs = &cl.socks[@intCast(child_idx)];
        if (peer_out_ptr != 0) {
            var peer: [8]u8 = @splat(0);
            const ip4 = wire.clusterNodeToIpv4(cs.peer_node);
            @memcpy(peer[0..4], &ip4);
            std.mem.writeInt(u16, peer[4..6], std.mem.nativeToBig(u16, cs.peer_port), .little);
            @memcpy(memPtr(vm, peer_out_ptr, 8)[0..8], &peer);
        }
        g_cluster_local_socks |= (@as(u64, 1) << @as(u6, @intCast(child_idx)));
        return child_idx;
    }
    const lfd = hnetGetFd(listen_hfd) orelse return -KW_EBADF;
    var sin: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
    var slen: c.socklen_t = @sizeOf(c.sockaddr.in);
    const cfd = c.accept(lfd, @ptrCast(&sin), &slen);
    if (cfd < 0) return -hostErrnoToLinux(c._errno().*);

    setNonBlockCloexec(cfd);
    const one: c_int = 1;
    _ = c.setsockopt(cfd, c.IPPROTO.TCP, c.TCP.NODELAY, &one, @sizeOf(c_int));

    const slot = hnetAllocSlot(cfd);
    if (slot < 0) {
        _ = c.close(cfd);
        return slot;
    }
    if (peer_out_ptr != 0) {
        var peer: [8]u8 = @splat(0);
        std.mem.writeInt(u32, peer[0..4], sin.addr, .little);
        std.mem.writeInt(u16, peer[4..6], sin.port, .little);
        @memcpy(memPtr(vm, peer_out_ptr, 8)[0..8], &peer);
    }
    return slot;
}

export fn w2c_unkernel_wasm_hnet_recv(uk: *W2cUnkernel, hfd: i32, buf_ptr: u64, len: u64, flags: u32) callconv(.c) i64 {
    const vm = uk.vm.?;
    if (clusterEnabled(vm)) |cl| {
        const det = detEnabled(vm) orelse return -KW_EINVAL;
        _ = detChargePartialFuel(vm.cpu_id, det);
        clusterMaterializeDue(vm, det, cl);
        if (hfd < 0 or hfd >= @as(i32, CLUSTER_MAX_SOCKS)) return -KW_EBADF;
        const s = &cl.socks[@intCast(hfd)];
        if (s.state == CSOCK_CLOSED_ERROR) return -@as(i64, if (s.so_error != 0) s.so_error else KW_ECONNRESET);
        if (s.state != CSOCK_CONNECTED) return -KW_ENOTCONN;
        if (len == 0) return 0;
        if (s.rx_len > 0) {
            const take: usize = @intCast(@min(len, @as(u64, s.rx_len)));
            const dst = memPtr(vm, buf_ptr, take);
            const peek = (flags & 0x2) != 0;
            const n = clusterSockRxRead(s, dst[0..take], peek);
            return @intCast(n);
        }
        if (s.peer_rst != 0) return -KW_ECONNRESET;
        if (s.peer_eof != 0) return 0;
        return -KW_EAGAIN;
    }
    const fd = hnetGetFd(hfd) orelse return -KW_EBADF;
    if (len == 0) return 0;
    const n: usize = @intCast(@min(len, 16 * 1024 * 1024));
    const dst = memPtr(vm, buf_ptr, n);
    // Linux MSG_PEEK == 0x2; use direct recvfrom() socket syscall (skips BSD VFS dofileread!).
    const rflags: u32 = if ((flags & 0x2) != 0) c.MSG.PEEK else 0;
    const rn: isize = c.recvfrom(fd, dst, n, rflags, null, null);
    if (rn < 0) return -@as(i64, hostErrnoToLinux(c._errno().*));
    return @intCast(rn);
}

export fn w2c_unkernel_wasm_hnet_send(uk: *W2cUnkernel, hfd: i32, buf_ptr: u64, len: u64, flags: u32) callconv(.c) i64 {
    _ = flags;
    const vm = uk.vm.?;
    if (clusterEnabled(vm)) |cl| {
        const det = detEnabled(vm) orelse return -KW_EINVAL;
        _ = detChargePartialFuel(vm.cpu_id, det);
        clusterMaterializeDue(vm, det, cl);
        if (hfd < 0 or hfd >= @as(i32, CLUSTER_MAX_SOCKS)) return -KW_EBADF;
        const s = &cl.socks[@intCast(hfd)];
        if (s.state == CSOCK_CLOSED_ERROR or s.peer_rst != 0 or s.local_shut_wr != 0) return -KW_EPIPE;
        if (s.state != CSOCK_CONNECTED) return -KW_ENOTCONN;
        if (len == 0) return 0;
        const take: usize = @intCast(@min(len, wire.CLUSTER_MAX_PAYLOAD));
        const src = memPtr(vm, buf_ptr, take);
        const dir: u8 = if (s.is_client != 0) 0 else 1;
        clusterEnqueueTx(vm, det, cl, wire.CLUSTER_EV_DATA, dir, s.peer_node, s.conn_id, s.local_port, s.peer_port, 0, src[0..take]);
        return @intCast(take);
    }
    const fd = hnetGetFd(hfd) orelse return -KW_EBADF;
    if (len == 0) return 0;
    const n: usize = @intCast(@min(len, 16 * 1024 * 1024));
    const src = memPtr(vm, buf_ptr, n);
    // SIGPIPE is set to SIG_IGN in hostMain, so sendto() returns -1/EPIPE safely.
    const wn = c.sendto(fd, src, n, 0, null, 0);
    if (wn < 0) return -@as(i64, hostErrnoToLinux(c._errno().*));
    return @intCast(wn);
}

export fn w2c_unkernel_wasm_hnet_poll(
    uk: *W2cUnkernel,
    hfds_ptr: u64,
    events_ptr: u64,
    revents_ptr: u64,
    nfds: u32,
    timeout_ms: i32,
) callconv(.c) i32 {
    const vm = uk.vm.?;
    checkExitRequested(vm);
    const ready = hnetPoll(vm, hfds_ptr, events_ptr, revents_ptr, nfds, timeout_ms);
    checkExitRequested(vm);
    return ready;
}

fn hnetPoll(vm: *KwW2cVm, hfds_ptr: u64, events_ptr: u64, revents_ptr: u64, nfds: u32, timeout_ms: i32) i32 {
    if (nfds > HNET_MAX_FDS) return -KW_EINVAL;
    const count: usize = @intCast(nfds);

    if (clusterEnabled(vm)) |cl| {
        const det = detEnabled(vm) orelse return -KW_EINVAL;
        _ = detChargePartialFuel(vm.cpu_id, det);
        const deadline_ns: u64 = if (timeout_ms < 0)
            std.math.maxInt(u64)
        else
            det.vtime_ns +| (@as(u64, @intCast(timeout_ms)) * 1_000_000);

        const hfds_bytes = if (count > 0) memPtr(vm, hfds_ptr, count * 4) else undefined;
        const ev_bytes = if (count > 0) memPtr(vm, events_ptr, count * 4) else undefined;
        const rev_bytes = if (count > 0) memPtr(vm, revents_ptr, count * 4) else undefined;

        while (true) {
            checkExitRequested(vm);
            clusterMaterializeDue(vm, det, cl);
            var ready: i32 = 0;
            for (0..count) |i| {
                const hfd = std.mem.readInt(i32, hfds_bytes[i * 4 ..][0..4], .little);
                const gev = std.mem.readInt(u32, ev_bytes[i * 4 ..][0..4], .little);
                const gr: u32 = if (hfd >= 0 and hfd < @as(i32, CLUSTER_MAX_SOCKS))
                    clusterSockPollRevents(&cl.socks[@intCast(hfd)], gev)
                else
                    0x0020; // POLLNVAL
                std.mem.writeInt(u32, rev_bytes[i * 4 ..][0..4], gr, .little);
                if (gr != 0) ready += 1;
            }
            if (ready > 0 or timeout_ms == 0 or det.vtime_ns >= deadline_ns or cl.exited_notified != 0) return ready;

            const cpu = vm.cpu_id;
            det.cpu_state[cpu] = DET_CPU_SOCK_WAIT;
            if (count == 1) {
                det.cpu_wait_hfd[cpu] = std.mem.readInt(i32, hfds_bytes[0..4], .little);
                det.cpu_wait_hev[cpu] = std.mem.readInt(u32, ev_bytes[0..4], .little);
            } else {
                det.cpu_wait_hfd[cpu] = -2;
                det.cpu_wait_hev[cpu] = @truncate(cl.rx_delivered_seq);
            }
            det.cpu_wake_ns[cpu] = deadline_ns;
            detScheduleNext(vm, det, false);
        }
    }

    const wake_rfd = hnetWakePipe(vm, vm.cpu_id)[0];

    // Fast persistent multi-FD kqueue (macOS) / epoll (Linux) path.
    // Handles 1..HNET_MAX_FDS sockets simultaneously with zero per-tick
    // poll() fd-table walks or socket waitqueue lock contention in steady state.
    if (comptime (builtin.os.tag == .macos or is_linux)) {
        if (count > 0) fast_path: {
            const hfds_bytes = memPtr(vm, hfds_ptr, count * 4);
            const ev_bytes = memPtr(vm, events_ptr, count * 4);
            const rev_bytes = memPtr(vm, revents_ptr, count * 4);

            // Validate inputs: all hfds must be valid, distinct, and not request POLLPRI (0x0002).
            g_hnet_ep_gen +%= 1;
            if (g_hnet_ep_gen == 0) {
                @memset(&g_hnet_ep_seen, 0);
                g_hnet_ep_gen = 1;
            }
            const gen = g_hnet_ep_gen;
            for (0..count) |i| {
                const hfd = std.mem.readInt(i32, hfds_bytes[i * 4 ..][0..4], .little);
                const gev = std.mem.readInt(u32, ev_bytes[i * 4 ..][0..4], .little);
                if ((gev & 0x0002) != 0) break :fast_path;
                if (hnetGetFd(hfd) == null) break :fast_path;
                const hfd_u: usize = @intCast(hfd);
                if (g_hnet_ep_seen[hfd_u] == gen) break :fast_path; // duplicate hfd
                g_hnet_ep_seen[hfd_u] = gen;
                g_hnet_ep_req_idx[hfd_u] = @intCast(i);
            }

            if (comptime builtin.os.tag == .macos) {
                if (g_hnet_kq < 0) {
                    const kq = c.kqueue();
                    if (kq < 0) break :fast_path;
                    _ = c.fcntl(kq, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
                    g_hnet_kq = kq;
                }
                var changes: [128]c.Kevent = undefined;
                var nchanges: usize = 0;
                var out_evs: [128]c.Kevent = undefined;

                if (wake_rfd >= 0 and g_hnet_kq_wake_fd != wake_rfd) {
                    if (g_hnet_kq_wake_fd >= 0) {
                        var del_w: [1]c.Kevent = .{std.mem.zeroes(c.Kevent)};
                        del_w[0].ident = @intCast(g_hnet_kq_wake_fd);
                        del_w[0].filter = c.EVFILT.READ;
                        del_w[0].flags = c.EV.DELETE;
                        _ = c.kevent(g_hnet_kq, &del_w, 1, &out_evs, 0, null);
                    }
                    changes[nchanges] = std.mem.zeroes(c.Kevent);
                    changes[nchanges].ident = @intCast(wake_rfd);
                    changes[nchanges].filter = c.EVFILT.READ;
                    changes[nchanges].flags = c.EV.ADD;
                    changes[nchanges].udata = 0;
                    nchanges += 1;
                    g_hnet_kq_wake_fd = wake_rfd;
                }

                // 1. Add/update any new or changed sockets in kqueue.
                for (0..count) |i| {
                    std.mem.writeInt(u32, rev_bytes[i * 4 ..][0..4], 0, .little);
                    const hfd = std.mem.readInt(i32, hfds_bytes[i * 4 ..][0..4], .little);
                    const hfd_u: usize = @intCast(hfd);
                    const fd = g_hnet_fds[hfd_u];
                    const gev = std.mem.readInt(u32, ev_bytes[i * 4 ..][0..4], .little);
                    const want: u8 = (if ((gev & 0x0001) != 0) @as(u8, 1) else 0) |
                        (if ((gev & 0x0004) != 0) @as(u8, 2) else 0);
                    const cur_fd = g_hnet_ep_fd[hfd_u];
                    const cur_mask = g_hnet_ep_mask[hfd_u];
                    if (cur_fd == fd and cur_mask == want) continue;

                    if (nchanges + 4 > changes.len) {
                        _ = c.kevent(g_hnet_kq, &changes, @intCast(nchanges), &out_evs, 0, null);
                        nchanges = 0;
                    }
                    if (cur_fd >= 0 and cur_fd != fd) {
                        if ((cur_mask & 1) != 0) {
                            changes[nchanges] = std.mem.zeroes(c.Kevent);
                            changes[nchanges].ident = @intCast(cur_fd);
                            changes[nchanges].filter = c.EVFILT.READ;
                            changes[nchanges].flags = c.EV.DELETE;
                            nchanges += 1;
                        }
                        if ((cur_mask & 2) != 0) {
                            changes[nchanges] = std.mem.zeroes(c.Kevent);
                            changes[nchanges].ident = @intCast(cur_fd);
                            changes[nchanges].filter = c.EVFILT.WRITE;
                            changes[nchanges].flags = c.EV.DELETE;
                            nchanges += 1;
                        }
                    }
                    const old_m: u8 = if (cur_fd == fd) cur_mask else 0;
                    if ((old_m & 1) != 0 and (want & 1) == 0) {
                        changes[nchanges] = std.mem.zeroes(c.Kevent);
                        changes[nchanges].ident = @intCast(fd);
                        changes[nchanges].filter = c.EVFILT.READ;
                        changes[nchanges].flags = c.EV.DELETE;
                        nchanges += 1;
                    } else if ((old_m & 1) == 0 and (want & 1) != 0) {
                        changes[nchanges] = std.mem.zeroes(c.Kevent);
                        changes[nchanges].ident = @intCast(fd);
                        changes[nchanges].filter = c.EVFILT.READ;
                        changes[nchanges].flags = c.EV.ADD;
                        changes[nchanges].udata = hfd_u + 1;
                        nchanges += 1;
                    }
                    if ((old_m & 2) != 0 and (want & 2) == 0) {
                        changes[nchanges] = std.mem.zeroes(c.Kevent);
                        changes[nchanges].ident = @intCast(fd);
                        changes[nchanges].filter = c.EVFILT.WRITE;
                        changes[nchanges].flags = c.EV.DELETE;
                        nchanges += 1;
                    } else if ((old_m & 2) == 0 and (want & 2) != 0) {
                        changes[nchanges] = std.mem.zeroes(c.Kevent);
                        changes[nchanges].ident = @intCast(fd);
                        changes[nchanges].filter = c.EVFILT.WRITE;
                        changes[nchanges].flags = c.EV.ADD;
                        changes[nchanges].udata = hfd_u + 1;
                        nchanges += 1;
                    }
                    const was_active = (cur_fd >= 0);
                    if (want != 0) {
                        if (!was_active) {
                            g_hnet_ep_active[g_hnet_ep_active_len] = @intCast(hfd_u);
                            g_hnet_ep_active_len += 1;
                        }
                        g_hnet_ep_fd[hfd_u] = fd;
                        g_hnet_ep_mask[hfd_u] = want;
                    } else {
                        if (was_active) hnetEpRemoveActiveSlot(hfd_u);
                        g_hnet_ep_fd[hfd_u] = -1;
                        g_hnet_ep_mask[hfd_u] = 0;
                    }
                }

                // 2. Remove any previously registered sockets no longer in the poll set.
                var ai: usize = 0;
                while (ai < g_hnet_ep_active_len) {
                    const h: usize = g_hnet_ep_active[ai];
                    if (g_hnet_ep_seen[h] == gen) {
                        ai += 1;
                        continue;
                    }
                    const old_fd = g_hnet_ep_fd[h];
                    const old_m = g_hnet_ep_mask[h];
                    if (old_fd >= 0) {
                        if (nchanges + 2 > changes.len) {
                            _ = c.kevent(g_hnet_kq, &changes, @intCast(nchanges), &out_evs, 0, null);
                            nchanges = 0;
                        }
                        if ((old_m & 1) != 0) {
                            changes[nchanges] = std.mem.zeroes(c.Kevent);
                            changes[nchanges].ident = @intCast(old_fd);
                            changes[nchanges].filter = c.EVFILT.READ;
                            changes[nchanges].flags = c.EV.DELETE;
                            nchanges += 1;
                        }
                        if ((old_m & 2) != 0) {
                            changes[nchanges] = std.mem.zeroes(c.Kevent);
                            changes[nchanges].ident = @intCast(old_fd);
                            changes[nchanges].filter = c.EVFILT.WRITE;
                            changes[nchanges].flags = c.EV.DELETE;
                            nchanges += 1;
                        }
                    }
                    g_hnet_ep_fd[h] = -1;
                    g_hnet_ep_mask[h] = 0;
                    g_hnet_ep_active_len -= 1;
                    g_hnet_ep_active[ai] = g_hnet_ep_active[g_hnet_ep_active_len];
                }

                var ts: c.timespec = undefined;
                const ts_ptr: ?*const c.timespec = if (timeout_ms < 0)
                    null
                else if (timeout_ms == 0) blk: {
                    ts = .{ .sec = 0, .nsec = 0 };
                    break :blk &ts;
                } else blk: {
                    ts = .{
                        .sec = @divTrunc(@as(isize, timeout_ms), 1000),
                        .nsec = @rem(@as(isize, timeout_ms), 1000) * 1_000_000,
                    };
                    break :blk &ts;
                };

                const kr = c.kevent(
                    g_hnet_kq,
                    &changes,
                    @intCast(nchanges),
                    &out_evs,
                    out_evs.len,
                    ts_ptr,
                );
                if (kr < 0) {
                    const e = c._errno().*;
                    if (e == @intFromEnum(c.E.INTR)) return 0;
                    return -hostErrnoToLinux(e);
                }
                var ready: i32 = 0;
                const n_out: usize = @intCast(kr);
                for (0..n_out) |i| {
                    const ev = out_evs[i];
                    if (ev.udata == 0) {
                        if (g_hnet_kq_wake_fd >= 0) {
                            var drain: [64]u8 = undefined;
                            while (c.read(g_hnet_kq_wake_fd, &drain, drain.len) > 0) {}
                        }
                        continue;
                    }
                    const hfd_u = ev.udata - 1;
                    if (hfd_u >= HNET_MAX_FDS or g_hnet_ep_seen[hfd_u] != gen) continue;
                    const req_idx: usize = g_hnet_ep_req_idx[hfd_u];
                    var gr: u32 = std.mem.readInt(u32, rev_bytes[req_idx * 4 ..][0..4], .little);
                    const was_zero = (gr == 0);
                    if (ev.filter == c.EVFILT.READ) {
                        gr |= 0x0001;
                        if ((ev.flags & c.EV.EOF) != 0) gr |= 0x0010 | 0x2000;
                    } else if (ev.filter == c.EVFILT.WRITE) {
                        gr |= 0x0004;
                        if ((ev.flags & c.EV.EOF) != 0) gr |= 0x0010;
                    }
                    if ((ev.flags & c.EV.ERROR) != 0) gr |= 0x0008;
                    if (gr != 0) {
                        std.mem.writeInt(u32, rev_bytes[req_idx * 4 ..][0..4], gr, .little);
                        if (was_zero) ready += 1;
                    }
                }
                return ready;
            } else {
                const linux = std.os.linux;
                if (g_hnet_kq < 0) {
                    const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
                    if (linux.errno(ep_rc) != .SUCCESS) break :fast_path;
                    g_hnet_kq = @intCast(ep_rc);
                }

                if (wake_rfd >= 0 and g_hnet_kq_wake_fd != wake_rfd) {
                    if (g_hnet_kq_wake_fd >= 0) {
                        _ = linux.epoll_ctl(g_hnet_kq, linux.EPOLL.CTL_DEL, g_hnet_kq_wake_fd, null);
                    }
                    var wev = linux.epoll_event{
                        .events = linux.EPOLL.IN,
                        .data = .{ .u64 = HNET_WAKE_TAG },
                    };
                    const arc = linux.epoll_ctl(g_hnet_kq, linux.EPOLL.CTL_ADD, wake_rfd, &wev);
                    // The host limits how much a user's epolls watch; poll() needs none of that.
                    g_hnet_kq_wake_fd = if (linux.errno(arc) == .SUCCESS) wake_rfd else -1;
                    if (g_hnet_kq_wake_fd < 0) break :fast_path;
                }

                // 1. Add/update any new or changed sockets in epoll (0 syscalls in steady state!).
                for (0..count) |i| {
                    std.mem.writeInt(u32, rev_bytes[i * 4 ..][0..4], 0, .little);
                    const hfd = std.mem.readInt(i32, hfds_bytes[i * 4 ..][0..4], .little);
                    const hfd_u: usize = @intCast(hfd);
                    const fd = g_hnet_fds[hfd_u];
                    const gev = std.mem.readInt(u32, ev_bytes[i * 4 ..][0..4], .little);
                    const want: u8 = (if ((gev & 0x0001) != 0) @as(u8, 1) else 0) |
                        (if ((gev & 0x0004) != 0) @as(u8, 2) else 0);
                    const cur_fd = g_hnet_ep_fd[hfd_u];
                    const cur_mask = g_hnet_ep_mask[hfd_u];
                    if (cur_fd == fd and cur_mask == want) continue;

                    const was_active = (cur_fd >= 0);
                    if (cur_fd >= 0 and cur_fd != fd) {
                        _ = linux.epoll_ctl(g_hnet_kq, linux.EPOLL.CTL_DEL, cur_fd, null);
                    }
                    if (want != 0) {
                        var ep_ev: u32 = linux.EPOLL.RDHUP;
                        if ((want & 1) != 0) ep_ev |= linux.EPOLL.IN;
                        if ((want & 2) != 0) ep_ev |= linux.EPOLL.OUT;
                        var ev = linux.epoll_event{
                            .events = ep_ev,
                            .data = .{ .u64 = @intCast(hfd_u) },
                        };
                        const known = cur_fd == fd and cur_mask != 0 and
                            linux.errno(linux.epoll_ctl(g_hnet_kq, linux.EPOLL.CTL_MOD, fd, &ev)) == .SUCCESS;
                        if (!known and linux.errno(linux.epoll_ctl(g_hnet_kq, linux.EPOLL.CTL_ADD, fd, &ev)) != .SUCCESS) {
                            if (was_active) hnetEpRemoveActiveSlot(hfd_u);
                            g_hnet_ep_fd[hfd_u] = -1;
                            g_hnet_ep_mask[hfd_u] = 0;
                            break :fast_path;
                        }
                        if (!was_active) {
                            g_hnet_ep_active[g_hnet_ep_active_len] = @intCast(hfd_u);
                            g_hnet_ep_active_len += 1;
                        }
                        g_hnet_ep_fd[hfd_u] = fd;
                        g_hnet_ep_mask[hfd_u] = want;
                    } else {
                        if (cur_fd == fd) {
                            _ = linux.epoll_ctl(g_hnet_kq, linux.EPOLL.CTL_DEL, fd, null);
                        }
                        if (was_active) hnetEpRemoveActiveSlot(hfd_u);
                        g_hnet_ep_fd[hfd_u] = -1;
                        g_hnet_ep_mask[hfd_u] = 0;
                    }
                }

                // 2. Remove any previously registered sockets no longer in the poll set.
                var ai: usize = 0;
                while (ai < g_hnet_ep_active_len) {
                    const h: usize = g_hnet_ep_active[ai];
                    if (g_hnet_ep_seen[h] == gen) {
                        ai += 1;
                        continue;
                    }
                    if (g_hnet_ep_fd[h] >= 0) {
                        _ = linux.epoll_ctl(g_hnet_kq, linux.EPOLL.CTL_DEL, g_hnet_ep_fd[h], null);
                    }
                    g_hnet_ep_fd[h] = -1;
                    g_hnet_ep_mask[h] = 0;
                    g_hnet_ep_active_len -= 1;
                    g_hnet_ep_active[ai] = g_hnet_ep_active[g_hnet_ep_active_len];
                }

                var out_evs: [128]linux.epoll_event = undefined;
                const er = linux.epoll_pwait(g_hnet_kq, &out_evs, out_evs.len, timeout_ms, null);
                const e = linux.errno(er);
                if (e != .SUCCESS) {
                    if (e == .INTR) return 0;
                    return -hostErrnoToLinux(@intFromEnum(e));
                }
                var ready: i32 = 0;
                const n_out: usize = er;
                for (0..n_out) |i| {
                    const ev = out_evs[i];
                    if (ev.data.u64 == HNET_WAKE_TAG) {
                        if (g_hnet_kq_wake_fd >= 0) {
                            var drain: [64]u8 = undefined;
                            while (c.read(g_hnet_kq_wake_fd, &drain, drain.len) > 0) {}
                        }
                        continue;
                    }
                    const hfd_u: usize = @intCast(ev.data.u64);
                    if (hfd_u >= HNET_MAX_FDS or g_hnet_ep_seen[hfd_u] != gen) continue;
                    var gr: u32 = 0;
                    if ((ev.events & linux.EPOLL.IN) != 0) gr |= 0x0001;
                    if ((ev.events & linux.EPOLL.OUT) != 0) gr |= 0x0004;
                    if ((ev.events & linux.EPOLL.ERR) != 0) gr |= 0x0008;
                    if ((ev.events & (linux.EPOLL.HUP | linux.EPOLL.RDHUP)) != 0) gr |= 0x0010 | 0x2000;
                    if (gr != 0) {
                        const req_idx: usize = g_hnet_ep_req_idx[hfd_u];
                        std.mem.writeInt(u32, rev_bytes[req_idx * 4 ..][0..4], gr, .little);
                        ready += 1;
                    }
                }
                return ready;
            }
        }
    }

    var pfds: [HNET_MAX_FDS + 1]c.pollfd = undefined;
    if (count > 0) {
        const hfds_bytes = memPtr(vm, hfds_ptr, count * 4);
        const ev_bytes = memPtr(vm, events_ptr, count * 4);
        for (0..count) |i| {
            const hfd = std.mem.readInt(i32, hfds_bytes[i * 4 ..][0..4], .little);
            const gev = std.mem.readInt(u32, ev_bytes[i * 4 ..][0..4], .little);
            var hev: i16 = 0;
            if ((gev & 0x0001) != 0) hev |= c.POLL.IN;
            if ((gev & 0x0004) != 0) hev |= c.POLL.OUT;
            if ((gev & 0x0002) != 0) hev |= c.POLL.PRI;
            pfds[i] = .{
                .fd = hnetGetFd(hfd) orelse -1,
                .events = hev,
                .revents = 0,
            };
        }
    }
    var total_nfds: usize = count;
    const poll_wake = (timeout_ms != 0 and wake_rfd >= 0);
    if (poll_wake) {
        pfds[total_nfds] = .{ .fd = wake_rfd, .events = c.POLL.IN, .revents = 0 };
        total_nfds += 1;
    }

    const pr = c.poll(&pfds, @intCast(total_nfds), timeout_ms);
    if (pr < 0) {
        const e = c._errno().*;
        if (e == @intFromEnum(c.E.INTR)) return 0;
        return -hostErrnoToLinux(e);
    }
    if (poll_wake and (pfds[count].revents & c.POLL.IN) != 0) {
        var drain: [64]u8 = undefined;
        while (c.read(wake_rfd, &drain, drain.len) > 0) {}
    }

    var ready: i32 = 0;
    if (count > 0) {
        const rev_bytes = memPtr(vm, revents_ptr, count * 4);
        for (0..count) |i| {
            const hr = pfds[i].revents;
            var gr: u32 = 0;
            if ((hr & c.POLL.IN) != 0) gr |= 0x0001;
            if ((hr & c.POLL.OUT) != 0) gr |= 0x0004;
            if ((hr & c.POLL.PRI) != 0) gr |= 0x0002;
            if ((hr & c.POLL.ERR) != 0) gr |= 0x0008;
            if ((hr & c.POLL.HUP) != 0) gr |= 0x0010 | 0x2000; // POLLHUP | POLLRDHUP
            if ((hr & c.POLL.NVAL) != 0) gr |= 0x0020;
            std.mem.writeInt(u32, rev_bytes[i * 4 ..][0..4], gr, .little);
            if (gr != 0) ready += 1;
        }
    }
    return ready;
}

export fn w2c_unkernel_wasm_hnet_wake(uk: *W2cUnkernel, cpu: u32) callconv(.c) void {
    const vm = uk.vm.?;
    if (clusterEnabled(vm) != null) return;
    const wake_wfd = hnetWakePipe(vm, cpu)[1];
    if (wake_wfd >= 0) {
        const b: [1]u8 = .{1};
        _ = c.write(wake_wfd, &b, 1);
    }
}

export fn w2c_unkernel_wasm_hnet_shutdown(uk: *W2cUnkernel, hfd: i32, how: i32) callconv(.c) i32 {
    if (uk.vm) |vm| {
        if (clusterEnabled(vm)) |cl| {
            const det = detEnabled(vm) orelse return -KW_EINVAL;
            if (hfd < 0 or hfd >= @as(i32, CLUSTER_MAX_SOCKS)) return -KW_EBADF;
            const s = &cl.socks[@intCast(hfd)];
            if (s.state == CSOCK_FREE) return -KW_EBADF;
            if ((how == 1 or how == 2) and s.state == CSOCK_CONNECTED and s.local_shut_wr == 0) {
                s.local_shut_wr = 1;
                const dir: u8 = if (s.is_client != 0) 0 else 1;
                clusterEnqueueTx(vm, det, cl, wire.CLUSTER_EV_FIN, dir, s.peer_node, s.conn_id, s.local_port, s.peer_port, 0, &.{});
            }
            return 0;
        }
    }
    const fd = hnetGetFd(hfd) orelse return -KW_EBADF;
    const h: c_int = switch (how) {
        0 => c.SHUT.RD,
        1 => c.SHUT.WR,
        else => c.SHUT.RDWR,
    };
    if (shutdown(fd, h) != 0) return -hostErrnoToLinux(c._errno().*);
    return 0;
}

export fn w2c_unkernel_wasm_hnet_close(uk: *W2cUnkernel, hfd: i32) callconv(.c) i32 {
    if (uk.vm) |vm| {
        if (clusterEnabled(vm)) |cl| {
            const det = detEnabled(vm) orelse return -KW_EINVAL;
            if (hfd < 0 or hfd >= @as(i32, CLUSTER_MAX_SOCKS)) return -KW_EBADF;
            const bit: u64 = @as(u64, 1) << @as(u6, @intCast(hfd));
            if ((g_cluster_local_socks & bit) == 0) return -KW_EBADF;
            g_cluster_local_socks &= ~bit;
            const s = &cl.socks[@intCast(hfd)];
            if (s.state == CSOCK_FREE) return -KW_EBADF;
            if (s.refcount > 1) {
                s.refcount -= 1;
                return 0;
            }
            s.refcount = 0;
            if (s.state == CSOCK_CONNECTED and s.local_shut_wr == 0) {
                const dir: u8 = if (s.is_client != 0) 0 else 1;
                clusterEnqueueTx(vm, det, cl, wire.CLUSTER_EV_FIN, dir, s.peer_node, s.conn_id, s.local_port, s.peer_port, 0, &.{});
            }
            s.state = CSOCK_FREE;
            return 0;
        }
    }
    if (hfd < 0 or hfd >= @as(i32, HNET_MAX_FDS)) return -KW_EBADF;
    const idx: usize = @intCast(hfd);
    const fd = g_hnet_fds[idx];
    if (fd < 0) return -KW_EBADF;
    if (g_hnet_ep_fd[idx] >= 0) {
        if (comptime is_linux) {
            if (g_hnet_kq >= 0) {
                _ = std.os.linux.epoll_ctl(g_hnet_kq, std.os.linux.EPOLL.CTL_DEL, g_hnet_ep_fd[idx], null);
            }
        }
        g_hnet_ep_fd[idx] = -1;
        g_hnet_ep_mask[idx] = 0;
        hnetEpRemoveActiveSlot(idx);
    }
    g_hnet_fds[idx] = -1;
    _ = c.close(fd);
    return 0;
}

// ---- Pre-sandbox SCM_RIGHTS Outbound Egress Broker (default-allow + --no-net / --allow-host) ----
// Spawned BEFORE entering Seatbelt/seccomp-bpf so the sandboxed Wasm host process
// itself NEVER holds socket()/bind()/connect() authority (SECURITY.md). Connected
// TCP/UDP FDs are passed back via SCM_RIGHTS over a pre-opened AF_UNIX socketpair,
// giving 1-hop native speed on all subsequent send/recv/kqueue/epoll operations.

const MAX_EGRESS_ALLOW_SPECS: usize = 64;
const MAX_EGRESS_RULES: usize = 256;

const EgressReq = wire.EgressReq;
const EgressResp = wire.EgressResp;
const EgressRule = wire.EgressRule;
const HostDnsInfo = wire.HostDnsInfo;

var g_egress_fd: c_int = -1;
var g_egress_broker_pid: c.pid_t = 0;

fn addEgressRule(rules: *[MAX_EGRESS_RULES]EgressRule, count: *usize, r: EgressRule) void {
    if (count.* >= MAX_EGRESS_RULES) return;
    rules[count.*] = r;
    count.* += 1;
}

fn compileAllowHostSpec(
    spec: []const u8,
    rules: *[MAX_EGRESS_RULES]EgressRule,
    num_rules: *usize,
    saw_hostname: *bool,
) void {
    var host_part = std.mem.trim(u8, spec, " \t\r\n");
    if (host_part.len == 0) return;

    var port_be: u16 = 0;
    if (host_part[0] == '[') {
        if (std.mem.indexOfScalar(u8, host_part, ']')) |rb| {
            const after = host_part[rb + 1 ..];
            if (after.len > 1 and after[0] == ':') {
                const p = std.fmt.parseInt(u16, after[1..], 10) catch 0;
                port_be = std.mem.nativeToBig(u16, p);
            }
            host_part = host_part[1..rb];
        }
    } else if (std.mem.lastIndexOfScalar(u8, host_part, ':')) |colon| {
        // Only split :PORT if there is a single colon (IPv4 or hostname, not bare IPv6).
        if (std.mem.indexOfScalar(u8, host_part, ':') == colon) {
            const p = std.fmt.parseInt(u16, host_part[colon + 1 ..], 10) catch 0;
            port_be = std.mem.nativeToBig(u16, p);
            host_part = host_part[0..colon];
        }
    }

    var prefix_opt: ?u8 = null;
    if (std.mem.indexOfScalar(u8, host_part, '/')) |slash| {
        prefix_opt = std.fmt.parseInt(u8, host_part[slash + 1 ..], 10) catch null;
        host_part = host_part[0..slash];
    }

    if (wire.parseIpv4Bytes(host_part)) |ip4| {
        var addr: [16]u8 = @splat(0);
        @memcpy(addr[0..4], &ip4);
        const plen: u8 = @min(prefix_opt orelse 32, 32);
        addEgressRule(rules, num_rules, .{ .af = 2, .prefix_len = plen, .port_be = port_be, .addr = addr });
        return;
    }

    // Hostname (or bare IPv6): resolve via host getaddrinfo() inside pre-sandbox broker.
    saw_hostname.* = true;
    var hbuf: [256]u8 = undefined;
    if (host_part.len >= hbuf.len) return;
    @memcpy(hbuf[0..host_part.len], host_part);
    hbuf[host_part.len] = 0;

    var out_af: [16]u8 = undefined;
    var out_addrs: [16 * 16]u8 = undefined;
    const n = uk_meta_resolve_host(@ptrCast(&hbuf), &out_af, &out_addrs, 16);
    if (n <= 0) return;
    const count: usize = @intCast(n);
    for (0..count) |i| {
        var addr: [16]u8 = undefined;
        @memcpy(&addr, out_addrs[i * 16 .. (i + 1) * 16]);
        const max_p: u8 = if (out_af[i] == 2) 32 else 128;
        const plen: u8 = @min(prefix_opt orelse max_p, max_p);
        addEgressRule(rules, num_rules, .{ .af = out_af[i], .prefix_len = plen, .port_be = port_be, .addr = addr });
    }
}

fn detectHostDnsServers() HostDnsInfo {
    const fd = c.open("/etc/resolv.conf", .{ .ACCMODE = .RDONLY }, @as(c.mode_t, 0));
    if (fd >= 0) {
        defer _ = c.close(fd);
        var buf: [4096]u8 = undefined;
        const rn = c.read(fd, &buf, buf.len);
        if (rn > 0) {
            return wire.parseResolvConfText(buf[0..@intCast(rn)]);
        }
    }
    return wire.parseResolvConfText("");
}

fn egressBrokerLoop(sock_fd: c_int, allow_specs: []const [*:0]const u8, dns_info: HostDnsInfo) noreturn {
    var rules: [MAX_EGRESS_RULES]EgressRule = @splat(.{});
    var num_rules: usize = 0;
    var saw_hostname = false;

    for (allow_specs) |sp_z| {
        compileAllowHostSpec(cSpan(sp_z), &rules, &num_rules, &saw_hostname);
    }
    if (saw_hostname and allow_specs.len > 0) {
        // Automatically permit DNS (:53) to active host resolvers when --allow-host uses hostnames.
        const dns_port_be = std.mem.nativeToBig(u16, 53);
        for (0..dns_info.num_guest_ips) |di| {
            var da: [16]u8 = @splat(0);
            @memcpy(da[0..4], &dns_info.guest_ips[di]);
            addEgressRule(&rules, &num_rules, .{ .af = 2, .prefix_len = 32, .port_be = dns_port_be, .addr = da });
        }
    }

    const has_allowlist = allow_specs.len > 0;
    const active_rules = if (has_allowlist) rules[0..num_rules] else rules[0..0];

    while (true) {
        var req: EgressReq = undefined;
        const req_bytes: [*]u8 = @ptrCast(&req);
        if (!readAllFd(sock_fd, req_bytes, @sizeOf(EgressReq))) break;

        var resp: EgressResp = .{ .status = -KW_EACCES };
        var conn_fd: c_int = -1;

        if (!wire.egressAllowed(has_allowlist, active_rules, &req)) {
            resp.status = -KW_EACCES;
        } else {
            // Translate synthetic 169.254.169.53:53 to host loopback stub resolver (e.g. 127.0.0.53).
            if (dns_info.has_loopback_map and req.af == 2 and
                req.port_be == std.mem.nativeToBig(u16, 53) and
                req.addr[0] == 169 and req.addr[1] == 254 and req.addr[2] == 169 and req.addr[3] == 53)
            {
                @memcpy(req.addr[0..4], &dns_info.loopback_target);
            }
            const rc = uk_meta_broker_connect(
                @intCast(req.af),
                @intCast(req.sock_type),
                &req.addr,
                req.port_be,
                @intCast(req.nonblock),
                &conn_fd,
            );
            resp.status = rc;
        }

        _ = uk_meta_send_fd(sock_fd, &resp, @sizeOf(EgressResp), conn_fd);
        if (conn_fd >= 0) _ = c.close(conn_fd);
    }

    _ = c.close(sock_fd);
    c._exit(0);
}

fn spawnEgressBroker(allow_specs: []const [*:0]const u8, dns_info: HostDnsInfo) bool {
    var pair: [2]c_int = .{ -1, -1 };
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return false;
    _ = c.fcntl(pair[0], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    _ = c.fcntl(pair[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(pair[0]);
        _ = c.close(pair[1]);
        return false;
    }
    if (pid == 0) {
        if (is_linux) {
            const PR_SET_PDEATHSIG: c_int = 1;
            _ = prctl(PR_SET_PDEATHSIG, @as(c_long, @intFromEnum(c.SIG.KILL)), @as(c_long, 0), @as(c_long, 0), @as(c_long, 0));
        }
        _ = c.close(pair[1]);
        if (g_exec_mem_fd >= 0) _ = c.close(g_exec_mem_fd);
        if (g_display_shm) |shm| {
            _ = c.munmap(@ptrCast(@alignCast(shm)), disp.DISPLAY_SHM_TOTAL_BYTES);
            g_display_shm = null;
        }
        closeHostOnlyFdsInChild();
        egressBrokerLoop(pair[0], allow_specs, dns_info);
    }
    _ = c.close(pair[0]);
    g_egress_fd = pair[1];
    g_egress_broker_pid = pid;
    return true;
}

fn stopEgressBroker() void {
    if (g_egress_fd >= 0) {
        _ = c.close(g_egress_fd);
        g_egress_fd = -1;
    }
    if (g_egress_broker_pid > 0) {
        _ = waitpid(g_egress_broker_pid, null, 0);
        g_egress_broker_pid = 0;
    }
}

// ---- Opt-in Pre-sandbox Dynamic Wasm Compilation & Execution Broker (--enable-wasm-exec) ----
// Strictly disabled by default; never enabled during --snapshot-out.

var g_want_shared_mem_fd: bool = false;
var g_exec_mem_fd: c_int = -1;
var g_exec_fd: c_int = -1;
var g_exec_caps: u32 = 0;
var g_exec_broker_pid: c.pid_t = 0;

fn spawnExecBroker(
    mem_fd: c_int,
    ram_bytes: u64,
    page_size: u64,
    cache_override: ?[]const u8,
    builder_override: ?[]const u8,
    allow_wasm: bool,
    allow_arm64: bool,
) bool {
    if (mem_fd < 0 or (!allow_wasm and !allow_arm64)) return false;
    var pair: [2]c_int = .{ -1, -1 };
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return false;
    _ = c.fcntl(pair[0], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    _ = c.fcntl(pair[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

    const bcfg = exec_broker.initDefaultConfig(mem_fd, ram_bytes, page_size, cache_override, builder_override, allow_wasm, allow_arm64);

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(pair[0]);
        _ = c.close(pair[1]);
        return false;
    }
    if (pid == 0) {
        if (is_linux) {
            const PR_SET_PDEATHSIG: c_int = 1;
            _ = prctl(PR_SET_PDEATHSIG, @as(c_long, @intFromEnum(c.SIG.KILL)), @as(c_long, 0), @as(c_long, 0), @as(c_long, 0));
        }
        _ = c.close(pair[1]);
        if (g_egress_fd >= 0) _ = c.close(g_egress_fd);
        if (g_display_shm) |shm| {
            _ = c.munmap(@ptrCast(@alignCast(shm)), disp.DISPLAY_SHM_TOTAL_BYTES);
            g_display_shm = null;
        }
        closeHostOnlyFdsInChild();
        exec_broker.brokerLoop(pair[0], bcfg);
    }
    _ = c.close(pair[0]);
    g_exec_fd = pair[1];
    g_exec_caps = (if (allow_wasm) wire.EXEC_CAP_WASM else 0) | (if (allow_arm64) wire.EXEC_CAP_ARM64 else 0);
    g_exec_broker_pid = pid;
    // On Linux and macOS UP, the container process no longer needs mem_fd after mmap.
    // On macOS SMP, uk_meta_configure_cow() closes uk_meta_shared_mem_fd during early boot.
    if (!(is_macos and cfg.is_smp)) {
        _ = c.close(g_exec_mem_fd);
        g_exec_mem_fd = -1;
    }
    return true;
}

fn stopExecBroker() void {
    g_exec_caps = 0;
    if (g_exec_fd >= 0) {
        _ = c.close(g_exec_fd);
        g_exec_fd = -1;
    }
    if (g_exec_broker_pid > 0) {
        _ = waitpid(g_exec_broker_pid, null, 0);
        g_exec_broker_pid = 0;
    }
}

export fn w2c_unkernel_wasm_exec_caps(_: *W2cUnkernel) callconv(.c) u32 {
    return if (g_exec_fd >= 0) g_exec_caps else 0;
}

// Programs that the kernel loads from files need a host that compiles Wasm at run time
// (unkernel/js/core/programs.ts); here user code is only what was sealed into the image.
export fn w2c_unkernel_wasm_program_open(_: *W2cUnkernel, _: u64, _: u64, _: u64, _: u64) callconv(.c) i32 {
    return -KW_ENOSYS;
}
export fn w2c_unkernel_wasm_program_write(_: *W2cUnkernel, _: u32, _: u64, _: u64, _: u64) callconv(.c) i32 {
    return -KW_ENOSYS;
}
export fn w2c_unkernel_wasm_program_compile(_: *W2cUnkernel, _: u32, _: u64) callconv(.c) i32 {
    return -KW_ENOSYS;
}
export fn w2c_unkernel_wasm_program_start(_: *W2cUnkernel, _: u32, _: u64) callconv(.c) i64 {
    return -KW_ENOSYS;
}
export fn w2c_unkernel_wasm_program_close(_: *W2cUnkernel, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_program_clone(_: *W2cUnkernel, _: u32) callconv(.c) i32 {
    return -KW_ENOSYS;
}
export fn w2c_unkernel_wasm_program_publish(_: *W2cUnkernel, _: u32, _: u64) callconv(.c) i32 {
    return -KW_ENOSYS;
}
export fn w2c_unkernel_wasm_program_import(_: *W2cUnkernel, _: u64) callconv(.c) i32 {
    return -KW_ENOSYS;
}
export fn w2c_unkernel_wasm_program_unpublish(_: *W2cUnkernel, _: u64) callconv(.c) void {}
export fn w2c_unkernel_wasm_program_start_mmu(_: *W2cUnkernel, _: u32, _: u32, _: u64, _: u64) callconv(.c) i32 {
    return -KW_ENOSYS;
}
export fn w2c_unkernel_wasm_mmu_create(_: *W2cUnkernel) callconv(.c) i32 {
    return -KW_ENOSYS;
}
export fn w2c_unkernel_wasm_mmu_destroy(_: *W2cUnkernel, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_mmu_set_pte(_: *W2cUnkernel, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_mmu_clear_range(_: *W2cUnkernel, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}

export fn w2c_unkernel_wasm_exec_spawn(
    uk: *W2cUnkernel,
    wasm_ptr: u64,
    wasm_len: u32,
    shm_ptr: u64,
    shm_len: u32,
    flags: u32,
) callconv(.c) i32 {
    const vm = uk.vm.?;
    if (vm.snapshot_out_fd >= 0 or g_exec_fd < 0) return -KW_EACCES;
    if (wasm_len < 8 or wasm_len > wire.MAX_WASM_EXEC_BYTES) return -KW_EINVAL;
    if (shm_len < wire.DYN_SHM_MIN_LEN or shm_len > wire.DYN_SHM_MAX_LEN) return -KW_EINVAL;
    const ram_bytes = vm.ram_bytes;
    const ps: u64 = @intCast(vm.page_size);
    if (ps == 0 or (shm_ptr % ps) != 0 or (shm_len % ps) != 0) return -KW_EINVAL;
    if (shm_ptr > ram_bytes or shm_len > ram_bytes - shm_ptr) return -KW_EINVAL;
    if (wasm_ptr > ram_bytes or wasm_len > ram_bytes - wasm_ptr) return -KW_EINVAL;

    const base = vm.mem_data orelse return -KW_EIO;
    const wasm_slice = base[wasm_ptr .. wasm_ptr + wasm_len];

    var req: wire.ExecBrokerReqHdr = .{
        .wasm_len = wasm_len,
        .shm_off = shm_ptr,
        .shm_len = shm_len,
        .flags = flags,
    };

    if (cfg.is_smp) {
        if (vm.smp_ctrl) |sc| {
            while (@cmpxchgWeak(i32, &sc.exec_lock, 0, 1, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
        }
    }
    defer if (cfg.is_smp) {
        if (vm.smp_ctrl) |sc| {
            @atomicStore(i32, &sc.exec_lock, 0, .release);
        }
    };

    if (!writeAllFd(g_exec_fd, @ptrCast(&req), @sizeOf(wire.ExecBrokerReqHdr))) return -KW_EIO;
    if (!writeAllFd(g_exec_fd, wasm_slice.ptr, wasm_slice.len)) return -KW_EIO;

    var resp: wire.ExecBrokerResp = .{ .status = -KW_EIO };
    if (!readAllFd(g_exec_fd, @ptrCast(&resp), @sizeOf(wire.ExecBrokerResp))) return -KW_EIO;
    if (resp.status != 0) return resp.status;

    if (resp.cache_hit != 0) {
        const hdr: *wire.RkDynShmHdr = @ptrCast(@alignCast(base + shm_ptr));
        hdr.flags |= wire.DYN_FLAG_CACHE_HIT;
    }
    return @intCast(resp.child_handle);
}

export fn w2c_unkernel_wasm_exec_wait_state(
    uk: *W2cUnkernel,
    shm_ptr: u64,
    expected: u32,
    timeout_ns: i64,
) callconv(.c) u32 {
    const vm = uk.vm.?;
    const base = vm.mem_data orelse return 2;
    const state_off: u64 = @offsetOf(wire.RkDynShmHdr, "state");
    if ((shm_ptr & 3) != 0 or shm_ptr > vm.ram_bytes or @sizeOf(wire.RkDynShmHdr) > vm.ram_bytes - shm_ptr) return 1;
    return uk_meta_futex_wait32(@ptrCast(base + shm_ptr + state_off), expected, timeout_ns);
}

export fn w2c_unkernel_wasm_exec_wake_state(
    uk: *W2cUnkernel,
    shm_ptr: u64,
) callconv(.c) u32 {
    const vm = uk.vm.?;
    const base = vm.mem_data orelse return 0;
    const state_off: u64 = @offsetOf(wire.RkDynShmHdr, "state");
    if ((shm_ptr & 3) != 0 or shm_ptr > vm.ram_bytes or @sizeOf(wire.RkDynShmHdr) > vm.ram_bytes - shm_ptr) return 0;
    return uk_meta_futex_wake32(@ptrCast(base + shm_ptr + state_off), 1);
}

export fn w2c_unkernel_wasm_hnet_connect(
    uk: *W2cUnkernel,
    af: u32,
    sock_type: u32,
    addr_ptr: u64,
    port_be: u32,
    nonblock: u32,
) callconv(.c) i32 {
    const vm = uk.vm.?;
    if (clusterEnabled(vm)) |cl| {
        const det = detEnabled(vm) orelse return -KW_EINVAL;
        if (af != 2 or sock_type != 1) return -KW_EOPNOTSUPP;
        var addr4: [4]u8 = undefined;
        @memcpy(&addr4, memPtr(vm, addr_ptr, 4)[0..4]);
        const dst_node = wire.clusterIpv4ToNode(addr4, cl.num_nodes) orelse return -KW_ENETUNREACH;
        const dst_port = std.mem.bigToNative(u16, @intCast(port_be & 0xffff));
        if (dst_port == 0) return -KW_EINVAL;

        _ = detChargePartialFuel(vm.cpu_id, det);
        clusterMaterializeDue(vm, det, cl);

        const idx = clusterAllocSock(cl) orelse return -KW_EMFILE;
        const conn_id: u64 = (@as(u64, cl.node_id) << 32) | @as(u64, cl.next_conn_seq);
        cl.next_conn_seq += 1;
        const src_port = cl.next_ephemeral_port;
        cl.next_ephemeral_port = if (cl.next_ephemeral_port >= 60000) 40000 else cl.next_ephemeral_port + 1;

        cl.socks[idx].state = CSOCK_CONNECTING;
        cl.socks[idx].is_client = 1;
        cl.socks[idx].local_port = src_port;
        cl.socks[idx].peer_port = dst_port;
        cl.socks[idx].peer_node = dst_node;
        cl.socks[idx].conn_id = conn_id;

        clusterEnqueueTx(vm, det, cl, wire.CLUSTER_EV_CONNECT, 0, dst_node, conn_id, src_port, dst_port, 0, &.{});
        if (nonblock != 0) {
            g_cluster_local_socks |= (@as(u64, 1) << @as(u6, @intCast(idx)));
            return @as(i32, @intCast(idx)) | 0x40000000; // EINPROGRESS
        }
        _ = clusterWaitForSockReady(vm, det, cl, idx, 0x0004, std.math.maxInt(u64));
        if (cl.socks[idx].state == CSOCK_CONNECTED) {
            g_cluster_local_socks |= (@as(u64, 1) << @as(u6, @intCast(idx)));
            return @intCast(idx);
        }
        const err = if (cl.socks[idx].so_error != 0) cl.socks[idx].so_error else KW_ECONNREFUSED;
        cl.socks[idx].refcount = 0;
        cl.socks[idx].state = CSOCK_FREE;
        return -err;
    }
    if (vm.snapshot_out_fd >= 0) {
        writeStderr("rekernel-host: outbound network blocked during Wizer snapshot capture (non-deterministic boundary)\n");
        return -KW_EACCES;
    }
    if (g_egress_fd < 0) return -KW_EACCES;
    if (af != 2 and af != 10) return -KW_EINVAL;
    if (sock_type != 1 and sock_type != 2) return -KW_EINVAL;

    var req: EgressReq = .{
        .af = @intCast(af),
        .sock_type = @intCast(sock_type),
        .nonblock = if (nonblock != 0) 1 else 0,
        .port_be = @intCast(port_be & 0xffff),
        .addr = @splat(0),
    };
    const addr_len: usize = if (af == 2) 4 else 16;
    @memcpy(req.addr[0..addr_len], memPtr(vm, addr_ptr, addr_len)[0..addr_len]);

    if (cfg.is_smp) {
        if (vm.smp_ctrl) |sc| {
            while (@cmpxchgWeak(i32, &sc.egress_lock, 0, 1, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
        }
    }
    defer if (cfg.is_smp) {
        if (vm.smp_ctrl) |sc| {
            @atomicStore(i32, &sc.egress_lock, 0, .release);
        }
    };

    if (!writeAllFd(g_egress_fd, @ptrCast(&req), @sizeOf(EgressReq))) return -KW_EIO;
    var resp: EgressResp = .{ .status = -KW_EIO };
    var new_fd: c_int = -1;
    if (uk_meta_recv_fd(g_egress_fd, &resp, @sizeOf(EgressResp), &new_fd) != 0) {
        if (new_fd >= 0) _ = c.close(new_fd);
        return -KW_EIO;
    }
    if (resp.status < 0 or new_fd < 0) {
        if (new_fd >= 0) _ = c.close(new_fd);
        return if (resp.status < 0) resp.status else -KW_EIO;
    }
    const slot = hnetAllocSlot(new_fd);
    if (slot < 0) {
        _ = c.close(new_fd);
        return slot;
    }
    if (resp.status == 1) return slot | 0x40000000; // EINPROGRESS
    return slot;
}

export fn w2c_unkernel_wasm_hnet_so_error(uk: *W2cUnkernel, hfd: i32) callconv(.c) i32 {
    if (uk.vm) |vm| {
        if (clusterEnabled(vm)) |cl| {
            if (hfd < 0 or hfd >= @as(i32, CLUSTER_MAX_SOCKS)) return KW_EBADF;
            const s = &cl.socks[@intCast(hfd)];
            const err = s.so_error;
            s.so_error = 0;
            return err;
        }
    }
    const fd = hnetGetFd(hfd) orelse return KW_EBADF;
    return uk_meta_get_so_error(fd);
}

fn setNonBlockCloexec(fd: c_int) void {
    const fl = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (fl >= 0) {
        const nb: c_int = @bitCast(c.O{ .NONBLOCK = true });
        _ = c.fcntl(fd, c.F.SETFL, fl | nb);
    }
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}

const parsePortSpec = wire.parsePortSpec;
const addOrUpdatePort = wire.addOrUpdatePort;
const parseEmbeddedPorts = wire.parseEmbeddedPorts;

fn bindTcpListener(host_port: u16) c_int {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return -1;
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));

    var sa: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
    sa.family = c.AF.INET;
    sa.port = std.mem.nativeToBig(u16, host_port);
    sa.addr = std.mem.nativeToBig(u32, 0x7f000001); // 127.0.0.1
    if (c.bind(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in)) != 0) {
        _ = c.close(fd);
        return -1;
    }
    if (c.listen(fd, 128) != 0) {
        _ = c.close(fd);
        return -1;
    }
    setNonBlockCloexec(fd);
    return fd;
}

fn queueVsockPkt(
    mux: *PortForwardMux,
    src_port: u32,
    dst_port: u32,
    op: u16,
    flags: u32,
    fwd_cnt: u32,
    payload: []const u8,
) void {
    var frame_hdr: [4 + VSOCK_HEADER_SIZE]u8 = undefined;
    const total: u32 = @intCast(VSOCK_HEADER_SIZE + payload.len);
    std.mem.writeInt(u32, frame_hdr[0..4], total, .little);
    std.mem.writeInt(u64, frame_hdr[4..12], VSOCK_HOST_CID, .little);
    std.mem.writeInt(u64, frame_hdr[12..20], VSOCK_GUEST_CID, .little);
    std.mem.writeInt(u32, frame_hdr[20..24], src_port, .little);
    std.mem.writeInt(u32, frame_hdr[24..28], dst_port, .little);
    std.mem.writeInt(u32, frame_hdr[28..32], @intCast(payload.len), .little);
    std.mem.writeInt(u16, frame_hdr[32..34], VSOCK_TYPE_STREAM, .little);
    std.mem.writeInt(u16, frame_hdr[34..36], op, .little);
    std.mem.writeInt(u32, frame_hdr[36..40], flags, .little);
    std.mem.writeInt(u32, frame_hdr[40..44], FWD_HOST_BUF_ALLOC, .little);
    std.mem.writeInt(u32, frame_hdr[44..48], fwd_cnt, .little);
    if (mux.direct_vm) |vm| {
        // Direct in-process host->guest delivery: skips socketpair write/read + vsockFdRxLoop!
        _ = vsockDeliverParts(vm, frame_hdr[4..48], payload);
        return;
    }
    if (!mux.tx_q.append(&frame_hdr, 16 * 1024 * 1024)) return;
    if (payload.len > 0) {
        _ = mux.tx_q.append(payload, 16 * 1024 * 1024);
    }
}

fn closeFwdStream(mux: *PortForwardMux, idx: usize, send_rst: bool) void {
    const st = &mux.streams[idx];
    if (!st.used) return;
    if (send_rst and !st.reset) {
        queueVsockPkt(mux, st.host_port, st.guest_vsock_port, VSOCK_OP_SHUTDOWN, VSOCK_SHUTDOWN_RCV | VSOCK_SHUTDOWN_SEND, st.rx_fwd_cnt, &.{});
    }
    if (st.tcp_fd >= 0) _ = c.close(st.tcp_fd);
    st.v2t.deinit();
    st.* = .{};
}

fn findStreamByHostPort(mux: *PortForwardMux, host_port: u32) ?usize {
    for (0..MAX_FWD_STREAMS) |i| {
        if (mux.streams[i].used and mux.streams[i].host_port == host_port) return i;
    }
    return null;
}

fn handleGuestVsockPkt(mux: *PortForwardMux, pkt: []const u8) void {
    if (pkt.len < VSOCK_HEADER_SIZE) return;
    const dst_port = std.mem.readInt(u32, pkt[20..24], .little);
    const plen = std.mem.readInt(u32, pkt[24..28], .little);
    const op = std.mem.readInt(u16, pkt[30..32], .little);
    const flags = std.mem.readInt(u32, pkt[32..36], .little);
    const buf_alloc = std.mem.readInt(u32, pkt[36..40], .little);
    const fwd_cnt = std.mem.readInt(u32, pkt[40..44], .little);

    const idx = findStreamByHostPort(mux, dst_port) orelse return;
    const st = &mux.streams[idx];
    st.peer_buf_alloc = buf_alloc;
    st.peer_fwd_cnt = fwd_cnt;
    const in_flight = st.tx_cnt -% st.peer_fwd_cnt;
    if (st.peer_buf_alloc > in_flight) st.credit_req_sent = false;

    switch (op) {
        VSOCK_OP_RESPONSE => {
            st.connected = true;
        },
        VSOCK_OP_RW => {
            const avail = pkt.len - VSOCK_HEADER_SIZE;
            const take = @min(avail, @as(usize, plen));
            if (take > 0) {
                const slice = pkt[VSOCK_HEADER_SIZE .. VSOCK_HEADER_SIZE + take];
                // Fast path: write straight to nonblocking tcp_fd if queue is empty (zero copy!).
                var rem = slice;
                if (st.v2t.len() == 0) {
                    const wn = c.write(st.tcp_fd, rem.ptr, rem.len);
                    if (wn > 0) {
                        const uwn: usize = @intCast(wn);
                        rem = rem[uwn..];
                        st.rx_fwd_cnt +%= @intCast(uwn);
                        if (st.rx_fwd_cnt -% st.rx_advertised >= FWD_HOST_BUF_ALLOC / 2 and !st.reset) {
                            st.rx_advertised = st.rx_fwd_cnt;
                            queueVsockPkt(mux, st.host_port, st.guest_vsock_port, VSOCK_OP_CREDIT_UPDATE, 0, st.rx_fwd_cnt, &.{});
                        }
                    } else if (wn == 0 or (wn < 0 and c._errno().* != @intFromEnum(c.E.AGAIN) and c._errno().* != @intFromEnum(c.E.INTR))) {
                        closeFwdStream(mux, idx, true);
                        return;
                    }
                }
                if (rem.len > 0) {
                    if (!st.v2t.append(rem, 4 * 1024 * 1024)) {
                        closeFwdStream(mux, idx, true);
                    }
                }
            }
        },
        VSOCK_OP_CREDIT_REQUEST => {
            st.rx_advertised = st.rx_fwd_cnt;
            queueVsockPkt(mux, st.host_port, st.guest_vsock_port, VSOCK_OP_CREDIT_UPDATE, 0, st.rx_fwd_cnt, &.{});
        },
        VSOCK_OP_CREDIT_UPDATE => {},
        VSOCK_OP_SHUTDOWN => {
            if ((flags & VSOCK_SHUTDOWN_SEND) != 0) st.peer_eof = true;
            if ((flags & VSOCK_SHUTDOWN_RCV) != 0) st.tcp_eof = true;
        },
        VSOCK_OP_RST => {
            st.reset = true;
            st.peer_eof = true;
        },
        else => {},
    }
}

fn portForwardLoop(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const mux: *PortForwardMux = @ptrCast(@alignCast(arg.?));
    defer {
        for (0..MAX_FWD_STREAMS) |i| closeFwdStream(mux, i, false);
        mux.tx_q.deinit();
    }

    var rx_stream: [256 * 1024]u8 = undefined;
    var rx_have: usize = 0;
    var tcp_read_buf: [FWD_MAX_RW_CHUNK]u8 = undefined;

    var pfds: [2 + MAX_PORT_MAPPINGS + MAX_FWD_STREAMS]c.pollfd = undefined;
    var listener_pfd_idx: [MAX_PORT_MAPPINGS]i32 = @splat(-1);
    var stream_pfd_idx: [MAX_FWD_STREAMS]i32 = @splat(-1);

    var running = true;
    while (running) {
        // Flush any queued packets to vsock_fd opportunistically before polling.
        while (mux.tx_q.len() > 0) {
            const slice = mux.tx_q.readable();
            const wn = c.write(mux.vsock_fd, slice.ptr, slice.len);
            if (wn < 0) {
                const e = c._errno().*;
                if (e == @intFromEnum(c.E.AGAIN)) break;
                if (e == @intFromEnum(c.E.INTR)) continue;
                running = false;
                break;
            }
            if (wn == 0) {
                running = false;
                break;
            }
            mux.tx_q.consume(@intCast(wn));
        }
        if (!running) break;

        var nfds: usize = 0;
        var v_events: i16 = c.POLL.IN;
        if (mux.tx_q.len() > 0) v_events |= c.POLL.OUT;
        pfds[nfds] = .{ .fd = mux.vsock_fd, .events = v_events, .revents = 0 };
        nfds += 1;

        var ctrl_pfd_idx: i32 = -1;
        if (mux.ctrl_pipe[0] >= 0) {
            ctrl_pfd_idx = @intCast(nfds);
            pfds[nfds] = .{ .fd = mux.ctrl_pipe[0], .events = c.POLL.IN, .revents = 0 };
            nfds += 1;
        }

        for (0..mux.num_listeners) |i| {
            listener_pfd_idx[i] = -1;
            if (@atomicLoad(i32, &mux.listeners[i].claimed, .acquire) != 0) continue;
            listener_pfd_idx[i] = @intCast(nfds);
            pfds[nfds] = .{ .fd = mux.listeners[i].fd, .events = c.POLL.IN, .revents = 0 };
            nfds += 1;
        }

        for (0..MAX_FWD_STREAMS) |i| {
            stream_pfd_idx[i] = -1;
            const st = &mux.streams[i];
            if (!st.used) continue;

            if (st.reset and st.v2t.len() == 0) {
                closeFwdStream(mux, i, false);
                continue;
            }
            if (st.peer_eof and st.v2t.len() == 0 and !st.tcp_shut) {
                _ = shutdown(st.tcp_fd, c.SHUT.WR);
                st.tcp_shut = true;
            }
            if (st.tcp_shut and st.tcp_eof) {
                closeFwdStream(mux, i, false);
                continue;
            }

            var ev: i16 = 0;
            const in_flight = st.tx_cnt -% st.peer_fwd_cnt;
            const credit: u32 = if (st.peer_buf_alloc > in_flight) st.peer_buf_alloc - in_flight else 0;
            if (st.connected and !st.tcp_eof and !st.reset and credit > 0 and mux.tx_q.len() < 4 * 1024 * 1024) {
                ev |= c.POLL.IN;
            } else if (st.connected and !st.tcp_eof and !st.reset and credit == 0 and !st.credit_req_sent) {
                queueVsockPkt(mux, st.host_port, st.guest_vsock_port, VSOCK_OP_CREDIT_REQUEST, 0, st.rx_fwd_cnt, &.{});
                st.credit_req_sent = true;
                pfds[0].events |= c.POLL.OUT;
            }
            if (st.v2t.len() > 0) ev |= c.POLL.OUT;
            if (ev != 0) {
                stream_pfd_idx[i] = @intCast(nfds);
                pfds[nfds] = .{ .fd = st.tcp_fd, .events = ev, .revents = 0 };
                nfds += 1;
            }
        }

        const pr = c.poll(&pfds, @intCast(nfds), 100);
        if (pr < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            break;
        }
        if (pr == 0) continue;

        // 1. Service vsock_fd RX (packets from guest) in batched single read() syscalls.
        const vrev = pfds[0].revents;
        if ((vrev & (c.POLL.ERR | c.POLL.NVAL)) != 0) break;
        if ((vrev & (c.POLL.IN | c.POLL.HUP)) != 0) {
            while (running) {
                const space = rx_stream.len - rx_have;
                if (space == 0) {
                    running = false;
                    break;
                }
                const rn = c.read(mux.vsock_fd, @as([*]u8, &rx_stream) + rx_have, space);
                if (rn < 0) {
                    const e = c._errno().*;
                    if (e == @intFromEnum(c.E.AGAIN)) break;
                    if (e == @intFromEnum(c.E.INTR)) continue;
                    running = false;
                    break;
                }
                if (rn == 0) {
                    running = false;
                    break;
                }
                rx_have += @intCast(rn);
                var off: usize = 0;
                while (rx_have - off >= 4) {
                    const total: usize = std.mem.readInt(u32, rx_stream[off..][0..4], .little);
                    if (total < VSOCK_HEADER_SIZE or total + 4 > rx_stream.len) {
                        running = false;
                        break;
                    }
                    if (rx_have - off < 4 + total) break;
                    handleGuestVsockPkt(mux, rx_stream[off + 4 .. off + 4 + total]);
                    off += 4 + total;
                }
                if (off > 0) {
                    const rem = rx_have - off;
                    if (rem > 0) std.mem.copyForwards(u8, rx_stream[0..rem], rx_stream[off..rx_have]);
                    rx_have = rem;
                }
            }
        }
        if (!running) break;

        // 1b. Service hnet claim control pipe so claimed listeners are dropped immediately.
        if (ctrl_pfd_idx >= 0 and (pfds[@intCast(ctrl_pfd_idx)].revents & c.POLL.IN) != 0) {
            var drain: [32]u8 = undefined;
            while (c.read(mux.ctrl_pipe[0], &drain, drain.len) > 0) {}
            _ = @atomicRmw(u32, &mux.ctrl_ack, .Add, 1, .release);
        }

        // 2. Accept incoming host TCP connections on unclaimed pre-bound listeners.
        for (0..mux.num_listeners) |li| {
            const lpi = listener_pfd_idx[li];
            if (lpi < 0) continue;
            if (@atomicLoad(i32, &mux.listeners[li].claimed, .acquire) != 0) continue;
            if ((pfds[@intCast(lpi)].revents & c.POLL.IN) == 0) continue;
            while (true) {
                const cfd = c.accept(mux.listeners[li].fd, null, null);
                if (cfd < 0) break;
                setNonBlockCloexec(cfd);
                const one: c_int = 1;
                _ = c.setsockopt(cfd, c.IPPROTO.TCP, c.TCP.NODELAY, &one, @sizeOf(c_int));

                var slot: ?usize = null;
                for (0..MAX_FWD_STREAMS) |si| {
                    if (!mux.streams[si].used) {
                        slot = si;
                        break;
                    }
                }
                const si = slot orelse {
                    _ = c.close(cfd);
                    continue;
                };

                var hp = mux.next_ephemeral;
                for (0..25000) |_| {
                    mux.next_ephemeral = if (mux.next_ephemeral >= 65000) 40000 else mux.next_ephemeral + 1;
                    if (findStreamByHostPort(mux, hp) == null) break;
                    hp = mux.next_ephemeral;
                }
                const gvport = VSOCK_TCP_BASE + @as(u32, mux.listeners[li].guest_port);
                mux.streams[si] = .{
                    .used = true,
                    .tcp_fd = cfd,
                    .host_port = hp,
                    .guest_vsock_port = gvport,
                };
                queueVsockPkt(mux, hp, gvport, VSOCK_OP_REQUEST, 0, 0, &.{});
            }
        }

        // 3. Service active host TCP sockets (write guest->host, read host->guest).
        for (0..MAX_FWD_STREAMS) |i| {
            const st = &mux.streams[i];
            if (!st.used) continue;

            const pi = stream_pfd_idx[i];
            const rev: i16 = if (pi >= 0) pfds[@intCast(pi)].revents else 0;
            if ((rev & (c.POLL.ERR | c.POLL.NVAL)) != 0) {
                closeFwdStream(mux, i, true);
                continue;
            }

            // Flush guest->host bytes to TCP client.
            if (st.v2t.len() > 0) {
                var written_total: usize = 0;
                var failed = false;
                while (st.v2t.len() > 0) {
                    const chunk = st.v2t.readable();
                    const wn = c.write(st.tcp_fd, chunk.ptr, chunk.len);
                    if (wn < 0) {
                        const e = c._errno().*;
                        if (e == @intFromEnum(c.E.AGAIN)) break;
                        if (e == @intFromEnum(c.E.INTR)) continue;
                        failed = true;
                        break;
                    }
                    if (wn == 0) {
                        failed = true;
                        break;
                    }
                    const uwn: usize = @intCast(wn);
                    st.v2t.consume(uwn);
                    written_total += uwn;
                }
                if (failed) {
                    closeFwdStream(mux, i, true);
                    continue;
                }
                if (written_total > 0) {
                    st.rx_fwd_cnt +%= @intCast(written_total);
                    if (st.rx_fwd_cnt -% st.rx_advertised >= FWD_HOST_BUF_ALLOC / 2 and !st.reset) {
                        st.rx_advertised = st.rx_fwd_cnt;
                        queueVsockPkt(mux, st.host_port, st.guest_vsock_port, VSOCK_OP_CREDIT_UPDATE, 0, st.rx_fwd_cnt, &.{});
                    }
                }
            }

            // Read host->guest bytes from TCP client when credit allows.
            if ((rev & (c.POLL.IN | c.POLL.HUP)) != 0 and st.connected and !st.tcp_eof and !st.reset) {
                const in_flight = st.tx_cnt -% st.peer_fwd_cnt;
                const credit: u32 = if (st.peer_buf_alloc > in_flight) st.peer_buf_alloc - in_flight else 0;
                if (credit > 0) {
                    const want = @min(FWD_MAX_RW_CHUNK, @as(usize, credit));
                    const rn = c.read(st.tcp_fd, &tcp_read_buf, want);
                    if (rn > 0) {
                        const urn: usize = @intCast(rn);
                        st.rx_advertised = st.rx_fwd_cnt;
                        queueVsockPkt(mux, st.host_port, st.guest_vsock_port, VSOCK_OP_RW, 0, st.rx_fwd_cnt, tcp_read_buf[0..urn]);
                        st.tx_cnt +%= @intCast(urn);
                    } else if (rn == 0) {
                        st.tcp_eof = true;
                        queueVsockPkt(mux, st.host_port, st.guest_vsock_port, VSOCK_OP_SHUTDOWN, VSOCK_SHUTDOWN_SEND, st.rx_fwd_cnt, &.{});
                    } else {
                        const e = c._errno().*;
                        if (e != @intFromEnum(c.E.AGAIN) and e != @intFromEnum(c.E.INTR)) {
                            closeFwdStream(mux, i, true);
                            continue;
                        }
                    }
                }
            }
        }
    }
    return null;
}

/// The exit status of a host that was given more than the guest's command line takes.
fn cmdlineTooLong() c_int {
    writeStderr("rekernel-host: " ++ Cmdline.TOO_LONG ++ "\n");
    return 1;
}

fn fdFileSize(fd: c_int) ?u64 {
    const end = c.lseek(fd, 0, c.SEEK.END);
    if (end < 0) return null;
    _ = c.lseek(fd, 0, c.SEEK.SET);
    return @intCast(end);
}

fn addFdDisk(
    fd_disks: *[KW_W2C_MAX_DISKS]FdDisk,
    blk_ops: *[KW_W2C_MAX_DISKS]KwW2cBlkOps,
    num_disks: *usize,
    fd: c_int,
    ro: bool,
    close_on_exit: bool,
) bool {
    if (num_disks.* >= KW_W2C_MAX_DISKS) {
        writeStderr("rekernel-host: too many disks\n");
        return false;
    }
    const raw_size = fdFileSize(fd) orelse {
        perror("rekernel-host: lseek disk");
        return false;
    };
    const size: u64 = raw_size & ~@as(u64, 511);
    const idx = num_disks.*;
    num_disks.* += 1;
    fd_disks[idx] = .{ .fd = fd, .ro = ro, .close_on_exit = close_on_exit };

    var flags: u32 = if (ro) KW_W2C_BLK_F_RO else KW_W2C_BLK_F_FLUSH;
    if (cfg.is_smp) flags |= KWBLK_F_ANY_CPU;
    blk_ops[idx] = .{
        .ctx = &fd_disks[idx],
        .info = .{ .size = size, .flags = flags, .block_size = 512 },
        .read = fdDiskRead,
        .write = fdDiskWrite,
        .flush = fdDiskFlush,
    };
    return true;
}

fn hostMain(argc: c_int, argv: [*]?[*:0]u8) callconv(.c) c_int {
    // Ignore SIGPIPE so abrupt client disconnects on forwarded TCP ports never kill the host.
    var pipe_sa: c.Sigaction = std.mem.zeroes(c.Sigaction);
    pipe_sa.handler = .{ .handler = c.SIG.IGN };
    _ = c.sigemptyset(&pipe_sa.mask);
    _ = c.sigaction(c.SIG.PIPE, &pipe_sa, null);

    const emb_mem = uk_meta_embedded_mem_mib();
    var mem_mib: usize = if (emb_mem != 0) emb_mem else 128;

    var cmdline: Cmdline = .{};
    var app_cmdline: Cmdline = .{};
    const emb_cmd = cSpan(uk_meta_embedded_cmdline());
    cmdline.append(if (emb_cmd.len > 0) emb_cmd else "console=hvc0 quiet") catch return cmdlineTooLong();

    var ports: [MAX_PORT_MAPPINGS]PortMapping = @splat(.{});
    var num_ports: usize = 0;
    const emb_ports = cSpan(uk_meta_embedded_ports());
    if (emb_ports.len > 0) parseEmbeddedPorts(emb_ports, &ports, &num_ports);

    var fd_disks: [KW_W2C_MAX_DISKS]FdDisk = @splat(.{});
    var blk_ops: [KW_W2C_MAX_DISKS]KwW2cBlkOps = @splat(.{});
    var num_disks: usize = 0;

    var dax_specs: [KW_W2C_MAX_DAX]KwW2cDaxSpec = @splat(.{});
    var dax_close: [KW_W2C_MAX_DAX]bool = @splat(false);
    var num_dax: usize = 0;

    var initrd_buf: ?[*]u8 = null;
    var initrd_len: usize = 0;
    defer if (initrd_buf) |b| free(b);

    var vsock_fd: c_int = -1;
    var snapshot_out_fd: c_int = -1;
    var no_ports = false;
    var no_net = false;
    var display_mode: enum { none, gui, headless } = .none;
    var display_req: disp.DisplayModeReq = .{};
    var screenshot_path: ?[*:0]const u8 = null;
    var enable_wasm_exec = false;
    var enable_arm64_exec = false;
    var wasm_exec_cache: ?[]const u8 = null;
    var wasm_exec_builder: ?[]const u8 = null;
    var allow_hosts: [MAX_EGRESS_ALLOW_SPECS][*:0]const u8 = undefined;
    var num_allow_hosts: usize = 0;
    var ports_overridden = false;
    var req_cpus: u32 = 0;
    var det_enabled = false;
    var det_seed: u64 = 1;
    var det_epoch: u64 = 1_704_067_200; // 2024-01-01T00:00:00Z
    var det_schedule: u64 = 0;
    var det_fuel_quantum: u64 = 100_000;
    var det_fuel_ns: u64 = 10;
    var det_keyframe_every: u64 = 0;
    var det_verify_hash = false;
    var cluster_fd: c_int = -1;
    var cluster_sock_path: ?[]const u8 = null;
    var jit_record_dir: ?[]const u8 = null;
    var jit_stats = false;
    var no_jit = false;
    var passthrough = false;
    var have_app_args = false;

    const uargc: usize = @intCast(argc);
    var i: usize = 1;
    while (i < uargc) : (i += 1) {
        const arg_z = argv[i] orelse continue;
        const arg = cSpan(arg_z);

        if (!passthrough and std.mem.eql(u8, arg, "--")) {
            passthrough = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--mem") and i + 1 < uargc) {
            i += 1;
            mem_mib = @intCast(strtoul(argv[i].?, null, 10));
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--cpus") and i + 1 < uargc) {
            i += 1;
            req_cpus = @intCast(strtoul(argv[i].?, null, 10));
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--cmdline") and i + 1 < uargc) {
            i += 1;
            cmdline = .{};
            app_cmdline = .{};
            cmdline.append(cSpan(argv[i].?)) catch return cmdlineTooLong();
            have_app_args = false;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--initrd") and i + 1 < uargc) {
            i += 1;
            const fd = c.open(argv[i].?, .{ .ACCMODE = .RDONLY });
            if (fd < 0) {
                perror("rekernel-host: open initrd");
                return 1;
            }
            defer _ = c.close(fd);
            const st_size: usize = @intCast(fdFileSize(fd) orelse {
                perror("rekernel-host: lseek initrd");
                return 1;
            });
            if (initrd_buf) |old| free(old);
            initrd_len = st_size;
            const raw = malloc(if (initrd_len > 0) initrd_len else 1) orelse return 1;
            initrd_buf = @ptrCast(raw);
            if (initrd_len > 0 and !readAllFd(fd, initrd_buf.?, initrd_len)) {
                perror("rekernel-host: read initrd");
                return 1;
            }
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--disk") and i + 1 < uargc) {
            i += 1;
            const spec = cSpan(argv[i].?);
            var ro = false;
            var path = spec;
            if (std.mem.endsWith(u8, spec, ":ro")) {
                ro = true;
                path = spec[0 .. spec.len - 3];
            }
            var pbuf: [4096]u8 = undefined;
            if (path.len >= pbuf.len) {
                writeStderr("rekernel-host: disk path too long\n");
                return 1;
            }
            @memcpy(pbuf[0..path.len], path);
            pbuf[path.len] = 0;
            const fd = c.open(@ptrCast(&pbuf), if (ro) .{ .ACCMODE = .RDONLY } else .{ .ACCMODE = .RDWR });
            if (fd < 0) {
                perror("rekernel-host: open disk");
                return 1;
            }
            if (!addFdDisk(&fd_disks, &blk_ops, &num_disks, fd, ro, true)) return 1;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--blk-fd") and i + 1 < uargc) {
            i += 1;
            var end: ?[*:0]u8 = null;
            const fd: c_int = @intCast(strtol(argv[i].?, &end, 10));
            const ro = end != null and std.mem.eql(u8, cSpan(end.?), ":ro");
            if (fd < 0 or !addFdDisk(&fd_disks, &blk_ops, &num_disks, fd, ro, false)) return 1;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--dax") and i + 1 < uargc) {
            i += 1;
            if (num_dax >= KW_W2C_MAX_DAX) {
                writeStderr("rekernel-host: too many --dax devices\n");
                return 1;
            }
            const spec = cSpan(argv[i].?);
            var ro = false;
            var path = spec;
            if (std.mem.endsWith(u8, spec, ":ro")) {
                ro = true;
                path = spec[0 .. spec.len - 3];
            }
            var pbuf: [4096]u8 = undefined;
            if (path.len >= pbuf.len) {
                writeStderr("rekernel-host: dax path too long\n");
                return 1;
            }
            @memcpy(pbuf[0..path.len], path);
            pbuf[path.len] = 0;
            const fd = c.open(@ptrCast(&pbuf), if (ro) .{ .ACCMODE = .RDONLY } else .{ .ACCMODE = .RDWR });
            if (fd < 0) {
                perror("rekernel-host: open dax");
                return 1;
            }
            dax_specs[num_dax] = .{ .fd = fd, .ro = if (ro) 1 else 0 };
            dax_close[num_dax] = true;
            num_dax += 1;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--dax-fd") and i + 1 < uargc) {
            i += 1;
            if (num_dax >= KW_W2C_MAX_DAX) {
                writeStderr("rekernel-host: too many --dax devices\n");
                return 1;
            }
            var end: ?[*:0]u8 = null;
            const fd: c_int = @intCast(strtol(argv[i].?, &end, 10));
            const ro = end != null and std.mem.eql(u8, cSpan(end.?), ":ro");
            if (fd < 0) return 1;
            dax_specs[num_dax] = .{ .fd = fd, .ro = if (ro) 1 else 0 };
            dax_close[num_dax] = false;
            num_dax += 1;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--vsock-fd") and i + 1 < uargc) {
            i += 1;
            vsock_fd = @intCast(strtol(argv[i].?, null, 10));
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--snapshot-out") and i + 1 < uargc) {
            i += 1;
            const sfd = c.open(argv[i].?, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o644));
            if (sfd < 0) {
                perror("rekernel-host: open --snapshot-out");
                return 1;
            }
            snapshot_out_fd = sfd;
            continue;
        }
        if (!passthrough and (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--port")) and i + 1 < uargc) {
            i += 1;
            const pspec = cSpan(argv[i].?);
            if (parsePortSpec(pspec)) |m| {
                addOrUpdatePort(&ports, &num_ports, m);
                ports_overridden = true;
            } else {
                writeStderr("rekernel-host: invalid --port specification (expected [HOST:]GUEST)\n");
                return 1;
            }
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--no-ports")) {
            no_ports = true;
            num_ports = 0;
            ports_overridden = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--no-net")) {
            no_net = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--deterministic")) {
            det_enabled = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--seed") and i + 1 < uargc) {
            i += 1;
            det_seed = std.fmt.parseInt(u64, cSpan(argv[i].?), 0) catch {
                writeStderr("rekernel-host: invalid --seed value\n");
                return 1;
            };
            det_enabled = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--epoch") and i + 1 < uargc) {
            i += 1;
            det_epoch = std.fmt.parseInt(u64, cSpan(argv[i].?), 0) catch {
                writeStderr("rekernel-host: invalid --epoch value\n");
                return 1;
            };
            det_enabled = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--schedule") and i + 1 < uargc) {
            i += 1;
            det_schedule = std.fmt.parseInt(u64, cSpan(argv[i].?), 0) catch {
                writeStderr("rekernel-host: invalid --schedule value\n");
                return 1;
            };
            det_enabled = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--fuel-quantum") and i + 1 < uargc) {
            i += 1;
            det_fuel_quantum = std.fmt.parseInt(u64, cSpan(argv[i].?), 0) catch {
                writeStderr("rekernel-host: invalid --fuel-quantum value\n");
                return 1;
            };
            det_enabled = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--fuel-ns") and i + 1 < uargc) {
            i += 1;
            det_fuel_ns = std.fmt.parseInt(u64, cSpan(argv[i].?), 0) catch {
                writeStderr("rekernel-host: invalid --fuel-ns value\n");
                return 1;
            };
            det_enabled = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--keyframe-every") and i + 1 < uargc) {
            i += 1;
            det_keyframe_every = std.fmt.parseInt(u64, cSpan(argv[i].?), 0) catch {
                writeStderr("rekernel-host: invalid --keyframe-every value\n");
                return 1;
            };
            det_enabled = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--verify-hash")) {
            det_verify_hash = true;
            det_enabled = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--cluster-fd") and i + 1 < uargc) {
            i += 1;
            cluster_fd = @intCast(strtol(argv[i].?, null, 10));
            det_enabled = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--cluster-sock") and i + 1 < uargc) {
            i += 1;
            cluster_sock_path = cSpan(argv[i].?);
            det_enabled = true;
            continue;
        }
        if (!passthrough and (std.mem.eql(u8, arg, "--display") or std.mem.startsWith(u8, arg, "--display="))) {
            display_mode = .gui;
            if (std.mem.startsWith(u8, arg, "--display=")) {
                display_req = disp.parseDisplaySpec(arg["--display=".len..]) orelse {
                    writeStderr("rekernel-host: invalid --display mode (expected WxH or WxH@DPI)\n");
                    return 1;
                };
            } else if (i + 1 < uargc) {
                const next_arg = cSpan(argv[i + 1].?);
                if (disp.parseDisplaySpec(next_arg)) |parsed| {
                    display_req = parsed;
                    i += 1;
                }
            }
            continue;
        }
        if (!passthrough and (std.mem.eql(u8, arg, "--display-headless") or std.mem.startsWith(u8, arg, "--display-headless="))) {
            display_mode = .headless;
            if (std.mem.startsWith(u8, arg, "--display-headless=")) {
                display_req = disp.parseDisplaySpec(arg["--display-headless=".len..]) orelse {
                    writeStderr("rekernel-host: invalid --display-headless mode (expected WxH or WxH@DPI)\n");
                    return 1;
                };
            } else if (i + 1 < uargc) {
                const next_arg = cSpan(argv[i + 1].?);
                if (disp.parseDisplaySpec(next_arg)) |parsed| {
                    display_req = parsed;
                    i += 1;
                }
            }
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--display-screenshot") and i + 1 < uargc) {
            i += 1;
            screenshot_path = argv[i].?;
            if (display_mode == .none) display_mode = .headless;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--enable-wasm-exec")) {
            enable_wasm_exec = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--enable-arm64-exec")) {
            enable_arm64_exec = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--wasm-exec-cache") and i + 1 < uargc) {
            i += 1;
            wasm_exec_cache = cSpan(argv[i].?);
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--wasm-exec-builder") and i + 1 < uargc) {
            i += 1;
            wasm_exec_builder = cSpan(argv[i].?);
            continue;
        }
        if (!passthrough and (std.mem.eql(u8, arg, "--jit-record") or std.mem.eql(u8, arg, "--jit-cache")) and i + 1 < uargc) {
            i += 1;
            jit_record_dir = cSpan(argv[i].?);
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--jit-stats")) {
            jit_stats = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--no-jit")) {
            no_jit = true;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--allow-host") and i + 1 < uargc) {
            i += 1;
            if (num_allow_hosts >= MAX_EGRESS_ALLOW_SPECS) {
                writeStderr("rekernel-host: too many --allow-host rules\n");
                return 1;
            }
            allow_hosts[num_allow_hosts] = argv[i].?;
            num_allow_hosts += 1;
            continue;
        }
        if (!passthrough and std.mem.eql(u8, arg, "--env") and i + 1 < uargc) {
            i += 1;
            var env_buf: [Cmdline.SIZE]u8 = undefined;
            const kv = std.fmt.bufPrint(&env_buf, "kw.env.{s}", .{cSpan(argv[i].?)}) catch return cmdlineTooLong();
            cmdline.appendArg(kv) catch return cmdlineTooLong();
            continue;
        }
        have_app_args = true;
        app_cmdline.appendArg(arg) catch return cmdlineTooLong();
    }

    var cluster_hello: wire.ClusterHello = .{};
    var cluster_active = false;
    if (cluster_fd < 0) {
        if (cluster_sock_path) |cpath| {
            const sfd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
            if (sfd < 0) {
                perror("rekernel-host: cluster unix socket");
                return 1;
            }
            var sun: c.sockaddr.un = std.mem.zeroes(c.sockaddr.un);
            sun.family = c.AF.UNIX;
            if (cpath.len >= sun.path.len) {
                writeStderr("rekernel-host: --cluster-sock path too long\n");
                _ = c.close(sfd);
                return 1;
            }
            @memcpy(sun.path[0..cpath.len], cpath);
            if (c.connect(sfd, @ptrCast(&sun), @sizeOf(c.sockaddr.un)) != 0) {
                perror("rekernel-host: connect --cluster-sock");
                _ = c.close(sfd);
                return 1;
            }
            cluster_fd = sfd;
        }
    }
    if (cluster_fd >= 0) {
        if (!readAllFd(cluster_fd, @ptrCast(&cluster_hello), @sizeOf(wire.ClusterHello)) or !wire.validateClusterHello(&cluster_hello)) {
            writeStderr("rekernel-host: invalid ClusterHello handshake from coordinator\n");
            _ = c.close(cluster_fd);
            return 1;
        }
        g_cluster_fd = cluster_fd;
        cluster_active = true;
        det_enabled = true;
        det_seed = cluster_hello.seed;
        det_epoch = cluster_hello.epoch_sec;
        det_schedule = cluster_hello.schedule;
        det_fuel_quantum = cluster_hello.fuel_quantum;
        det_fuel_ns = cluster_hello.fuel_ns_per_unit;
        if (cluster_hello.verify_hash != 0) det_verify_hash = true;

        var cenv_buf: [256]u8 = undefined;
        const ip4 = wire.clusterNodeToIpv4(cluster_hello.node_id);
        const cenv = std.fmt.bufPrint(
            &cenv_buf,
            "kw.env.REKERNEL_NODE_ID={d} kw.env.REKERNEL_CLUSTER_NODES={d} kw.env.REKERNEL_NODE_IP={d}.{d}.{d}.{d}",
            .{ cluster_hello.node_id, cluster_hello.num_nodes, ip4[0], ip4[1], ip4[2], ip4[3] },
        ) catch "";
        if (cenv.len > 0) cmdline.append(cenv) catch return cmdlineTooLong();
    }

    if (det_enabled) {
        // Isolate deterministic execution from host network, DNS, ports, display, and TTY stdin.
        no_net = true;
        no_ports = true;
        num_ports = 0;
        display_mode = .none;
        enable_wasm_exec = false;
        enable_arm64_exec = false;
        if (req_cpus == 0) req_cpus = if (cfg.is_smp) 4 else 1;
    }

    // Set up kwfb + kwinput display SHM (and on macOS --display, fork the Seatbelt-sandboxed
    // VM into a child while the pre-sandbox parent process runs the native Cocoa NSWindow!).
    if (display_mode != .none and snapshot_out_fd < 0) {
        const shm_raw = c.mmap(null, disp.DISPLAY_SHM_TOTAL_BYTES, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
        if (shm_raw == c.MAP_FAILED) {
            perror("rekernel-host: mmap display shm");
            return 1;
        }
        const shm_bytes: [*]u8 = @ptrCast(shm_raw);
        const hdr: *disp.DisplayShmHdr = @ptrCast(@alignCast(shm_bytes));
        hdr.* = .{
            .req_width = display_req.width,
            .req_height = display_req.height,
            .req_dpi = display_req.dpi,
        };
        g_display_shm = shm_bytes;
        g_display_req = display_req;
        g_display_enabled = true;

        if (display_mode == .gui) {
            if (is_macos and !cfg.is_lib) {
                var disp_pair: [2]c_int = .{ -1, -1 };
                if (c.socketpair(c.AF.UNIX, c.SOCK.DGRAM, 0, &disp_pair) != 0) {
                    perror("rekernel-host: display socketpair");
                    return 1;
                }
                const vm_pid = c.fork();
                if (vm_pid < 0) {
                    perror("rekernel-host: display fork");
                    _ = c.close(disp_pair[0]);
                    _ = c.close(disp_pair[1]);
                    return 1;
                }
                if (vm_pid > 0) {
                    // Pre-sandbox parent host process: close VM-only disk/dax FDs and run native macOS Cocoa window on main thread!
                    _ = c.close(disp_pair[1]);
                    for (0..num_disks) |k| {
                        if (fd_disks[k].close_on_exit) _ = c.close(fd_disks[k].fd);
                    }
                    for (0..num_dax) |k| {
                        if (dax_close[k]) _ = c.close(dax_specs[k].fd);
                    }
                    const ui_rc = macos_display_extern.rekernel_display_run_macos(shm_raw, disp_pair[0], vm_pid, "rekernel Display");
                    _ = c.close(disp_pair[0]);
                    _ = c.munmap(@alignCast(shm_raw), disp.DISPLAY_SHM_TOTAL_BYTES);
                    return ui_rc;
                }
                // Sandboxed VM child process: keep only the input RX socket end!
                _ = c.close(disp_pair[0]);
                g_display_ev_fd = disp_pair[1];
                _ = c.fcntl(g_display_ev_fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
                registerHostOnlyFd(g_display_ev_fd);
            } else {
                writeStderr("rekernel-host: --display GUI window is currently macOS-only; running headless\n");
            }
        }
        if (screenshot_path) |sp| {
            const sfd = c.open(sp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o644));
            if (sfd < 0) {
                perror("rekernel-host: open --display-screenshot");
                return 1;
            }
            _ = c.fcntl(sfd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            g_screenshot_fd = sfd;
            registerHostOnlyFd(sfd);
        }
        _ = pthread_mutex_init(&g_display_mu, null);
        g_display_mu_init = true;
    }

    // Set up built-in TCP port forwarding when --vsock-fd is not supplied by an external supervisor.
    var port_mux: PortForwardMux = .{};
    var internal_vsock_pair: [2]c_int = .{ -1, -1 };
    const use_builtin_ports = (vsock_fd < 0 and !no_ports and num_ports > 0);
    if (use_builtin_ports) {
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &internal_vsock_pair) != 0) {
            perror("rekernel-host: socketpair for port forwarding");
            return 1;
        }
        const sock_buf_sz: c_int = 512 * 1024;
        _ = c.setsockopt(internal_vsock_pair[0], c.SOL.SOCKET, c.SO.SNDBUF, &sock_buf_sz, @sizeOf(c_int));
        _ = c.setsockopt(internal_vsock_pair[0], c.SOL.SOCKET, c.SO.RCVBUF, &sock_buf_sz, @sizeOf(c_int));
        _ = c.setsockopt(internal_vsock_pair[1], c.SOL.SOCKET, c.SO.SNDBUF, &sock_buf_sz, @sizeOf(c_int));
        _ = c.setsockopt(internal_vsock_pair[1], c.SOL.SOCKET, c.SO.RCVBUF, &sock_buf_sz, @sizeOf(c_int));
        setNonBlockCloexec(internal_vsock_pair[0]);
        _ = c.fcntl(internal_vsock_pair[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

        port_mux.vsock_fd = internal_vsock_pair[0];
        registerHostOnlyFd(internal_vsock_pair[0]);
        vsock_fd = internal_vsock_pair[1];

        // Pre-bind all TCP listeners BEFORE kw_w2c_apply_sandbox() so zero network
        // permissions are needed after entering Seatbelt / seccomp-bpf!
        var ports_env_buf: [512]u8 = undefined;
        var pos: usize = 0;
        const prefix = "kw.env.REKERNEL_PORTS=";
        @memcpy(ports_env_buf[0..prefix.len], prefix);
        pos = prefix.len;

        for (0..num_ports) |pi| {
            const lfd = bindTcpListener(ports[pi].host_port);
            if (lfd < 0) {
                var ebuf: [128]u8 = undefined;
                const emsg = std.fmt.bufPrint(&ebuf, "rekernel-host: failed to bind 127.0.0.1:{d}\n", .{ports[pi].host_port}) catch "rekernel-host: bind failed\n";
                writeStderr(emsg);
                for (0..port_mux.num_listeners) |k| _ = c.close(port_mux.listeners[k].fd);
                _ = c.close(internal_vsock_pair[0]);
                _ = c.close(internal_vsock_pair[1]);
                return 1;
            }
            registerHostOnlyFd(lfd);
            port_mux.listeners[port_mux.num_listeners] = .{
                .fd = lfd,
                .host_port = ports[pi].host_port,
                .guest_port = ports[pi].guest_port,
            };
            port_mux.num_listeners += 1;
            if (pi > 0 and pos < ports_env_buf.len) {
                ports_env_buf[pos] = ',';
                pos += 1;
            }
            const gstr = std.fmt.bufPrint(ports_env_buf[pos..], "{d}", .{ports[pi].guest_port}) catch "";
            pos += gstr.len;
        }
        cmdline.append(ports_env_buf[0..pos]) catch return cmdlineTooLong();
    } else if (no_ports and ports_overridden) {
        cmdline.append("kw.env.REKERNEL_PORTS=") catch return cmdlineTooLong();
    }

    var host_dns: HostDnsInfo = .{};
    if (!no_net and snapshot_out_fd < 0) {
        host_dns = detectHostDnsServers();
        if (host_dns.cmdline_len > 0 and !cmdline.hasOption("kw.dns=")) {
            cmdline.append(host_dns.cmdline_buf[0..host_dns.cmdline_len]) catch return cmdlineTooLong();
        }
    }

    if (have_app_args) {
        if (!cmdline.hasArguments()) cmdline.append("--") catch return cmdlineTooLong();
        cmdline.append(app_cmdline.slice()) catch return cmdlineTooLong();
    }

    var vsock_bridge: VsockFdBridge = .{};
    var vsock_ops: KwW2cVsockOps = .{};
    var vm_cfg: KwW2cConfig = .{
        .mem_mib = mem_mib,
        .cmdline = @ptrCast(&cmdline.buf),
        .initrd = initrd_buf,
        .initrd_len = initrd_len,
        .disks = if (num_disks > 0) &blk_ops else null,
        .num_disks = num_disks,
        .stdin_fd = if (snapshot_out_fd >= 0 or det_enabled) -1 else 0,
        .dax_devs = if (num_dax > 0) &dax_specs else null,
        .num_dax = num_dax,
    };

    if (vsock_fd >= 0) {
        vsock_bridge.fd = vsock_fd;
        _ = pthread_mutex_init(&vsock_bridge.tx_mu, null);
        vsock_ops = .{ .ctx = &vsock_bridge, .on_send = vsockFdOnSend };
        vm_cfg.vsock = &vsock_ops;
    }

    if (snapshot_out_fd >= 0) {
        enable_wasm_exec = false;
        enable_arm64_exec = false;
    }
    g_want_shared_mem_fd = enable_wasm_exec or enable_arm64_exec;

    const vm = kw_w2c_create(&vm_cfg) orelse {
        writeStderr("rekernel-host: failed to create VM\n");
        return 255;
    };
    g_signal_vm = vm;
    var term_sa: c.Sigaction = std.mem.zeroes(c.Sigaction);
    term_sa.handler = .{ .handler = hostTermSignalHandler };
    _ = c.sigemptyset(&term_sa.mask);
    _ = c.sigaction(c.SIG.TERM, &term_sa, null);
    _ = c.sigaction(c.SIG.INT, &term_sa, null);
    if (req_cpus > 0) kw_w2c_set_cpus(vm, req_cpus);
    if (det_enabled) {
        kw_w2c_configure_det(
            vm,
            det_seed,
            det_epoch,
            det_schedule,
            det_fuel_quantum,
            det_fuel_ns,
            det_keyframe_every,
            det_verify_hash,
        );
    }
    if (cluster_active) {
        const cl_raw = c.mmap(null, @sizeOf(ClusterNetState), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
        if (cl_raw == c.MAP_FAILED) {
            perror("rekernel-host: mmap ClusterNetState");
            kw_w2c_destroy(vm);
            return 255;
        }
        const cl: *ClusterNetState = @ptrCast(@alignCast(cl_raw));
        cl.* = .{};
        cl.enabled = 1;
        cl.node_id = cluster_hello.node_id;
        cl.num_nodes = cluster_hello.num_nodes;
        cl.lookahead_ns = cluster_hello.lookahead_ns;
        cl.horizon_ns = 0;
        vm.cluster = cl;
    }
    if (snapshot_out_fd >= 0) vm.snapshot_out_fd = snapshot_out_fd;

    if (vsock_fd >= 0) {
        vsock_bridge.vm = vm;
        vsock_bridge.smp_ctrl = vm.smp_ctrl;
        if (!use_builtin_ports) {
            if (pthread_create(&vsock_bridge.rx_thread, null, vsockFdRxLoop, &vsock_bridge) == 0) {
                vsock_bridge.rx_started = true;
            }
        }
    }
    // Raise RLIMIT_NOFILE before pre-creating per-CPU wake pipes & pre-bound listeners.
    {
        var rl: c.rlimit = undefined;
        if (c.getrlimit(c.rlimit_resource.NOFILE, &rl) == 0) {
            const want: c.rlim_t = 4096;
            const target = if (rl.max != c.RLIM.INFINITY and rl.max < want) rl.max else want;
            if (rl.cur < target) {
                rl.cur = target;
                _ = c.setrlimit(c.rlimit_resource.NOFILE, &rl);
            }
        }
    }

    // Pre-create the other CPUs' hnet wake pipes BEFORE entering Seatbelt/seccomp so forked
    // vCPU host processes inherit them and can wake each other out of host poll().
    const wake_cpu_count: usize = if (cfg.is_smp) @min(if (req_cpus > 0) req_cpus else KW_MAX_CPUS, KW_MAX_CPUS) else 1;
    for (1..wake_cpu_count) |ci| {
        var pfd: [2]c_int = .{ -1, -1 };
        if (c.pipe(&pfd) == 0) {
            setNonBlockCloexec(pfd[0]);
            setNonBlockCloexec(pfd[1]);
            g_hnet_wake_pipes[ci] = pfd;
        }
    }

    if (use_builtin_ports) {
        if (c.pipe(&port_mux.ctrl_pipe) == 0) {
            setNonBlockCloexec(port_mux.ctrl_pipe[0]);
            setNonBlockCloexec(port_mux.ctrl_pipe[1]);
            registerHostOnlyFd(port_mux.ctrl_pipe[0]);
            registerHostOnlyFd(port_mux.ctrl_pipe[1]);
        }
        g_hnet_port_mux = &port_mux;
        port_mux.direct_vm = vm;
        if (pthread_create(&port_mux.thread, null, portForwardLoop, &port_mux) == 0) {
            port_mux.started = true;
        }
    }

    // Spawn all pre-sandbox broker child processes BEFORE starting helper threads so fork()
    // never runs while helper threads hold mutexes.
    if (!no_net and snapshot_out_fd < 0) {
        if (!spawnEgressBroker(allow_hosts[0..num_allow_hosts], host_dns)) {
            perror("rekernel-host: spawn egress broker");
            stopDisplay();
            stopExecBroker();
            stopEgressBroker();
            kw_w2c_destroy(vm);
            return 255;
        }
        _ = pthread_mutex_init(&g_kwnet_rx_mu, null);
        _ = pthread_mutex_init(&g_kwnet_tx_mu, null);
        g_kwnet_mu_init = true;
        if (!spawnKwnetBroker(allow_hosts[0..num_allow_hosts])) {
            perror("rekernel-host: spawn kwnet broker");
            stopDisplay();
            stopKwnetBroker();
            stopExecBroker();
            stopEgressBroker();
            kw_w2c_destroy(vm);
            return 255;
        }
    }

    // Opt-in pre-sandbox dynamic exec broker (strictly disabled by default; requires --enable-wasm-exec or --enable-arm64-exec).
    if ((enable_wasm_exec or enable_arm64_exec) and snapshot_out_fd < 0 and g_exec_mem_fd >= 0) {
        if (!spawnExecBroker(g_exec_mem_fd, vm.ram_bytes, @intCast(vm.page_size), wasm_exec_cache, wasm_exec_builder, enable_wasm_exec, enable_arm64_exec)) {
            perror("rekernel-host: spawn dynamic exec broker");
            stopDisplay();
            stopKwnetBroker();
            stopExecBroker();
            stopEgressBroker();
            kw_w2c_destroy(vm);
            return 255;
        }
    }

    // Opt-in pre-sandbox JIT cache recorder (must fork before spawning pthreads
    // so the helper inherits a clean single-threaded state outside Seatbelt/seccomp).
    g_jit_disabled = no_jit;
    if (!no_jit and snapshot_out_fd < 0) {
        if (jit_record_dir) |jdir| {
            if (!spawnJitRecorder(jdir)) {
                perror("rekernel-host: spawn jit recorder");
                stopDisplay();
                stopKwnetBroker();
                stopJitRecorder();
                stopExecBroker();
                stopEgressBroker();
                kw_w2c_destroy(vm);
                return 255;
            }
        }
    }

    if (!no_net and snapshot_out_fd < 0 and g_kwnet_fd >= 0) {
        g_kwnet_vm = vm;
        if (pthread_create(&g_kwnet_rx_thread, null, kwnetRxLoop, null) == 0) {
            g_kwnet_rx_started = true;
        }
    }

    if (g_display_enabled) {
        g_display_vm = vm;
        @atomicStore(i32, &g_display_stop, 0, .release);
        if (pthread_create(&g_display_pump_thread, null, displayPumpLoop, null) == 0) {
            g_display_pump_started = true;
        }
        if (g_display_ev_fd >= 0) {
            if (pthread_create(&g_display_ev_thread, null, displayInputLoop, null) == 0) {
                g_display_ev_started = true;
            }
        }
    }

    uk_meta_pgo_init();
    if (cfg.is_smp) uk_meta_hugepage_text();

    if (kw_w2c_apply_sandbox() != 0) {
        perror("rekernel-host: sandbox failed");
        stopDisplay();
        stopKwnetBroker();
        stopJitRecorder();
        stopExecBroker();
        stopEgressBroker();
        kw_w2c_destroy(vm);
        return 255;
    }

    const rc = kw_w2c_run(vm);
    uk_meta_pgo_flush();
    var exit_code: c_int = 0;
    if (rc == KW_W2C_ERR_TRAP) {
        if (!vm.trap_reported) {
            var buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "rekernel-host: wasm trap {d}\n", .{kw_w2c_last_trap(vm)}) catch "rekernel-host: wasm trap\n";
            writeStderr(msg);
        }
        exit_code = 254;
    } else if (rc < 0) {
        exit_code = 255;
    } else {
        exit_code = rc;
    }

    if (jit_stats) {
        const baked = uk_meta_jit_baked_count();
        const hits = if (cfg.is_smp and vm.smp_ctrl != null) @atomicLoad(u64, &vm.smp_ctrl.?.jit_hits, .monotonic) else vm.jit_hits;
        const misses = if (cfg.is_smp and vm.smp_ctrl != null) @atomicLoad(u64, &vm.smp_ctrl.?.jit_misses, .monotonic) else vm.jit_misses;
        const rec = if (cfg.is_smp and vm.smp_ctrl != null) @atomicLoad(u64, &vm.smp_ctrl.?.jit_recorded, .monotonic) else vm.jit_recorded;
        const freed = if (cfg.is_smp and vm.smp_ctrl != null) @atomicLoad(u64, &vm.smp_ctrl.?.jit_freed, .monotonic) else vm.jit_freed;
        const bytes = if (cfg.is_smp and vm.smp_ctrl != null) @atomicLoad(u64, &vm.smp_ctrl.?.jit_bytes, .monotonic) else vm.jit_bytes;
        var jbuf: [256]u8 = undefined;
        const jmsg = std.fmt.bufPrint(
            &jbuf,
            "REKERNEL_JIT_STATS baked={d} hits={d} misses={d} recorded={d} freed={d} bytes={d}\n",
            .{ baked, hits, misses, rec, freed, bytes },
        ) catch "";
        if (jmsg.len > 0) writeStderr(jmsg);
    }

    if (det_enabled and det_verify_hash) {
        if (vm.det) |det| {
            const digest = detComputeStateHash(vm, det, exit_code);
            detPrintHash("REKERNEL_DET_HASH", digest, det, exit_code);
        }
    }

    if (vsock_bridge.rx_started) {
        _ = shutdown(vsock_fd, c.SHUT.RDWR);
        _ = pthread_join(vsock_bridge.rx_thread, null);
        _ = pthread_mutex_destroy(&vsock_bridge.tx_mu);
    }
    if (port_mux.started) {
        _ = shutdown(port_mux.vsock_fd, c.SHUT.RDWR);
        _ = pthread_join(port_mux.thread, null);
    }
    if (use_builtin_ports) {
        for (0..port_mux.num_listeners) |k| _ = c.close(port_mux.listeners[k].fd);
        _ = c.close(internal_vsock_pair[0]);
        _ = c.close(internal_vsock_pair[1]);
    }
    stopDisplay();
    stopKwnetBroker();
    stopJitRecorder();
    stopExecBroker();
    stopEgressBroker();
    kw_w2c_destroy(vm);
    for (0..num_disks) |k| {
        if (fd_disks[k].close_on_exit) _ = c.close(fd_disks[k].fd);
    }
    for (0..num_dax) |k| {
        if (dax_close[k]) _ = c.close(dax_specs[k].fd);
    }
    return exit_code;
}

comptime {
    if (!cfg.is_lib) {
        @export(&hostMain, .{ .name = "main", .linkage = .strong });
    }
}
