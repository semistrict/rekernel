// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Hardened native host runtime linked into every dynamically compiled `.wasm`
// AOT executable spawned by the opt-in pre-sandbox Exec Broker (--enable-wasm-exec).
//
// Security invariants:
//   - Receives ONLY `--mem-fd N --shm-off O --shm-len L` (the single RkDynShm
//     mailbox window inside the container's MAP_SHARED memory).
//   - Maps ONLY [shm_off, shm_off + shm_len), immediately closes mem_fd.
//   - Allocates a private Wasm linear memory completely isolated from the
//     container's Linux kernel memory.
//   - Unconditionally applies default-deny macOS Seatbelt / Linux seccomp-bpf
//     (zero execve, zero fork, zero open/openat, zero socket/connect, zero
//     PROT_EXEC) BEFORE instantiating or entering any compiled Wasm code.
//   - Proxies narrow wasm64-uk (`env.kw_uk_syscall`) and wasm32-wasip1
//     (`wasi_snapshot_preview1.*`) syscalls across RkDynShm via cross-process
//     futexes to the container's Linux 7.3 kernel task.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const wire = @import("host_wire.zig");

const is_macos = builtin.os.tag == .macos;
const is_linux = builtin.os.tag == .linux;
const is_arm64 = builtin.cpu.arch == .aarch64;
const is_x64 = builtin.cpu.arch == .x86_64;

// Linux arm64 syscall numbers (matching arch/wasm & musl wasm64)
const NR_GETCWD: i64 = 17;
const NR_DUP: i64 = 23;
const NR_DUP3: i64 = 24;
const NR_FCNTL: i64 = 25;
const NR_IOCTL: i64 = 29;
const NR_MKDIRAT: i64 = 34;
const NR_UNLINKAT: i64 = 35;
const NR_SYMLINKAT: i64 = 36;
const NR_LINKAT: i64 = 37;
const NR_RENAMEAT: i64 = 38;
const NR_TRUNCATE: i64 = 45;
const NR_FTRUNCATE: i64 = 46;
const NR_FACCESSAT: i64 = 48;
const NR_CHDIR: i64 = 49;
const NR_FCHDIR: i64 = 50;
const NR_FCHMOD: i64 = 52;
const NR_FCHMODAT: i64 = 53;
const NR_FCHOWN: i64 = 55;
const NR_OPENAT: i64 = 56;
const NR_CLOSE: i64 = 57;
const NR_PIPE2: i64 = 59;
const NR_GETDENTS64: i64 = 61;
const NR_LSEEK: i64 = 62;
const NR_READ: i64 = 63;
const NR_WRITE: i64 = 64;
const NR_READV: i64 = 65;
const NR_WRITEV: i64 = 66;
const NR_PREAD64: i64 = 67;
const NR_PWRITE64: i64 = 68;
const NR_PPOLL: i64 = 73;
const NR_READLINKAT: i64 = 78;
const NR_NEWFSTATAT: i64 = 79;
const NR_FSTAT: i64 = 80;
const NR_SYNC: i64 = 81;
const NR_FSYNC: i64 = 82;
const NR_FDATASYNC: i64 = 83;
const NR_EXIT: i64 = 93;
const NR_EXIT_GROUP: i64 = 94;
const NR_SET_TID_ADDRESS: i64 = 96;
const NR_FUTEX: i64 = 98;
const NR_SET_ROBUST_LIST: i64 = 99;
const NR_NANOSLEEP: i64 = 101;
const NR_CLOCK_GETTIME: i64 = 113;
const NR_CLOCK_GETRES: i64 = 114;
const NR_SCHED_GETAFFINITY: i64 = 123;
const NR_SCHED_YIELD: i64 = 124;
const NR_KILL: i64 = 129;
const NR_TKILL: i64 = 130;
const NR_TGKILL: i64 = 131;
const NR_SIGALTSTACK: i64 = 132;
const NR_RT_SIGACTION: i64 = 134;
const NR_RT_SIGPROCMASK: i64 = 135;
const NR_UNAME: i64 = 160;
const NR_UMASK: i64 = 166;
const NR_PRCTL: i64 = 167;
const NR_GETPID: i64 = 172;
const NR_GETPPID: i64 = 173;
const NR_GETUID: i64 = 174;
const NR_GETEUID: i64 = 175;
const NR_GETGID: i64 = 176;
const NR_GETEGID: i64 = 177;
const NR_GETTID: i64 = 178;
const NR_SYSINFO: i64 = 179;
const NR_SOCKET: i64 = 198;
const NR_BIND: i64 = 200;
const NR_LISTEN: i64 = 201;
const NR_CONNECT: i64 = 203;
const NR_GETSOCKNAME: i64 = 204;
const NR_GETPEERNAME: i64 = 205;
const NR_SENDTO: i64 = 206;
const NR_RECVFROM: i64 = 207;
const NR_SHUTDOWN: i64 = 210;
const NR_BRK: i64 = 214;
const NR_MUNMAP: i64 = 215;
const NR_MREMAP: i64 = 216;
const NR_CLONE: i64 = 220;
const NR_EXECVE: i64 = 221;
const NR_MMAP: i64 = 222;
const NR_MPROTECT: i64 = 226;
const NR_MADVISE: i64 = 233;
const NR_ACCEPT4: i64 = 242;
const NR_PRLIMIT64: i64 = 261;
const NR_RENAMEAT2: i64 = 276;
const NR_GETRANDOM: i64 = 278;
const NR_MEMBARRIER: i64 = 283;
const NR_STATX: i64 = 291;
const NR_RSEQ: i64 = 293;
const NR_FACCESSAT2: i64 = 439;

const LINUX_AT_FDCWD: i64 = -100;
const LINUX_EPERM: i64 = 1;
const LINUX_ENOENT: i64 = 2;
const LINUX_EIO: i64 = 5;
const LINUX_EBADF: i64 = 9;
const LINUX_EAGAIN: i64 = 11;
const LINUX_ENOMEM: i64 = 12;
const LINUX_EACCES: i64 = 13;
const LINUX_EFAULT: i64 = 14;
const LINUX_EEXIST: i64 = 17;
const LINUX_ENOTDIR: i64 = 20;
const LINUX_EISDIR: i64 = 21;
const LINUX_EINVAL: i64 = 22;
const LINUX_ENOSYS: i64 = 38;
const LINUX_MAP_FIXED: i64 = 0x10;
const LINUX_MAP_ANONYMOUS: i64 = 0x20;
const LINUX_MREMAP_MAYMOVE: u64 = 1;
const LINUX_MREMAP_FIXED: u64 = 2;
const LINUX_MREMAP_DONTUNMAP: u64 = 4;
const LINUX_O_RDONLY: i64 = 0;
const LINUX_O_WRONLY: i64 = 1;
const LINUX_O_RDWR: i64 = 2;
const LINUX_O_CREAT: i64 = 0x40;
const LINUX_O_EXCL: i64 = 0x80;
const LINUX_O_TRUNC: i64 = 0x200;
const LINUX_O_APPEND: i64 = 0x400;
const LINUX_O_DIRECTORY: i64 = 0x4000;

// WASI preview1 errno values
const WASI_ESUCCESS: u32 = 0;
const WASI_EACCES: u32 = 2;
const WASI_EAGAIN: u32 = 6;
const WASI_EBADF: u32 = 8;
const WASI_EEXIST: u32 = 20;
const WASI_EINVAL: u32 = 28;
const WASI_EIO: u32 = 29;
const WASI_EISDIR: u32 = 31;
const WASI_ENOENT: u32 = 44;
const WASI_ENOSYS: u32 = 52;
const WASI_ENOTDIR: u32 = 54;
const WASI_EPERM: u32 = 63;

// Generated per-module glue C bridge (compiled from dyn_glue.c)
extern "c" fn dyn_glue_run(
    env_ctx: *anyopaque,
    wasi_ctx: *anyopaque,
    entry_argc: u32,
    entry_argv: u64,
    entry_envp: u64,
    mem_data_out: *?[*]u8,
    mem_size_out: *u64,
    trap_out: *c_int,
    exit_code_out: *c_int,
    ret_out: *u32,
) c_int;
extern "c" fn dyn_glue_mem_data() ?[*]u8;
extern "c" fn dyn_glue_mem_size() u64;
extern "c" fn dyn_glue_mem_grow(delta_pages: u64) u64;
extern "c" fn dyn_glue_exit_longjmp(code: c_int) noreturn;
extern "c" fn dyn_glue_futex_wait32(addr: *anyopaque, expected: u32, timeout_ns: i64) u32;
extern "c" fn dyn_glue_futex_wake32(addr: *anyopaque, count: u32) u32;

extern "c" fn strtoul(nptr: [*:0]const u8, endptr: ?*?[*:0]u8, base: c_int) c_ulong;
extern "c" fn strtol(nptr: [*:0]const u8, endptr: ?*?[*:0]u8, base: c_int) c_long;
extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, errorbuf: *?[*:0]u8) c_int;
extern "c" fn sandbox_free_error(errorbuf: [*:0]u8) void;
extern "c" fn prctl(option: c_int, ...) c_int;
extern "c" fn wasm_rt_init() void;
extern "c" fn wasm_rt_trap(code: c_int) noreturn;

const WASM_RT_TRAP_OOB: c_int = 1;

const WASI_MAX_FDS: usize = 256;
const WASI_FD_CLOSED: i32 = -1;
const WASI_FD_ROOT: i32 = -2;

const DynState = struct {
    shm_base: [*]u8 = undefined,
    shm_hdr: *wire.RkDynShmHdr = undefined,
    shm_off: u64 = 0,
    shm_len: u32 = 0,
    tls_val: u64 = 0,
    brk_base: u64 = 0,
    brk_cur: u64 = 0,
    brk_end: u64 = 0,
    mmap_cur: u64 = 0,
    wasi_fds: [WASI_MAX_FDS]i32 = initWasiFds(),
    wasi_is_dir: [WASI_MAX_FDS]bool = initWasiIsDir(),
};

fn initWasiFds() [WASI_MAX_FDS]i32 {
    var arr: [WASI_MAX_FDS]i32 = @splat(WASI_FD_CLOSED);
    arr[0] = 0;
    arr[1] = 1;
    arr[2] = 2;
    arr[3] = WASI_FD_ROOT;
    return arr;
}

fn initWasiIsDir() [WASI_MAX_FDS]bool {
    var arr: [WASI_MAX_FDS]bool = @splat(false);
    arr[3] = true;
    return arr;
}

var g_dyn: DynState = .{};

const W2cDynEnv = extern struct {
    mem: ?*anyopaque = null,
    state: ?*DynState = null,
};

const W2cDynWasi = extern struct {
    state: ?*DynState = null,
};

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

inline fn dynMemPtr(addr: u64, len: usize) ?[*]u8 {
    const base = dyn_glue_mem_data() orelse return null;
    const sz = dyn_glue_mem_size();
    if (len > sz or addr > sz - len) return null;
    return base + @as(usize, @intCast(addr));
}

inline fn dynMemReadU16(addr: u64) ?u16 {
    const p = dynMemPtr(addr, 2) orelse return null;
    return std.mem.readInt(u16, p[0..2], .little);
}

inline fn dynMemReadU32(addr: u64) ?u32 {
    const p = dynMemPtr(addr, 4) orelse return null;
    return std.mem.readInt(u32, p[0..4], .little);
}

