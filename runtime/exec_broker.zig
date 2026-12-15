// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Pre-sandbox Dynamic Wasm Compilation & Execution Broker (opt-in via --enable-wasm-exec,
// disabled by default).
//
// Runs as a sibling host process forked BEFORE Seatbelt / seccomp-bpf activation
// (mirroring the pre-sandbox egress broker). Untrusted guest `.wasm` bytes travel
// over a private AF_UNIX socketpair to this broker, are transpiled to C strictly
// INSIDE the sealed `rekernel-wasm-builder` sandbox (Wasm SFI + Seatbelt/seccomp +
// --no-net), compiled by an OS-sandboxed C compiler child, linked against the
// pre-compiled `libdynhost.a` runtime, ad-hoc signed on macOS, cached by
// SHA-256(wasm_bytes), and spawned as a fresh Seatbelt/seccomp-bpf child process
// attached ONLY to the container's RkDynShm mailbox window inside `mem_fd`.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const wire = @import("host_wire.zig");

const is_macos = builtin.os.tag == .macos;
const is_linux = builtin.os.tag == .linux;

const KW_EIO: i32 = 5;
const KW_ENOEXEC: i32 = 8;
const KW_EAGAIN: i32 = 11;
const KW_ENOMEM: i32 = 12;
const KW_EACCES: i32 = 13;
const KW_EINVAL: i32 = 22;
const KW_ENOSYS: i32 = 38;

const MAX_ACTIVE_CHILDREN: usize = 64;

extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn free(ptr: ?*anyopaque) void;
extern "c" fn waitpid(pid: c.pid_t, status: ?*c_int, options: c_int) c.pid_t;
extern "c" fn prctl(option: c_int, ...) c_int;
extern "c" fn ftruncate(fd: c_int, length: i64) c_int;
extern "c" fn pread(fd: c_int, buf: [*]u8, count: usize, offset: i64) isize;
extern "c" fn pwrite(fd: c_int, buf: [*]const u8, count: usize, offset: i64) isize;
extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: c.mode_t) c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn rmdir(path: [*:0]const u8) c_int;
extern "c" fn uk_meta_apply_cc_sandbox(job_dir: [*:0]const u8) c_int;
extern "c" fn uk_meta_futex_wake32(addr: *anyopaque, count: u32) u32;

pub const ExecBrokerConfig = struct {
    mem_fd: c_int = -1,
    ram_bytes: u64 = 0,
    page_size: u64 = 4096,
    cache_dir: [1024]u8 = @splat(0),
    builder_dir: [1024]u8 = @splat(0),
    builder_bin: [1024]u8 = @splat(0),
    cc_bin: [512]u8 = @splat(0),
    allow_wasm: bool = false,
    allow_arm64: bool = false,
    trace: bool = false,
};

const ActiveChild = struct {
    pid: c.pid_t = 0,
    shm_off: u64 = 0,
    shm_len: u32 = 0,
};

fn cSpan(p: [*:0]const u8) []const u8 {
    return std.mem.span(p);
}

fn bufSlice(buf: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

fn fmtZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    if (buf.len == 0) return error.NoSpaceLeft;
    const s = try std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

fn writeStderr(msg: []const u8) void {
    var off: usize = 0;
    while (off < msg.len) {
        const n = c.write(2, msg.ptr + off, msg.len - off);
        if (n <= 0) break;
        off += @intCast(n);
    }
}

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

fn preadAll(fd: c_int, off: u64, buf: [*]u8, len: usize) bool {
    var done: usize = 0;
    while (done < len) {
        const n = pread(fd, buf + done, len - done, @intCast(off + done));
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        done += @intCast(n);
    }
    return true;
}

fn pwriteAll(fd: c_int, off: u64, buf: [*]const u8, len: usize) bool {
    var done: usize = 0;
    while (done < len) {
        const n = pwrite(fd, buf + done, len - done, @intCast(off + done));
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        done += @intCast(n);
    }
    return true;
}

fn mkdirP(path: []const u8) void {
    var tmp: [1024]u8 = @splat(0);
    if (path.len == 0 or path.len >= tmp.len) return;
    @memcpy(tmp[0..path.len], path);
    tmp[path.len] = 0;
    var i: usize = 1;
    while (i < path.len) : (i += 1) {
        if (tmp[i] == '/') {
            tmp[i] = 0;
            _ = c.mkdir(@ptrCast(&tmp), 0o755);
            tmp[i] = '/';
        }
    }
    _ = c.mkdir(@ptrCast(&tmp), 0o755);
}

fn fileExistsZ(path: [*:0]const u8) bool {
    return c.access(path, c.F_OK) == 0;
}

fn fileExecZ(path: [*:0]const u8) bool {
    return c.access(path, c.X_OK) == 0;
}

fn writeFileBytes(path_z: [*:0]const u8, data: []const u8) bool {
    const fd = c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return false;
    defer _ = c.close(fd);
    return if (data.len == 0) true else writeAllFd(fd, data.ptr, data.len);
}

fn findExeInPath(name: []const u8, out: []u8) bool {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        if (name.len >= out.len) return false;
        @memcpy(out[0..name.len], name);
        out[name.len] = 0;
        return fileExecZ(@ptrCast(out.ptr));
    }
    const path_c = c.getenv("PATH") orelse return false;
    const path_env = cSpan(path_c);
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const s = fmtZ(out, "{s}/{s}", .{ dir, name }) catch continue;
        if (fileExecZ(s.ptr)) return true;
    }
    return false;
}

fn copyStrToBuf(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
}

