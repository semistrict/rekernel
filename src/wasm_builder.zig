// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Builds the sealed rekernel wasm2c builder sandbox (`rekernel-wasm-builder`)
// and the pre-compiled dynamic child host runtime (`libdynhost.a`) used by
// the opt-in `--enable-wasm-exec` compilation broker.
//
// Untrusted guest `.wasm` bytes are parsed, validated, and transpiled to C
// strictly INSIDE `rekernel-wasm-builder` (running Linux 7.3 + wabt wasm2c
// compiled to wasm64 under Wasm SFI + Seatbelt/seccomp-bpf + --no-net).

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const native = @import("native.zig");
const seal = @import("seal.zig");
const spec_mod = @import("spec.zig");

pub const BuildBuilderOptions = struct {
    kit_dir: ?[]const u8 = null,
    kernel_wasm: ?[]const u8 = null,
    emit_wasm: ?[]const u8 = null,
    repo_root: []const u8,
    out_dir: []const u8,
    opt: []const u8 = "O2",
    wasm2c: ?[]const u8 = null,
    wasm_ld: ?[]const u8 = null,
    wasm_clang: ?[]const u8 = null,
    cc: ?[]const u8 = null,
    snapshot: bool = false,
};

pub const BuildBuilderResult = struct {
    builder_path: []u8,
    dynhost_lib_path: []u8,
    builder_bytes: u64,
    dynhost_bytes: u64,
};

fn findZigLibDir(arena: std.mem.Allocator, io: std.Io, zig_bin: []const u8) ![]const u8 {
    const res = try std.process.run(arena, io, .{ .argv = &.{ zig_bin, "env" } });
    switch (res.term) {
        .exited => |code| if (code != 0) return error.ZigEnvFailed,
        else => return error.ZigEnvFailed,
    }
    const needle = ".lib_dir = \"";
    const start = (std.mem.indexOf(u8, res.stdout, needle) orelse return error.ZigLibDirNotFound) + needle.len;
    const end = std.mem.indexOfScalarPos(u8, res.stdout, start, '"') orelse return error.ZigLibDirNotFound;
    return res.stdout[start..end];
}

fn findWasmClangxx(arena: std.mem.Allocator, io: std.Io, repo_root: []const u8, override: ?[]const u8) ![]const u8 {
    if (override) |p| {
        if (std.mem.endsWith(u8, p, "clang")) {
            const pp = try std.fmt.allocPrint(arena, "{s}++", .{p});
            if (native.fileExists(io, pp)) return pp;
        }
        return p;
    }
    if (c.getenv("REKERNEL_WASM_CLANGXX")) |env_p| {
        const s = std.mem.span(env_p);
        if (s.len > 0) return try arena.dupe(u8, s);
    }
    if (c.getenv("REKERNEL_WASM_CLANG")) |env_p| {
        const s = std.mem.span(env_p);
        if (s.len > 0) {
            const pp = try std.fmt.allocPrint(arena, "{s}++", .{s});
            if (native.fileExists(io, pp)) return pp;
        }
    }
    const cands = [_][]const u8{
        try std.fmt.allocPrint(arena, "{s}/unkernel/vendor/toolchain/bin/clang++", .{repo_root}),
        "/usr/lib/llvm-22/bin/clang++",
        "/usr/lib/llvm-21/bin/clang++",
        "/usr/lib/llvm-19/bin/clang++",
        "/opt/homebrew/opt/llvm/bin/clang++",
        "clang++-22",
        "clang++-19",
        "clang++",
    };
    for (cands) |cand| {
        if (native.findInPath(arena, io, cand)) |found| return found;
    }
    return error.WasmClangxxNotFound;
}

fn findWasmLd(arena: std.mem.Allocator, io: std.Io, repo_root: []const u8, kit_dir: []const u8, override: ?[]const u8) ![]const u8 {
    if (override) |p| return p;
    if (c.getenv("REKERNEL_WASM_LD")) |env_p| {
        const s = std.mem.span(env_p);
        if (s.len > 0) return try arena.dupe(u8, s);
    }
    const cands = [_][]const u8{
        try std.fmt.allocPrint(arena, "{s}/bin/wasm-ld", .{kit_dir}),
        try std.fmt.allocPrint(arena, "{s}/unkernel/vendor/toolchain/bin/wasm-ld", .{repo_root}),
        "wasm-ld",
    };
    for (cands) |cand| {
        if (native.findInPath(arena, io, cand)) |found| return found;
    }
    return error.WasmLdNotFound;
}

const CompileJob = struct {
    argv: []const []const u8,
};

const PoolCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    jobs: []const CompileJob,
    next_idx: std.atomic.Value(usize),
    failed: std.atomic.Value(bool),
};

fn workerFn(ctx: *PoolCtx) void {
    while (true) {
        if (ctx.failed.load(.acquire)) return;
        const idx = ctx.next_idx.fetchAdd(1, .acq_rel);
        if (idx >= ctx.jobs.len) return;
        native.runChecked(ctx.gpa, ctx.io, ctx.jobs[idx].argv) catch {
            ctx.failed.store(true, .release);
            return;
        };
    }
}