inline fn dynMemReadU64(addr: u64) ?u64 {
    const p = dynMemPtr(addr, 8) orelse return null;
    return std.mem.readInt(u64, p[0..8], .little);
}

inline fn dynMemWriteU16(addr: u64, v: u16) bool {
    const p = dynMemPtr(addr, 2) orelse return false;
    std.mem.writeInt(u16, p[0..2], v, .little);
    return true;
}

inline fn dynMemWriteU32(addr: u64, v: u32) bool {
    const p = dynMemPtr(addr, 4) orelse return false;
    std.mem.writeInt(u32, p[0..4], v, .little);
    return true;
}

inline fn dynMemWriteU64(addr: u64, v: u64) bool {
    const p = dynMemPtr(addr, 8) orelse return false;
    std.mem.writeInt(u64, p[0..8], v, .little);
    return true;
}

fn bounceSlice() []u8 {
    const hdr = g_dyn.shm_hdr;
    return g_dyn.shm_base[hdr.bounce_off .. hdr.bounce_off + hdr.bounce_cap];
}

inline fn guestBounceAddr(rel: usize) i64 {
    return @intCast(g_dyn.shm_off + @as(u64, g_dyn.shm_hdr.bounce_off) + @as(u64, rel));
}

fn copyGuestCStrToBounce(addr: u64, bounce_pos: usize, max_len: usize) ?usize {
    const base = dyn_glue_mem_data() orelse return null;
    const sz = dyn_glue_mem_size();
    if (addr >= sz) return null;
    const b = bounceSlice();
    if (bounce_pos >= b.len) return null;
    const lim = @min(max_len, @min(b.len - bounce_pos, @as(usize, @intCast(sz - addr))));
    var i: usize = 0;
    while (i < lim) : (i += 1) {
        const ch = base[@as(usize, @intCast(addr)) + i];
        b[bounce_pos + i] = ch;
        if (ch == 0) return i + 1;
    }
    return null;
}

fn rpcSyscall(nr: i64, a0: i64, a1: i64, a2: i64, a3: i64, a4: i64, a5: i64) i64 {
    const hdr = g_dyn.shm_hdr;
    hdr.sys_nr = nr;
    hdr.sys_a0 = a0;
    hdr.sys_a1 = a1;
    hdr.sys_a2 = a2;
    hdr.sys_a3 = a3;
    hdr.sys_a4 = a4;
    hdr.sys_a5 = a5;
    hdr.sys_ret = -LINUX_ENOSYS;

    const state_ptr: *u32 = &hdr.state;
    @atomicStore(u32, state_ptr, wire.DYN_STATE_SYSCALL_REQ, .release);
    _ = dyn_glue_futex_wake32(@ptrCast(state_ptr), 1);

    while (true) {
        const st = @atomicLoad(u32, state_ptr, .acquire);
        if (st == wire.DYN_STATE_SYSCALL_DONE) {
            const ret = hdr.sys_ret;
            @atomicStore(u32, state_ptr, wire.DYN_STATE_IDLE, .release);
            return ret;
        }
        if (st == wire.DYN_STATE_CHILD_EXITED or st == wire.DYN_STATE_CHILD_TRAPPED) {
            c._exit(1);
        }
        _ = dyn_glue_futex_wait32(@ptrCast(state_ptr), st, 50_000_000);
    }
}

fn ensureLinearAlloc(bytes: u64) ?u64 {
    const sum = std.math.add(u64, bytes, 65535) catch return null;
    const aligned = sum & ~@as(u64, 65535);
    if (aligned > std.math.maxInt(usize)) return null;
    const cur_sz = dyn_glue_mem_size();
    if (g_dyn.mmap_cur == 0) {
        g_dyn.mmap_cur = (cur_sz + 65535) & ~@as(u64, 65535);
    }
    const need_end = std.math.add(u64, g_dyn.mmap_cur, aligned) catch return null;
    if (need_end > cur_sz) {
        const delta_pages = (need_end - cur_sz + 65535) / 65536;
        if (dyn_glue_mem_grow(delta_pages) == std.math.maxInt(u64)) return null;
    }
    const base = g_dyn.mmap_cur;
    g_dyn.mmap_cur = need_end;
    if (dynMemPtr(base, @intCast(aligned))) |p| {
        @memset(p[0..@intCast(aligned)], 0);
    }
    return base;
}

fn doReadChunked(is_pread: bool, fd: i64, buf_addr: u64, count: u64, off: i64) i64 {
    if (count == 0) return 0;
    const b = bounceSlice();
    if (b.len == 0) return -LINUX_EIO;
    const take: usize = @intCast(@min(count, @as(u64, b.len)));
    const dst = dynMemPtr(buf_addr, take) orelse return -LINUX_EFAULT;
    const rc = if (is_pread)
        rpcSyscall(NR_PREAD64, fd, guestBounceAddr(0), @intCast(take), off, 0, 0)
    else
        rpcSyscall(NR_READ, fd, guestBounceAddr(0), @intCast(take), 0, 0, 0);
    if (rc > 0) {
        const n: usize = @min(@as(usize, @intCast(rc)), take);
        @memcpy(dst[0..n], b[0..n]);
    }
    return rc;
}

fn doWriteChunked(is_pwrite: bool, fd: i64, buf_addr: u64, count: u64, off: i64) i64 {
    if (count == 0) return 0;
    const b = bounceSlice();
    if (b.len == 0) return -LINUX_EIO;
    var total: i64 = 0;
    var rem: u64 = count;
    var cur_addr: u64 = buf_addr;
    var cur_off: i64 = off;
    while (rem > 0) {
        const chunk: usize = @intCast(@min(rem, @as(u64, b.len)));
        const src = dynMemPtr(cur_addr, chunk) orelse return if (total > 0) total else -LINUX_EFAULT;
        @memcpy(b[0..chunk], src[0..chunk]);
        const rc = if (is_pwrite)
            rpcSyscall(NR_PWRITE64, fd, guestBounceAddr(0), @intCast(chunk), cur_off, 0, 0)
        else
            rpcSyscall(NR_WRITE, fd, guestBounceAddr(0), @intCast(chunk), 0, 0, 0);
        if (rc < 0) return if (total > 0) total else rc;
        total += rc;
        if (@as(usize, @intCast(rc)) < chunk) break;
        rem -= @intCast(rc);
        cur_addr += @intCast(rc);
        cur_off += rc;
    }
    return total;
}

// ---- Narrow wasm64-uk env.* imports ----

export fn w2c_env_kw_uk_tls_get(_: *W2cDynEnv) callconv(.c) u64 {
    return g_dyn.tls_val;
}

export fn w2c_env_kw_uk_tls_set(_: *W2cDynEnv, tp: u64) callconv(.c) void {
    g_dyn.tls_val = tp;
}

/// The C library then asks for the time as programs of any Linux do.
export fn w2c_env_kw_sys_clock_ns(_: *W2cDynEnv, _: u64) callconv(.c) u64 {
    return @bitCast(-LINUX_ENOSYS);
}

export fn w2c_env_kw_uk_poll(_: *W2cDynEnv) callconv(.c) void {}

export fn w2c_env_kw_uk_unmap_exit(_: *W2cDynEnv, _: u64, _: u64) callconv(.c) void {
    dyn_glue_exit_longjmp(0);
}

export fn w2c_env_kw_uk_clone(_: *W2cDynEnv, _: u64, _: u64, _: u32, _: u64, _: u64, _: u64, _: u64) callconv(.c) u64 {
    return @bitCast(-LINUX_ENOSYS);
}