pub fn initDefaultConfig(
    mem_fd: c_int,
    ram_bytes: u64,
    page_size: u64,
    cache_override: ?[]const u8,
    builder_override: ?[]const u8,
    allow_wasm: bool,
    allow_arm64: bool,
) ExecBrokerConfig {
    var cfg: ExecBrokerConfig = .{
        .mem_fd = mem_fd,
        .ram_bytes = ram_bytes,
        .page_size = page_size,
        .allow_wasm = allow_wasm,
        .allow_arm64 = allow_arm64,
        .trace = (c.getenv("REKERNEL_WASM_EXEC_TRACE") != null),
    };

    const home = if (c.getenv("HOME")) |h| cSpan(h) else "/tmp";

    if (cache_override) |co| {
        copyStrToBuf(&cfg.cache_dir, co);
    } else if (c.getenv("REKERNEL_WASM_EXEC_CACHE")) |ce| {
        copyStrToBuf(&cfg.cache_dir, cSpan(ce));
    } else {
        _ = fmtZ(&cfg.cache_dir, "{s}/.rekernel/wasm-exec-cache", .{home}) catch {};
    }

    if (builder_override) |bo| {
        copyStrToBuf(&cfg.builder_bin, bo);
        if (std.fs.path.dirname(bo)) |dir| {
            copyStrToBuf(&cfg.builder_dir, dir);
        }
    } else if (c.getenv("REKERNEL_WASM_EXEC_BUILDER")) |be| {
        const bs = cSpan(be);
        copyStrToBuf(&cfg.builder_bin, bs);
        if (std.fs.path.dirname(bs)) |dir| {
            copyStrToBuf(&cfg.builder_dir, dir);
        }
    } else if (c.getenv("REKERNEL_WASM_EXEC_BUILDER_DIR")) |bd| {
        const bds = cSpan(bd);
        copyStrToBuf(&cfg.builder_dir, bds);
        _ = fmtZ(&cfg.builder_bin, "{s}/rekernel-wasm-builder", .{bds}) catch {};
    } else {
        _ = fmtZ(&cfg.builder_dir, "{s}/.rekernel/wasm-exec-builder", .{home}) catch {};
        _ = fmtZ(&cfg.builder_bin, "{s}/.rekernel/wasm-exec-builder/rekernel-wasm-builder", .{home}) catch {};
    }

    if (c.getenv("REKERNEL_CC")) |cc_e| {
        _ = findExeInPath(cSpan(cc_e), &cfg.cc_bin);
    }
    if (cfg.cc_bin[0] == 0) {
        const cands = [_][]const u8{ "/usr/bin/clang", "clang", "gcc", "cc" };
        for (cands) |cand| {
            if (findExeInPath(cand, &cfg.cc_bin)) break;
        }
    }

    return cfg;
}

fn runSubprocess(argv: [*:null]const ?[*:0]const u8, sandbox_cc_dir: ?[*:0]const u8, quiet: bool) bool {
    const pid = c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        if (is_linux) {
            const PR_SET_PDEATHSIG: c_int = 1;
            _ = prctl(PR_SET_PDEATHSIG, @as(c_long, @intFromEnum(c.SIG.KILL)), @as(c_long, 0), @as(c_long, 0), @as(c_long, 0));
        }
        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(c.mode_t, 0));
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            if (quiet) {
                _ = c.dup2(devnull, 1);
                _ = c.dup2(devnull, 2);
            }
            if (devnull > 2) _ = c.close(devnull);
        }
        if (sandbox_cc_dir) |jdir| {
            _ = setenv("TMPDIR", jdir, 1);
            if (uk_meta_apply_cc_sandbox(jdir) != 0) c._exit(126);
        }
        _ = execv(argv[0].?, argv);
        c._exit(127);
    }
    var status: c_int = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (c._errno().* != @intFromEnum(c.E.INTR)) return false;
    }
    return ((status & 0x7f) == 0) and (((status >> 8) & 0xff) == 0);
}