fn runPool(gpa: std.mem.Allocator, a: std.mem.Allocator, io: std.Io, jobs: []const CompileJob) !void {
    if (jobs.len == 0) return;
    const cpu_count = std.Thread.getCpuCount() catch 4;
    const worker_count = @min(cpu_count, jobs.len);
    var ctx: PoolCtx = .{
        .gpa = gpa,
        .io = io,
        .jobs = jobs,
        .next_idx = std.atomic.Value(usize).init(0),
        .failed = std.atomic.Value(bool).init(false),
    };
    const threads = try a.alloc(std.Thread, worker_count);
    for (0..worker_count) |ti| {
        threads[ti] = try std.Thread.spawn(.{}, workerFn, .{&ctx});
    }
    for (threads) |t| t.join();
    if (ctx.failed.load(.acquire)) return error.CompileFailed;
}

const WABT_CONFIG_H =
    \\#ifndef WABT_CONFIG_H_
    \\#define WABT_CONFIG_H_
    \\#include <stdint.h>
    \\#include <stdlib.h>
    \\#include <stdio.h>
    \\#include <stdarg.h>
    \\#include <alloca.h>
    \\#include <unistd.h>
    \\#include <strings.h>
    \\#define WABT_VERSION_STRING "1.0.42-rekernel"
    \\#define HAVE_ALLOCA_H 1
    \\#define HAVE_UNISTD_H 1
    \\#define HAVE_SNPRINTF 1
    \\#define HAVE_SSIZE_T 1
    \\#define HAVE_STRCASECMP 1
    \\#define HAVE_WIN32_VT100 0
    \\#define WABT_BIG_ENDIAN 0
    \\#define HAVE_OPENSSL_SHA_H 0
    \\#define COMPILER_IS_CLANG 1
    \\#define COMPILER_IS_GNU 0
    \\#define COMPILER_IS_MSVC 0
    \\#define WITH_EXCEPTIONS 0
    \\#define SIZEOF_SIZE_T 8
    \\#define WABT_UNLIKELY(x) __builtin_expect(!!(x), 0)
    \\#define WABT_LIKELY(x) __builtin_expect(!!(x), 1)
    \\#define WABT_VECTORCALL
    \\#define WABT_PRINTF_FORMAT(format_arg, first_arg) __attribute__((format(printf, (format_arg), (first_arg))))
    \\#ifdef __cplusplus
    \\#define WABT_STATIC_ASSERT(x) static_assert((x), #x)
    \\#define PRIzd "zd"
    \\#define PRIzx "zx"
    \\#define wabt_snprintf snprintf
    \\#define wabt_vsnprintf vsnprintf
    \\double wabt_convert_uint64_to_double(uint64_t x);
    \\float wabt_convert_uint64_to_float(uint64_t x);
    \\double wabt_convert_int64_to_double(int64_t x);
    \\float wabt_convert_int64_to_float(int64_t x);
    \\#else
    \\#define WABT_STATIC_ASSERT(x) _Static_assert((x), #x)
    \\#endif
    \\#define WABT_UNREACHABLE abort()
    \\#endif
    \\
;

const LIBCXX_CONFIG_SITE =
    \\#ifndef _LIBCPP___CONFIG_SITE
    \\#define _LIBCPP___CONFIG_SITE
    \\#define _LIBCPP_ABI_VERSION 1
    \\#define _LIBCPP_ABI_NAMESPACE __1
    \\#define _LIBCPP_HAS_THREADS 0
    \\#define _LIBCPP_HAS_MONOTONIC_CLOCK 1
    \\#define _LIBCPP_HAS_TERMINAL 0
    \\#define _LIBCPP_HAS_MUSL_LIBC 1
    \\#define _LIBCPP_HAS_NO_EXCEPTIONS 1
    \\#define _LIBCPP_HAS_NO_RTTI 1
    \\#define _LIBCPP_HAS_FILESYSTEM 0
    \\#define _LIBCPP_HAS_LOCALIZATION 0
    \\#define _LIBCPP_HAS_WIDE_CHARACTERS 0
    \\#define _LIBCPP_HAS_UNICODE 1
    \\#define _LIBCPP_HAS_RANDOM_DEVICE 0
    \\#define _LIBCPP_HAS_TIME_ZONE_DATABASE 0
    \\#define _LIBCPP_HAS_EXPERIMENTAL_TZDB 0
    \\#define _LIBCPP_HARDENING_MODE_DEFAULT 2
    \\#define _LIBCPP_ASSERTION_SEMANTIC_DEFAULT 2
    \\#define _LIBCPP_AVAILABILITY_HAS_BAD_OPTIONAL_ACCESS 1
    \\#define _LIBCPP_AVAILABILITY_HAS_BAD_VARIANT_ACCESS 1
    \\#define _LIBCPP_AVAILABILITY_HAS_BAD_ANY_CAST 1
    \\#define _LIBCPP_AVAILABILITY_HAS_FILESYSTEM_LIBRARY 0
    \\#define _LIBCPP_AVAILABILITY_HAS_SYNC 0
    \\#define _LIBCPP_AVAILABILITY_HAS_ADDITIONAL_IOSTREAM_EXPLICIT_INSTANTIATIONS_1 0
    \\#define _LIBCPP_AVAILABILITY_HAS_TO_CHARS_FLOATING_POINT 1
    \\#define _LIBCPP_AVAILABILITY_HAS_VERBOSE_ABORT 1
    \\#define _LIBCPP_AVAILABILITY_HAS_PMR 0
    \\#define _LIBCPP_AVAILABILITY_HAS_INIT_PRIMARY_EXCEPTION 0
    \\#define _LIBCPP_AVAILABILITY_HAS_PRINT 0
    \\#define _LIBCPP_AVAILABILITY_HAS_TZDB 0
    \\#define _LIBCPP_AVAILABILITY_HAS_BAD_FUNCTION_CALL_KEY_FUNCTION 1
    \\#define _LIBCPP_AVAILABILITY_HAS_BAD_EXPECTED_ACCESS 1
    \\#define _LIBCPP_AVAILABILITY_HAS_FROM_CHARS_FLOATING_POINT 1
    \\#define _LIBCPP_PSTL_BACKEND_SERIAL
    \\#endif
    \\