export fn w2c_env_kw_uk_syscall(
    _: *W2cDynEnv,
    nr_u: u64,
    a0_u: u64,
    a1_u: u64,
    a2_u: u64,
    a3_u: u64,
    a4_u: u64,
    a5_u: u64,
) callconv(.c) u64 {
    const nr: i64 = @bitCast(nr_u);
    const a0: i64 = @bitCast(a0_u);
    const a1: i64 = @bitCast(a1_u);
    const a2: i64 = @bitCast(a2_u);
    const a3: i64 = @bitCast(a3_u);
    const a4: i64 = @bitCast(a4_u);
    const a5: i64 = @bitCast(a5_u);

    const rc: i64 = switch (nr) {
        NR_EXIT, NR_EXIT_GROUP => {
            dyn_glue_exit_longjmp(@intCast(a0 & 0xff));
        },
        NR_BRK => blk: {
            if (g_dyn.brk_base == 0) {
                const base = ensureLinearAlloc(16 * 1024 * 1024) orelse break :blk -LINUX_ENOMEM;
                g_dyn.brk_base = base;
                g_dyn.brk_cur = base;
                g_dyn.brk_end = base + 16 * 1024 * 1024;
            }
            if (a0_u >= g_dyn.brk_base and a0_u <= g_dyn.brk_end) {
                g_dyn.brk_cur = a0_u;
            }
            break :blk @intCast(g_dyn.brk_cur);
        },
        NR_MMAP => blk: {
            if (a1_u == 0) break :blk -LINUX_EINVAL;
            var ptr: u64 = 0;
            if ((a3 & LINUX_MAP_FIXED) != 0 and a0_u != 0) {
                const target = dynMemPtr(a0_u, a1_u) orelse break :blk -LINUX_ENOMEM;
                @memset(target[0..@intCast(a1_u)], 0);
                ptr = a0_u;
            } else {
                ptr = ensureLinearAlloc(a1_u) orelse break :blk -LINUX_ENOMEM;
            }
            if ((a3 & LINUX_MAP_ANONYMOUS) == 0 and a4 >= 0) {
                var done: u64 = 0;
                while (done < a1_u) {
                    const r = doReadChunked(true, a4, ptr + done, a1_u - done, a5 + @as(i64, @intCast(done)));
                    if (r <= 0) break;
                    done += @intCast(r);
                }
            }
            break :blk @intCast(ptr);
        },
        NR_MREMAP => blk: {
            // mremap(old_address=a0, old_size=a1, new_size=a2, flags=a3, new_address=a4)
            if (a2_u == 0 or (a0_u & 4095) != 0) break :blk -LINUX_EINVAL;
            if ((a3_u & ~(LINUX_MREMAP_MAYMOVE | LINUX_MREMAP_FIXED | LINUX_MREMAP_DONTUNMAP)) != 0) {
                break :blk -LINUX_EINVAL;
            }
            const maymove = (a3_u & LINUX_MREMAP_MAYMOVE) != 0;
            const fixed = (a3_u & LINUX_MREMAP_FIXED) != 0;
            const dontunmap = (a3_u & LINUX_MREMAP_DONTUNMAP) != 0;
            if (fixed and !maymove) break :blk -LINUX_EINVAL;
            if (dontunmap and (!maymove or a1_u != a2_u)) break :blk -LINUX_EINVAL;

            if (fixed) {
                if (a4_u == 0 or (a4_u & 4095) != 0) break :blk -LINUX_EINVAL;
                const old_end = std.math.add(u64, a0_u, a1_u) catch break :blk -LINUX_EINVAL;
                const new_end = std.math.add(u64, a4_u, a2_u) catch break :blk -LINUX_EINVAL;
                if (a0_u < new_end and a4_u < old_end) break :blk -LINUX_EINVAL;
                if (a2_u > std.math.maxInt(usize)) break :blk -LINUX_ENOMEM;
                const dst = dynMemPtr(a4_u, @intCast(a2_u)) orelse break :blk -LINUX_ENOMEM;
                const copy_len = @min(a1_u, a2_u);
                if (copy_len > 0) {
                    const src = dynMemPtr(a0_u, @intCast(copy_len)) orelse break :blk -LINUX_EFAULT;
                    @memcpy(dst[0..@intCast(copy_len)], src[0..@intCast(copy_len)]);
                }
                if (a2_u > copy_len) {
                    @memset(dst[@intCast(copy_len)..@intCast(a2_u)], 0);
                }
                break :blk @intCast(a4_u);
            }

            if (dontunmap) {
                if (a1_u > std.math.maxInt(usize)) break :blk -LINUX_ENOMEM;
                if (a1_u > 0 and dynMemPtr(a0_u, @intCast(a1_u)) == null) break :blk -LINUX_EFAULT;
                const ptr = ensureLinearAlloc(a2_u) orelse break :blk -LINUX_ENOMEM;
                if (a1_u > 0) {
                    const src = dynMemPtr(a0_u, @intCast(a1_u)) orelse break :blk -LINUX_EFAULT;
                    const dst = dynMemPtr(ptr, @intCast(a1_u)) orelse break :blk -LINUX_ENOMEM;
                    @memcpy(dst[0..@intCast(a1_u)], src[0..@intCast(a1_u)]);
                }
                break :blk @intCast(ptr);
            }

            if (a2_u <= a1_u) break :blk @intCast(a0_u);

            // Attempt in-place growth when old mapping sits at the bump-allocator frontier.
            if (a0_u != 0 and a1_u > 0 and a1_u <= std.math.maxInt(usize) and g_dyn.mmap_cur != 0 and dynMemPtr(a0_u, @intCast(a1_u)) != null) {
                const old_aligned = (std.math.add(u64, a1_u, 65535) catch break :blk -LINUX_ENOMEM) & ~@as(u64, 65535);
                const new_aligned = (std.math.add(u64, a2_u, 65535) catch break :blk -LINUX_ENOMEM) & ~@as(u64, 65535);
                if (std.math.add(u64, a0_u, old_aligned)) |old_end| {
                    if (old_end == g_dyn.mmap_cur) {
                        const extra = new_aligned - old_aligned;
                        if (extra > 0 and ensureLinearAlloc(extra) == null) break :blk -LINUX_ENOMEM;
                        const tail_end = @min(a2_u, old_aligned);
                        if (tail_end > a1_u) {
                            if (dynMemPtr(a0_u + a1_u, @intCast(tail_end - a1_u))) |tail| {
                                @memset(tail[0..@intCast(tail_end - a1_u)], 0);
                            }
                        }
                        break :blk @intCast(a0_u);
                    }
                } else |_| {}
            }

            if (!maymove) break :blk -LINUX_ENOMEM;
            if (a1_u > std.math.maxInt(usize)) break :blk -LINUX_ENOMEM;
            if (a1_u > 0 and dynMemPtr(a0_u, @intCast(a1_u)) == null) break :blk -LINUX_EFAULT;
            const ptr = ensureLinearAlloc(a2_u) orelse break :blk -LINUX_ENOMEM;
            if (a1_u > 0) {
                const src = dynMemPtr(a0_u, @intCast(a1_u)) orelse break :blk -LINUX_EFAULT;
                const dst = dynMemPtr(ptr, @intCast(a1_u)) orelse break :blk -LINUX_ENOMEM;
                @memcpy(dst[0..@intCast(a1_u)], src[0..@intCast(a1_u)]);
            }
            break :blk @intCast(ptr);
        },
        NR_MUNMAP, NR_MPROTECT, NR_MADVISE, NR_SET_ROBUST_LIST, NR_SIGALTSTACK, NR_RT_SIGACTION, NR_RT_SIGPROCMASK, NR_MEMBARRIER => 0,
        NR_PRCTL => 0,
        NR_RSEQ, NR_CLONE => -LINUX_ENOSYS,
        NR_SCHED_GETAFFINITY => blk: {
            if (a1_u < 8) break :blk -LINUX_EINVAL;
            const dst = dynMemPtr(a2_u, 8) orelse break :blk -LINUX_EFAULT;
            @memset(dst[0..8], 0);
            dst[0] = 1; // 1 vCPU online
            break :blk 8;
        },
        NR_PRLIMIT64 => blk: {
            // a0=pid, a1=resource, a2=new_limit, a3=old_limit
            if (a3_u != 0) {
                const dst = dynMemPtr(a3_u, 16) orelse break :blk -LINUX_EFAULT;
                const lim: u64 = switch (a1) {
                    3 => 4 * 1024 * 1024, // RLIMIT_STACK = 4 MiB
                    7 => 1024, // RLIMIT_NOFILE = 1024
                    else => ~@as(u64, 0), // RLIM_INFINITY
                };
                std.mem.writeInt(u64, dst[0..8], lim, .little);
                std.mem.writeInt(u64, dst[8..16], lim, .little);
            }
            break :blk 0;
        },
        NR_FUTEX => blk: {
            const cmd = a1_u & 0x7f;
            if (cmd == 0 or cmd == 9) { // FUTEX_WAIT / FUTEX_WAIT_BITSET (single-threaded)
                const cur = dynMemReadU32(a0_u) orelse break :blk -LINUX_EFAULT;
                if (cur != @as(u32, @truncate(a2_u))) break :blk -LINUX_EAGAIN;
                break :blk 0;
            }
            if (cmd == 1 or cmd == 10) break :blk 0; // FUTEX_WAKE / FUTEX_WAKE_BITSET
            break :blk 0;
        },
        NR_TKILL, NR_TGKILL => blk: {
            const sig = if (nr == NR_TGKILL) a2 else a1;
            if (sig == 6 or sig == 9 or sig == 11 or sig == 15) {
                dyn_glue_exit_longjmp(@intCast((128 + sig) & 0xff));
            }
            break :blk 0;
        },
        NR_SET_TID_ADDRESS => rpcSyscall(NR_GETPID, 0, 0, 0, 0, 0, 0),
        NR_READ => doReadChunked(false, a0, a1_u, a2_u, 0),
        NR_PREAD64 => doReadChunked(true, a0, a1_u, a2_u, a3),
        NR_WRITE => doWriteChunked(false, a0, a1_u, a2_u, 0),
        NR_PWRITE64 => doWriteChunked(true, a0, a1_u, a2_u, a3),
        NR_READV => blk: {
            var total: i64 = 0;
            const cnt: usize = @intCast(@min(@max(a2, 0), 1024));
            for (0..cnt) |i| {
                const iov_base = dynMemReadU64(a1_u + @as(u64, i) * 16) orelse break :blk -LINUX_EFAULT;
                const iov_len = dynMemReadU64(a1_u + @as(u64, i) * 16 + 8) orelse break :blk -LINUX_EFAULT;
                if (iov_len == 0) continue;
                const r = doReadChunked(false, a0, iov_base, iov_len, 0);
                if (r < 0) break :blk if (total > 0) total else r;
                total += r;
                if (@as(u64, @intCast(r)) < iov_len) break;
            }
            break :blk total;
        },
        NR_WRITEV => blk: {
            var total: i64 = 0;
            const cnt: usize = @intCast(@min(@max(a2, 0), 1024));
            for (0..cnt) |i| {
                const iov_base = dynMemReadU64(a1_u + @as(u64, i) * 16) orelse break :blk -LINUX_EFAULT;
                const iov_len = dynMemReadU64(a1_u + @as(u64, i) * 16 + 8) orelse break :blk -LINUX_EFAULT;
                if (iov_len == 0) continue;
                const r = doWriteChunked(false, a0, iov_base, iov_len, 0);
                if (r < 0) break :blk if (total > 0) total else r;
                total += r;
                if (@as(u64, @intCast(r)) < iov_len) break;
            }
            break :blk total;
        },
        NR_OPENAT => blk: {
            _ = copyGuestCStrToBounce(a1_u, 0, 4096) orelse break :blk -LINUX_EFAULT;
            break :blk rpcSyscall(NR_OPENAT, a0, guestBounceAddr(0), a2, a3, 0, 0);
        },
        NR_MKDIRAT, NR_UNLINKAT, NR_FACCESSAT, NR_FACCESSAT2, NR_FCHMODAT => blk: {
            _ = copyGuestCStrToBounce(a1_u, 0, 4096) orelse break :blk -LINUX_EFAULT;
            break :blk rpcSyscall(nr, a0, guestBounceAddr(0), a2, a3, 0, 0);
        },
        NR_CHDIR, NR_TRUNCATE => blk: {
            _ = copyGuestCStrToBounce(a0_u, 0, 4096) orelse break :blk -LINUX_EFAULT;
            break :blk rpcSyscall(nr, guestBounceAddr(0), a1, 0, 0, 0, 0);
        },
        NR_RENAMEAT, NR_RENAMEAT2, NR_LINKAT => blk: {
            _ = copyGuestCStrToBounce(a1_u, 0, 4096) orelse break :blk -LINUX_EFAULT;
            _ = copyGuestCStrToBounce(a3_u, 4096, 4096) orelse break :blk -LINUX_EFAULT;
            break :blk rpcSyscall(nr, a0, guestBounceAddr(0), a2, guestBounceAddr(4096), a4, 0);
        },
        NR_SYMLINKAT => blk: {
            _ = copyGuestCStrToBounce(a0_u, 0, 4096) orelse break :blk -LINUX_EFAULT;
            _ = copyGuestCStrToBounce(a2_u, 4096, 4096) orelse break :blk -LINUX_EFAULT;
            break :blk rpcSyscall(nr, guestBounceAddr(0), a1, guestBounceAddr(4096), 0, 0, 0);
        },
        NR_GETCWD => blk: {
            const b = bounceSlice();
            const cap: usize = @intCast(@min(a1_u, @as(u64, @min(b.len, 4096))));
            if (cap == 0) break :blk -LINUX_EINVAL;
            const dst = dynMemPtr(a0_u, cap) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_GETCWD, guestBounceAddr(0), @intCast(cap), 0, 0, 0, 0);
            if (r > 0) {
                const n: usize = @min(@as(usize, @intCast(r)), cap);
                @memcpy(dst[0..n], b[0..n]);
            }
            break :blk r;
        },
        NR_READLINKAT => blk: {
            const b = bounceSlice();
            _ = copyGuestCStrToBounce(a1_u, 0, 4096) orelse break :blk -LINUX_EFAULT;
            const cap: usize = @intCast(@min(a3_u, @as(u64, b.len -| 4096)));
            const dst = dynMemPtr(a2_u, cap) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_READLINKAT, a0, guestBounceAddr(0), guestBounceAddr(4096), @intCast(cap), 0, 0);
            if (r > 0) {
                const n: usize = @min(@as(usize, @intCast(r)), cap);
                @memcpy(dst[0..n], b[4096 .. 4096 + n]);
            }
            break :blk r;
        },
        NR_FSTAT => blk: {
            const dst = dynMemPtr(a1_u, 128) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_FSTAT, a0, guestBounceAddr(0), 0, 0, 0, 0);
            if (r == 0) @memcpy(dst[0..128], bounceSlice()[0..128]);
            break :blk r;
        },
        NR_NEWFSTATAT => blk: {
            _ = copyGuestCStrToBounce(a1_u, 0, 4096) orelse break :blk -LINUX_EFAULT;
            const dst = dynMemPtr(a2_u, 128) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_NEWFSTATAT, a0, guestBounceAddr(0), guestBounceAddr(4096), a3, 0, 0);
            if (r == 0) @memcpy(dst[0..128], bounceSlice()[4096 .. 4096 + 128]);
            break :blk r;
        },
        NR_STATX => blk: {
            _ = copyGuestCStrToBounce(a1_u, 0, 4096) orelse break :blk -LINUX_EFAULT;
            const dst = dynMemPtr(a4_u, 256) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_STATX, a0, guestBounceAddr(0), a2, a3, guestBounceAddr(4096), 0);
            if (r == 0) @memcpy(dst[0..256], bounceSlice()[4096 .. 4096 + 256]);
            break :blk r;
        },
        NR_GETDENTS64 => blk: {
            const b = bounceSlice();
            const cap: usize = @intCast(@min(a2_u, @as(u64, b.len)));
            const dst = dynMemPtr(a1_u, cap) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_GETDENTS64, a0, guestBounceAddr(0), @intCast(cap), 0, 0, 0);
            if (r > 0) {
                const n: usize = @min(@as(usize, @intCast(r)), cap);
                @memcpy(dst[0..n], b[0..n]);
            }
            break :blk r;
        },
        NR_PIPE2 => blk: {
            const dst = dynMemPtr(a0_u, 8) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_PIPE2, guestBounceAddr(0), a1, 0, 0, 0, 0);
            if (r == 0) @memcpy(dst[0..8], bounceSlice()[0..8]);
            break :blk r;
        },
        NR_CLOCK_GETTIME, NR_CLOCK_GETRES => blk: {
            const dst = dynMemPtr(a1_u, 16) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(nr, a0, guestBounceAddr(0), 0, 0, 0, 0);
            if (r == 0) @memcpy(dst[0..16], bounceSlice()[0..16]);
            break :blk r;
        },
        NR_NANOSLEEP => blk: {
            const src = dynMemPtr(a0_u, 16) orelse break :blk -LINUX_EFAULT;
            const b = bounceSlice();
            @memcpy(b[0..16], src[0..16]);
            const rem_arg: i64 = if (a1_u != 0) guestBounceAddr(16) else 0;
            const r = rpcSyscall(NR_NANOSLEEP, guestBounceAddr(0), rem_arg, 0, 0, 0, 0);
            if (a1_u != 0) {
                if (dynMemPtr(a1_u, 16)) |rdst| @memcpy(rdst[0..16], b[16..32]);
            }
            break :blk r;
        },
        NR_GETRANDOM => blk: {
            const b = bounceSlice();
            const cap: usize = @intCast(@min(a1_u, @as(u64, b.len)));
            const dst = dynMemPtr(a0_u, cap) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_GETRANDOM, guestBounceAddr(0), @intCast(cap), a2, 0, 0, 0);
            if (r > 0) {
                const n: usize = @min(@as(usize, @intCast(r)), cap);
                @memcpy(dst[0..n], b[0..n]);
            }
            break :blk r;
        },
        NR_UNAME => blk: {
            const dst = dynMemPtr(a0_u, 390) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_UNAME, guestBounceAddr(0), 0, 0, 0, 0, 0);
            if (r == 0) @memcpy(dst[0..390], bounceSlice()[0..390]);
            break :blk r;
        },
        NR_SYSINFO => blk: {
            const dst = dynMemPtr(a0_u, 112) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_SYSINFO, guestBounceAddr(0), 0, 0, 0, 0, 0);
            if (r == 0) @memcpy(dst[0..112], bounceSlice()[0..112]);
            break :blk r;
        },
        NR_IOCTL => blk: {
            const req: u64 = a1_u & 0xffffffff;
            if (req == 0x5413) { // TIOCGWINSZ
                const dst = dynMemPtr(a2_u, 8) orelse break :blk -LINUX_EFAULT;
                const r = rpcSyscall(NR_IOCTL, a0, a1, guestBounceAddr(0), 0, 0, 0);
                if (r == 0) @memcpy(dst[0..8], bounceSlice()[0..8]);
                break :blk r;
            }
            if (req == 0x5401) { // TCGETS
                const dst = dynMemPtr(a2_u, 60) orelse break :blk -LINUX_EFAULT;
                const r = rpcSyscall(NR_IOCTL, a0, a1, guestBounceAddr(0), 0, 0, 0);
                if (r == 0) @memcpy(dst[0..60], bounceSlice()[0..60]);
                break :blk r;
            }
            break :blk -LINUX_EINVAL;
        },
        NR_PPOLL => blk: {
            const nfds: usize = @intCast(@min(a1_u, 64));
            const b = bounceSlice();
            const fds_bytes = nfds * 8;
            if (nfds > 0) {
                const src = dynMemPtr(a0_u, fds_bytes) orelse break :blk -LINUX_EFAULT;
                @memcpy(b[0..fds_bytes], src[0..fds_bytes]);
            }
            var tmo_arg: i64 = 0;
            if (a2_u != 0) {
                const ts_src = dynMemPtr(a2_u, 16) orelse break :blk -LINUX_EFAULT;
                @memcpy(b[1024..1040], ts_src[0..16]);
                tmo_arg = guestBounceAddr(1024);
            }
            const r = rpcSyscall(NR_PPOLL, if (nfds > 0) guestBounceAddr(0) else 0, @intCast(nfds), tmo_arg, 0, 0, 0);
            if (r >= 0 and nfds > 0) {
                if (dynMemPtr(a0_u, fds_bytes)) |dst| @memcpy(dst[0..fds_bytes], b[0..fds_bytes]);
            }
            break :blk r;
        },
        NR_CONNECT, NR_BIND => blk: {
            const alen: usize = @intCast(@min(a2_u, 128));
            const src = dynMemPtr(a1_u, alen) orelse break :blk -LINUX_EFAULT;
            @memcpy(bounceSlice()[0..alen], src[0..alen]);
            break :blk rpcSyscall(nr, a0, guestBounceAddr(0), @intCast(alen), 0, 0, 0);
        },
        NR_SENDTO => blk: {
            const b = bounceSlice();
            const take: usize = @intCast(@min(a2_u, @as(u64, b.len -| 256)));
            const src = dynMemPtr(a1_u, take) orelse break :blk -LINUX_EFAULT;
            @memcpy(b[256 .. 256 + take], src[0..take]);
            var addr_arg: i64 = 0;
            var alen: usize = 0;
            if (a4_u != 0 and a5_u > 0) {
                alen = @intCast(@min(a5_u, 128));
                const asrc = dynMemPtr(a4_u, alen) orelse break :blk -LINUX_EFAULT;
                @memcpy(b[0..alen], asrc[0..alen]);
                addr_arg = guestBounceAddr(0);
            }
            break :blk rpcSyscall(NR_SENDTO, a0, guestBounceAddr(256), @intCast(take), a3, addr_arg, @intCast(alen));
        },
        NR_RECVFROM => blk: {
            const b = bounceSlice();
            const take: usize = @intCast(@min(a2_u, @as(u64, b.len -| 256)));
            const dst = dynMemPtr(a1_u, take) orelse break :blk -LINUX_EFAULT;
            const r = rpcSyscall(NR_RECVFROM, a0, guestBounceAddr(256), @intCast(take), a3, 0, 0);
            if (r > 0) {
                const n: usize = @min(@as(usize, @intCast(r)), take);
                @memcpy(dst[0..n], b[256 .. 256 + n]);
            }
            break :blk r;
        },
        NR_CLOSE, NR_LSEEK, NR_FTRUNCATE, NR_FSYNC, NR_FDATASYNC, NR_DUP, NR_DUP3, NR_FCNTL, NR_GETPID, NR_GETPPID, NR_GETUID, NR_GETEUID, NR_GETGID, NR_GETEGID, NR_GETTID, NR_UMASK, NR_FCHMOD, NR_FCHOWN, NR_SYNC, NR_SCHED_YIELD, NR_SOCKET, NR_LISTEN, NR_SHUTDOWN, NR_FCHDIR, NR_KILL => rpcSyscall(nr, a0, a1, a2, a3, a4, a5),
        else => -LINUX_ENOSYS,
    };
    return @bitCast(rc);
}