fn generateDynGlueC(out: []u8, info: wire.DynHeaderInfo) ?[]const u8 {
    var pos: usize = 0;
    const append = struct {
        fn add(buf: []u8, p: *usize, s: []const u8) bool {
            if (p.* + s.len > buf.len) return false;
            @memcpy(buf[p.* .. p.* + s.len], s);
            p.* += s.len;
            return true;
        }
    }.add;

    if (!append(out, &pos,
        \\/* Auto-generated trusted dynamic Wasm AOT glue (narrow validated ABI). */
        \\#include <setjmp.h>
        \\#include <stdint.h>
        \\#include <stdlib.h>
        \\#include <string.h>
        \\#include <errno.h>
        \\#include <stdatomic.h>
        \\#if defined(__APPLE__)
        \\#include <os/os_sync_wait_on_address.h>
        \\#elif defined(__linux__)
        \\#include <linux/futex.h>
        \\#include <sys/syscall.h>
        \\#include <unistd.h>
        \\#include <time.h>
        \\#endif
        \\#include "dyn.h"
        \\#include "wasm-rt-impl.h"
        \\#include "wasm-rt-exceptions.h"
        \\
        \\extern int dynHostPackArgsForEntry(uint64_t *argv_out, uint64_t *envp_out);
        \\static _Thread_local wasm_rt_jmp_buf g_trap_jmp;
        \\static _Thread_local sigjmp_buf g_exit_jmp;
        \\static _Thread_local int g_exit_code = 0;
        \\void dyn_glue_trap_handler(wasm_rt_trap_t code) { WASM_RT_LONGJMP(g_trap_jmp, code); }
        \\void dyn_glue_exit_longjmp(int code) { g_exit_code = code; siglongjmp(g_exit_jmp, 1); }
        \\uint32_t dyn_glue_futex_wait32(void *addr, uint32_t expected, int64_t timeout_ns) {
        \\  _Atomic uint32_t *p = (_Atomic uint32_t *)addr;
        \\  if (atomic_load_explicit(p, memory_order_acquire) != expected) return 1;
        \\  if (timeout_ns == 0) return 2;
        \\#if defined(__APPLE__)
        \\  int rc = (timeout_ns < 0)
        \\    ? os_sync_wait_on_address(addr, expected, sizeof(uint32_t), OS_SYNC_WAIT_ON_ADDRESS_SHARED)
        \\    : os_sync_wait_on_address_with_timeout(addr, expected, sizeof(uint32_t), OS_SYNC_WAIT_ON_ADDRESS_SHARED, OS_CLOCK_MACH_ABSOLUTE_TIME, (uint64_t)timeout_ns);
        \\  if (rc >= 0) return 0;
        \\  if (errno == ETIMEDOUT) return 2;
        \\  return (atomic_load_explicit(p, memory_order_acquire) != expected) ? 1 : 0;
        \\#elif defined(__linux__)
        \\  struct timespec ts; struct timespec *tsp = NULL;
        \\  if (timeout_ns > 0) { ts.tv_sec = timeout_ns / 1000000000LL; ts.tv_nsec = timeout_ns % 1000000000LL; tsp = &ts; }
        \\  long rc = syscall(SYS_futex, (uint32_t *)addr, FUTEX_WAIT, expected, tsp, NULL, 0);
        \\  if (rc == 0) return 0;
        \\  if (errno == EAGAIN) return 1;
        \\  if (errno == ETIMEDOUT) return 2;
        \\  return 0;
        \\#else
        \\  return 2;
        \\#endif
        \\}
        \\uint32_t dyn_glue_futex_wake32(void *addr, uint32_t count) {
        \\#if defined(__APPLE__)
        \\  return os_sync_wake_by_address_all(addr, sizeof(uint32_t), OS_SYNC_WAKE_BY_ADDRESS_SHARED) == 0 ? count : 0;
        \\#elif defined(__linux__)
        \\  long rc = syscall(SYS_futex, (uint32_t *)addr, FUTEX_WAKE, (int)count, NULL, NULL, 0);
        \\  return rc > 0 ? (uint32_t)rc : 0;
        \\#else
        \\  (void)addr; (void)count; return 0;
        \\#endif
        \\}
        \\
    )) return null;

    if (info.imports_env_memory) {
        if (info.is_shared_mem) {
            if (!append(out, &pos,
                \\static wasm_rt_shared_memory_t g_env_mem;
                \\wasm_rt_shared_memory_t *w2c_env_memory(struct w2c_env *env) { (void)env; return &g_env_mem; }
                \\uint8_t *dyn_glue_mem_data(void) { return (uint8_t *)g_env_mem.data; }
                \\uint64_t dyn_glue_mem_size(void) { return g_env_mem.size; }
                \\uint64_t dyn_glue_mem_grow(uint64_t d) { return wasm_rt_grow_memory_shared(&g_env_mem, d); }
                \\
            )) return null;
        } else {
            if (!append(out, &pos,
                \\static wasm_rt_memory_t g_env_mem;
                \\wasm_rt_memory_t *w2c_env_memory(struct w2c_env *env) { (void)env; return &g_env_mem; }
                \\uint8_t *dyn_glue_mem_data(void) { return g_env_mem.data; }
                \\uint64_t dyn_glue_mem_size(void) { return g_env_mem.size; }
                \\uint64_t dyn_glue_mem_grow(uint64_t d) { return wasm_rt_grow_memory(&g_env_mem, d); }
                \\
            )) return null;
        }
    } else {
        if (info.is_shared_mem) {
            if (!append(out, &pos,
                \\static w2c_dyn *g_inst_ptr = NULL;
                \\uint8_t *dyn_glue_mem_data(void) { return g_inst_ptr ? (uint8_t *)w2c_dyn_memory(g_inst_ptr)->data : NULL; }
                \\uint64_t dyn_glue_mem_size(void) { return g_inst_ptr ? w2c_dyn_memory(g_inst_ptr)->size : 0; }
                \\uint64_t dyn_glue_mem_grow(uint64_t d) { return g_inst_ptr ? wasm_rt_grow_memory_shared(w2c_dyn_memory(g_inst_ptr), d) : (uint64_t)-1; }
                \\
            )) return null;
        } else {
            if (!append(out, &pos,
                \\static w2c_dyn *g_inst_ptr = NULL;
                \\uint8_t *dyn_glue_mem_data(void) { return g_inst_ptr ? w2c_dyn_memory(g_inst_ptr)->data : NULL; }
                \\uint64_t dyn_glue_mem_size(void) { return g_inst_ptr ? w2c_dyn_memory(g_inst_ptr)->size : 0; }
                \\uint64_t dyn_glue_mem_grow(uint64_t d) { return g_inst_ptr ? wasm_rt_grow_memory(w2c_dyn_memory(g_inst_ptr), d) : (uint64_t)-1; }
                \\
            )) return null;
        }
    }

    if (!append(out, &pos,
        \\int dyn_glue_run(void *env_ctx, void *wasi_ctx, uint32_t entry_argc, uint64_t entry_argv, uint64_t entry_envp,
        \\                 uint8_t **mem_data_out, uint64_t *mem_size_out, int *trap_out, int *exit_code_out, uint32_t *ret_out) {
        \\  (void)env_ctx; (void)wasi_ctx; (void)entry_argc; (void)entry_argv; (void)entry_envp;
        \\  w2c_dyn *inst = (w2c_dyn *)calloc(1, sizeof(w2c_dyn));
        \\  if (!inst) return -1;
        \\
    )) return null;

    if (info.imports_env_memory) {
        const is64_str = if (info.is_memory64) "true" else "false";
        const alloc_fn = if (info.is_shared_mem) "wasm_rt_allocate_memory_shared" else "wasm_rt_allocate_memory";
        var abuf: [512]u8 = undefined;
        const alloc_snippet = std.fmt.bufPrint(&abuf,
            \\  uint64_t min_p = wasm2c_dyn_min_env_memory;
            \\  if (min_p < 256) min_p = 256;
            \\  uint64_t max_p = wasm2c_dyn_max_env_memory;
            \\  if (max_p < min_p) max_p = min_p;
            \\  if (max_p > 16384) max_p = 16384;
            \\  {s}(&g_env_mem, min_p, max_p, {s}, 65536);
            \\
        , .{ alloc_fn, is64_str }) catch return null;
        if (!append(out, &pos, alloc_snippet)) return null;
    } else {
        if (!append(out, &pos, "  g_inst_ptr = inst;\n")) return null;
    }

    if (!append(out, &pos,
        \\  int trap = WASM_RT_SETJMP(g_trap_jmp);
        \\  if (trap != 0) { if (trap_out) *trap_out = trap; return -1; }
        \\  int ex = sigsetjmp(g_exit_jmp, 0);
        \\  if (ex != 0) { if (exit_code_out) *exit_code_out = g_exit_code; return 1; }
        \\  wasm2c_dyn_instantiate(inst
    )) return null;

    for (0..info.inst_param_count) |pi| {
        if (info.inst_params[pi] == 1) {
            if (!append(out, &pos, ", (struct w2c_env *)env_ctx")) return null;
        } else if (info.inst_params[pi] == 2) {
            if (!append(out, &pos, ", (struct w2c_wasi__snapshot__preview1 *)wasi_ctx")) return null;
        }
    }
    if (!append(out, &pos,
        \\);
        \\  if (mem_data_out) *mem_data_out = dyn_glue_mem_data();
        \\  if (mem_size_out) *mem_size_out = dyn_glue_mem_size();
        \\  uint32_t rc = 0;
        \\
    )) return null;

    switch (info.entry_kind) {
        .kw_unikernel_entry => {
            if (!append(out, &pos,
                \\  uint64_t av = 0, ev = 0;
                \\  if (dynHostPackArgsForEntry(&av, &ev) != 0) return -1;
                \\  rc = w2c_dyn_kw_unikernel_entry(inst, entry_argc, av, ev);
                \\
            )) return null;
        },
        .wasi_start => {
            if (!append(out, &pos, "  w2c_dyn_0x5Fstart(inst);\n")) return null;
        },
        .main_argc_argv_64 => {
            if (!append(out, &pos,
                \\  uint64_t av = 0, ev = 0;
                \\  if (dynHostPackArgsForEntry(&av, &ev) != 0) return -1;
                \\  rc = w2c_dyn_main(inst, entry_argc, av);
                \\
            )) return null;
        },
        .__main_argc_argv_64 => {
            if (!append(out, &pos,
                \\  uint64_t av = 0, ev = 0;
                \\  if (dynHostPackArgsForEntry(&av, &ev) != 0) return -1;
                \\  rc = w2c_dyn_0x5F_main_argc_argv(inst, entry_argc, av);
                \\
            )) return null;
        },
        .main_argc_argv_32 => {
            if (!append(out, &pos,
                \\  uint64_t av = 0, ev = 0;
                \\  if (dynHostPackArgsForEntry(&av, &ev) != 0) return -1;
                \\  rc = w2c_dyn_main(inst, entry_argc, (uint32_t)av);
                \\
            )) return null;
        },
        .__main_argc_argv_32 => {
            if (!append(out, &pos,
                \\  uint64_t av = 0, ev = 0;
                \\  if (dynHostPackArgsForEntry(&av, &ev) != 0) return -1;
                \\  rc = w2c_dyn_0x5F_main_argc_argv(inst, entry_argc, (uint32_t)av);
                \\
            )) return null;
        },
        .main_void => {
            if (!append(out, &pos, "  rc = w2c_dyn_main(inst);\n")) return null;
        },
        .__main_void => {
            if (!append(out, &pos, "  rc = w2c_dyn_0x5F_main_void(inst);\n")) return null;
        },
        .none => return null,
    }

    if (!append(out, &pos,
        \\  if (ret_out) *ret_out = rc;
        \\  return 0;
        \\}
        \\
    )) return null;

    return out[0..pos];
}