;

const CXX_RUNTIME_STUBS_CC =
    \\#include <cstddef>
    \\#include <cstdint>
    \\#include <cstdlib>
    \\#include <cstdio>
    \\#include <cstring>
    \\#include <new>
    \\#include <string>
    \\#include <string_view>
    \\
    \\void* operator new(std::size_t n) {
    \\  if (n == 0) n = 1;
    \\  void* p = std::malloc(n);
    \\  if (!p) std::abort();
    \\  return p;
    \\}
    \\void* operator new[](std::size_t n) { return ::operator new(n); }
    \\void* operator new(std::size_t n, const std::nothrow_t&) noexcept {
    \\  if (n == 0) n = 1;
    \\  return std::malloc(n);
    \\}
    \\void* operator new[](std::size_t n, const std::nothrow_t&) noexcept {
    \\  if (n == 0) n = 1;
    \\  return std::malloc(n);
    \\}
    \\void* operator new(std::size_t n, std::align_val_t al) {
    \\  std::size_t a = static_cast<std::size_t>(al);
    \\  if (a < sizeof(void*)) a = sizeof(void*);
    \\  if (n == 0) n = a;
    \\  void* p = nullptr;
    \\  if (posix_memalign(&p, a, n) != 0 || !p) std::abort();
    \\  return p;
    \\}
    \\void* operator new[](std::size_t n, std::align_val_t al) { return ::operator new(n, al); }
    \\void operator delete(void* p) noexcept { std::free(p); }
    \\void operator delete[](void* p) noexcept { std::free(p); }
    \\void operator delete(void* p, std::size_t) noexcept { std::free(p); }
    \\void operator delete[](void* p, std::size_t) noexcept { std::free(p); }
    \\void operator delete(void* p, std::align_val_t) noexcept { std::free(p); }
    \\void operator delete[](void* p, std::align_val_t) noexcept { std::free(p); }
    \\void operator delete(void* p, std::size_t, std::align_val_t) noexcept { std::free(p); }
    \\void operator delete[](void* p, std::size_t, std::align_val_t) noexcept { std::free(p); }
    \\extern "C" void __cxa_pure_virtual(void) { std::abort(); }
    \\extern "C" void __cxa_deleted_virtual(void) { std::abort(); }
    \\extern "C" int __cxa_guard_acquire(unsigned long long* g) { return (*g == 0) ? 1 : 0; }
    \\extern "C" void __cxa_guard_release(unsigned long long* g) { *g = 1; }
    \\extern "C" void __cxa_guard_abort(unsigned long long*) {}
    \\extern "C" int __cxa_atexit(void (*)(void*), void*, void*) { return 0; }
    \\namespace std {
    \\  inline namespace __1 {
    \\    void __libcpp_verbose_abort(const char* fmt, ...) noexcept {
    \\      (void)fmt;
    \\      std::abort();
    \\    }
    \\    [[__gnu__::__pure__]] std::size_t __hash_memory(_LIBCPP_NOESCAPE const void* ptr, std::size_t size) noexcept {
    \\      const uint8_t* p = static_cast<const uint8_t*>(ptr);
    \\      std::size_t h = 14695981039346656037ULL;
    \\      for (std::size_t i = 0; i < size; i++) {
    \\        h ^= static_cast<std::size_t>(p[i]);
    \\        h *= 1099511628211ULL;
    \\      }
    \\      return h;
    \\    }
    \\    void __throw_bad_alloc() { std::abort(); }
    \\    void __throw_bad_array_new_length() { std::abort(); }
    \\    void __throw_bad_function_call() { std::abort(); }
    \\  }
    \\}
    \\
    \\// Standalone FIPS 180-4 SHA-256 for wabt::sha256 (avoids <iostream> dependency in picosha2).
    \\namespace wabt {
    \\static inline uint32_t rk_rotr(uint32_t x, uint32_t n) { return (x >> n) | (x << (32 - n)); }
    \\static void rk_sha256_block(uint32_t h[8], const uint8_t blk[64]) {
    \\  static const uint32_t k[64] = {
    \\    0x428a2f98u,0x71374491u,0xb5c0fbcfu,0xe9b5dba5u,0x3956c25bu,0x59f111f1u,0x923f82a4u,0xab1c5ed5u,
    \\    0xd807aa98u,0x12835b01u,0x243185beu,0x550c7dc3u,0x72be5d74u,0x80deb1feu,0x9bdc06a7u,0xc19bf174u,
    \\    0xe49b69c1u,0xefbe4786u,0x0fc19dc6u,0x240ca1ccu,0x2de92c6fu,0x4a7484aau,0x5cb0a9dcu,0x76f988dau,
    \\    0x983e5152u,0xa831c66du,0xb00327c8u,0xbf597fc7u,0xc6e00bf3u,0xd5a79147u,0x06ca6351u,0x14292967u,
    \\    0x27b70a85u,0x2e1b2138u,0x4d2c6dfcu,0x53380d13u,0x650a7354u,0x766a0abbu,0x81c2c92eu,0x92722c85u,
    \\    0xa2bfe8a1u,0xa81a664bu,0xc24b8b70u,0xc76c51a3u,0xd192e819u,0xd6990624u,0xf40e3585u,0x106aa070u,
    \\    0x19a4c116u,0x1e376c08u,0x2748774cu,0x34b0bcb5u,0x391c0cb3u,0x4ed8aa4au,0x5b9cca4fu,0x682e6ff3u,
    \\    0x748f82eeu,0x78a5636fu,0x84c87814u,0x8cc70208u,0x90befffau,0xa4506cebu,0xbef9a3f7u,0xc67178f2u
    \\  };
    \\  uint32_t w[64];
    \\  for (int i = 0; i < 16; i++) {
    \\    w[i] = ((uint32_t)blk[i*4] << 24) | ((uint32_t)blk[i*4+1] << 16) | ((uint32_t)blk[i*4+2] << 8) | (uint32_t)blk[i*4+3];
    \\  }
    \\  for (int i = 16; i < 64; i++) {
    \\    uint32_t s0 = rk_rotr(w[i-15], 7) ^ rk_rotr(w[i-15], 18) ^ (w[i-15] >> 3);
    \\    uint32_t s1 = rk_rotr(w[i-2], 17) ^ rk_rotr(w[i-2], 19) ^ (w[i-2] >> 10);
    \\    w[i] = w[i-16] + s0 + w[i-7] + s1;
    \\  }
    \\  uint32_t a=h[0], b=h[1], c=h[2], d=h[3], e=h[4], f=h[5], g=h[6], hh=h[7];
    \\  for (int i = 0; i < 64; i++) {
    \\    uint32_t S1 = rk_rotr(e, 6) ^ rk_rotr(e, 11) ^ rk_rotr(e, 25);
    \\    uint32_t ch = (e & f) ^ ((~e) & g);
    \\    uint32_t t1 = hh + S1 + ch + k[i] + w[i];
    \\    uint32_t S0 = rk_rotr(a, 2) ^ rk_rotr(a, 13) ^ rk_rotr(a, 22);
    \\    uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
    \\    uint32_t t2 = S0 + maj;
    \\    hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    \\  }
    \\  h[0]+=a; h[1]+=b; h[2]+=c; h[3]+=d; h[4]+=e; h[5]+=f; h[6]+=g; h[7]+=hh;
    \\}
    \\void sha256(std::string_view input, std::string& digest) {
    \\  uint32_t h[8] = {
    \\    0x6a09e667u,0xbb67ae85u,0x3c6ef372u,0xa54ff53au,0x510e527fu,0x9b05688cu,0x1f83d9abu,0x5be0cd19u
    \\  };
    \\  const uint8_t* p = reinterpret_cast<const uint8_t*>(input.data());
    \\  size_t len = input.size();
    \\  size_t i = 0;
    \\  while (i + 64 <= len) { rk_sha256_block(h, p + i); i += 64; }
    \\  uint8_t tail[128];
    \\  std::memset(tail, 0, sizeof(tail));
    \\  size_t rem = len - i;
    \\  if (rem) std::memcpy(tail, p + i, rem);
    \\  tail[rem] = 0x80;
    \\  size_t pad_len = (rem < 56) ? 64 : 128;
    \\  uint64_t bits = static_cast<uint64_t>(len) * 8ULL;
    \\  for (int j = 0; j < 8; j++) tail[pad_len - 1 - j] = static_cast<uint8_t>((bits >> (j * 8)) & 0xffu);
    \\  rk_sha256_block(h, tail);
    \\  if (pad_len == 128) rk_sha256_block(h, tail + 64);
    \\  digest.resize(32);
    \\  for (int j = 0; j < 8; j++) {
    \\    digest[j*4+0] = static_cast<char>((h[j] >> 24) & 0xffu);
    \\    digest[j*4+1] = static_cast<char>((h[j] >> 16) & 0xffu);
    \\    digest[j*4+2] = static_cast<char>((h[j] >> 8) & 0xffu);
    \\    digest[j*4+3] = static_cast<char>(h[j] & 0xffu);
    \\  }
    \\}
    \\}  // namespace wabt
    \\