// ---- Optional wasm32-wasip1 (`wasi_snapshot_preview1.*`) imports ----

fn linuxErrToWasi(rc: i64) u32 {
    if (rc >= 0) return WASI_ESUCCESS;
    return switch (-rc) {
        LINUX_EPERM => WASI_EPERM,
        LINUX_ENOENT => WASI_ENOENT,
        LINUX_EIO => WASI_EIO,
        LINUX_EBADF => WASI_EBADF,
        LINUX_EACCES => WASI_EACCES,
        LINUX_EEXIST => WASI_EEXIST,
        LINUX_ENOTDIR => WASI_ENOTDIR,
        LINUX_EISDIR => WASI_EISDIR,
        LINUX_EINVAL => WASI_EINVAL,
        LINUX_ENOSYS => WASI_ENOSYS,
        11 => WASI_EAGAIN,
        else => WASI_EIO,
    };
}

export fn w2c_wasi__snapshot__preview1_args_sizes_get(_: *W2cDynWasi, argc_out: u32, buf_size_out: u32) callconv(.c) u32 {
    const hdr = g_dyn.shm_hdr;
    if (!dynMemWriteU32(argc_out, hdr.argc) or !dynMemWriteU32(buf_size_out, hdr.argv_len)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_args_get(_: *W2cDynWasi, argv_ptr: u32, buf_ptr: u32) callconv(.c) u32 {
    const hdr = g_dyn.shm_hdr;
    const src = g_dyn.shm_base[hdr.argv_off .. hdr.argv_off + hdr.argv_len];
    if (src.len > 0) {
        const dst = dynMemPtr(buf_ptr, src.len) orelse return WASI_EINVAL;
        @memcpy(dst[0..src.len], src);
    }
    var off: usize = 0;
    for (0..hdr.argc) |i| {
        if (!dynMemWriteU32(argv_ptr + @as(u32, @intCast(i * 4)), buf_ptr + @as(u32, @intCast(off)))) return WASI_EINVAL;
        while (off < src.len and src[off] != 0) : (off += 1) {}
        if (off < src.len) off += 1;
    }
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_environ_sizes_get(_: *W2cDynWasi, envc_out: u32, buf_size_out: u32) callconv(.c) u32 {
    const hdr = g_dyn.shm_hdr;
    if (!dynMemWriteU32(envc_out, hdr.envc) or !dynMemWriteU32(buf_size_out, hdr.envp_len)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_environ_get(_: *W2cDynWasi, envp_ptr: u32, buf_ptr: u32) callconv(.c) u32 {
    const hdr = g_dyn.shm_hdr;
    const src = g_dyn.shm_base[hdr.envp_off .. hdr.envp_off + hdr.envp_len];
    if (src.len > 0) {
        const dst = dynMemPtr(buf_ptr, src.len) orelse return WASI_EINVAL;
        @memcpy(dst[0..src.len], src);
    }
    var off: usize = 0;
    for (0..hdr.envc) |i| {
        if (!dynMemWriteU32(envp_ptr + @as(u32, @intCast(i * 4)), buf_ptr + @as(u32, @intCast(off)))) return WASI_EINVAL;
        while (off < src.len and src[off] != 0) : (off += 1) {}
        if (off < src.len) off += 1;
    }
    return WASI_ESUCCESS;
}

fn wasiResolveFd(wfd: u32) ?i32 {
    if (wfd >= WASI_MAX_FDS) return null;
    const lfd = g_dyn.wasi_fds[wfd];
    if (lfd == WASI_FD_CLOSED) return null;
    return lfd;
}

fn wasiAllocFd(linux_fd: i32, is_dir: bool) ?u32 {
    var i: usize = 4;
    while (i < WASI_MAX_FDS) : (i += 1) {
        if (g_dyn.wasi_fds[i] == WASI_FD_CLOSED) {
            g_dyn.wasi_fds[i] = linux_fd;
            g_dyn.wasi_is_dir[i] = is_dir;
            return @intCast(i);
        }
    }
    return null;
}

fn wasiFiletypeFromMode(mode: u32) u8 {
    return switch (mode & 0xf000) {
        0x2000 => 2, // CHARACTER_DEVICE
        0x4000 => 3, // DIRECTORY
        0x8000 => 4, // REGULAR_FILE
        0xa000 => 7, // SYMBOLIC_LINK
        0xc000 => 6, // SOCKET_STREAM
        else => 0, // UNKNOWN
    };
}

fn fillWasiFilestatFromLinux(dst: [*]u8, st: []const u8) void {
    @memset(dst[0..64], 0);
    const dev = std.mem.readInt(u64, st[0..8], .little);
    const ino = std.mem.readInt(u64, st[8..16], .little);
    const mode = std.mem.readInt(u32, st[16..20], .little);
    const nlink = std.mem.readInt(u32, st[20..24], .little);
    const size = std.mem.readInt(u64, st[48..56], .little);
    const atim_s = std.mem.readInt(i64, st[72..80], .little);
    const atim_ns = std.mem.readInt(i64, st[80..88], .little);
    const mtim_s = std.mem.readInt(i64, st[88..96], .little);
    const mtim_ns = std.mem.readInt(i64, st[96..104], .little);
    const ctim_s = std.mem.readInt(i64, st[104..112], .little);
    const ctim_ns = std.mem.readInt(i64, st[112..120], .little);

    std.mem.writeInt(u64, dst[0..8], dev, .little);
    std.mem.writeInt(u64, dst[8..16], ino, .little);
    dst[16] = wasiFiletypeFromMode(mode);
    std.mem.writeInt(u64, dst[24..32], @as(u64, if (nlink > 0) nlink else 1), .little);
    std.mem.writeInt(u64, dst[32..40], size, .little);
    std.mem.writeInt(u64, dst[40..48], @as(u64, @intCast(@max(atim_s, 0))) * 1_000_000_000 + @as(u64, @intCast(@max(atim_ns, 0))), .little);
    std.mem.writeInt(u64, dst[48..56], @as(u64, @intCast(@max(mtim_s, 0))) * 1_000_000_000 + @as(u64, @intCast(@max(mtim_ns, 0))), .little);
    std.mem.writeInt(u64, dst[56..64], @as(u64, @intCast(@max(ctim_s, 0))) * 1_000_000_000 + @as(u64, @intCast(@max(ctim_ns, 0))), .little);
}

export fn w2c_wasi__snapshot__preview1_fd_write(_: *W2cDynWasi, fd: u32, iovs_ptr: u32, iovs_len: u32, nwritten_ptr: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_EISDIR;
    var total: u32 = 0;
    for (0..iovs_len) |i| {
        const p = dynMemReadU32(iovs_ptr + @as(u64, i) * 8) orelse return WASI_EINVAL;
        const len = dynMemReadU32(iovs_ptr + @as(u64, i) * 8 + 4) orelse return WASI_EINVAL;
        if (len == 0) continue;
        const r = doWriteChunked(false, lfd, p, len, 0);
        if (r < 0) return linuxErrToWasi(r);
        total += @intCast(r);
        if (@as(u32, @intCast(r)) < len) break;
    }
    if (!dynMemWriteU32(nwritten_ptr, total)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_read(_: *W2cDynWasi, fd: u32, iovs_ptr: u32, iovs_len: u32, nread_ptr: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_EISDIR;
    var total: u32 = 0;
    for (0..iovs_len) |i| {
        const p = dynMemReadU32(iovs_ptr + @as(u64, i) * 8) orelse return WASI_EINVAL;
        const len = dynMemReadU32(iovs_ptr + @as(u64, i) * 8 + 4) orelse return WASI_EINVAL;
        if (len == 0) continue;
        const r = doReadChunked(false, lfd, p, len, 0);
        if (r < 0) return linuxErrToWasi(r);
        total += @intCast(r);
        if (@as(u32, @intCast(r)) < len) break;
    }
    if (!dynMemWriteU32(nread_ptr, total)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_pread(_: *W2cDynWasi, fd: u32, iovs_ptr: u32, iovs_len: u32, offset: u64, nread_ptr: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_EISDIR;
    var total: u32 = 0;
    var cur_off: i64 = @intCast(offset);
    for (0..iovs_len) |i| {
        const p = dynMemReadU32(iovs_ptr + @as(u64, i) * 8) orelse return WASI_EINVAL;
        const len = dynMemReadU32(iovs_ptr + @as(u64, i) * 8 + 4) orelse return WASI_EINVAL;
        if (len == 0) continue;
        const r = doReadChunked(true, lfd, p, len, cur_off);
        if (r < 0) return linuxErrToWasi(r);
        total += @intCast(r);
        cur_off += r;
        if (@as(u32, @intCast(r)) < len) break;
    }
    if (!dynMemWriteU32(nread_ptr, total)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_pwrite(_: *W2cDynWasi, fd: u32, iovs_ptr: u32, iovs_len: u32, offset: u64, nwritten_ptr: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_EISDIR;
    var total: u32 = 0;
    var cur_off: i64 = @intCast(offset);
    for (0..iovs_len) |i| {
        const p = dynMemReadU32(iovs_ptr + @as(u64, i) * 8) orelse return WASI_EINVAL;
        const len = dynMemReadU32(iovs_ptr + @as(u64, i) * 8 + 4) orelse return WASI_EINVAL;
        if (len == 0) continue;
        const r = doWriteChunked(true, lfd, p, len, cur_off);
        if (r < 0) return linuxErrToWasi(r);
        total += @intCast(r);
        cur_off += r;
        if (@as(u32, @intCast(r)) < len) break;
    }
    if (!dynMemWriteU32(nwritten_ptr, total)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_close(_: *W2cDynWasi, fd: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_ESUCCESS;
    g_dyn.wasi_fds[fd] = WASI_FD_CLOSED;
    g_dyn.wasi_is_dir[fd] = false;
    return linuxErrToWasi(rpcSyscall(NR_CLOSE, lfd, 0, 0, 0, 0, 0));
}

export fn w2c_wasi__snapshot__preview1_fd_renumber(_: *W2cDynWasi, from: u32, to: u32) callconv(.c) u32 {
    if (from >= WASI_MAX_FDS or to >= WASI_MAX_FDS) return WASI_EBADF;
    const from_lfd = wasiResolveFd(from) orelse return WASI_EBADF;
    if (from == to) return WASI_ESUCCESS;
    if (g_dyn.wasi_fds[to] >= 0) {
        _ = rpcSyscall(NR_CLOSE, g_dyn.wasi_fds[to], 0, 0, 0, 0, 0);
    }
    g_dyn.wasi_fds[to] = from_lfd;
    g_dyn.wasi_is_dir[to] = g_dyn.wasi_is_dir[from];
    g_dyn.wasi_fds[from] = WASI_FD_CLOSED;
    g_dyn.wasi_is_dir[from] = false;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_seek(_: *W2cDynWasi, fd: u32, offset: u64, whence: u32, newoffset_ptr: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_EBADF;
    const r = rpcSyscall(NR_LSEEK, lfd, @bitCast(offset), @intCast(whence), 0, 0, 0);
    if (r < 0) return linuxErrToWasi(r);
    if (!dynMemWriteU64(newoffset_ptr, @intCast(r))) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_tell(_: *W2cDynWasi, fd: u32, offset_ptr: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_EBADF;
    const r = rpcSyscall(NR_LSEEK, lfd, 0, 1, 0, 0, 0);
    if (r < 0) return linuxErrToWasi(r);
    if (!dynMemWriteU64(offset_ptr, @intCast(r))) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_sync(_: *W2cDynWasi, fd: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_ESUCCESS;
    return linuxErrToWasi(rpcSyscall(NR_FSYNC, lfd, 0, 0, 0, 0, 0));
}

export fn w2c_wasi__snapshot__preview1_fd_datasync(_: *W2cDynWasi, fd: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_ESUCCESS;
    return linuxErrToWasi(rpcSyscall(NR_FDATASYNC, lfd, 0, 0, 0, 0, 0));
}

export fn w2c_wasi__snapshot__preview1_fd_fdstat_get(_: *W2cDynWasi, fd: u32, buf_ptr: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    const dst = dynMemPtr(buf_ptr, 24) orelse return WASI_EINVAL;
    @memset(dst[0..24], 0);
    dst[0] = if (fd <= 2) 2 else if (lfd == WASI_FD_ROOT or g_dyn.wasi_is_dir[fd]) 3 else 4;
    std.mem.writeInt(u64, dst[8..16], 0xffffffff, .little);
    std.mem.writeInt(u64, dst[16..24], 0xffffffff, .little);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_fdstat_set_flags(_: *W2cDynWasi, fd: u32, _: u32) callconv(.c) u32 {
    _ = wasiResolveFd(fd) orelse return WASI_EBADF;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_fdstat_set_rights(_: *W2cDynWasi, fd: u32, _: u64, _: u64) callconv(.c) u32 {
    _ = wasiResolveFd(fd) orelse return WASI_EBADF;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_filestat_get(_: *W2cDynWasi, fd: u32, buf_ptr: u32) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    const dst = dynMemPtr(buf_ptr, 64) orelse return WASI_EINVAL;
    @memset(dst[0..64], 0);
    if (fd <= 2) {
        dst[16] = 2;
        return WASI_ESUCCESS;
    }
    if (lfd == WASI_FD_ROOT) {
        const b = bounceSlice();
        b[0] = '/';
        b[1] = 0;
        const r = rpcSyscall(NR_NEWFSTATAT, LINUX_AT_FDCWD, guestBounceAddr(0), guestBounceAddr(4096), 0, 0, 0);
        if (r < 0) {
            dst[16] = 3;
            return WASI_ESUCCESS;
        }
        fillWasiFilestatFromLinux(dst, b[4096 .. 4096 + 128]);
        return WASI_ESUCCESS;
    }
    const r = rpcSyscall(NR_FSTAT, lfd, guestBounceAddr(0), 0, 0, 0, 0);
    if (r < 0) return linuxErrToWasi(r);
    fillWasiFilestatFromLinux(dst, bounceSlice()[0..128]);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_filestat_set_size(_: *W2cDynWasi, fd: u32, size: u64) callconv(.c) u32 {
    const lfd = wasiResolveFd(fd) orelse return WASI_EBADF;
    if (lfd == WASI_FD_ROOT) return WASI_EISDIR;
    return linuxErrToWasi(rpcSyscall(NR_FTRUNCATE, lfd, @intCast(size), 0, 0, 0, 0));
}

export fn w2c_wasi__snapshot__preview1_fd_filestat_set_times(_: *W2cDynWasi, fd: u32, _: u64, _: u64, _: u32) callconv(.c) u32 {
    _ = wasiResolveFd(fd) orelse return WASI_EBADF;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_advise(_: *W2cDynWasi, fd: u32, _: u64, _: u64, _: u32) callconv(.c) u32 {
    _ = wasiResolveFd(fd) orelse return WASI_EBADF;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_allocate(_: *W2cDynWasi, fd: u32, _: u64, _: u64) callconv(.c) u32 {
    _ = wasiResolveFd(fd) orelse return WASI_EBADF;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_prestat_get(_: *W2cDynWasi, fd: u32, buf_ptr: u32) callconv(.c) u32 {
    if (fd != 3) return WASI_EBADF;
    if (!dynMemWriteU32(buf_ptr, 0) or !dynMemWriteU32(buf_ptr + 4, 1)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_fd_prestat_dir_name(_: *W2cDynWasi, fd: u32, path_ptr: u32, path_len: u32) callconv(.c) u32 {
    if (fd != 3) return WASI_EBADF;
    if (path_len >= 1) {
        const p = dynMemPtr(path_ptr, 1) orelse return WASI_EINVAL;
        p[0] = '/';
    }
    return WASI_ESUCCESS;
}

fn resolveWasiDirPath(dirfd: u32, path_ptr: u32, path_len: u32, bounce_pos: usize) ?i64 {
    const lfd = wasiResolveFd(dirfd) orelse return null;
    const b = bounceSlice();
    if (path_len > 4093 or bounce_pos + path_len + 3 > b.len) return null;
    if (lfd == WASI_FD_ROOT) {
        if (path_len == 0) {
            b[bounce_pos] = '/';
            b[bounce_pos + 1] = 0;
            return LINUX_AT_FDCWD;
        }
        const src = dynMemPtr(path_ptr, path_len) orelse return null;
        if (path_len == 1 and src[0] == '.') {
            b[bounce_pos] = '/';
            b[bounce_pos + 1] = 0;
            return LINUX_AT_FDCWD;
        }
        var off = bounce_pos;
        if (src[0] != '/') {
            b[off] = '/';
            off += 1;
        }
        @memcpy(b[off .. off + path_len], src[0..path_len]);
        off += path_len;
        b[off] = 0;
        return LINUX_AT_FDCWD;
    } else {
        if (path_len == 0) {
            b[bounce_pos] = '.';
            b[bounce_pos + 1] = 0;
            return lfd;
        }
        const src = dynMemPtr(path_ptr, path_len) orelse return null;
        @memcpy(b[bounce_pos .. bounce_pos + path_len], src[0..path_len]);
        b[bounce_pos + path_len] = 0;
        return lfd;
    }
}

export fn w2c_wasi__snapshot__preview1_path_open(
    _: *W2cDynWasi,
    dirfd: u32,
    _: u32,
    path_ptr: u32,
    path_len: u32,
    oflags: u32,
    fs_rights_base: u64,
    _: u64,
    fdflags: u32,
    opened_fd_ptr: u32,
) callconv(.c) u32 {
    const linux_dirfd = resolveWasiDirPath(dirfd, path_ptr, path_len, 0) orelse return WASI_EBADF;
    const want_dir = (oflags & 2) != 0;
    const want_write = !want_dir and ((fs_rights_base & (1 << 6)) != 0 or (oflags & (1 | 8)) != 0);
    const want_read = (fs_rights_base & (1 << 1)) != 0;
    var lflags: i64 = if (want_write and want_read)
        LINUX_O_RDWR
    else if (want_write)
        LINUX_O_WRONLY
    else
        LINUX_O_RDONLY;
    if ((oflags & 1) != 0) lflags |= LINUX_O_CREAT;
    if (want_dir) lflags |= LINUX_O_DIRECTORY;
    if ((oflags & 4) != 0) lflags |= LINUX_O_EXCL;
    if ((oflags & 8) != 0) lflags |= LINUX_O_TRUNC;
    if ((fdflags & 1) != 0) lflags |= LINUX_O_APPEND;

    var r = rpcSyscall(NR_OPENAT, linux_dirfd, guestBounceAddr(0), lflags, 0o644, 0, 0);
    // WASI callers (e.g. Go/Rust) may pass read+write rights when opening a directory without O_DIRECTORY.
    if (r == -LINUX_EISDIR and !want_dir) {
        r = rpcSyscall(NR_OPENAT, linux_dirfd, guestBounceAddr(0), LINUX_O_RDONLY | LINUX_O_DIRECTORY, 0, 0, 0);
    }
    if (r < 0) return linuxErrToWasi(r);

    // Check whether opened fd is a directory via fstat.
    var is_dir = want_dir;
    if (!is_dir) {
        if (rpcSyscall(NR_FSTAT, r, guestBounceAddr(4096), 0, 0, 0, 0) == 0) {
            const mode = std.mem.readInt(u32, bounceSlice()[4096 + 16 .. 4096 + 20], .little);
            is_dir = (mode & 0xf000) == 0x4000;
        }
    }
    const wfd = wasiAllocFd(@intCast(r), is_dir) orelse {
        _ = rpcSyscall(NR_CLOSE, r, 0, 0, 0, 0, 0);
        return WASI_EIO;
    };
    if (!dynMemWriteU32(opened_fd_ptr, wfd)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_path_filestat_get(_: *W2cDynWasi, dirfd: u32, flags: u32, path_ptr: u32, path_len: u32, buf_ptr: u32) callconv(.c) u32 {
    const linux_dirfd = resolveWasiDirPath(dirfd, path_ptr, path_len, 0) orelse return WASI_EBADF;
    const dst = dynMemPtr(buf_ptr, 64) orelse return WASI_EINVAL;
    const at_flags: i64 = if ((flags & 1) == 0) 0x100 else 0; // AT_SYMLINK_NOFOLLOW when LOOKUP_SYMLINK_FOLLOW unset
    const r = rpcSyscall(NR_NEWFSTATAT, linux_dirfd, guestBounceAddr(0), guestBounceAddr(4096), at_flags, 0, 0);
    if (r < 0) return linuxErrToWasi(r);
    fillWasiFilestatFromLinux(dst, bounceSlice()[4096 .. 4096 + 128]);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_path_create_directory(_: *W2cDynWasi, dirfd: u32, path_ptr: u32, path_len: u32) callconv(.c) u32 {
    const linux_dirfd = resolveWasiDirPath(dirfd, path_ptr, path_len, 0) orelse return WASI_EBADF;
    return linuxErrToWasi(rpcSyscall(NR_MKDIRAT, linux_dirfd, guestBounceAddr(0), 0o755, 0, 0, 0));
}

export fn w2c_wasi__snapshot__preview1_path_remove_directory(_: *W2cDynWasi, dirfd: u32, path_ptr: u32, path_len: u32) callconv(.c) u32 {
    const linux_dirfd = resolveWasiDirPath(dirfd, path_ptr, path_len, 0) orelse return WASI_EBADF;
    return linuxErrToWasi(rpcSyscall(NR_UNLINKAT, linux_dirfd, guestBounceAddr(0), 0x200, 0, 0, 0));
}

export fn w2c_wasi__snapshot__preview1_path_unlink_file(_: *W2cDynWasi, dirfd: u32, path_ptr: u32, path_len: u32) callconv(.c) u32 {
    const linux_dirfd = resolveWasiDirPath(dirfd, path_ptr, path_len, 0) orelse return WASI_EBADF;
    return linuxErrToWasi(rpcSyscall(NR_UNLINKAT, linux_dirfd, guestBounceAddr(0), 0, 0, 0, 0));
}

export fn w2c_wasi__snapshot__preview1_path_rename(_: *W2cDynWasi, old_fd: u32, old_p: u32, old_l: u32, new_fd: u32, new_p: u32, new_l: u32) callconv(.c) u32 {
    const old_lfd = resolveWasiDirPath(old_fd, old_p, old_l, 0) orelse return WASI_EBADF;
    const new_lfd = resolveWasiDirPath(new_fd, new_p, new_l, 4096) orelse return WASI_EBADF;
    return linuxErrToWasi(rpcSyscall(NR_RENAMEAT, old_lfd, guestBounceAddr(0), new_lfd, guestBounceAddr(4096), 0, 0));
}

export fn w2c_wasi__snapshot__preview1_path_filestat_set_times(_: *W2cDynWasi, dirfd: u32, _: u32, _: u32, _: u32, _: u64, _: u64, _: u32) callconv(.c) u32 {
    _ = wasiResolveFd(dirfd) orelse return WASI_EBADF;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_path_link(_: *W2cDynWasi, old_fd: u32, _: u32, old_p: u32, old_l: u32, new_fd: u32, new_p: u32, new_l: u32) callconv(.c) u32 {
    const old_lfd = resolveWasiDirPath(old_fd, old_p, old_l, 0) orelse return WASI_EBADF;
    const new_lfd = resolveWasiDirPath(new_fd, new_p, new_l, 4096) orelse return WASI_EBADF;
    return linuxErrToWasi(rpcSyscall(NR_LINKAT, old_lfd, guestBounceAddr(0), new_lfd, guestBounceAddr(4096), 0, 0));
}

export fn w2c_wasi__snapshot__preview1_path_readlink(_: *W2cDynWasi, dirfd: u32, path_ptr: u32, path_len: u32, buf_ptr: u32, buf_len: u32, bufused_ptr: u32) callconv(.c) u32 {
    const linux_dirfd = resolveWasiDirPath(dirfd, path_ptr, path_len, 0) orelse return WASI_EBADF;
    const b = bounceSlice();
    const take: usize = @min(@as(usize, buf_len), b.len -| 4096);
    const dst = dynMemPtr(buf_ptr, take) orelse return WASI_EINVAL;
    const r = rpcSyscall(NR_READLINKAT, linux_dirfd, guestBounceAddr(0), guestBounceAddr(4096), @intCast(take), 0, 0);
    if (r < 0) return linuxErrToWasi(r);
    const n: usize = @min(@as(usize, @intCast(r)), take);
    if (n > 0) @memcpy(dst[0..n], b[4096 .. 4096 + n]);
    if (!dynMemWriteU32(bufused_ptr, @intCast(n))) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_path_symlink(_: *W2cDynWasi, old_p: u32, old_l: u32, dirfd: u32, new_p: u32, new_l: u32) callconv(.c) u32 {
    const b = bounceSlice();
    if (old_l == 0 or old_l > 4094) return WASI_EINVAL;
    const old_src = dynMemPtr(old_p, old_l) orelse return WASI_EINVAL;
    @memcpy(b[0..old_l], old_src[0..old_l]);
    b[old_l] = 0;
    const new_lfd = resolveWasiDirPath(dirfd, new_p, new_l, 4096) orelse return WASI_EBADF;
    return linuxErrToWasi(rpcSyscall(NR_SYMLINKAT, guestBounceAddr(0), new_lfd, guestBounceAddr(4096), 0, 0, 0));
}

export fn w2c_wasi__snapshot__preview1_fd_readdir(_: *W2cDynWasi, fd: u32, buf_ptr: u32, buf_len: u32, cookie: u64, bufused_ptr: u32) callconv(.c) u32 {
    const lfd_raw = wasiResolveFd(fd) orelse return WASI_EBADF;
    var temp_root_fd: i64 = -1;
    const lfd: i64 = if (lfd_raw == WASI_FD_ROOT) blk: {
        const b = bounceSlice();
        b[0] = '/';
        b[1] = 0;
        const r = rpcSyscall(NR_OPENAT, LINUX_AT_FDCWD, guestBounceAddr(0), LINUX_O_RDONLY | LINUX_O_DIRECTORY, 0, 0, 0);
        if (r < 0) return linuxErrToWasi(r);
        temp_root_fd = r;
        break :blk r;
    } else lfd_raw;
    defer if (temp_root_fd >= 0) {
        _ = rpcSyscall(NR_CLOSE, temp_root_fd, 0, 0, 0, 0, 0);
    };

    if (cookie == 0) {
        _ = rpcSyscall(NR_LSEEK, lfd, 0, 0, 0, 0, 0);
    }

    const out = dynMemPtr(buf_ptr, buf_len) orelse return WASI_EINVAL;
    const b = bounceSlice();
    const read_cap: usize = @min(b.len, 32768);
    var out_pos: usize = 0;
    var entry_idx: u64 = 0;

    // Rewind and skip up to `cookie` entries so repeated fd_readdir calls resume accurately.
    if (cookie > 0) {
        _ = rpcSyscall(NR_LSEEK, lfd, 0, 0, 0, 0, 0);
    }

    while (out_pos < buf_len) {
        const nread = rpcSyscall(NR_GETDENTS64, lfd, guestBounceAddr(0), @intCast(read_cap), 0, 0, 0);
        if (nread < 0) return linuxErrToWasi(nread);
        if (nread == 0) break;
        const total: usize = @intCast(nread);
        var pos: usize = 0;
        while (pos + 19 <= total) {
            const d_ino = std.mem.readInt(u64, b[pos..][0..8], .little);
            const d_reclen = std.mem.readInt(u16, b[pos + 16 ..][0..2], .little);
            const d_type = b[pos + 18];
            if (d_reclen < 19 or pos + d_reclen > total) break;
            const name_start = pos + 19;
            const name_max = pos + d_reclen;
            var name_end = name_start;
            while (name_end < name_max and b[name_end] != 0) : (name_end += 1) {}
            const name = b[name_start..name_end];
            pos += d_reclen;

            entry_idx += 1;
            if (entry_idx <= cookie) continue;

            const wtype: u8 = switch (d_type) {
                4 => 3, // DT_DIR -> DIRECTORY
                8 => 4, // DT_REG -> REGULAR_FILE
                10 => 7, // DT_LNK -> SYMBOLIC_LINK
                2 => 2, // DT_CHR -> CHARACTER_DEVICE
                12 => 6, // DT_SOCK -> SOCKET_STREAM
                else => 0,
            };
            var rec: [24]u8 = @splat(0);
            std.mem.writeInt(u64, rec[0..8], entry_idx, .little); // d_next cookie
            std.mem.writeInt(u64, rec[8..16], d_ino, .little);
            std.mem.writeInt(u32, rec[16..20], @intCast(name.len), .little);
            rec[20] = wtype;

            const hdr_take = @min(24, buf_len - out_pos);
            @memcpy(out[out_pos .. out_pos + hdr_take], rec[0..hdr_take]);
            out_pos += hdr_take;
            if (out_pos >= buf_len) break;

            const name_take = @min(name.len, buf_len - out_pos);
            @memcpy(out[out_pos .. out_pos + name_take], name[0..name_take]);
            out_pos += name_take;
            if (out_pos >= buf_len) break;
        }
    }

    if (!dynMemWriteU32(bufused_ptr, @intCast(out_pos))) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_clock_res_get(_: *W2cDynWasi, _: u32, out_ptr: u32) callconv(.c) u32 {
    if (!dynMemWriteU64(out_ptr, 1)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_clock_time_get(_: *W2cDynWasi, id: u32, _: u64, out_ptr: u32) callconv(.c) u32 {
    const clk_id: i64 = if (id == 0) 0 else 1; // CLOCK_REALTIME : CLOCK_MONOTONIC
    const r = rpcSyscall(NR_CLOCK_GETTIME, clk_id, guestBounceAddr(0), 0, 0, 0, 0);
    if (r < 0) return linuxErrToWasi(r);
    const b = bounceSlice();
    const sec = std.mem.readInt(i64, b[0..8], .little);
    const nsec = std.mem.readInt(i64, b[8..16], .little);
    const ns: u64 = @as(u64, @intCast(@max(sec, 0))) * 1_000_000_000 + @as(u64, @intCast(@max(nsec, 0)));
    if (!dynMemWriteU64(out_ptr, ns)) return WASI_EINVAL;
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_random_get(_: *W2cDynWasi, buf_ptr: u32, buf_len: u32) callconv(.c) u32 {
    if (buf_len == 0) return WASI_ESUCCESS;
    const b = bounceSlice();
    var off: u32 = 0;
    while (off < buf_len) {
        const take: usize = @intCast(@min(buf_len - off, @as(u32, @intCast(b.len))));
        const dst = dynMemPtr(buf_ptr + off, take) orelse return WASI_EINVAL;
        const r = rpcSyscall(NR_GETRANDOM, guestBounceAddr(0), @intCast(take), 0, 0, 0, 0);
        if (r <= 0) return linuxErrToWasi(r);
        const n: usize = @min(@as(usize, @intCast(r)), take);
        @memcpy(dst[0..n], b[0..n]);
        off += @intCast(n);
    }
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_poll_oneoff(_: *W2cDynWasi, in_ptr: u32, out_ptr: u32, nsubs: u32, nevents_ptr: u32) callconv(.c) u32 {
    if (nsubs == 0) return WASI_EINVAL;
    var nev: u32 = 0;
    var min_sleep_ns: ?u64 = null;
    var has_fd_sub = false;

    // First pass: check if any fd_read/fd_write subscriptions are immediately ready and find shortest clock timeout.
    for (0..nsubs) |i| {
        const sub: u64 = in_ptr + @as(u64, i) * 48;
        const ud = dynMemReadU64(sub) orelse return WASI_EINVAL;
        const tag_p = dynMemPtr(sub + 8, 1) orelse return WASI_EINVAL;
        if (tag_p[0] == 0) { // CLOCK
            const clock_id = dynMemReadU32(sub + 16) orelse return WASI_EINVAL;
            const timeout = dynMemReadU64(sub + 24) orelse return WASI_EINVAL;
            const flags = dynMemReadU16(sub + 40) orelse return WASI_EINVAL;
            var rel_ns: u64 = timeout;
            if ((flags & 1) != 0) { // SUBCLOCKFLAGS_ABSTIME (used by Go/Rust timers)
                const clk: i64 = if (clock_id == 0) 0 else 1;
                if (rpcSyscall(NR_CLOCK_GETTIME, clk, guestBounceAddr(0), 0, 0, 0, 0) == 0) {
                    const b = bounceSlice();
                    const sec = std.mem.readInt(i64, b[0..8], .little);
                    const nsec = std.mem.readInt(i64, b[8..16], .little);
                    const now: u64 = @as(u64, @intCast(@max(sec, 0))) * 1_000_000_000 + @as(u64, @intCast(@max(nsec, 0)));
                    rel_ns = if (timeout > now) timeout - now else 0;
                } else {
                    rel_ns = 0;
                }
            }
            if (min_sleep_ns == null or rel_ns < min_sleep_ns.?) min_sleep_ns = rel_ns;
        } else if (tag_p[0] == 1 or tag_p[0] == 2) { // FD_READ / FD_WRITE
            has_fd_sub = true;
            const wfd = dynMemReadU32(sub + 16) orelse return WASI_EINVAL;
            const ev_out: u64 = out_ptr + @as(u64, nev) * 32;
            const dst = dynMemPtr(ev_out, 32) orelse return WASI_EINVAL;
            @memset(dst[0..32], 0);
            std.mem.writeInt(u64, dst[0..8], ud, .little);
            dst[10] = tag_p[0];
            if (wasiResolveFd(wfd) == null) {
                std.mem.writeInt(u16, dst[8..10], @intCast(WASI_EBADF), .little);
            }
            nev += 1;
        }
    }

    if (!has_fd_sub) {
        if (min_sleep_ns) |sleep_ns| {
            if (sleep_ns > 0) {
                const b = bounceSlice();
                std.mem.writeInt(i64, b[0..8], @intCast(sleep_ns / 1_000_000_000), .little);
                std.mem.writeInt(i64, b[8..16], @intCast(sleep_ns % 1_000_000_000), .little);
                _ = rpcSyscall(NR_NANOSLEEP, guestBounceAddr(0), 0, 0, 0, 0, 0);
            }
        }
        for (0..nsubs) |i| {
            const sub: u64 = in_ptr + @as(u64, i) * 48;
            const ud = dynMemReadU64(sub) orelse return WASI_EINVAL;
            const tag_p = dynMemPtr(sub + 8, 1) orelse return WASI_EINVAL;
            if (tag_p[0] == 0) {
                const ev_out: u64 = out_ptr + @as(u64, nev) * 32;
                const dst = dynMemPtr(ev_out, 32) orelse return WASI_EINVAL;
                @memset(dst[0..32], 0);
                std.mem.writeInt(u64, dst[0..8], ud, .little);
                dst[10] = 0;
                nev += 1;
            }
        }
    }
    _ = dynMemWriteU32(nevents_ptr, nev);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_sched_yield(_: *W2cDynWasi) callconv(.c) u32 {
    _ = rpcSyscall(NR_SCHED_YIELD, 0, 0, 0, 0, 0, 0);
    return WASI_ESUCCESS;
}

export fn w2c_wasi__snapshot__preview1_proc_exit(_: *W2cDynWasi, code: u32) callconv(.c) void {
    dyn_glue_exit_longjmp(@intCast(code & 0xff));
}

export fn w2c_wasi__snapshot__preview1_proc_raise(_: *W2cDynWasi, sig: u32) callconv(.c) u32 {
    dyn_glue_exit_longjmp(@intCast((128 + sig) & 0xff));
}

export fn w2c_wasi__snapshot__preview1_sock_accept(_: *W2cDynWasi, _: u32, _: u32, _: u32) callconv(.c) u32 {
    return WASI_ENOSYS;
}

export fn w2c_wasi__snapshot__preview1_sock_recv(_: *W2cDynWasi, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) u32 {
    return WASI_ENOSYS;
}

export fn w2c_wasi__snapshot__preview1_sock_send(_: *W2cDynWasi, _: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) u32 {
    return WASI_ENOSYS;
}

export fn w2c_wasi__snapshot__preview1_sock_shutdown(_: *W2cDynWasi, _: u32, _: u32) callconv(.c) u32 {
    return WASI_ENOSYS;
}

// ---- Default-deny OS sandbox (strictly tighter than container: NO fork, NO exec, NO open, NO socket, NO PROT_EXEC) ----

fn applyDynSandbox() c_int {
    if (is_macos) {
        const profile: [*:0]const u8 =
            "(version 1)\n(deny default)\n(allow process-info* (target self))\n(allow sysctl-read)\n";
        var errbuf: ?[*:0]u8 = null;
        const rc = sandbox_init(profile, 0, &errbuf);
        if (rc != 0) {
            if (errbuf) |eb| {
                writeStderr("rekernel-dyn-host: sandbox_init failed: ");
                writeStderr(cSpan(eb));
                writeStderr("\n");
                sandbox_free_error(eb);
            }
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
        const BPF_JSET: u16 = 0x40;
        const BPF_K: u16 = 0x00;
        const BPF_RET: u16 = 0x06;
        const expected_arch: u32 = if (is_arm64) 0xc00000b7 else 0xc000003e;
        const nr_mmap: u32 = if (is_arm64) 222 else 9;
        const nr_mprotect: u32 = if (is_arm64) 226 else 10;

        const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
        const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };
        // Strictly NO execve/open/openat/socket/connect/bind/clone/fork!
        const syscalls = if (is_arm64) [_]u32{
            64, // write (stderr diagnostics only; no open FDs except stderr)
            215, 216, 233, 214, // munmap/mremap/madvise/brk
            113, 278, 98, 134, 135, 139, 132, 124, // clock_gettime/getrandom/futex/rt_sigaction/rt_sigprocmask/rt_sigreturn/sigaltstack/sched_yield
            172, 178, 99, 293, // getpid/gettid/set_robust_list/rseq
            93, 94, // exit/exit_group
        } else [_]u32{
            1, // write
            11, 25, 28, 12, // munmap/mremap/madvise/brk
            228, 318, 202, 13, 14, 15, 131, 24, 158, // clock_gettime/getrandom/futex/rt_sigaction/rt_sigprocmask/rt_sigreturn/sigaltstack/sched_yield/arch_prctl
            39, 186, 273, 334, // getpid/gettid/set_robust_list/rseq
            60, 231, // exit/exit_group
        };

        // Check arch, check mmap/mprotect with PROT_EXEC denied, then allowlist.
        var filter: [64]SockFilter = undefined;
        var idx: usize = 0;
        filter[idx] = .{ .code = BPF_LD | BPF_W | BPF_ABS, .jt = 0, .jf = 0, .k = 4 }; // arch
        idx += 1;
        filter[idx] = .{ .code = BPF_JMP | BPF_JEQ | BPF_K, .jt = 1, .jf = 0, .k = expected_arch };
        idx += 1;
        filter[idx] = .{ .code = BPF_RET | BPF_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_KILL_PROCESS };
        idx += 1;
        filter[idx] = .{ .code = BPF_LD | BPF_W | BPF_ABS, .jt = 0, .jf = 0, .k = 0 }; // nr
        idx += 1;

        // Allow mmap / mprotect ONLY when (prot & PROT_EXEC) == 0 (arg2 = offset 32 in seccomp_data).
        filter[idx] = .{ .code = BPF_JMP | BPF_JEQ | BPF_K, .jt = 1, .jf = 0, .k = nr_mmap };
        idx += 1;
        filter[idx] = .{ .code = BPF_JMP | BPF_JEQ | BPF_K, .jt = 0, .jf = 4, .k = nr_mprotect };
        idx += 1;
        filter[idx] = .{ .code = BPF_LD | BPF_W | BPF_ABS, .jt = 0, .jf = 0, .k = 32 }; // args[2] low 32 bits (prot)
        idx += 1;
        filter[idx] = .{ .code = BPF_JMP | BPF_JSET | BPF_K, .jt = 0, .jf = 1, .k = 0x4 }; // PROT_EXEC
        idx += 1;
        filter[idx] = .{ .code = BPF_RET | BPF_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO | 1 }; // EPERM
        idx += 1;
        filter[idx] = .{ .code = BPF_RET | BPF_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ALLOW };
        idx += 1;

        for (syscalls) |nr| {
            filter[idx] = .{ .code = BPF_JMP | BPF_JEQ | BPF_K, .jt = 0, .jf = 1, .k = nr };
            idx += 1;
            filter[idx] = .{ .code = BPF_RET | BPF_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ALLOW };
            idx += 1;
        }
        filter[idx] = .{ .code = BPF_RET | BPF_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO | 1 };
        idx += 1;

        if (prctl(PR_SET_NO_NEW_PRIVS, @as(c_long, 1), @as(c_long, 0), @as(c_long, 0), @as(c_long, 0)) != 0) return -1;
        var prog: SockFprog = .{ .len = @intCast(idx), .filter = &filter };
        if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, @intFromPtr(&prog), @as(c_long, 0), @as(c_long, 0)) != 0) return -1;
        return 0;
    } else {
        return -1;
    }
}

fn finishChild(state: u32, exit_code: i32, trap_code: i32) noreturn {
    const hdr = g_dyn.shm_hdr;
    hdr.exit_code = exit_code;
    hdr.trap_code = trap_code;
    const state_ptr: *u32 = &hdr.state;
    @atomicStore(u32, state_ptr, state, .release);
    _ = dyn_glue_futex_wake32(@ptrCast(state_ptr), 1);
    c._exit(0);
}

fn packArgvEnvpIntoDynMem(argv_ptr_out: *u64, envp_ptr_out: *u64) bool {
    const hdr = g_dyn.shm_hdr;
    const total_ptrs: u64 = (@as(u64, hdr.argc) + 1 + @as(u64, hdr.envc) + 1) * 8;
    const total_bytes: u64 = total_ptrs + @as(u64, hdr.argv_len) + @as(u64, hdr.envp_len) + 64;
    const arena = ensureLinearAlloc(total_bytes) orelse return false;

    const argv_table = arena;
    const envp_table = argv_table + (@as(u64, hdr.argc) + 1) * 8;
    const argv_data = envp_table + (@as(u64, hdr.envc) + 1) * 8;
    const envp_data = argv_data + hdr.argv_len;

    const argv_src = g_dyn.shm_base[hdr.argv_off .. hdr.argv_off + hdr.argv_len];
    if (argv_src.len > 0) {
        const dst = dynMemPtr(argv_data, argv_src.len) orelse return false;
        @memcpy(dst[0..argv_src.len], argv_src);
    }
    var off: usize = 0;
    for (0..hdr.argc) |i| {
        if (!dynMemWriteU64(argv_table + @as(u64, i) * 8, argv_data + @as(u64, off))) return false;
        while (off < argv_src.len and argv_src[off] != 0) : (off += 1) {}
        if (off < argv_src.len) off += 1;
    }
    if (!dynMemWriteU64(argv_table + @as(u64, hdr.argc) * 8, 0)) return false;

    const envp_src = g_dyn.shm_base[hdr.envp_off .. hdr.envp_off + hdr.envp_len];
    if (envp_src.len > 0) {
        const dst = dynMemPtr(envp_data, envp_src.len) orelse return false;
        @memcpy(dst[0..envp_src.len], envp_src);
    }
    off = 0;
    for (0..hdr.envc) |i| {
        if (!dynMemWriteU64(envp_table + @as(u64, i) * 8, envp_data + @as(u64, off))) return false;
        while (off < envp_src.len and envp_src[off] != 0) : (off += 1) {}
        if (off < envp_src.len) off += 1;
    }
    if (!dynMemWriteU64(envp_table + @as(u64, hdr.envc) * 8, 0)) return false;

    argv_ptr_out.* = argv_table;
    envp_ptr_out.* = envp_table;
    return true;
}

export fn dynHostPackArgsForEntry(argv_out: *u64, envp_out: *u64) callconv(.c) c_int {
    return if (packArgvEnvpIntoDynMem(argv_out, envp_out)) 0 else -1;
}

fn dynMain(argc: c_int, argv: [*]?[*:0]u8) callconv(.c) c_int {
    var mem_fd: c_int = -1;
    var shm_off: u64 = 0;
    var shm_len: u32 = 0;

    const uargc: usize = @intCast(argc);
    var i: usize = 1;
    while (i < uargc) : (i += 1) {
        const a = cSpan(argv[i] orelse continue);
        if (std.mem.eql(u8, a, "--mem-fd") and i + 1 < uargc) {
            i += 1;
            mem_fd = @intCast(strtol(argv[i].?, null, 10));
        } else if (std.mem.eql(u8, a, "--shm-off") and i + 1 < uargc) {
            i += 1;
            shm_off = @intCast(strtoul(argv[i].?, null, 10));
        } else if (std.mem.eql(u8, a, "--shm-len") and i + 1 < uargc) {
            i += 1;
            shm_len = @intCast(strtoul(argv[i].?, null, 10));
        }
    }

    if (mem_fd < 0 or shm_len < wire.DYN_SHM_MIN_LEN or shm_len > wire.DYN_SHM_MAX_LEN) {
        writeStderr("rekernel-dyn-host: invalid --mem-fd / --shm-off / --shm-len\n");
        return 2;
    }

    // Map ONLY the single RkDynShm mailbox window from mem_fd, then close mem_fd immediately!
    const mapped = c.mmap(
        null,
        shm_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        mem_fd,
        @intCast(shm_off),
    );
    _ = c.close(mem_fd);
    if (mapped == c.MAP_FAILED) {
        writeStderr("rekernel-dyn-host: mmap RkDynShm failed\n");
        return 3;
    }

    const shm_base: [*]u8 = @ptrCast(mapped);
    const shm_hdr: *wire.RkDynShmHdr = @ptrCast(@alignCast(shm_base));
    if (!wire.validateDynShmHdr(shm_hdr, shm_len)) {
        writeStderr("rekernel-dyn-host: invalid RkDynShm header\n");
        return 4;
    }

    g_dyn = .{
        .shm_base = shm_base,
        .shm_hdr = shm_hdr,
        .shm_off = shm_off,
        .shm_len = shm_len,
    };

    // Initialize wasm2c runtime (signal handlers/altstack) BEFORE sandboxing.
    wasm_rt_init();

    // UNCONDITIONALLY apply Seatbelt / seccomp-bpf BEFORE entering any Wasm code!
    if (applyDynSandbox() != 0) {
        writeStderr("rekernel-dyn-host: sandbox failed\n");
        finishChild(wire.DYN_STATE_CHILD_TRAPPED, 255, -1);
    }

    var env_ctx: W2cDynEnv = .{ .mem = null, .state = &g_dyn };
    var wasi_ctx: W2cDynWasi = .{ .state = &g_dyn };
    var mem_data_tmp: ?[*]u8 = null;
    var mem_size_tmp: u64 = 0;
    var trap_code: c_int = 0;
    var exit_code: c_int = 0;
    var ret_val: u32 = 0;

    const status = dyn_glue_run(
        &env_ctx,
        &wasi_ctx,
        shm_hdr.argc,
        0,
        0,
        &mem_data_tmp,
        &mem_size_tmp,
        &trap_code,
        &exit_code,
        &ret_val,
    );
    if (status == -1) {
        finishChild(wire.DYN_STATE_CHILD_TRAPPED, 128 + 11, trap_code);
    } else if (status == 1) {
        finishChild(wire.DYN_STATE_CHILD_EXITED, exit_code & 0xff, 0);
    } else {
        finishChild(wire.DYN_STATE_CHILD_EXITED, @intCast(ret_val & 0xff), 0);
    }
}

comptime {
    @export(&dynMain, .{ .name = "main", .linkage = .strong });
}