fn compileWasmViaSandboxedBuilder(
    cfg: *const ExecBrokerConfig,
    wasm_bytes: []const u8,
    cache_path_z: [*:0]const u8,
    job_seq: u32,
    builder_flags: u32,
    abi_kind_out: *u8,
) i32 {
    const builder_bin = bufSlice(&cfg.builder_bin);
    const builder_dir = bufSlice(&cfg.builder_dir);
    const cache_dir = bufSlice(&cfg.cache_dir);
    const cc_bin = bufSlice(&cfg.cc_bin);

    if (builder_bin.len == 0 or !fileExecZ(@ptrCast(&cfg.builder_bin))) {
        if (cfg.trace) writeStderr("[wasm-exec-broker] rekernel-wasm-builder not found (run `rekernel build-builder`)\n");
        return -KW_ENOSYS;
    }
    if (cc_bin.len == 0 or !fileExecZ(@ptrCast(&cfg.cc_bin))) {
        if (cfg.trace) writeStderr("[wasm-exec-broker] host C compiler not found\n");
        return -KW_ENOSYS;
    }

    var dynhost_lib_buf: [1024]u8 = undefined;
    const dynhost_lib_z = fmtZ(&dynhost_lib_buf, "{s}/libdynhost.a", .{builder_dir}) catch return -KW_EIO;
    if (!fileExistsZ(dynhost_lib_z.ptr)) {
        if (cfg.trace) writeStderr("[wasm-exec-broker] libdynhost.a not found alongside builder\n");
        return -KW_ENOSYS;
    }
    var inc_dir_buf: [1024]u8 = undefined;
    const inc_dir_z = fmtZ(&inc_dir_buf, "{s}/include", .{builder_dir}) catch return -KW_EIO;

    mkdirP(cache_dir);
    var job_dir_buf: [1024]u8 = undefined;
    const job_dir_z = fmtZ(&job_dir_buf, "{s}/.job-{d}-{d}", .{ cache_dir, c.getpid(), job_seq }) catch return -KW_EIO;
    _ = c.mkdir(job_dir_z.ptr, 0o700);

    var job_img_buf: [1024]u8 = undefined;
    const job_img_z = fmtZ(&job_img_buf, "{s}/job.img", .{job_dir_z}) catch return -KW_EIO;
    var dyn_h_buf: [1024]u8 = undefined;
    const dyn_h_z = fmtZ(&dyn_h_buf, "{s}/dyn.h", .{job_dir_z}) catch return -KW_EIO;
    var dyn_c_buf: [1024]u8 = undefined;
    const dyn_c_z = fmtZ(&dyn_c_buf, "{s}/dyn.c", .{job_dir_z}) catch return -KW_EIO;
    var glue_c_buf: [1024]u8 = undefined;
    const glue_c_z = fmtZ(&glue_c_buf, "{s}/dyn_glue.c", .{job_dir_z}) catch return -KW_EIO;
    var dyn_o_buf: [1024]u8 = undefined;
    const dyn_o_z = fmtZ(&dyn_o_buf, "{s}/dyn.o", .{job_dir_z}) catch return -KW_EIO;
    var glue_o_buf: [1024]u8 = undefined;
    const glue_o_z = fmtZ(&glue_o_buf, "{s}/dyn_glue.o", .{job_dir_z}) catch return -KW_EIO;
    var tmp_bin_buf: [1024]u8 = undefined;
    const tmp_bin_z = fmtZ(&tmp_bin_buf, "{s}/out.bin", .{job_dir_z}) catch return -KW_EIO;

    defer {
        _ = c.unlink(job_img_z.ptr);
        _ = c.unlink(dyn_h_z.ptr);
        _ = c.unlink(dyn_c_z.ptr);
        _ = c.unlink(glue_c_z.ptr);
        _ = c.unlink(dyn_o_z.ptr);
        _ = c.unlink(glue_o_z.ptr);
        _ = c.unlink(tmp_bin_z.ptr);
        _ = rmdir(job_dir_z.ptr);
    }

    // 1. Prepare raw block job.img for the sealed rekernel-wasm-builder sandbox.
    const is_arm64_job = (builder_flags & wire.BUILDER_F_ALLOW_ARM64) != 0;
    const out_off: u32 = @intCast((@as(u64, wire.BUILDER_IN_DATA_OFF) + wasm_bytes.len + 4095) & ~@as(u64, 4095));
    const min_cap: u64 = if (is_arm64_job) 64 * 1024 * 1024 else 16 * 1024 * 1024;
    const mult: u64 = if (is_arm64_job) 160 else 24;
    const out_cap: u32 = @intCast(@min(@as(u64, 160 * 1024 * 1024), @max(min_cap, @as(u64, wasm_bytes.len) * mult)));
    const total_img_sz: u64 = @as(u64, out_off) + @as(u64, out_cap);

    const img_fd = c.open(job_img_z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o600));
    if (img_fd < 0) return -KW_EIO;
    defer _ = c.close(img_fd);
    if (ftruncate(img_fd, @intCast(total_img_sz)) != 0) return -KW_EIO;

    var in_hdr: wire.RkBuilderInHdr = .{
        .wasm_len = @intCast(wasm_bytes.len),
        .out_off = out_off,
        .out_cap = out_cap,
        .flags = builder_flags,
    };
    if (!pwriteAll(img_fd, 0, @ptrCast(&in_hdr), @sizeOf(wire.RkBuilderInHdr))) return -KW_EIO;
    if (!pwriteAll(img_fd, wire.BUILDER_IN_DATA_OFF, wasm_bytes.ptr, wasm_bytes.len)) return -KW_EIO;

    // 2. Execute sealed `rekernel-wasm-builder` sandbox (Wasm SFI + Seatbelt/seccomp + --no-net)!
    if (cfg.trace) writeStderr("[wasm-exec-broker] running sealed rekernel-wasm-builder sandbox...\n");
    const builder_mem: [*:0]const u8 = if (is_arm64_job and wasm_bytes.len > 400 * 1024)
        "1536"
    else if (is_arm64_job and wasm_bytes.len > 150 * 1024)
        "1024"
    else if (is_arm64_job or wasm_bytes.len > 512 * 1024)
        "768"
    else
        "384";
    var b_argv = [_:null]?[*:0]const u8{
        @ptrCast(&cfg.builder_bin),
        "--no-net",
        "--no-ports",
        "--mem",
        builder_mem,
        "--disk",
        job_img_z.ptr,
        null,
    };
    if (!runSubprocess(@ptrCast(&b_argv), null, !cfg.trace)) {
        if (cfg.trace) writeStderr("[wasm-exec-broker] sealed rekernel-wasm-builder failed\n");
        return -KW_ENOEXEC;
    }

    // 3. Read RKOUT001 output header + dyn.h + dyn.c from job.img.
    var out_hdr: wire.RkBuilderOutHdr = undefined;
    if (!preadAll(img_fd, out_off, @ptrCast(&out_hdr), @sizeOf(wire.RkBuilderOutHdr))) return -KW_EIO;
    if (!std.mem.eql(u8, &out_hdr.magic, &wire.BUILDER_OUT_MAGIC)) return -KW_ENOEXEC;
    if (out_hdr.status != 0) {
        if (cfg.trace and out_hdr.err_len > 0 and out_hdr.err_len < 4096) {
            var ebuf: [4096]u8 = undefined;
            if (preadAll(img_fd, out_off + @sizeOf(wire.RkBuilderOutHdr), &ebuf, out_hdr.err_len)) {
                writeStderr("[wasm-exec-broker] builder rejected wasm: ");
                writeStderr(ebuf[0..out_hdr.err_len]);
                writeStderr("\n");
            }
        }
        return if (out_hdr.status < 0) out_hdr.status else -KW_ENOEXEC;
    }
    if (out_hdr.hdr_len == 0 or out_hdr.code_len == 0) return -KW_ENOEXEC;
    if (@as(u64, out_hdr.hdr_len) + @as(u64, out_hdr.code_len) > out_cap - @sizeOf(wire.RkBuilderOutHdr)) return -KW_EIO;

    const h_raw = malloc(out_hdr.hdr_len) orelse return -KW_ENOMEM;
    defer free(h_raw);
    const c_raw = malloc(out_hdr.code_len) orelse return -KW_ENOMEM;
    defer free(c_raw);
    const h_slice: []u8 = @as([*]u8, @ptrCast(h_raw))[0..out_hdr.hdr_len];
    const c_slice: []u8 = @as([*]u8, @ptrCast(c_raw))[0..out_hdr.code_len];

    const h_off: u64 = @as(u64, out_off) + @sizeOf(wire.RkBuilderOutHdr);
    if (!preadAll(img_fd, h_off, h_slice.ptr, h_slice.len)) return -KW_EIO;
    if (!preadAll(img_fd, h_off + h_slice.len, c_slice.ptr, c_slice.len)) return -KW_EIO;

    // 4. Host defense-in-depth validation of generated dyn.h against narrow ABI allowlist!
    const h_info = wire.validateDynWasm2cHeaderWithOpts(h_slice, is_arm64_job) orelse {
        if (cfg.trace) writeStderr("[wasm-exec-broker] dyn.h failed narrow ABI validation\n");
        return -KW_EACCES;
    };
    abi_kind_out.* = @intCast(h_info.abi_kind);

    var glue_storage: [16384]u8 = undefined;
    const glue_src = generateDynGlueC(&glue_storage, h_info) orelse return -KW_EINVAL;

    if (!writeFileBytes(dyn_h_z.ptr, h_slice)) return -KW_EIO;
    if (!writeFileBytes(dyn_c_z.ptr, c_slice)) return -KW_EIO;
    if (!writeFileBytes(glue_c_z.ptr, glue_src)) return -KW_EIO;

    // 5. Compile dyn.c and dyn_glue.c inside OS-sandboxed C compiler children!
    var inc_flag_buf: [1040]u8 = undefined;
    const inc_flag_z = fmtZ(&inc_flag_buf, "-I{s}", .{inc_dir_z}) catch return -KW_EIO;
    var job_inc_buf: [1040]u8 = undefined;
    const job_inc_z = fmtZ(&job_inc_buf, "-I{s}", .{job_dir_z}) catch return -KW_EIO;

    if (cfg.trace) writeStderr("[wasm-exec-broker] compiling dyn.c inside OS-sandboxed cc...\n");
    const dyn_opt: [*:0]const u8 = if (c_slice.len > 2 * 1024 * 1024) "-O1" else "-O2";
    var c1_argv = [_:null]?[*:0]const u8{
        @ptrCast(&cfg.cc_bin),
        dyn_opt,
        "-w",
        "-DWASM_RT_TRAP_HANDLER=dyn_glue_trap_handler",
        inc_flag_z.ptr,
        job_inc_z.ptr,
        "-c",
        dyn_c_z.ptr,
        "-o",
        dyn_o_z.ptr,
        null,
    };
    if (!runSubprocess(@ptrCast(&c1_argv), job_dir_z.ptr, !cfg.trace)) return -KW_ENOEXEC;

    var c2_argv = [_:null]?[*:0]const u8{
        @ptrCast(&cfg.cc_bin),
        "-O2",
        "-w",
        "-fstack-protector-strong",
        "-DWASM_RT_TRAP_HANDLER=dyn_glue_trap_handler",
        inc_flag_z.ptr,
        job_inc_z.ptr,
        "-c",
        glue_c_z.ptr,
        "-o",
        glue_o_z.ptr,
        null,
    };
    if (!runSubprocess(@ptrCast(&c2_argv), job_dir_z.ptr, !cfg.trace)) return -KW_ENOEXEC;

    // 6. Link dyn.o + dyn_glue.o + trusted prebuilt libdynhost.a -> tmp_bin.
    var ld_argv = [_:null]?[*:0]const u8{
        @ptrCast(&cfg.cc_bin),
        "-O2",
        dyn_o_z.ptr,
        glue_o_z.ptr,
        dynhost_lib_z.ptr,
        "-lm",
        "-lpthread",
        "-o",
        tmp_bin_z.ptr,
        null,
    };
    if (!runSubprocess(@ptrCast(&ld_argv), null, !cfg.trace)) return -KW_ENOEXEC;

    // 7. Ad-hoc code sign on macOS arm64 (mandatory on Apple Silicon).
    if (is_macos) {
        var cs_argv = [_:null]?[*:0]const u8{
            "/usr/bin/codesign",
            "--force",
            "--sign",
            "-",
            tmp_bin_z.ptr,
            null,
        };
        if (!runSubprocess(@ptrCast(&cs_argv), null, !cfg.trace)) return -KW_EIO;
    }

    _ = chmod(tmp_bin_z.ptr, 0o755);
    if (c.rename(tmp_bin_z.ptr, cache_path_z) != 0) {
        // Another concurrent request may have populated the same SHA-256 entry; accept if present.
        if (!fileExecZ(cache_path_z)) return -KW_EIO;
    }
    return 0;
}