;

/// Build pre-compiled trusted `libdynhost.a` (rekernel_dyn_host.o + wasm-rt-*.o)
/// so the Exec Broker links dynamically compiled .wasm binaries in ~50-150 ms.
pub fn buildDynHostLib(
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    out_lib_path: []const u8,
    cc_override: ?[]const u8,
    opt: []const u8,
) !u64 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const cc = try native.findCompiler(a, io, cc_override);
    const zig_bin = try native.findZig(a, io);

    const top_wabt_dir = try std.fmt.allocPrint(a, "{s}/wabt", .{repo_root});
    const runtime_dir = try std.fmt.allocPrint(a, "{s}/wasm2c", .{top_wabt_dir});
    const simde_dir = try std.fmt.allocPrint(a, "{s}/third_party/simde", .{top_wabt_dir});
    const host_src = try std.fmt.allocPrint(a, "{s}/runtime/rekernel_dyn_host.zig", .{repo_root});

    var rand_buf: [6]u8 = undefined;
    io.random(&rand_buf);
    const hex = std.fmt.bytesToHex(rand_buf, .lower);
    const tmp = try std.fmt.allocPrint(a, "{s}/rekernel-dynhost-{d}-{s}", .{ native.tempBase(), c.getpid(), hex });
    try std.Io.Dir.cwd().createDirPath(io, tmp);
    defer std.Io.Dir.cwd().deleteTree(io, tmp) catch {};

    var jobs: std.ArrayList(CompileJob) = .empty;
    var objs: std.ArrayList([]const u8) = .empty;

    // 1. Compile runtime/rekernel_dyn_host.zig -> dyn_host.o
    const dyn_host_o = try std.fmt.allocPrint(a, "{s}/dyn_host.o", .{tmp});
    const zopt: []const u8 = if (std.mem.eql(u8, opt, "O0")) "-ODebug" else "-OReleaseSafe";
    var zargv: std.ArrayList([]const u8) = .empty;
    try zargv.appendSlice(a, &.{
        zig_bin,
        "build-obj",
        "-fllvm",
        "-fno-stack-check",
        "-fstack-protector",
        zopt,
        try std.fmt.allocPrint(a, "-Mroot={s}", .{host_src}),
        "-lc",
        try std.fmt.allocPrint(a, "-femit-bin={s}", .{dyn_host_o}),
    });
    try jobs.append(a, .{ .argv = try zargv.toOwnedSlice(a) });
    try objs.append(a, dyn_host_o);

    // 1b. Compile runtime/a64_step.zig -> a64_step.o (cold fallback for AOT-lifted ARM64 ELFs)
    const a64_step_src = try std.fmt.allocPrint(a, "{s}/runtime/a64_step.zig", .{repo_root});
    const a64_step_o = try std.fmt.allocPrint(a, "{s}/a64_step.o", .{tmp});
    var a64_argv: std.ArrayList([]const u8) = .empty;
    try a64_argv.appendSlice(a, &.{
        zig_bin,
        "build-obj",
        "-fllvm",
        "-fno-stack-check",
        "-fstack-protector",
        zopt,
        try std.fmt.allocPrint(a, "-Mroot={s}", .{a64_step_src}),
        "-lc",
        try std.fmt.allocPrint(a, "-femit-bin={s}", .{a64_step_o}),
    });
    try jobs.append(a, .{ .argv = try a64_argv.toOwnedSlice(a) });
    try objs.append(a, a64_step_o);

    // 2. Compile wabt wasm-rt-*.c (compiled with WASM_RT_TRAP_HANDLER=dyn_glue_trap_handler)
    //    and runtime/dyn_sys_shims.c (env.kw_sys_* -> env.kw_uk_syscall forwarders).
    const dyn_shims_c = try std.fmt.allocPrint(a, "{s}/runtime/dyn_sys_shims.c", .{repo_root});
    const rt_files = [_][]const u8{
        try std.fmt.allocPrint(a, "{s}/wasm-rt-impl.c", .{runtime_dir}),
        try std.fmt.allocPrint(a, "{s}/wasm-rt-mem-impl.c", .{runtime_dir}),
        try std.fmt.allocPrint(a, "{s}/wasm-rt-exceptions-impl.c", .{runtime_dir}),
        dyn_shims_c,
    };
    for (rt_files, 0..) |src, i| {
        const obj = try std.fmt.allocPrint(a, "{s}/rt_{d}.o", .{ tmp, i });
        var cargv: std.ArrayList([]const u8) = .empty;
        try cargv.appendSlice(a, &.{
            cc,
            try std.fmt.allocPrint(a, "-{s}", .{opt}),
            "-fstack-protector-strong",
            "-ftrivial-auto-var-init=zero",
            "-DWASM_RT_TRAP_HANDLER=dyn_glue_trap_handler",
            try std.fmt.allocPrint(a, "-I{s}", .{runtime_dir}),
        });
        try cargv.appendSlice(a, &native.wasm_rt_defines);
        if (native.fileExists(io, simde_dir)) {
            try cargv.append(a, try std.fmt.allocPrint(a, "-I{s}", .{simde_dir}));
        }
        if (builtin.os.tag == .macos) {
            try cargv.append(a, "-Wno-deprecated-declarations");
        }
        try cargv.appendSlice(a, &.{ "-c", src, "-o", obj });
        try jobs.append(a, .{ .argv = try cargv.toOwnedSlice(a) });
        try objs.append(a, obj);
    }

    try runPool(gpa, a, io, jobs.items);

    if (std.fs.path.dirname(out_lib_path)) |parent| {
        if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    std.Io.Dir.cwd().deleteFile(io, out_lib_path) catch {};

    var ar_argv: std.ArrayList([]const u8) = .empty;
    try ar_argv.appendSlice(a, &.{ "ar", "rcs", out_lib_path });
    try ar_argv.appendSlice(a, objs.items);
    try native.runChecked(a, io, ar_argv.items);

    const st = try std.Io.Dir.cwd().statFile(io, out_lib_path, .{});
    return st.size;
}