fn reapDeadChildren(cfg: *const ExecBrokerConfig, children: *[MAX_ACTIVE_CHILDREN]ActiveChild) void {
    while (true) {
        var st: c_int = 0;
        const pid = waitpid(-1, &st, c.W.NOHANG);
        if (pid <= 0) break;
        const clean_exit = ((st & 0x7f) == 0) and (((st >> 8) & 0xff) == 0);
        for (children, 0..) |*ch, idx| {
            if (ch.pid == pid) {
                const dead_off = ch.shm_off;
                const dead_len = ch.shm_len;
                ch.* = .{};
                // A clean exit (code 0) always ran finishChild() before _exit(0);
                // never touch dead_off since the guest may have already reused it!
                if (!clean_exit and dead_len > 0) {
                    var reused = false;
                    for (children, 0..) |other, oidx| {
                        if (oidx != idx and other.pid > 0 and other.shm_off == dead_off) {
                            reused = true;
                            break;
                        }
                    }
                    if (!reused) {
                        const mapped = c.mmap(null, dead_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, cfg.mem_fd, @intCast(dead_off));
                        if (mapped != c.MAP_FAILED) {
                            const hdr: *wire.RkDynShmHdr = @ptrCast(@alignCast(mapped));
                            const cur = @atomicLoad(u32, &hdr.state, .acquire);
                            if (cur != wire.DYN_STATE_CHILD_EXITED and cur != wire.DYN_STATE_CHILD_TRAPPED) {
                                hdr.exit_code = 137;
                                hdr.trap_code = -1;
                                @atomicStore(u32, &hdr.state, wire.DYN_STATE_CHILD_TRAPPED, .release);
                                _ = uk_meta_futex_wake32(@ptrCast(&hdr.state), 1);
                            }
                            _ = c.munmap(@alignCast(mapped), dead_len);
                        }
                    }
                }
                break;
            }
        }
    }
}

fn spawnDynChild(
    cfg: *const ExecBrokerConfig,
    cache_path_z: [*:0]const u8,
    shm_off: u64,
    shm_len: u32,
    children: *[MAX_ACTIVE_CHILDREN]ActiveChild,
) i32 {
    reapDeadChildren(cfg, children);
    var slot: ?usize = null;
    for (children, 0..) |ch, idx| {
        if (ch.pid == 0) {
            slot = idx;
            break;
        }
    }
    const sidx = slot orelse return -KW_EAGAIN;

    var off_buf: [32]u8 = undefined;
    var len_buf: [32]u8 = undefined;
    const off_z = fmtZ(&off_buf, "{d}", .{shm_off}) catch return -KW_EINVAL;
    const len_z = fmtZ(&len_buf, "{d}", .{shm_len}) catch return -KW_EINVAL;

    const pid = c.fork();
    if (pid < 0) return -KW_EAGAIN;
    if (pid == 0) {
        if (is_linux) {
            const PR_SET_PDEATHSIG: c_int = 1;
            _ = prctl(PR_SET_PDEATHSIG, @as(c_long, @intFromEnum(c.SIG.KILL)), @as(c_long, 0), @as(c_long, 0), @as(c_long, 0));
        }
        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(c.mode_t, 0));
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
            if (!cfg.trace) _ = c.dup2(devnull, 2);
            if (devnull > 2) _ = c.close(devnull);
        }
        // Pass ONLY mem_fd as FD 3 (non-CLOEXEC); close all other inherited FDs!
        if (cfg.mem_fd != 3) {
            if (c.dup2(cfg.mem_fd, 3) < 0) c._exit(126);
        }
        _ = c.fcntl(3, c.F.SETFD, @as(c_int, 0));
        var fd: c_int = 4;
        while (fd < 256) : (fd += 1) {
            _ = c.close(fd);
        }
        var argv = [_:null]?[*:0]const u8{
            cache_path_z,
            "--mem-fd",
            "3",
            "--shm-off",
            off_z.ptr,
            "--shm-len",
            len_z.ptr,
            null,
        };
        _ = execv(cache_path_z, @ptrCast(&argv));
        c._exit(127);
    }

    children[sidx] = .{ .pid = pid, .shm_off = shm_off, .shm_len = shm_len };
    return @intCast(sidx);
}