/// Build the sealed `rekernel-wasm-builder` unikernel + `libdynhost.a`.
pub fn buildWasmBuilder(gpa: std.mem.Allocator, io: std.Io, opts: BuildBuilderOptions) !BuildBuilderResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const wabt_dir = try std.fmt.allocPrint(a, "{s}/wabt", .{opts.repo_root});
    const out_dir_abs = try std.fs.path.resolve(a, &.{opts.out_dir});
    try std.Io.Dir.cwd().createDirPath(io, out_dir_abs);
    const builder_out = try std.fmt.allocPrint(a, "{s}/rekernel-wasm-builder", .{out_dir_abs});

    var sspec: spec_mod.UnikernelSpec = .{
        .name = "rekernel-wasm-builder",
        .memory_mib = 384,
        .snapshot = opts.snapshot,
    };

    var tmp_to_clean: ?[]const u8 = null;
    defer if (tmp_to_clean) |td| std.Io.Dir.cwd().deleteTree(io, td) catch {};

    if (opts.kernel_wasm) |kw| {
        sspec.kernel_wasm = try std.fs.path.resolve(a, &.{kw});
    } else {
        const kit_dir = try std.fs.path.resolve(a, &.{opts.kit_dir orelse return error.UnikernelKitNotFound});
        const sysroot_inc = try std.fmt.allocPrint(a, "{s}/sysroot/include", .{kit_dir});
        const kit_json_path = try std.fmt.allocPrint(a, "{s}/kernel/link-kit.json", .{kit_dir});
        if (!native.fileExists(io, kit_json_path)) return error.UnikernelKitNotFound;
        const kit_json = try std.Io.Dir.cwd().readFileAlloc(io, kit_json_path, a, .unlimited);
        const is_smp = std.mem.indexOf(u8, kit_json, "--shared-memory") != null;

        const zig_bin = try native.findZig(a, io);
        const zig_lib = try findZigLibDir(a, io, zig_bin);
        const clangxx = try findWasmClangxx(a, io, opts.repo_root, opts.wasm_clang);
        const wasm_ld = try findWasmLd(a, io, opts.repo_root, kit_dir, opts.wasm_ld);

        const wabt_inc = try std.fmt.allocPrint(a, "{s}/include", .{wabt_dir});
        const picosha2_inc = try std.fmt.allocPrint(a, "{s}/third_party/picosha2", .{wabt_dir});
        const runtime_inc = try std.fmt.allocPrint(a, "{s}/runtime", .{opts.repo_root});
        const libcxx_inc = try std.fmt.allocPrint(a, "{s}/libcxx/include", .{zig_lib});

        // Ensure wabt prebuilt C writer templates exist (generate via cmake or check existing).
        const prebuilt_probe = try std.fmt.allocPrint(a, "{s}/src/prebuilt/wasm2c_header_top.cc", .{wabt_dir});
        if (!native.fileExists(io, prebuilt_probe)) {
            return error.WabtPrebuiltTemplatesMissing;
        }

        var rand_buf: [6]u8 = undefined;
        io.random(&rand_buf);
        const hex = std.fmt.bytesToHex(rand_buf, .lower);
        const tmp = try std.fmt.allocPrint(a, "{s}/rekernel-w2cbld-{d}-{s}", .{ native.tempBase(), c.getpid(), hex });
        const gen_wabt_inc = try std.fmt.allocPrint(a, "{s}/gen_inc/wabt", .{tmp});
        try std.Io.Dir.cwd().createDirPath(io, gen_wabt_inc);
        tmp_to_clean = tmp;

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/config.h", .{gen_wabt_inc}),
        .data = WABT_CONFIG_H,
    });
    const cfg_site_path = try std.fmt.allocPrint(a, "{s}/__config_site", .{tmp});
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = cfg_site_path,
        .data = LIBCXX_CONFIG_SITE,
    });
    const stubs_cc = try std.fmt.allocPrint(a, "{s}/cxx_stubs.cc", .{tmp});
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = stubs_cc,
        .data = CXX_RUNTIME_STUBS_CC,
    });

    const wabt_cc_sources = [_][]const u8{
        "src/apply-names.cc",
        "src/binary.cc",
        "src/binary-reader.cc",
        "src/binary-reader-ir.cc",
        "src/binary-reader-logging.cc",
        "src/binding-hash.cc",
        "src/c-writer.cc",
        "src/color.cc",
        "src/common.cc",
        "src/config.cc",
        "src/error-formatter.cc",
        "src/expr-visitor.cc",
        "src/feature.cc",
        "src/filenames.cc",
        "src/generate-names.cc",
        "src/ir.cc",
        "src/ir-util.cc",
        "src/leb128.cc",
        "src/lexer-source.cc",
        "src/lexer-source-line-finder.cc",
        "src/literal.cc",
        "src/opcode.cc",
        "src/option-parser.cc",
        "src/shared-validator.cc",
        "src/stream.cc",
        "src/tracing.cc",
        "src/type-checker.cc",
        "src/utf8.cc",
        "src/validator.cc",
        "src/prebuilt/wasm2c_header_top.cc",
        "src/prebuilt/wasm2c_header_bottom.cc",
        "src/prebuilt/wasm2c_source_includes.cc",
        "src/prebuilt/wasm2c_source_declarations.cc",
        "src/prebuilt/wasm2c_simd_source_declarations.cc",
        "src/prebuilt/wasm2c_atomicops_source_declarations.cc",
    };

    var common_cxx: std.ArrayList([]const u8) = .empty;
    try common_cxx.appendSlice(a, &.{
        clangxx,
        "--target=wasm64-unknown-unknown",
        try std.fmt.allocPrint(a, "-{s}", .{opts.opt}),
        "-std=c++20",
        "-fno-exceptions",
        "-fno-rtti",
        "-mbulk-memory",
        "-msimd128",
        "-mtail-call",
        "-mextended-const",
        "-fno-stack-protector",
        "-D__linux__",
        "-D__unix__",
        "-D_LIBCPP_DISABLE_AVAILABILITY",
        "-Wno-deprecated-declarations",
        "-Wno-unused-parameter",
        "-nostdinc++",
        "-nostdlibinc",
        "-include",
        cfg_site_path,
        "-I",
        try std.fmt.allocPrint(a, "{s}/gen_inc", .{tmp}),
        "-I",
        wabt_inc,
        "-I",
        picosha2_inc,
        "-I",
        runtime_inc,
        "-isystem",
        libcxx_inc,
        "-isystem",
        sysroot_inc,
    });
    if (is_smp) {
        try common_cxx.appendSlice(a, &.{ "-matomics", "-pthread" });
    }

    var jobs: std.ArrayList(CompileJob) = .empty;
    var objs: std.ArrayList([]const u8) = .empty;

    for (wabt_cc_sources, 0..) |rel, idx| {
        const src = try std.fmt.allocPrint(a, "{s}/{s}", .{ wabt_dir, rel });
        const obj = try std.fmt.allocPrint(a, "{s}/wabt_{d}.o", .{ tmp, idx });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, common_cxx.items);
        try argv.appendSlice(a, &.{ "-c", src, "-o", obj });
        try jobs.append(a, .{ .argv = try argv.toOwnedSlice(a) });
        try objs.append(a, obj);
    }

    // Compile opcode-code-table.c as C.
    {
        const clang_c = if (std.mem.endsWith(u8, clangxx, "++"))
            clangxx[0 .. clangxx.len - 2]
        else
            clangxx;
        const src = try std.fmt.allocPrint(a, "{s}/src/opcode-code-table.c", .{wabt_dir});
        const obj = try std.fmt.allocPrint(a, "{s}/opcode_table.o", .{tmp});
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            clang_c,
            "--target=wasm64-unknown-unknown",
            try std.fmt.allocPrint(a, "-{s}", .{opts.opt}),
            "-mbulk-memory",
            "-msimd128",
            "-mtail-call",
            "-mextended-const",
            "-fno-stack-protector",
            "-D__linux__",
            "-D__unix__",
            "-I",
            try std.fmt.allocPrint(a, "{s}/gen_inc", .{tmp}),
            "-I",
            wabt_inc,
            "-isystem",
            sysroot_inc,
        });
        if (is_smp) try argv.appendSlice(a, &.{ "-matomics", "-pthread" });
        try argv.appendSlice(a, &.{ "-c", src, "-o", obj });
        try jobs.append(a, .{ .argv = try argv.toOwnedSlice(a) });
        try objs.append(a, obj);
    }

    // Compile builder app + C++ runtime stubs.
    const app_sources = [_][]const u8{
        try std.fmt.allocPrint(a, "{s}/runtime/wasm2c_builder_app.cc", .{opts.repo_root}),
        stubs_cc,
    };
    for (app_sources, 0..) |src, idx| {
        const obj = try std.fmt.allocPrint(a, "{s}/app_{d}.o", .{ tmp, idx });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, common_cxx.items);
        try argv.appendSlice(a, &.{ "-c", src, "-o", obj });
        try jobs.append(a, .{ .argv = try argv.toOwnedSlice(a) });
        try objs.append(a, obj);
    }

    // Compile pure-Zig flat-memory A64 ELF -> Wasm64 AOT lifter into wasm64 object.
    {
        const a64_aot_src = try std.fmt.allocPrint(a, "{s}/runtime/a64_aot.zig", .{opts.repo_root});
        const a64_aot_o = try std.fmt.allocPrint(a, "{s}/a64_aot.o", .{tmp});
        const mcpu: []const u8 = if (is_smp)
            "-mcpu=generic+bulk_memory+mutable_globals+sign_ext+nontrapping_fptoint+atomics"
        else
            "-mcpu=generic+bulk_memory+mutable_globals+sign_ext+nontrapping_fptoint";
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            zig_bin,
            "build-obj",
            "-target",
            "wasm64-freestanding",
            mcpu,
            "-OReleaseSmall",
            "-fstrip",
            "-fno-stack-protector",
            try std.fmt.allocPrint(a, "-Mroot={s}", .{a64_aot_src}),
            try std.fmt.allocPrint(a, "-femit-bin={s}", .{a64_aot_o}),
        });
        try jobs.append(a, .{ .argv = try argv.toOwnedSlice(a) });
        try objs.append(a, a64_aot_o);
    }

    // Compile minimal libcxx runtime sources needed by std::string / std::unordered_map.
    const libcxx_srcs = [_][]const u8{
        "libcxx/src/hash.cpp",
        "libcxx/src/string.cpp",
    };
    const libcxx_src_inc = try std.fmt.allocPrint(a, "{s}/libcxx/src", .{zig_lib});
    for (libcxx_srcs, 0..) |rel, idx| {
        const src = try std.fmt.allocPrint(a, "{s}/{s}", .{ zig_lib, rel });
        if (!native.fileExists(io, src)) continue;
        const obj = try std.fmt.allocPrint(a, "{s}/libcxx_{d}.o", .{ tmp, idx });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, common_cxx.items);
        try argv.appendSlice(a, &.{
            "-D_LIBCPP_BUILDING_LIBRARY",
            "-I",
            libcxx_src_inc,
            "-c",
            src,
            "-o",
            obj,
        });
        try jobs.append(a, .{ .argv = try argv.toOwnedSlice(a) });
        try objs.append(a, obj);
    }

    try runPool(gpa, a, io, jobs.items);

    // Relocatable link into a single wasm64 app object.
    const builder_app_o = try std.fmt.allocPrint(a, "{s}/wasm2c_builder_app.o", .{tmp});
    var ld_argv: std.ArrayList([]const u8) = .empty;
    try ld_argv.appendSlice(a, &.{ wasm_ld, "-mwasm64", "-r", "--strip-debug" });
    if (is_smp) try ld_argv.append(a, "--no-check-features");
    try ld_argv.appendSlice(a, objs.items);
    try ld_argv.appendSlice(a, &.{ "-o", builder_app_o });
    try native.runChecked(a, io, ld_argv.items);

        sspec.kit_dir = kit_dir;
        // Its programs come from a broker outside of the guest, and need no address spaces in there.
        sspec.fuse = .always;
        try sspec.apps.append(a, .{
            .name = "wasm2c-builder",
            .guest_path = "/usr/bin/wasm2c-builder",
            .path = builder_app_o,
        });
        sspec.entrypoint = &.{"/usr/bin/wasm2c-builder"};
    }

    const sealed = try seal.sealUnikernel(gpa, io, .{
        .spec = sspec,
        .repo_root = opts.repo_root,
        .output = builder_out,
        .emit_wasm = opts.emit_wasm,
        .opt = opts.opt,
        .wasm2c = opts.wasm2c,
        .wasm_ld = opts.wasm_ld,
        .wasm_clang = opts.wasm_clang,
        .cc = opts.cc,
        .snapshot = opts.snapshot,
    });
    defer gpa.free(sealed.output_path);
    if (sealed.header_path) |h| gpa.free(h);

    // Build libdynhost.a alongside the builder!
    const dynhost_lib = try std.fmt.allocPrint(a, "{s}/libdynhost.a", .{out_dir_abs});
    const dynhost_bytes = try buildDynHostLib(gpa, io, opts.repo_root, dynhost_lib, opts.cc, opts.opt);

    // Copy wabt/wasm2c headers alongside libdynhost.a so broker is self-contained.
    const dst_inc = try std.fmt.allocPrint(a, "{s}/include", .{out_dir_abs});
    try std.Io.Dir.cwd().createDirPath(io, dst_inc);
    const hdr_files = [_][]const u8{
        "wasm-rt.h",
        "wasm-rt-impl.h",
        "wasm-rt-exceptions.h",
    };
    for (hdr_files) |hf| {
        const src_h = try std.fmt.allocPrint(a, "{s}/wasm2c/{s}", .{ wabt_dir, hf });
        const dst_h = try std.fmt.allocPrint(a, "{s}/{s}", .{ dst_inc, hf });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src_h, a, .unlimited);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst_h, .data = bytes });
    }
    const wire_h_src = try std.fmt.allocPrint(a, "{s}/runtime/dyn_exec_wire.h", .{opts.repo_root});
    const wire_h_dst = try std.fmt.allocPrint(a, "{s}/dyn_exec_wire.h", .{dst_inc});
    const wire_bytes = try std.Io.Dir.cwd().readFileAlloc(io, wire_h_src, a, .unlimited);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wire_h_dst, .data = wire_bytes });

    // Copy SIMDe headers if present so Go/Zig/Rust Wasm modules using SIMD128 compile cleanly.
    const simde_src = try std.fmt.allocPrint(a, "{s}/third_party/simde/simde", .{wabt_dir});
    if (native.fileExists(io, simde_src)) {
        const simde_dst = try std.fmt.allocPrint(a, "{s}/simde", .{dst_inc});
        copyDirTree(a, io, simde_src, simde_dst) catch {};
    }

    return .{
        .builder_path = try gpa.dupe(u8, builder_out),
        .dynhost_lib_path = try gpa.dupe(u8, dynhost_lib),
        .builder_bytes = sealed.binary_bytes,
        .dynhost_bytes = dynhost_bytes,
    };
}

fn copyDirTree(a: std.mem.Allocator, io: std.Io, src_dir: []const u8, dst_dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dst_dir);
    var dir = try std.Io.Dir.cwd().openDir(io, src_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        const sp = try std.fmt.allocPrint(a, "{s}/{s}", .{ src_dir, ent.name });
        const dp = try std.fmt.allocPrint(a, "{s}/{s}", .{ dst_dir, ent.name });
        if (ent.kind == .directory) {
            try copyDirTree(a, io, sp, dp);
        } else if (ent.kind == .file) {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, sp, a, .unlimited);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dp, .data = bytes });
        }
    }
}