pub fn brokerLoop(sock_fd: c_int, cfg: ExecBrokerConfig) noreturn {
    var children: [MAX_ACTIVE_CHILDREN]ActiveChild = @splat(.{});
    var job_seq: u32 = 0;

    const os_tag = if (is_macos) "macos" else "linux";
    const arch_tag = if (builtin.cpu.arch == .aarch64) "arm64" else "amd64";

    while (true) {
        // Poll broker socket with 50 ms timeout so crashed children are reaped promptly.
        var pfd = [_]c.pollfd{.{ .fd = sock_fd, .events = c.POLL.IN, .revents = 0 }};
        const pr = c.poll(&pfd, 1, 50);
        reapDeadChildren(&cfg, &children);
        if (pr == 0) continue;
        if (pr < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            break;
        }
        if ((pfd[0].revents & (c.POLL.ERR | c.POLL.NVAL)) != 0) break;
        if ((pfd[0].revents & c.POLL.IN) == 0) {
            if ((pfd[0].revents & c.POLL.HUP) != 0) break;
            continue;
        }

        var req: wire.ExecBrokerReqHdr = undefined;
        if (!readAllFd(sock_fd, @ptrCast(&req), @sizeOf(wire.ExecBrokerReqHdr))) break;

        var resp: wire.ExecBrokerResp = .{ .status = -KW_EINVAL };

        if (!wire.validateExecBrokerReq(&req, cfg.ram_bytes, cfg.page_size)) {
            _ = writeAllFd(sock_fd, @ptrCast(&resp), @sizeOf(wire.ExecBrokerResp));
            break; // Framing desync if wasm_len untrusted
        }

        const raw_buf = malloc(req.wasm_len) orelse {
            resp.status = -KW_ENOMEM;
            _ = writeAllFd(sock_fd, @ptrCast(&resp), @sizeOf(wire.ExecBrokerResp));
            break;
        };
        defer free(raw_buf);
        const wasm_bytes: []u8 = @as([*]u8, @ptrCast(raw_buf))[0..req.wasm_len];
        if (!readAllFd(sock_fd, wasm_bytes.ptr, wasm_bytes.len)) break;

        const is_wasm = wasm_bytes.len >= 8 and std.mem.eql(u8, wasm_bytes[0..4], "\x00asm");
        const is_elf = wasm_bytes.len >= 64 and std.mem.eql(u8, wasm_bytes[0..4], "\x7fELF");
        if (!is_wasm and !is_elf) {
            resp.status = -KW_ENOEXEC;
            _ = writeAllFd(sock_fd, @ptrCast(&resp), @sizeOf(wire.ExecBrokerResp));
            continue;
        }
        if (is_wasm and !cfg.allow_wasm) {
            resp.status = -KW_EACCES;
            _ = writeAllFd(sock_fd, @ptrCast(&resp), @sizeOf(wire.ExecBrokerResp));
            continue;
        }
        if (is_elf and (!cfg.allow_arm64 or (req.flags & wire.EXEC_F_ALLOW_ARM64) == 0)) {
            resp.status = -KW_EACCES;
            _ = writeAllFd(sock_fd, @ptrCast(&resp), @sizeOf(wire.ExecBrokerResp));
            continue;
        }
        const builder_flags: u32 = if (is_elf) wire.BUILDER_F_ALLOW_ARM64 else 0;

        // Content-address by SHA-256(payload)!
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(wasm_bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);

        var cache_path_buf: [1200]u8 = undefined;
        const cache_path_z = fmtZ(&cache_path_buf, "{s}/v3-{s}-{s}-{s}", .{
            bufSlice(&cfg.cache_dir),
            os_tag,
            arch_tag,
            hex,
        }) catch {
            resp.status = -KW_EIO;
            _ = writeAllFd(sock_fd, @ptrCast(&resp), @sizeOf(wire.ExecBrokerResp));
            continue;
        };

        var cache_hit: u8 = 0;
        var abi_kind: u8 = 0;
        if (fileExecZ(cache_path_z.ptr)) {
            cache_hit = 1;
            if (cfg.trace) {
                var tbuf: [256]u8 = undefined;
                const ts = std.fmt.bufPrint(&tbuf, "[wasm-exec-broker] CACHE HIT sha256={s}\n", .{hex[0..16]}) catch "";
                writeStderr(ts);
            }
        } else {
            job_seq +%= 1;
            if (cfg.trace) {
                var tbuf: [256]u8 = undefined;
                const ts = std.fmt.bufPrint(&tbuf, "[wasm-exec-broker] CACHE MISS ({s}) sha256={s} ({d} bytes)\n", .{
                    if (is_elf) "arm64-elf" else "wasm",
                    hex[0..16],
                    wasm_bytes.len,
                }) catch "";
                writeStderr(ts);
            }
            const crc = compileWasmViaSandboxedBuilder(&cfg, wasm_bytes, cache_path_z.ptr, job_seq, builder_flags, &abi_kind);
            if (crc != 0) {
                resp.status = crc;
                _ = writeAllFd(sock_fd, @ptrCast(&resp), @sizeOf(wire.ExecBrokerResp));
                continue;
            }
        }

        const handle_rc = spawnDynChild(&cfg, cache_path_z.ptr, req.shm_off, req.shm_len, &children);
        if (handle_rc < 0) {
            resp.status = handle_rc;
        } else {
            resp.status = 0;
            resp.child_handle = @intCast(handle_rc);
            resp.cache_hit = cache_hit;
            resp.abi_kind = abi_kind;
        }
        _ = writeAllFd(sock_fd, @ptrCast(&resp), @sizeOf(wire.ExecBrokerResp));
    }

    // Container exited: kill all active dynamic children cleanly (zero orphans!).
    for (&children) |*ch| {
        if (ch.pid > 0) {
            _ = c.kill(ch.pid, c.SIG.KILL);
            _ = waitpid(ch.pid, null, 0);
            ch.pid = 0;
        }
    }
    _ = c.close(sock_fd);
    if (cfg.mem_fd >= 0) _ = c.close(cfg.mem_fd);
    c._exit(0);
}
