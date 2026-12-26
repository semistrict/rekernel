// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Pure-Zig wasm2c AOT compiler driver: transpiles wasm64 Linux kernels to
// sharded C, compiles shards in parallel across CPU cores, and links native
// Mach-O/ELF executables (normal, builder, or snapshot-baked) or .a libraries.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const a64_aot = @import("a64_aot");
const jit_cache = @import("jit_cache.zig");
const obj_cache = @import("obj_cache.zig");
const wasm = @import("wasm.zig");

pub const NativeBuildOptions = struct {
    wasm_path: []const u8,
    output_path: []const u8,
    repo_root: []const u8,
    host_src: []const u8,
    initrd_bytes: ?[]const u8 = null,
    cmdline: []const u8 = "console=hvc0 quiet",
    ports: []const u8 = "",
    memory_mib: u32 = 128,
    /// When set, embeds RKSNAP01 post-boot snapshot instead of initrd/cmdline.
    snapshot_blob: ?[]const u8 = null,
    /// When set, statically lifts a static ARM64 ELF binary to Wasm64 via `a64_aot`
    /// and fuses it directly with Linux 7.3's `kw_uk_syscall` (zero `kwemu`).
    arm64_app_path: ?[]const u8 = null,
    binary_name: []const u8 = "rekernel-box",
    opt: []const u8 = "O3",
    shards: ?u32 = null,
    lto: bool = false,
    lib: bool = false,
    strip: bool = false,
    pgo_generate: ?[]const u8 = null,
    pgo_use: ?[]const u8 = null,
    deterministic_fuel: bool = false,
    jit_cache: ?[]const u8 = null,
    wasm2c_override: ?[]const u8 = null,
    cc_override: ?[]const u8 = null,
    /// Print a per-phase wall-clock breakdown to stderr.
    timings: bool = false,
    /// Content-addressed object cache for kernel shard + runtime compiles
    /// (see `obj_cache.zig`); null disables it.
    obj_cache_dir: ?[]const u8 = null,
};

pub const NativeBuildResult = struct {
    output_path: []u8,
    header_path: ?[]u8 = null,
    binary_bytes: u64,
    shards: u32,
    jit_baked: usize = 0,
    jit_obj_hits: usize = 0,
    jit_obj_compiled: usize = 0,
};

pub fn fileExists(io: std.Io, p: []const u8) bool {
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

pub fn findInPath(gpa: std.mem.Allocator, io: std.Io, name: []const u8) ?[]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        if (fileExists(io, name)) return gpa.dupe(u8, name) catch null;
        return null;
    }
    if (c.getenv("PATH")) |path_c| {
        const path_env = std.mem.span(path_c);
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name }) catch continue;
            if (fileExists(io, full)) return full;
            gpa.free(full);
        }
    }
    return null;
}

pub fn findCompiler(gpa: std.mem.Allocator, io: std.Io, override: ?[]const u8) ![]u8 {
    if (override) |cc| return findInPath(gpa, io, cc) orelse error.NoCompilerFound;
    if (c.getenv("CC")) |cc_c| {
        const s = std.mem.span(cc_c);
        if (s.len > 0) {
            if (findInPath(gpa, io, s)) |found| return found;
        }
    }
    const cands = [_][]const u8{ "/usr/lib/llvm-22/bin/clang", "clang", "gcc", "cc" };
    for (cands) |cand| {
        if (findInPath(gpa, io, cand)) |found| return found;
    }
    return error.NoCompilerFound;
}

/// Whether `cc` is a Clang, which its name need not tell: only Clang defines `__clang__`.
fn isClang(gpa: std.mem.Allocator, io: std.Io, cc: []const u8) bool {
    const res = std.process.run(gpa, io, .{ .argv = &.{ cc, "-dM", "-E", "-x", "c", "/dev/null" } }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return std.mem.indexOf(u8, res.stdout, "#define __clang__ ") != null;
}

pub fn findLld(gpa: std.mem.Allocator, io: std.Io, cc: []const u8) ?[]u8 {
    if (c.getenv("REKERNEL_LLD")) |env_c| {
        const s = std.mem.span(env_c);
        if (s.len > 0 and fileExists(io, s)) return gpa.dupe(u8, s) catch null;
    }
    if (std.fs.path.dirname(cc)) |cc_dir| {
        const sibling = std.fmt.allocPrint(gpa, "{s}/ld.lld", .{cc_dir}) catch null;
        if (sibling) |p| {
            if (fileExists(io, p)) return p;
            gpa.free(p);
        }
    }
    const cands = [_][]const u8{ "ld.lld", "/usr/lib/llvm-22/bin/ld.lld" };
    for (cands) |cand| {
        if (findInPath(gpa, io, cand)) |found| return found;
    }
    return null;
}

pub fn findProfdata(gpa: std.mem.Allocator, io: std.Io, cc: []const u8) ?[]u8 {
    if (c.getenv("REKERNEL_LLVM_PROFDATA")) |env_c| {
        const s = std.mem.span(env_c);
        if (s.len > 0 and fileExists(io, s)) return gpa.dupe(u8, s) catch null;
    }
    if (builtin.os.tag == .macos) {
        if (findInPath(gpa, io, "xcrun")) |found| return found;
    }
    if (std.fs.path.dirname(cc)) |cc_dir| {
        const sibling = std.fmt.allocPrint(gpa, "{s}/llvm-profdata", .{cc_dir}) catch null;
        if (sibling) |p| {
            if (fileExists(io, p)) return p;
            gpa.free(p);
        }
    }
    const cands = [_][]const u8{ "/usr/lib/llvm-22/bin/llvm-profdata", "llvm-profdata-22", "llvm-profdata" };
    for (cands) |cand| {
        if (findInPath(gpa, io, cand)) |found| return found;
    }
    return null;
}

pub fn findZig(gpa: std.mem.Allocator, io: std.Io) ![]u8 {
    if (c.getenv("REKERNEL_ZIG")) |z| {
        const s = std.mem.span(z);
        if (s.len > 0) return try gpa.dupe(u8, s);
    }
    if (findInPath(gpa, io, "zig")) |found| return found;
    const fallbacks = [_][]const u8{ "/opt/homebrew/bin/zig", "/usr/local/bin/zig", "/usr/bin/zig" };
    for (fallbacks) |cand| {
        if (fileExists(io, cand)) return try gpa.dupe(u8, cand);
    }
    return error.ZigNotFound;
}

pub fn findWasm2c(gpa: std.mem.Allocator, io: std.Io, repo_root: []const u8, override: ?[]const u8) ![]u8 {
    if (override) |p| {
        if (!fileExists(io, p)) return error.Wasm2cNotFound;
        return try gpa.dupe(u8, p);
    }
    const candidates = [_][]const u8{
        "wabt/build/wasm2c",
        "unkernel/vendor/build/wabt/wasm2c",
    };
    for (candidates) |rel| {
        const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ repo_root, rel });
        if (fileExists(io, p)) return p;
        gpa.free(p);
    }

    if (findInPath(gpa, io, "wasm2c")) |p| return p;
    return error.Wasm2cNotFound;
}

fn wasmOptVersion(gpa: std.mem.Allocator, io: std.Io, bin: []const u8) u32 {
    const res = std.process.run(gpa, io, .{ .argv = &.{ bin, "--version" } }) catch return 0;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const out = if (res.stdout.len > 0) res.stdout else res.stderr;
    if (std.mem.indexOf(u8, out, "version ")) |idx| {
        const rest = out[idx + 8 ..];
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        if (end > 0) return std.fmt.parseInt(u32, rest[0..end], 10) catch 0;
    }
    return 0;
}

pub fn findWasmOpt(gpa: std.mem.Allocator, io: std.Io, override: ?[]const u8) ![]u8 {
    if (override) |p| {
        if (!fileExists(io, p)) return error.WasmOptNotFound;
        return try gpa.dupe(u8, p);
    }
    var cands: std.ArrayList([]u8) = .empty;
    defer {
        for (cands.items) |p| gpa.free(p);
        cands.deinit(gpa);
    }
    const static_cands = [_][]const u8{
        "/opt/homebrew/bin/wasm-opt",
        "/usr/local/bin/wasm-opt",
        "/usr/bin/wasm-opt",
    };
    for (static_cands) |cand| {
        if (fileExists(io, cand)) try cands.append(gpa, try gpa.dupe(u8, cand));
    }
    if (std.Io.Dir.cwd().openDir(io, "/opt/homebrew/Cellar/binaryen", .{ .iterate = true })) |dir_val| {
        var dir = dir_val;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |ent| {
            const p = std.fmt.allocPrint(gpa, "/opt/homebrew/Cellar/binaryen/{s}/bin/wasm-opt", .{ent.name}) catch continue;
            if (fileExists(io, p)) {
                try cands.append(gpa, p);
            } else {
                gpa.free(p);
            }
        }
    } else |_| {}
    if (findInPath(gpa, io, "wasm-opt")) |p| {
        try cands.append(gpa, p);
    }

    var best_idx: ?usize = null;
    var best_ver: u32 = 0;
    for (cands.items, 0..) |cand, i| {
        const ver = wasmOptVersion(gpa, io, cand);
        if (best_idx == null or ver > best_ver) {
            best_idx = i;
            best_ver = ver;
        }
    }
    if (best_idx) |idx| {
        return try gpa.dupe(u8, cands.items[idx]);
    }
    return error.WasmOptNotFound;
}

pub fn runCheckedInDir(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: ?[]const u8) !void {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = if (cwd) |dir| .{ .path = dir } else .inherit,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    if (res.stderr.len > 0) {
        _ = std.Io.File.stderr().writeStreamingAll(io, res.stderr) catch {};
    }
    return error.SubprocessFailed;
}

pub fn runChecked(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    return runCheckedInDir(gpa, io, argv, null);
}

fn cEscapeString(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '"' => try out.appendSlice(gpa, "\\\""),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => try out.append(gpa, ch),
        }
    }
    try out.append(gpa, '"');
    return try out.toOwnedSlice(gpa);
}

pub fn tempBase() []const u8 {
    if (c.getenv("TMPDIR")) |td| {
        const s = std.mem.span(td);
        if (s.len > 0) return std.mem.trimEnd(u8, s, "/");
    }
    return "/tmp";
}

fn makeTempDir(gpa: std.mem.Allocator, io: std.Io, prefix: []const u8) ![]u8 {
    var rand_buf: [6]u8 = undefined;
    io.random(&rand_buf);
    const hex = std.fmt.bytesToHex(rand_buf, .lower);
    const dir = try std.fmt.allocPrint(gpa, "{s}/{s}-{d}-{s}", .{ tempBase(), prefix, c.getpid(), hex });
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

fn buildIncbinAsm(gpa: std.mem.Allocator, sym: []const u8, bin_path: []const u8) ![]u8 {
    const escaped = try cEscapeString(gpa, bin_path);
    defer gpa.free(escaped);
    if (builtin.os.tag == .macos) {
        return std.fmt.allocPrint(gpa,
            \\.section __TEXT,__const
            \\.globl _{s}
            \\.p2align 4
            \\_{s}:
            \\    .incbin {s}
            \\
        , .{ sym, sym, escaped });
    }
    return std.fmt.allocPrint(gpa,
        \\.section .rodata
        \\.globl {s}
        \\.p2align 4
        \\{s}:
        \\    .incbin {s}
        \\.section .note.GNU-stack,"",@progbits
        \\
    , .{ sym, sym, escaped });
}

/// For wabt's wasm-rt-*.c. They allocate the signal stack that traps are handled on with SIGSTKSZ,
/// which glibc otherwise keeps at 8 KiB: too little where the kernel saves AVX-512 state there too.
pub const wasm_rt_defines = if (builtin.os.tag == .linux) [_][]const u8{"-D_DYNAMIC_STACK_SIZE_SOURCE=1"} else [_][]const u8{};

const CompileJob = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    /// Whether the output may be served from / published to the object cache.
    /// Only set for C compiles whose inputs `ObjCache.key` fully captures.
    cacheable: bool = false,

    fn output(self: CompileJob) ?[]const u8 {
        for (self.argv, 0..) |arg, i| {
            if (std.mem.eql(u8, arg, "-o") and i + 1 < self.argv.len) return self.argv[i + 1];
            if (std.mem.startsWith(u8, arg, "-femit-bin=")) return arg["-femit-bin=".len..];
        }
        return null;
    }

    /// Basename of the job's output object, for timing reports.
    fn label(self: CompileJob) []const u8 {
        return std.fs.path.basename(self.output() orelse "?");
    }
};

pub fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn nsToMs(ns: i96) i64 {
    return @intCast(@divTrunc(ns, 1_000_000));
}

/// Wall-clock phase breakdown of one `buildNative` call, printed to stderr when
/// `NativeBuildOptions.timings` is set so seal-pipeline regressions are visible.
const PhaseTimer = struct {
    io: std.Io,
    enabled: bool,
    start_ns: i96,
    last_ns: i96,
    line: std.ArrayList(u8) = .empty,

    fn init(io: std.Io, enabled: bool) PhaseTimer {
        const t = nowNs(io);
        return .{ .io = io, .enabled = enabled, .start_ns = t, .last_ns = t };
    }

    fn lap(self: *PhaseTimer, a: std.mem.Allocator, name: []const u8) void {
        if (!self.enabled) return;
        const t = nowNs(self.io);
        const s = std.fmt.allocPrint(a, " {s}={d}ms", .{ name, nsToMs(t - self.last_ns) }) catch return;
        self.line.appendSlice(a, s) catch {};
        self.last_ns = t;
    }

    fn note(self: *PhaseTimer, a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
        if (!self.enabled) return;
        const s = std.fmt.allocPrint(a, " " ++ fmt, args) catch return;
        self.line.appendSlice(a, s) catch {};
    }

    fn emit(self: *PhaseTimer, a: std.mem.Allocator, output_path: []const u8) void {
        if (!self.enabled) return;
        const s = std.fmt.allocPrint(a, "rekernel: timings {s}:{s} total={d}ms\n", .{
            std.fs.path.basename(output_path), self.line.items, nsToMs(nowNs(self.io) - self.start_ns),
        }) catch return;
        _ = std.Io.File.stderr().writeStreamingAll(self.io, s) catch {};
    }
};

const PoolCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    jobs: []const CompileJob,
    /// Per-job wall time in ns (filled by workers; 0 for jobs never run).
    durations_ns: []i96,
    cache: ?*obj_cache.ObjCache,
    /// Build temp dir, normalized out of cache keys.
    tmp_dir: []const u8,
    next_idx: std.atomic.Value(usize),
    failed: std.atomic.Value(bool),
};

fn workerFn(ctx: *PoolCtx) void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    while (true) {
        if (ctx.failed.load(.acquire)) return;
        const idx = ctx.next_idx.fetchAdd(1, .acq_rel);
        if (idx >= ctx.jobs.len) return;
        _ = arena_state.reset(.retain_capacity);
        const t0 = nowNs(ctx.io);
        runJob(ctx, arena_state.allocator(), ctx.jobs[idx]) catch {
            ctx.failed.store(true, .release);
            return;
        };
        ctx.durations_ns[idx] = nowNs(ctx.io) - t0;
    }
}

fn runJob(ctx: *PoolCtx, a: std.mem.Allocator, job: CompileJob) !void {
    const cache = if (job.cacheable) ctx.cache else null;
    const out = job.output();
    if (cache == null or out == null) return runCheckedInDir(ctx.gpa, ctx.io, job.argv, job.cwd);
    // The cache only ever saves work: any failure to key or fetch falls back
    // to compiling.
    const key = cache.?.key(a, ctx.io, job.argv, job.cwd, ctx.tmp_dir) catch
        return runCheckedInDir(ctx.gpa, ctx.io, job.argv, job.cwd);
    if (cache.?.fetch(a, ctx.io, key, out.?) catch false) return;
    try runCheckedInDir(ctx.gpa, ctx.io, job.argv, job.cwd);
    // A failed publish only costs a future recompile.
    cache.?.store(a, ctx.io, key, out.?) catch {};
}

/// C files to split a module into. A compiler needs about 1 GB for the C of 3 MiB of wasm, and as
/// many of them run at once as there are CPUs. More files than that only cost time: each includes
/// the declarations of the whole module.
fn defaultShards(wasm_size: u64) u32 {
    const mib = 1024 * 1024;
    // wasm2c has all of its files open at once, and macOS lets a process have 256.
    const by_size: u32 = @intCast(@min(wasm_size / (3 * mib), 240));
    const at_least: u32 = if (wasm_size >= 12 * mib) 32 else if (wasm_size >= 4 * mib) 16 else 8;
    return @max(at_least, by_size);
}

/// Compilers to run at once: as many as Nix allows (`--cores`), or one per CPU.
fn maxJobs() usize {
    if (c.getenv("NIX_BUILD_CORES")) |cores| {
        const n = std.fmt.parseInt(usize, std.mem.span(cores), 10) catch 0;
        if (n > 0) return n;
    }
    return std.Thread.getCpuCount() catch 4;
}

/// `path` as a command that runs in another directory finds it.
fn absolutePath(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), path });
}

pub fn buildNative(gpa: std.mem.Allocator, io: std.Io, given: NativeBuildOptions) !NativeBuildResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Most sources are compiled in their own directory (see `addJob`), so every path that a compiler
    // gets has to be absolute.
    var opts = given;
    opts.repo_root = try absolutePath(a, io, given.repo_root);
    if (given.pgo_use) |profile| opts.pgo_use = try absolutePath(a, io, profile);
    if (given.jit_cache) |dir| opts.jit_cache = try absolutePath(a, io, dir);
    var timer = PhaseTimer.init(io, opts.timings);

    const cc = try absolutePath(a, io, try findCompiler(a, io, opts.cc_override));
    const wasm2c_bin = try findWasm2c(a, io, opts.repo_root, opts.wasm2c_override);
    const wabt_dir = try std.fmt.allocPrint(a, "{s}/wabt", .{opts.repo_root});
    const runtime_dir = try std.fmt.allocPrint(a, "{s}/wasm2c", .{wabt_dir});
    const simde_dir = try std.fmt.allocPrint(a, "{s}/third_party/simde", .{wabt_dir});
    const include_dir = try std.fmt.allocPrint(a, "{s}/unkernel/unikernel/include", .{opts.repo_root});

    // Determine shard count from wasm file size.
    const wasm_stat = try std.Io.Dir.cwd().statFile(io, opts.wasm_path, .{});
    const shards: u32 = @max(@as(u32, 1), opts.shards orelse defaultShards(wasm_stat.size));

    const tmp = try absolutePath(a, io, try makeTempDir(a, io, "rekernel-native"));
    defer std.Io.Dir.cwd().deleteTree(io, tmp) catch {};

    // 1. Transpile wasm64 -> sharded C via wasm2c.
    const uk_c = try std.fmt.allocPrint(a, "{s}/uk.c", .{tmp});
    const uk_h = try std.fmt.allocPrint(a, "{s}/uk.h", .{tmp});
    const num_outputs_arg = try std.fmt.allocPrint(a, "--num-outputs={d}", .{shards});
    var wasm2c_argv: std.ArrayList([]const u8) = .empty;
    try wasm2c_argv.appendSlice(a, &.{
        wasm2c_bin,
        opts.wasm_path,
        "--enable-threads",
        "--no-debug-names",
        "--module-name=uk",
        num_outputs_arg,
    });
    if (opts.deterministic_fuel) {
        try wasm2c_argv.append(a, "--deterministic-fuel");
    }
    if (opts.arm64_app_path != null) {
        try wasm2c_argv.append(a, "--a64-host-entry");
    }
    try wasm2c_argv.appendSlice(a, &.{ "-o", uk_c });
    try runChecked(a, io, wasm2c_argv.items);
    timer.lap(a, "wasm2c");
    const uk_h_bytes = try std.Io.Dir.cwd().readFileAlloc(io, uk_h, a, .unlimited);
    const is_smp = std.mem.indexOf(u8, uk_h_bytes, "wasm_rt_shared_memory_t") != null;

    // 1b. Optional whole-function static ARM64 -> Wasm64 AOT app lifting.
    // Place the 64 MiB MAP_PRIVATE COW arena at 14 GiB (>= 4 GiB, inside the 16 GiB
    // memory64 guard reservation) so Linux's `kw_uk_ptr_ok` accepts all pointers in
    // [4 GiB, wasm_linear_end) with zero kernel patches while leaving [4 GiB, 14 GiB)
    // completely free for `--dax` disks and keeping Linux RAM untouched in [0, ram_bytes).
    const a64_arena_base: u64 = 0x3_8000_0000;
    const a64_arena_size: u64 = 64 * 1024 * 1024;
    var has_a64_app = false;
    if (opts.arm64_app_path) |elf_path| {
        const elf_bytes = try std.Io.Dir.cwd().readFileAlloc(io, elf_path, a, .unlimited);
        const a64_wasm_bytes = try a64_aot.liftElfToWasm64WithOpts(a, elf_bytes, .{
            .base_va = a64_arena_base,
            .arena_size = a64_arena_size,
            .shared_memory = is_smp,
            .max_region_insns = 4096,
            .max_pages = 262144,
        });
        const a64_wasm_path = try std.fmt.allocPrint(a, "{s}/a64app.wasm", .{tmp});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = a64_wasm_path, .data = a64_wasm_bytes });
        const a64_c = try std.fmt.allocPrint(a, "{s}/a64app.c", .{tmp});
        const a64_shards: u32 = if (a64_wasm_bytes.len >= 8 * 1024 * 1024) 32 else 16;
        const a64_num_out = try std.fmt.allocPrint(a, "--num-outputs={d}", .{a64_shards});
        var a64_w2c: std.ArrayList([]const u8) = .empty;
        try a64_w2c.appendSlice(a, &.{
            wasm2c_bin,
            a64_wasm_path,
            "--enable-threads",
            "--no-debug-names",
            "--module-name=a64app",
            a64_num_out,
        });
        if (opts.deterministic_fuel) {
            try a64_w2c.append(a, "--deterministic-fuel");
        }
        try a64_w2c.appendSlice(a, &.{ "-o", a64_c });
        try runChecked(a, io, a64_w2c.items);
        has_a64_app = true;
        timer.lap(a, "a64-lift");
    }
    const has_start = std.mem.indexOf(u8, uk_h_bytes, "void w2c_uk_0x5Fstart(w2c_uk*);") != null;
    const has_resume = std.mem.indexOf(u8, uk_h_bytes, "void w2c_uk_kw_resume(w2c_uk*);") != null;
    const has_sec_entry = std.mem.indexOf(u8, uk_h_bytes, "void w2c_uk_kw_secondary_entry(w2c_uk*, u64);") != null;
    const has_sec_resume = std.mem.indexOf(u8, uk_h_bytes, "void w2c_uk_kw_secondary_resume(w2c_uk*, u64);") != null;
    const has_init_flag = std.mem.indexOf(u8, uk_h_bytes, "w2c_uk_0x5F_wasm_init_memory_flag(w2c_uk* instance);") != null;
    const has_ret_from_fork = std.mem.indexOf(u8, uk_h_bytes, "void w2c_uk_ret_from_fork(w2c_uk*, u64, u64);") != null;
    const has_host_irqs = std.mem.indexOf(u8, uk_h_bytes, "w2c_uk_wasm_host_irqs(w2c_uk* instance);") != null;
    const has_env_mem = std.mem.indexOf(u8, uk_h_bytes, "wasm2c_uk_min_env_memory") != null;
    const has_jit_table = std.mem.indexOf(u8, uk_h_bytes, "w2c_uk_0x5F_indirect_function_table(w2c_uk* instance);") != null;

    // Parse exact wasm2c_uk_instantiate(...) import parameter list from uk.h so
    // any valid Wasm64 module (importing any subset of env / unkernel / wasi_snapshot_preview1)
    // compiles cleanly, while unknown import modules fail fast with a clean error.
    var inst_args: std.ArrayList(u8) = .empty;
    try inst_args.appendSlice(a, "(w2c_uk *)inst");
    if (std.mem.indexOf(u8, uk_h_bytes, "void wasm2c_uk_instantiate(")) |sig_pos| {
        const rest = uk_h_bytes[sig_pos + "void wasm2c_uk_instantiate(".len ..];
        const close_paren = std.mem.indexOfScalar(u8, rest, ')') orelse return error.InvalidWasm2cHeader;
        var pit = std.mem.splitScalar(u8, rest[0..close_paren], ',');
        var p_idx: usize = 0;
        while (pit.next()) |raw_param| : (p_idx += 1) {
            if (p_idx == 0) continue; // w2c_uk*
            const p = std.mem.trim(u8, raw_param, " \t\r\n");
            if (p.len == 0) continue;
            if (std.mem.indexOf(u8, p, "w2c_env") != null) {
                try inst_args.appendSlice(a, ", (struct w2c_env *)env");
            } else if (std.mem.indexOf(u8, p, "w2c_unkernel") != null) {
                try inst_args.appendSlice(a, ", (struct w2c_unkernel *)uk");
            } else if (std.mem.indexOf(u8, p, "w2c_wasi__snapshot__preview1") != null) {
                try inst_args.appendSlice(a, ", (struct w2c_wasi__snapshot__preview1 *)wasi");
            } else {
                return error.UnsupportedWasmImportModule;
            }
        }
    }
    const inst_call_args = try inst_args.toOwnedSlice(a);

    // 2. Generate embedded asset C + assembly (.incbin).
    var extra_sources: std.ArrayList([]const u8) = .empty;
    const meta_c = try std.fmt.allocPrint(a, "{s}/uk_embedded_meta.c", .{tmp});
    try extra_sources.append(a, meta_c);

    if (opts.snapshot_blob) |snap_blob| {
        const snap_bin = try std.fmt.allocPrint(a, "{s}/snapshot.bin", .{tmp});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = snap_bin, .data = snap_blob });
        const snap_asm = try std.fmt.allocPrint(a, "{s}/uk_embedded_snapshot.S", .{tmp});
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = snap_asm,
            .data = try buildIncbinAsm(a, "uk_embedded_snapshot", snap_bin),
        });
        try extra_sources.append(a, snap_asm);

        const esc_cmd = try cEscapeString(a, opts.cmdline);
        const esc_ports = try cEscapeString(a, opts.ports);
        const esc_bin = try cEscapeString(a, opts.binary_name);
        const meta_src = try std.fmt.allocPrint(a,
            \\#if defined(__linux__) && !defined(_GNU_SOURCE)
            \\#define _GNU_SOURCE
            \\#endif
            \\#include <stddef.h>
            \\const unsigned char uk_embedded_initrd[1] = {{0}};
            \\const size_t uk_embedded_initrd_len = 0ULL;
            \\const char uk_embedded_cmdline[] = {s};
            \\const char uk_embedded_ports[] = {s};
            \\const size_t uk_embedded_snapshot_len = {d}ULL;
            \\const size_t uk_embedded_mem_mib = {d}ULL;
            \\const char uk_embedded_binary_name[] = {s};
            \\
        , .{ esc_cmd, esc_ports, snap_blob.len, opts.memory_mib, esc_bin });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_c, .data = meta_src });
    } else if (opts.initrd_bytes) |initrd| {
        if (initrd.len > 0) {
            const initrd_bin = try std.fmt.allocPrint(a, "{s}/initrd.bin", .{tmp});
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = initrd_bin, .data = initrd });
            const initrd_asm = try std.fmt.allocPrint(a, "{s}/uk_embedded_initrd.S", .{tmp});
            try std.Io.Dir.cwd().writeFile(io, .{
                .sub_path = initrd_asm,
                .data = try buildIncbinAsm(a, "uk_embedded_initrd", initrd_bin),
            });
            try extra_sources.append(a, initrd_asm);

            const esc_cmd = try cEscapeString(a, opts.cmdline);
            const esc_ports = try cEscapeString(a, opts.ports);
            const meta_src = try std.fmt.allocPrint(a,
                \\#if defined(__linux__) && !defined(_GNU_SOURCE)
                \\#define _GNU_SOURCE
                \\#endif
                \\#include <stddef.h>
                \\const size_t uk_embedded_initrd_len = {d}ULL;
                \\const unsigned char uk_embedded_snapshot[1] = {{0}};
                \\const size_t uk_embedded_snapshot_len = 0ULL;
                \\const char uk_embedded_cmdline[] = {s};
                \\const char uk_embedded_ports[] = {s};
                \\const size_t uk_embedded_mem_mib = {d}ULL;
                \\
            , .{ initrd.len, esc_cmd, esc_ports, opts.memory_mib });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_c, .data = meta_src });
        } else {
            const esc_cmd = try cEscapeString(a, opts.cmdline);
            const esc_ports = try cEscapeString(a, opts.ports);
            const meta_src = try std.fmt.allocPrint(a,
                \\#if defined(__linux__) && !defined(_GNU_SOURCE)
                \\#define _GNU_SOURCE
                \\#endif
                \\#include <stddef.h>
                \\const unsigned char uk_embedded_initrd[1] = {{0}};
                \\const size_t uk_embedded_initrd_len = 0ULL;
                \\const unsigned char uk_embedded_snapshot[1] = {{0}};
                \\const size_t uk_embedded_snapshot_len = 0ULL;
                \\const char uk_embedded_cmdline[] = {s};
                \\const char uk_embedded_ports[] = {s};
                \\const size_t uk_embedded_mem_mib = {d}ULL;
                \\
            , .{ esc_cmd, esc_ports, opts.memory_mib });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_c, .data = meta_src });
        }
    } else {
        const esc_cmd = try cEscapeString(a, opts.cmdline);
        const esc_ports = try cEscapeString(a, opts.ports);
        const meta_src = try std.fmt.allocPrint(a,
            \\#if defined(__linux__) && !defined(_GNU_SOURCE)
            \\#define _GNU_SOURCE
            \\#endif
            \\#include <stddef.h>
            \\const unsigned char uk_embedded_initrd[1] = {{0}};
            \\const size_t uk_embedded_initrd_len = 0ULL;
            \\const unsigned char uk_embedded_snapshot[1] = {{0}};
            \\const size_t uk_embedded_snapshot_len = 0ULL;
            \\const char uk_embedded_cmdline[] = {s};
            \\const char uk_embedded_ports[] = {s};
            \\const size_t uk_embedded_mem_mib = {d}ULL;
            \\
        , .{ esc_cmd, esc_ports, opts.memory_mib });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_c, .data = meta_src });
    }

    const is_zig_host = std.mem.endsWith(u8, opts.host_src, ".zig");
    const zig_host_bridge =
        \\
        \\#include <setjmp.h>
        \\#include <stdio.h>
        \\#include <stdlib.h>
        \\#include <string.h>
        \\#include <errno.h>
        \\#include <fcntl.h>
        \\#include <poll.h>
        \\#include <unistd.h>
        \\#include <sys/mman.h>
        \\#include <sys/socket.h>
        \\#include <sys/stat.h>
        \\#include <sys/resource.h>
        \\#include <netinet/in.h>
        \\#include <netinet/tcp.h>
        \\#include <netdb.h>
        \\#include <stdatomic.h>
        \\#include <time.h>
        \\#if defined(__APPLE__)
        \\#include <os/os_sync_wait_on_address.h>
        \\#include <mach/mach_time.h>
        \\extern int sandbox_init(const char *profile, uint64_t flags, char **errorbuf);
        \\extern void sandbox_free_error(char *errorbuf);
        \\#elif defined(__linux__)
        \\#include <linux/futex.h>
        \\#include <linux/filter.h>
        \\#include <linux/seccomp.h>
        \\#include <sys/prctl.h>
        \\#include <sys/syscall.h>
        \\#endif
        \\#if defined(__linux__)
        \\#include <link.h>
        \\#include <sched.h>
        \\#endif
        \\#if defined(__APPLE__) || defined(__linux__)
        \\#include <dlfcn.h>
        \\#include <stdarg.h>
        \\#endif
        \\#if defined(__APPLE__) || defined(__GLIBC__)
        \\#include <execinfo.h>
        \\#endif
        \\#include "uk.h"
        \\#include "wasm-rt-exceptions.h"
        \\#include "wasm-rt-impl.h"
        \\static int uk_meta_hex_val(char c) {
        \\  if (c >= '0' && c <= '9') return c - '0';
        \\  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        \\  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        \\  return -1;
        \\}
        \\static void uk_meta_decode_wasm_sym(const char *sym, char *out, size_t cap) {
        \\  if (cap == 0) return;
        \\  if (strncmp(sym, "w2c_uk_", 7) == 0) sym += 7;
        \\  size_t j = 0;
        \\  for (size_t i = 0; sym[i] != '\0' && j + 1 < cap;) {
        \\    if (sym[i] == '0' && sym[i + 1] == 'x') {
        \\      int hi = uk_meta_hex_val(sym[i + 2]);
        \\      int lo = hi >= 0 ? uk_meta_hex_val(sym[i + 3]) : -1;
        \\      if (hi >= 0 && lo >= 0) {
        \\        unsigned ch = (unsigned)((hi << 4) | lo);
        \\        if (ch >= 0x20u && ch <= 0x7eu) {
        \\          out[j++] = (char)ch;
        \\          i += 4;
        \\          continue;
        \\        }
        \\      }
        \\    }
        \\    out[j++] = sym[i++];
        \\  }
        \\  out[j] = '\0';
        \\}
        \\static size_t uk_meta_append_fmt(char *buf, size_t cap, size_t off, const char *fmt, ...) {
        \\  if (off >= cap) return cap ? cap - 1 : 0;
        \\  va_list ap;
        \\  va_start(ap, fmt);
        \\  int n = vsnprintf(buf + off, cap - off, fmt, ap);
        \\  va_end(ap);
        \\  if (n < 0) return off;
        \\  size_t next = off + (size_t)n;
        \\  return next >= cap ? cap - 1 : next;
        \\}
        \\size_t uk_meta_format_backtrace(char *buf, size_t cap, uintptr_t stack_lo, uintptr_t stack_hi) {
        \\  if (!buf || cap == 0) return 0;
        \\  buf[0] = '\0';
        \\  uintptr_t pcs[48];
        \\  size_t n = 0;
        \\  if (stack_lo < stack_hi) {
        \\    uintptr_t fp = (uintptr_t)__builtin_frame_address(0);
        \\    while (n < 48) {
        \\      if (fp == 0 || (fp & (sizeof(uintptr_t) - 1u)) != 0) break;
        \\      if (fp < stack_lo || fp + 2u * sizeof(uintptr_t) > stack_hi) break;
        \\      const uintptr_t *frame = (const uintptr_t *)fp;
        \\      uintptr_t next_fp = frame[0];
        \\      uintptr_t ret_pc = frame[1];
        \\      if (ret_pc == 0) break;
        \\      pcs[n++] = ret_pc;
        \\      if (next_fp <= fp || (next_fp - fp) > (2u << 20)) break;
        \\      fp = next_fp;
        \\    }
        \\  }
        \\#if defined(__APPLE__) || defined(__GLIBC__)
        \\  if (n == 0) {
        \\    void *raw[48];
        \\    int cnt = backtrace(raw, 48);
        \\    for (int i = 0; i < cnt && n < 48; i++) pcs[n++] = (uintptr_t)raw[i];
        \\  }
        \\#endif
        \\  size_t off = 0;
        \\  if (n == 0) return uk_meta_append_fmt(buf, cap, 0, "  (no frames captured)\n");
        \\  for (size_t i = 0; i < n && off + 1 < cap; i++) {
        \\    uintptr_t pc = pcs[i];
        \\#if defined(__APPLE__) || defined(__linux__)
        \\    Dl_info info;
        \\    memset(&info, 0, sizeof(info));
        \\    if (dladdr((const void *)pc, &info) != 0 && info.dli_sname) {
        \\      char clean[256];
        \\      uk_meta_decode_wasm_sym(info.dli_sname, clean, sizeof(clean));
        \\      uintptr_t delta = pc >= (uintptr_t)info.dli_saddr ? pc - (uintptr_t)info.dli_saddr : 0;
        \\      off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  0x%016lx  %s + 0x%lx\n",
        \\                               i, (unsigned long)pc, clean, (unsigned long)delta);
        \\    } else if (info.dli_fname && info.dli_fbase) {
        \\      const char *base = strrchr(info.dli_fname, '/');
        \\      base = base ? base + 1 : info.dli_fname;
        \\      uintptr_t delta = pc >= (uintptr_t)info.dli_fbase ? pc - (uintptr_t)info.dli_fbase : 0;
        \\      off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  0x%016lx  %s (+0x%lx)\n",
        \\                               i, (unsigned long)pc, base, (unsigned long)delta);
        \\    } else {
        \\      off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  0x%016lx\n", i, (unsigned long)pc);
        \\    }
        \\#else
        \\    off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  0x%016lx\n", i, (unsigned long)pc);
        \\#endif
        \\  }
        \\  return off;
        \\}
        \\static _Thread_local wasm_rt_jmp_buf uk_meta_trap_jmp;
        \\/* Not inlined: the trap handler runs on the signal stack, which has little room for this buffer. */
        \\__attribute__((noinline)) static void uk_meta_write_trap_backtrace(void) {
        \\  char msg[4096];
        \\  size_t n = uk_meta_format_backtrace(msg, sizeof(msg), 0, 0);
        \\  if (n > 0) (void)write(STDERR_FILENO, msg, n);
        \\}
        \\void uk_meta_trap_handler(wasm_rt_trap_t code) {
        \\  if (getenv("REKERNEL_TRAP_BT")) uk_meta_write_trap_backtrace();
        \\  WASM_RT_LONGJMP(uk_meta_trap_jmp, code);
        \\}
        \\extern const unsigned char uk_embedded_initrd[];
        \\extern const unsigned char uk_embedded_snapshot[];
        \\size_t uk_meta_sizeof_inst(void) { return sizeof(w2c_uk); }
        \\static int uk_meta_shared_mem_fd = -1;
        \\static int uk_meta_up_mmap_active = 0;
        \\int uk_meta_create_shared_mem_fd(uint64_t size) {
        \\  int fd = -1;
        \\#if defined(__linux__) && defined(SYS_memfd_create)
        \\  fd = (int)syscall(SYS_memfd_create, "rekernel-mem", 0);
        \\  if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
        \\#endif
        \\  if (fd < 0) {
        \\    const char *tmp = getenv("TMPDIR");
        \\    if (!tmp || !tmp[0]) tmp = "/tmp";
        \\    char path[512];
        \\    int n = snprintf(path, sizeof(path), "%s/rekernel-mem-XXXXXX", tmp);
        \\    if (n <= 0 || n >= (int)sizeof(path)) return -1;
        \\    fd = mkstemp(path);
        \\    if (fd >= 0) {
        \\      unlink(path);
        \\      fcntl(fd, F_SETFD, FD_CLOEXEC);
        \\    }
        \\  }
        \\  if (fd < 0) return -1;
        \\  if (size > 0 && ftruncate(fd, (off_t)size) != 0) {
        \\    close(fd);
        \\    return -1;
        \\  }
        \\  return fd;
        \\}
        \\void *uk_meta_alloc_mem_fd(uint64_t pages, uint64_t max_pages, int mem_fd) {
        \\  uk_meta_shared_mem_fd = -1;
        \\  uk_meta_up_mmap_active = 0;
        \\#ifdef WASM_SMP
        \\  wasm_rt_shared_memory_t *m = (wasm_rt_shared_memory_t *)calloc(1, sizeof(*m));
        \\  if (!m) return NULL;
        \\  wasm_rt_allocate_memory_shared(m, pages, max_pages, true, 65536);
        \\  if (mem_fd >= 0) {
        \\    if (ftruncate(mem_fd, (off_t)m->size) != 0) {
        \\      wasm_rt_free_memory_shared(m);
        \\      free(m);
        \\      return NULL;
        \\    }
        \\    void *mapped = mmap((void *)m->data, (size_t)m->size, PROT_READ | PROT_WRITE,
        \\                        MAP_SHARED | MAP_FIXED, mem_fd, 0);
        \\    if (mapped != (void *)m->data) {
        \\      wasm_rt_free_memory_shared(m);
        \\      free(m);
        \\      return NULL;
        \\    }
        \\    uk_meta_shared_mem_fd = mem_fd;
        \\  }
        \\#else
        \\  wasm_rt_memory_t *m = (wasm_rt_memory_t *)calloc(1, sizeof(*m));
        \\  if (!m) return NULL;
        \\  wasm_rt_allocate_memory(m, pages, max_pages, true, 65536);
        \\  if (mem_fd >= 0) {
        \\    if (ftruncate(mem_fd, (off_t)m->size) != 0) {
        \\      wasm_rt_free_memory(m);
        \\      free(m);
        \\      return NULL;
        \\    }
        \\    void *mapped = mmap(NULL, (size_t)m->size, PROT_READ | PROT_WRITE,
        \\                        MAP_SHARED, mem_fd, 0);
        \\    if (mapped == MAP_FAILED) {
        \\      wasm_rt_free_memory(m);
        \\      free(m);
        \\      return NULL;
        \\    }
        \\    free(m->data);
        \\    m->data = (uint8_t *)mapped;
        \\    uk_meta_shared_mem_fd = mem_fd;
        \\    uk_meta_up_mmap_active = 1;
        \\  }
        \\#endif
        \\#if defined(__linux__) && defined(MADV_HUGEPAGE)
        \\  madvise((void *)m->data, m->size, MADV_HUGEPAGE);
        \\#endif
        \\  return m;
        \\}
        \\void *uk_meta_alloc_mem(uint64_t pages, uint64_t max_pages) {
        \\  return uk_meta_alloc_mem_fd(pages, max_pages, -1);
        \\}
        \\void uk_meta_free_mem(void *mem) {
        \\  if (!mem) return;
        \\#ifdef WASM_SMP
        \\  wasm_rt_free_memory_shared((wasm_rt_shared_memory_t *)mem);
        \\#else
        \\  if (uk_meta_up_mmap_active) {
        \\    wasm_rt_memory_t *m = (wasm_rt_memory_t *)mem;
        \\    if (m->data && m->size) munmap(m->data, (size_t)m->size);
        \\    uk_meta_up_mmap_active = 0;
        \\  } else {
        \\    wasm_rt_free_memory((wasm_rt_memory_t *)mem);
        \\  }
        \\#endif
        \\  free(mem);
        \\}
        \\uint8_t *uk_meta_mem_data(void *mem) {
        \\#ifdef WASM_SMP
        \\  return (uint8_t *)((wasm_rt_shared_memory_t *)mem)->data;
        \\#else
        \\  return ((wasm_rt_memory_t *)mem)->data;
        \\#endif
        \\}
        \\uint64_t uk_meta_mem_size(void *mem) {
        \\#ifdef WASM_SMP
        \\  return ((wasm_rt_shared_memory_t *)mem)->size;
        \\#else
        \\  return ((wasm_rt_memory_t *)mem)->size;
        \\#endif
        \\}
        \\uint64_t uk_meta_min_mem_pages(void) {
        \\#ifdef REKERNEL_HAS_ENV_MEM
        \\  return wasm2c_uk_min_env_memory;
        \\#else
        \\  return 16;
        \\#endif
        \\}
        \\uint64_t uk_meta_max_mem_pages(void) {
        \\#ifdef REKERNEL_HAS_ENV_MEM
        \\  return wasm2c_uk_max_env_memory;
        \\#else
        \\  return 65536;
        \\#endif
        \\}
        \\uint32_t uk_meta_atomic_wait32(void *mem, uint64_t addr, uint32_t expected, int64_t timeout_ns) {
        \\#ifdef WASM_SMP
        \\  return wasm_rt_atomic_wait32((wasm_rt_shared_memory_t *)mem, addr, expected, timeout_ns);
        \\#else
        \\  (void)mem; (void)addr; (void)expected; (void)timeout_ns; return 2;
        \\#endif
        \\}
        \\uint32_t uk_meta_atomic_notify(void *mem, uint64_t addr, uint32_t count) {
        \\#ifdef WASM_SMP
        \\  return wasm_rt_atomic_notify((wasm_rt_shared_memory_t *)mem, addr, count);
        \\#else
        \\  (void)mem; (void)addr; (void)count; return 0;
        \\#endif
        \\}
        \\void uk_meta_set_fuel(int64_t fuel) { wasm_rt_set_fuel(fuel); }
        \\int64_t uk_meta_get_fuel(void) { return wasm_rt_get_fuel(); }
        \\void uk_meta_set_fuel_handler(void (*handler)(void)) { wasm_rt_set_fuel_exhausted_handler(handler); }
        \\void uk_meta_set_icount_handlers(void (*on_enter)(uint64_t), void (*on_exit)(uint64_t)) { wasm_rt_set_icount_handlers(on_enter, on_exit); }
        \\void uk_meta_set_det_atomic_hooks(
        \\    uint32_t (*w32)(void *, uint64_t, uint32_t, int64_t),
        \\    uint32_t (*w64)(void *, uint64_t, uint64_t, int64_t),
        \\    uint32_t (*notify)(void *, uint64_t, uint32_t)) {
        \\#ifdef WASM_SMP
        \\  wasm_rt_set_det_atomic_hooks(
        \\      (wasm_rt_det_atomic_wait32_fn)w32,
        \\      (wasm_rt_det_atomic_wait64_fn)w64,
        \\      (wasm_rt_det_atomic_notify_fn)notify);
        \\#else
        \\  (void)w32; (void)w64; (void)notify;
        \\#endif
        \\}
        \\uint32_t uk_meta_futex_wait32(void *addr, uint32_t expected, int64_t timeout_ns) {
        \\  _Atomic uint32_t *p = (_Atomic uint32_t *)addr;
        \\  if (atomic_load_explicit(p, memory_order_acquire) != expected) return 1;
        \\  if (timeout_ns == 0) return 2;
        \\#if defined(__APPLE__)
        \\  int rc;
        \\  if (timeout_ns < 0) {
        \\    rc = os_sync_wait_on_address(addr, expected, sizeof(uint32_t), OS_SYNC_WAIT_ON_ADDRESS_SHARED);
        \\  } else {
        \\    mach_timebase_info_data_t tb;
        \\    (void)mach_timebase_info(&tb);
        \\    uint64_t ns = (uint64_t)timeout_ns;
        \\    uint64_t ticks = ns / tb.numer * tb.denom + (ns % tb.numer) * tb.denom / tb.numer;
        \\    rc = os_sync_wait_on_address_with_timeout(addr, expected, sizeof(uint32_t),
        \\      OS_SYNC_WAIT_ON_ADDRESS_SHARED, OS_CLOCK_MACH_ABSOLUTE_TIME, ticks ? ticks : 1);
        \\  }
        \\  if (rc >= 0) return 0;
        \\  if (errno == ETIMEDOUT) return 2;
        \\  return (atomic_load_explicit(p, memory_order_acquire) != expected) ? 1 : 0;
        \\#elif defined(__linux__)
        \\  struct timespec ts;
        \\  struct timespec *tsp = NULL;
        \\  if (timeout_ns > 0) {
        \\    ts.tv_sec = (time_t)(timeout_ns / 1000000000LL);
        \\    ts.tv_nsec = (long)(timeout_ns % 1000000000LL);
        \\    tsp = &ts;
        \\  }
        \\  long rc = syscall(SYS_futex, (uint32_t *)addr, FUTEX_WAIT, expected, tsp, NULL, 0);
        \\  if (rc == 0) return 0;
        \\  if (errno == EAGAIN) return 1;
        \\  if (errno == ETIMEDOUT) return 2;
        \\  return 0;
        \\#else
        \\  (void)timeout_ns; return 2;
        \\#endif
        \\}
        \\uint32_t uk_meta_futex_wake32(void *addr, uint32_t count) {
        \\  if (count == 0) return 0;
        \\#if defined(__APPLE__)
        \\  int rc = os_sync_wake_by_address_all(addr, sizeof(uint32_t), OS_SYNC_WAKE_BY_ADDRESS_SHARED);
        \\  return (rc == 0) ? count : 0;
        \\#elif defined(__linux__)
        \\  long rc = syscall(SYS_futex, (uint32_t *)addr, FUTEX_WAKE, (int)count, NULL, NULL, 0);
        \\  return (rc > 0) ? (uint32_t)rc : 0;
        \\#else
        \\  (void)addr; (void)count; return 0;
        \\#endif
        \\}
        \\/* The private memory of the VM's processes, and the file with what is in it at the start of a
        \\ * program. */
        \\static int uk_meta_cow_taken = 0; /* by a VM */
        \\static int uk_meta_cow_fd = -1;
        \\static uint8_t *uk_meta_cow_base = NULL;
        \\static uint64_t uk_meta_cow_offset = 0;
        \\static uint64_t uk_meta_cow_size = 0;
        \\static uint64_t uk_meta_cow_last_nz_end = 0;
        \\static uint64_t uk_meta_cow_heap_off = 0;
        \\static uint64_t uk_meta_cow_heap_len = 0;
        \\#if defined(__linux__) && defined(MADV_HUGEPAGE)
        \\static int uk_meta_text_hp_cb(struct dl_phdr_info *info, size_t size, void *data) {
        \\  (void)size; (void)data;
        \\  if (info->dlpi_name && info->dlpi_name[0] != '\0') return 0;
        \\  long ps = sysconf(_SC_PAGESIZE);
        \\  if (ps <= 0) return 0;
        \\  for (ElfW(Half) i = 0; i < info->dlpi_phnum; i++) {
        \\    const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
        \\    if (ph->p_type == PT_LOAD && (ph->p_flags & PF_X) && ph->p_memsz >= (2u << 20)) {
        \\      uintptr_t start = (uintptr_t)(info->dlpi_addr + ph->p_vaddr) & ~((uintptr_t)ps - 1u);
        \\      uintptr_t end = ((uintptr_t)(info->dlpi_addr + ph->p_vaddr + ph->p_memsz) + (uintptr_t)ps - 1u) & ~((uintptr_t)ps - 1u);
        \\      if (end > start) (void)madvise((void *)start, (size_t)(end - start), MADV_HUGEPAGE);
        \\    }
        \\  }
        \\  return 0;
        \\}
        \\#endif
        \\/* The program is mostly the guest's code. */
        \\void uk_meta_hugepage_text(void) {
        \\#if defined(__linux__) && defined(MADV_HUGEPAGE)
        \\  dl_iterate_phdr(uk_meta_text_hp_cb, NULL);
        \\#endif
        \\}
        \\/* The next VM of this process has memory of its own. */
        \\void uk_meta_close_cow(void) {
        \\  if (uk_meta_cow_fd >= 0) close(uk_meta_cow_fd);
        \\  uk_meta_cow_fd = -1;
        \\  uk_meta_cow_base = NULL;
        \\  uk_meta_cow_offset = uk_meta_cow_size = uk_meta_cow_last_nz_end = 0;
        \\  uk_meta_cow_heap_off = uk_meta_cow_heap_len = 0;
        \\  __atomic_store_n(&uk_meta_cow_taken, 0, __ATOMIC_RELEASE);
        \\}
        \\/* Before the sandbox, which lets no file be opened. Fails while another VM has it. */
        \\int uk_meta_open_cow(void) {
        \\  if (__atomic_exchange_n(&uk_meta_cow_taken, 1, __ATOMIC_ACQUIRE)) { errno = EBUSY; return -1; }
        \\  uk_meta_cow_fd = uk_meta_create_shared_mem_fd(0);
        \\  if (uk_meta_cow_fd >= 0) return 0;
        \\  int e = errno;
        \\  uk_meta_close_cow();
        \\  errno = e;
        \\  return -1;
        \\}
        \\static int uk_meta_pwrite_all(int fd, const uint8_t *buf, size_t len, off_t off) {
        \\  size_t done = 0;
        \\  while (done < len) {
        \\    ssize_t n = pwrite(fd, buf + done, len - done, off + (off_t)done);
        \\    if (n < 0) {
        \\      if (errno == EINTR) continue;
        \\      return -1;
        \\    }
        \\    if (n == 0) return -1;
        \\    done += (size_t)n;
        \\  }
        \\  return 0;
        \\}
        \\static int uk_meta_page_nonzero(const uint8_t *p, size_t len) {
        \\  const uint64_t *w = (const uint64_t *)p;
        \\  size_t nw = len / sizeof(uint64_t);
        \\  for (size_t i = 0; i < nw; i++) {
        \\    if (w[i] != 0) return 1;
        \\  }
        \\  for (size_t i = nw * sizeof(uint64_t); i < len; i++) {
        \\    if (p[i] != 0) return 1;
        \\  }
        \\  return 0;
        \\}
        \\int uk_meta_configure_cow(void *mem, uint64_t cow_offset, uint64_t cow_size) {
        \\#ifdef WASM_SMP
        \\  wasm_rt_shared_memory_t *m = (wasm_rt_shared_memory_t *)mem;
        \\  if (!m || !m->data || cow_size == 0 || uk_meta_cow_fd < 0) return -1;
        \\  uint64_t ram_bytes = (m->ram_size != 0 && m->ram_size <= m->size) ? m->ram_size : m->size;
        \\  if (cow_offset > ram_bytes || cow_size > ram_bytes - cow_offset) return -1;
        \\  long ps = sysconf(_SC_PAGESIZE);
        \\  if (ps <= 0 || (cow_offset % (uint64_t)ps) != 0 || (cow_size % (uint64_t)ps) != 0) return -1;
        \\  uint8_t *base = (uint8_t *)m->data;
        \\  /* Populate sparse pristine COW backing fd: skip all-zero .uk.user.bss pages
        \\   * except the final page (so file size == cow_size) so BSS stays sparse in tmpfs. */
        \\  size_t step = (size_t)ps;
        \\  uint64_t last_nz_end = cow_offset;
        \\  for (uint64_t off = 0; off < cow_size; off += step) {
        \\    int is_last = (off + step >= cow_size);
        \\    int nz = uk_meta_page_nonzero(base + cow_offset + off, step);
        \\    if (nz) last_nz_end = cow_offset + off + step;
        \\    if (is_last || nz) {
        \\      if (uk_meta_pwrite_all(uk_meta_cow_fd, base + cow_offset + off, step, (off_t)off) != 0) {
        \\        return -1;
        \\      }
        \\    }
        \\  }
        \\  if (mmap(base + cow_offset, (size_t)cow_size, PROT_READ | PROT_WRITE,
        \\           MAP_PRIVATE | MAP_FIXED, uk_meta_cow_fd, 0) != (void *)(base + cow_offset)) {
        \\    return -1;
        \\  }
        \\  uk_meta_cow_base = base + cow_offset;
        \\  uk_meta_cow_offset = cow_offset;
        \\  uk_meta_cow_size = cow_size;
        \\  uk_meta_cow_last_nz_end = last_nz_end;
        \\  uk_meta_cow_heap_off = 0;
        \\  uk_meta_cow_heap_len = 0;
        \\#if defined(__APPLE__)
        \\  if (uk_meta_shared_mem_fd >= 0) {
        \\    if (cow_offset > 0) {
        \\      if (mmap(base, (size_t)cow_offset, PROT_READ | PROT_WRITE,
        \\               MAP_SHARED | MAP_FIXED, uk_meta_shared_mem_fd, 0) != (void *)base) return -1;
        \\    }
        \\    uint64_t tail_off = cow_offset + cow_size;
        \\    if (tail_off < ram_bytes) {
        \\      if (mmap(base + tail_off, (size_t)(ram_bytes - tail_off), PROT_READ | PROT_WRITE,
        \\               MAP_SHARED | MAP_FIXED, uk_meta_shared_mem_fd, (off_t)tail_off) != (void *)(base + tail_off)) return -1;
        \\    }
        \\    close(uk_meta_shared_mem_fd);
        \\    uk_meta_shared_mem_fd = -1;
        \\  }
        \\#endif
        \\  return 0;
        \\#else
        \\  (void)mem; (void)cow_offset; (void)cow_size; return -1;
        \\#endif
        \\}
        \\/* Forget what was written to private memory: it is as in @fd again, or zero without one. */
        \\static int uk_meta_forget(uint8_t *addr, size_t len, int fd, off_t off) {
        \\  if (len == 0) return 0;
        \\#if defined(__linux__) && defined(MADV_DONTNEED)
        \\  if (madvise(addr, len, MADV_DONTNEED) == 0) return 0;
        \\#endif
        \\  return mmap(addr, len, PROT_READ | PROT_WRITE,
        \\              MAP_PRIVATE | MAP_FIXED | (fd < 0 ? MAP_ANONYMOUS : 0), fd, off) == (void *)addr ? 0 : -1;
        \\}
        \\/* Give [reset_offset, +size) of the private memory back as it was in the snapshot.
        \\ * reset_size: bits 0-47 the size, bit 62 the heap too, bit 63 take the snapshot
        \\ * instead, with bits 48-60 the main stack's size in 64 KiB (it is not heap). */
        \\int uk_meta_reset_cow(uint64_t reset_offset, uint64_t reset_size) {
        \\#ifdef WASM_SMP
        \\  if (!uk_meta_cow_base || uk_meta_cow_size == 0 || uk_meta_cow_fd < 0) return -1;
        \\  long ps = sysconf(_SC_PAGESIZE);
        \\  if (ps <= 0) return -1;
        \\  int is_snapshot = ((reset_size & (1ULL << 63)) != 0);
        \\  int reset_heap = ((reset_size & (1ULL << 62)) != 0);
        \\  uint64_t stack_reserve = is_snapshot ? (((reset_size >> 48) & 0x1fffULL) << 16) : 0ULL;
        \\  uint64_t raw_size = reset_size & ((1ULL << 48) - 1ULL);
        \\  uint64_t cow_end = uk_meta_cow_offset + uk_meta_cow_size;
        \\  uint64_t lo = reset_offset;
        \\  uint64_t hi = reset_offset + raw_size;
        \\  if (lo < uk_meta_cow_offset) lo = uk_meta_cow_offset;
        \\  if (hi > cow_end) hi = cow_end;
        \\  lo &= ~((uint64_t)ps - 1ULL);
        \\  hi = (hi + (uint64_t)ps - 1ULL) & ~((uint64_t)ps - 1ULL);
        \\  if (hi > cow_end) hi = cow_end;
        \\  if (raw_size == 0 || hi < lo) hi = lo;
        \\  uint64_t rel = lo - uk_meta_cow_offset;
        \\  size_t len = (size_t)(hi - lo);
        \\  uint8_t *addr = uk_meta_cow_base + rel;
        \\  if (is_snapshot) {
        \\    /* Refresh pristine snapshot in uk_meta_cow_fd (captures post-uk_priv_init
        \\     * kernel state such as uk_priv_cur/uk_priv_end before userland starts). */
        \\    size_t step = (size_t)ps;
        \\    for (size_t off = 0; off < len; off += step) {
        \\      if (uk_meta_page_nonzero(addr + off, step)) {
        \\        if (uk_meta_pwrite_all(uk_meta_cow_fd, addr + off, step, (off_t)(rel + off)) != 0) {
        \\          return -1;
        \\        }
        \\      }
        \\    }
        \\    /* Remap the all-zero dynamic COW heap [hstart .. hend) as MAP_PRIVATE | MAP_ANONYMOUS
        \\     * with MADV_HUGEPAGE so parallel forked children allocate 2 MiB THPs with zero
        \\     * shared memfd inode contention or 4 KiB page-fault storms. Exclude the top
        \\     * stack_reserve region [hend .. cow_end) where PID 1's live user stack sits. */
        \\    uint64_t hstart = hi > uk_meta_cow_last_nz_end ? hi : uk_meta_cow_last_nz_end;
        \\    hstart = (hstart + 65535ULL) & ~65535ULL;
        \\    uint64_t hend = (stack_reserve < cow_end) ? (cow_end - stack_reserve) : cow_end;
        \\    if (hstart < hend) {
        \\      uint64_t hlen = hend - hstart;
        \\      uint8_t *haddr = uk_meta_cow_base + (hstart - uk_meta_cow_offset);
        \\      if (mmap(haddr, (size_t)hlen, PROT_READ | PROT_WRITE,
        \\               MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) != (void *)haddr) return -1;
        \\#if defined(__linux__) && defined(MADV_HUGEPAGE)
        \\      (void)madvise(haddr, (size_t)hlen, MADV_HUGEPAGE);
        \\#endif
        \\      uk_meta_cow_heap_off = hstart;
        \\      uk_meta_cow_heap_len = hlen;
        \\    }
        \\    return 0;
        \\  }
        \\  if (uk_meta_forget(addr, len, uk_meta_cow_fd, (off_t)rel) != 0) return -1;
        \\  if (!reset_heap || uk_meta_cow_heap_len == 0) return 0;
        \\  return uk_meta_forget(uk_meta_cow_base + (uk_meta_cow_heap_off - uk_meta_cow_offset),
        \\                        (size_t)uk_meta_cow_heap_len, -1, 0);
        \\#else
        \\  (void)reset_offset; (void)reset_size;
        \\  return -1;
        \\#endif
        \\}
        \\int uk_meta_apply_cc_sandbox(const char *job_dir) {
        \\  struct rlimit rl;
        \\  rl.rlim_cur = 120; rl.rlim_max = 120;
        \\  setrlimit(RLIMIT_CPU, &rl);
        \\  rl.rlim_cur = 512ULL * 1024 * 1024; rl.rlim_max = 512ULL * 1024 * 1024;
        \\  setrlimit(RLIMIT_FSIZE, &rl);
        \\#if defined(__APPLE__)
        \\  char resolved[1024];
        \\  const char *wdir = job_dir ? job_dir : "/tmp";
        \\  if (realpath(wdir, resolved) != NULL) wdir = resolved;
        \\  char prof[2048];
        \\  /* Deny all network and all host writes outside the single ephemeral job_dir. */
        \\  int n = snprintf(prof, sizeof(prof),
        \\    "(version 1)\n"
        \\    "(allow default)\n"
        \\    "(deny network*)\n"
        \\    "(deny file-write*)\n"
        \\    "(allow file-write* (subpath \"%s\"))\n"
        \\    "(allow file-write* (literal \"/dev/null\"))\n",
        \\    wdir);
        \\  if (n <= 0 || n >= (int)sizeof(prof)) return -1;
        \\  char *err = NULL;
        \\  int rc = sandbox_init(prof, 0, &err);
        \\  if (err) sandbox_free_error(err);
        \\  return rc;
        \\#elif defined(__linux__)
        \\  (void)job_dir;
        \\  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return -1;
        \\  /* Block network socket creation (socket/connect/bind/listen/accept/accept4) via seccomp-bpf. */
        \\#if defined(__x86_64__)
        \\  const uint32_t nr_socket = 41, nr_connect = 42, nr_accept = 43, nr_bind = 49, nr_listen = 50, nr_accept4 = 288;
        \\#elif defined(__aarch64__)
        \\  const uint32_t nr_socket = 198, nr_connect = 203, nr_accept = 202, nr_bind = 200, nr_listen = 201, nr_accept4 = 242;
        \\#else
        \\  return 0;
        \\#endif
        \\  struct sock_filter filter[] = {
        \\    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, (uint32_t)offsetof(struct seccomp_data, nr)),
        \\    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_socket, 5, 0),
        \\    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_connect, 4, 0),
        \\    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_accept, 3, 0),
        \\    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_bind, 2, 0),
        \\    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_listen, 1, 0),
        \\    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_accept4, 0, 1),
        \\    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES),
        \\    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        \\  };
        \\  struct sock_fprog prog = { (unsigned short)(sizeof(filter) / sizeof(filter[0])), filter };
        \\  return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog, 0, 0);
        \\#else
        \\  (void)job_dir;
        \\  return 0;
        \\#endif
        \\}
        \\int uk_meta_map_dax(void *mem, uint64_t phys_base, uint64_t map_len, uint64_t window_len, int fd, int ro) {
        \\#ifdef WASM_SMP
        \\  return wasm_rt_map_dax_shared((wasm_rt_shared_memory_t *)mem, phys_base, map_len, window_len, fd, ro);
        \\#else
        \\  (void)mem; (void)phys_base; (void)map_len; (void)window_len; (void)fd; (void)ro; return -1;
        \\#endif
        \\}
        \\void uk_meta_instantiate(void *inst, void *env, void *uk, void *wasi) {
        \\  (void)env; (void)uk; (void)wasi;
        \\  wasm2c_uk_instantiate(REKERNEL_INST_ARGS);
        \\}
        \\void uk_meta_free_inst(void *inst) { wasm2c_uk_free((w2c_uk *)inst); }
        \\void uk_meta_start(void *inst) {
        \\#ifdef REKERNEL_HAS_START
        \\  w2c_uk_0x5Fstart((w2c_uk *)inst);
        \\#else
        \\  (void)inst;
        \\#endif
        \\}
        \\void uk_meta_resume(void *inst) {
        \\#ifdef REKERNEL_HAS_RESUME
        \\  w2c_uk_kw_resume((w2c_uk *)inst);
        \\#else
        \\  (void)inst;
        \\#endif
        \\}
        \\void uk_meta_secondary_entry(void *inst, uint64_t idle) {
        \\#ifdef REKERNEL_HAS_SEC_ENTRY
        \\  w2c_uk_kw_secondary_entry((w2c_uk *)inst, idle);
        \\#else
        \\  (void)inst; (void)idle;
        \\#endif
        \\}
        \\void uk_meta_secondary_resume(void *inst, uint64_t idle) {
        \\#ifdef REKERNEL_HAS_SEC_RESUME
        \\  w2c_uk_kw_secondary_resume((w2c_uk *)inst, idle);
        \\#else
        \\  (void)inst; (void)idle;
        \\#endif
        \\}
        \\void uk_meta_ret_from_fork(void *inst, uint64_t prev, uint64_t next) {
        \\#ifdef REKERNEL_HAS_RET_FROM_FORK
        \\  w2c_uk_ret_from_fork((w2c_uk *)inst, prev, next);
        \\#else
        \\  (void)inst; (void)prev; (void)next;
        \\#endif
        \\}
        \\uint64_t uk_meta_irq_word_addr(void *inst) {
        \\#ifdef REKERNEL_HAS_HOST_IRQS
        \\  return (uint64_t)*w2c_uk_wasm_host_irqs((w2c_uk *)inst);
        \\#else
        \\  (void)inst; return 0;
        \\#endif
        \\}
        \\uint64_t uk_meta_init_flag_addr(void *inst) {
        \\#ifdef REKERNEL_HAS_INIT_FLAG
        \\  return (uint64_t)*w2c_uk_0x5F_wasm_init_memory_flag((w2c_uk *)inst);
        \\#else
        \\  (void)inst; return 0;
        \\#endif
        \\}
        \\static _Thread_local sigjmp_buf tls_exit_jmp;
        \\static _Thread_local int tls_exit_code = 0;
        \\void uk_meta_exit_longjmp(int kind, int code) {
        \\  tls_exit_code = code;
        \\  siglongjmp(tls_exit_jmp, kind);
        \\}
        \\int uk_meta_run_guarded(void (*fn)(void *), void *arg, int *trap_out, int *exit_code_out) {
        \\  int trap = WASM_RT_SETJMP(uk_meta_trap_jmp);
        \\  if (trap != 0) { if (trap_out) *trap_out = trap; return -1; }
        \\  int ex = sigsetjmp(tls_exit_jmp, 0);
        \\  if (ex != 0) { if (exit_code_out) *exit_code_out = tls_exit_code; return ex; }
        \\  fn(arg);
        \\  return 0;
        \\}
        \\void *uk_meta_get_unwind_target(void) { return (void *)wasm_rt_get_unwind_target(); }
        \\void uk_meta_set_unwind_target(void *t) { wasm_rt_set_unwind_target((WASM_RT_UNWIND_TARGET *)t); }
        \\const uint8_t *uk_meta_embedded_initrd(void) { return uk_embedded_initrd; }
        \\size_t uk_meta_embedded_initrd_len(void) { return uk_embedded_initrd_len; }
        \\const uint8_t *uk_meta_embedded_snapshot(void) { return uk_embedded_snapshot; }
        \\size_t uk_meta_embedded_snapshot_len(void) { return uk_embedded_snapshot_len; }
        \\const char *uk_meta_embedded_cmdline(void) { return uk_embedded_cmdline; }
        \\const char *uk_meta_embedded_ports(void) { return uk_embedded_ports; }
        \\size_t uk_meta_embedded_mem_mib(void) { return uk_embedded_mem_mib; }
        \\static int uk_meta_errno_to_linux(int e) {
        \\  switch (e) {
        \\    case 0: return 0;
        \\    case EACCES: case EPERM: return 13;
        \\    case EINVAL: return 22;
        \\    case EAGAIN: return 11;
        \\    case EINPROGRESS: return 115;
        \\    case ECONNREFUSED: return 111;
        \\    case EHOSTUNREACH: return 113;
        \\    case ENETUNREACH: return 101;
        \\    case ETIMEDOUT: return 110;
        \\    case ECONNRESET: return 104;
        \\    case EPIPE: return 32;
        \\    case EAFNOSUPPORT: return 97;
        \\    case EPROTONOSUPPORT: return 93;
        \\    case EMFILE: case ENFILE: return 24;
        \\    default: return 5;
        \\  }
        \\}
        \\int uk_meta_send_fd(int sock, const void *buf, size_t len, int fd) {
        \\  struct iovec iov = { (void *)buf, len };
        \\  struct msghdr msg;
        \\  memset(&msg, 0, sizeof(msg));
        \\  msg.msg_iov = &iov;
        \\  msg.msg_iovlen = 1;
        \\  char cbuf[CMSG_SPACE(sizeof(int))];
        \\  if (fd >= 0) {
        \\    memset(cbuf, 0, sizeof(cbuf));
        \\    msg.msg_control = cbuf;
        \\    msg.msg_controllen = sizeof(cbuf);
        \\    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
        \\    cm->cmsg_level = SOL_SOCKET;
        \\    cm->cmsg_type = SCM_RIGHTS;
        \\    cm->cmsg_len = CMSG_LEN(sizeof(int));
        \\    memcpy(CMSG_DATA(cm), &fd, sizeof(int));
        \\  }
        \\  ssize_t n;
        \\  do { n = sendmsg(sock, &msg, 0); } while (n < 0 && errno == EINTR);
        \\  return (n == (ssize_t)len) ? 0 : -1;
        \\}
        \\int uk_meta_recv_fd(int sock, void *buf, size_t len, int *fd_out) {
        \\  if (fd_out) *fd_out = -1;
        \\  struct iovec iov = { buf, len };
        \\  char cbuf[CMSG_SPACE(sizeof(int))];
        \\  struct msghdr msg;
        \\  memset(&msg, 0, sizeof(msg));
        \\  msg.msg_iov = &iov;
        \\  msg.msg_iovlen = 1;
        \\  msg.msg_control = cbuf;
        \\  msg.msg_controllen = sizeof(cbuf);
        \\  ssize_t n;
        \\  do { n = recvmsg(sock, &msg, 0); } while (n < 0 && errno == EINTR);
        \\  if (n != (ssize_t)len) return -1;
        \\  for (struct cmsghdr *cm = CMSG_FIRSTHDR(&msg); cm; cm = CMSG_NXTHDR(&msg, cm)) {
        \\    if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS &&
        \\        cm->cmsg_len >= CMSG_LEN(sizeof(int))) {
        \\      int rfd = -1;
        \\      memcpy(&rfd, CMSG_DATA(cm), sizeof(int));
        \\      if (rfd >= 0) {
        \\        fcntl(rfd, F_SETFD, FD_CLOEXEC);
        \\        if (fd_out) *fd_out = rfd; else close(rfd);
        \\      }
        \\      break;
        \\    }
        \\  }
        \\  return 0;
        \\}
        \\int uk_meta_get_so_error(int fd) {
        \\  int err = 0;
        \\  socklen_t slen = sizeof(err);
        \\  if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &slen) != 0)
        \\    return uk_meta_errno_to_linux(errno);
        \\  return uk_meta_errno_to_linux(err);
        \\}
        \\int uk_meta_broker_connect(int linux_af, int sock_type, const uint8_t *addr16, uint16_t port_be, int nonblock, int *out_fd) {
        \\  if (out_fd) *out_fd = -1;
        \\  int host_af = (linux_af == 2) ? AF_INET : ((linux_af == 10) ? AF_INET6 : -1);
        \\  int host_type = (sock_type == 1) ? SOCK_STREAM : ((sock_type == 2) ? SOCK_DGRAM : -1);
        \\  if (host_af < 0 || host_type < 0) return -97;
        \\  int fd = socket(host_af, host_type, 0);
        \\  if (fd < 0) return -uk_meta_errno_to_linux(errno);
        \\  int fl = fcntl(fd, F_GETFL, 0);
        \\  if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        \\  fcntl(fd, F_SETFD, FD_CLOEXEC);
        \\  if (host_type == SOCK_STREAM) {
        \\    int one = 1;
        \\    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        \\  }
        \\  struct sockaddr_storage ss;
        \\  socklen_t slen = 0;
        \\  memset(&ss, 0, sizeof(ss));
        \\  if (host_af == AF_INET) {
        \\    struct sockaddr_in *sin = (struct sockaddr_in *)&ss;
        \\    sin->sin_family = AF_INET;
        \\    sin->sin_port = port_be;
        \\    memcpy(&sin->sin_addr, addr16, 4);
        \\    slen = sizeof(*sin);
        \\  } else {
        \\    struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&ss;
        \\    sin6->sin6_family = AF_INET6;
        \\    sin6->sin6_port = port_be;
        \\    memcpy(&sin6->sin6_addr, addr16, 16);
        \\    slen = sizeof(*sin6);
        \\  }
        \\  int rc = connect(fd, (struct sockaddr *)&ss, slen);
        \\  if (rc == 0) {
        \\    if (out_fd) *out_fd = fd;
        \\    return 0;
        \\  }
        \\  int e = errno;
        \\  if (e == EINPROGRESS) {
        \\    if (nonblock) {
        \\      if (out_fd) *out_fd = fd;
        \\      return 1;
        \\    }
        \\    struct pollfd pfd = { fd, POLLOUT, 0 };
        \\    int pr;
        \\    do { pr = poll(&pfd, 1, 15000); } while (pr < 0 && errno == EINTR);
        \\    if (pr <= 0) {
        \\      close(fd);
        \\      return -110;
        \\    }
        \\    int so_err = 0;
        \\    socklen_t elen = sizeof(so_err);
        \\    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &elen) != 0 || so_err != 0) {
        \\      close(fd);
        \\      return -uk_meta_errno_to_linux(so_err ? so_err : errno);
        \\    }
        \\    if (out_fd) *out_fd = fd;
        \\    return 0;
        \\  }
        \\  close(fd);
        \\  return -uk_meta_errno_to_linux(e);
        \\}
        \\int uk_meta_resolve_host(const char *host, uint8_t *out_af, uint8_t *out_addrs16, int max_addrs) {
        \\  struct addrinfo hints, *res = NULL;
        \\  memset(&hints, 0, sizeof(hints));
        \\  hints.ai_family = AF_UNSPEC;
        \\  hints.ai_socktype = SOCK_STREAM;
        \\  if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return 0;
        \\  int count = 0;
        \\  for (struct addrinfo *p = res; p && count < max_addrs; p = p->ai_next) {
        \\    if (p->ai_family == AF_INET) {
        \\      struct sockaddr_in *sin = (struct sockaddr_in *)p->ai_addr;
        \\      out_af[count] = 2;
        \\      memset(out_addrs16 + count * 16, 0, 16);
        \\      memcpy(out_addrs16 + count * 16, &sin->sin_addr, 4);
        \\      count++;
        \\    } else if (p->ai_family == AF_INET6) {
        \\      struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)p->ai_addr;
        \\      out_af[count] = 10;
        \\      memcpy(out_addrs16 + count * 16, &sin6->sin6_addr, 16);
        \\      count++;
        \\    }
        \\  }
        \\  freeaddrinfo(res);
        \\  return count;
        \\}
        \\#ifdef REKERNEL_PGO_GEN
        \\#include <stdio.h>
        \\#include <stdlib.h>
        \\#include <sys/mman.h>
        \\#include <unistd.h>
        \\extern void __llvm_profile_set_filename(const char *Name);
        \\extern int __llvm_profile_set_file_object(FILE *File, int EnableMerge);
        \\extern int __llvm_profile_write_file(void);
        \\#define UK_PGO_MAX_SLOTS 256
        \\static FILE *uk_pgo_files[UK_PGO_MAX_SLOTS];
        \\static volatile int *uk_pgo_slot = NULL;
        \\void uk_meta_pgo_init(void) {
        \\  const char *dir = getenv("REKERNEL_PGO_DIR");
        \\  if (!dir || !dir[0]) return;
        \\  void *p = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
        \\  if (p == MAP_FAILED) return;
        \\  uk_pgo_slot = (volatile int *)p;
        \\  *uk_pgo_slot = 0;
        \\  for (int i = 0; i < UK_PGO_MAX_SLOTS; i++) {
        \\    char buf[512];
        \\    snprintf(buf, sizeof(buf), "%s/rk-%03d.profraw", dir, i);
        \\    uk_pgo_files[i] = fopen(buf, "wb");
        \\  }
        \\}
        \\void uk_meta_pgo_flush(void) {
        \\  if (!uk_pgo_slot) return;
        \\  int slot = __sync_fetch_and_add(uk_pgo_slot, 1);
        \\  if (slot < 0 || slot >= UK_PGO_MAX_SLOTS || !uk_pgo_files[slot]) return;
        \\  __llvm_profile_set_filename("rk.profraw");
        \\  __llvm_profile_set_file_object(uk_pgo_files[slot], 0);
        \\  (void)__llvm_profile_write_file();
        \\  fflush(uk_pgo_files[slot]);
        \\}
        \\#else
        \\void uk_meta_pgo_init(void) {}
        \\void uk_meta_pgo_flush(void) {}
        \\#endif
        \\
    ;
    var jit_prep: jit_cache.PrepareResult = .{
        .modules = &.{},
        .work_dir = "",
        .cache_hits = 0,
        .compiled_new = 0,
        .skipped_invalid = 0,
    };
    const jit_use_obj_cache = (opts.pgo_generate == null and opts.pgo_use == null);
    if (is_zig_host and has_jit_table) {
        if (opts.jit_cache) |jc_dir| {
            jit_prep = try jit_cache.prepareCache(
                a,
                io,
                jc_dir,
                tmp,
                wasm2c_bin,
                opts.opt,
                is_smp,
                opts.deterministic_fuel,
                opts.lto,
                jit_use_obj_cache,
            );
            timer.lap(a, "jit-prep");
            timer.note(a, "(jit {d} hits/{d} new)", .{ jit_prep.cache_hits, jit_prep.compiled_new });
        }
    }
    if (is_zig_host) {
        const existing = try std.Io.Dir.cwd().readFileAlloc(io, meta_c, a, .unlimited);
        const jit_glue = try jit_cache.generateMetaGlue(a, jit_prep.modules);
        const a64_glue = if (has_a64_app) try std.fmt.allocPrint(a,
            \\#include "a64app.h"
            \\extern u64 w2c_uk_kw_uk_syscall_host(void *inst, u64 a0, u64 a1, u64 a2, u64 a3, u64 a4, u64 a5, u64 a6);
            \\extern u32 w2c_uk_install_sig_trampoline(void *raw_inst, void (*fn)(void *, u32));
            \\static void *g_a64_mem = NULL;
            \\static w2c_a64app g_a64_inst;
            \\static int g_a64_inst_inited = 0;
            \\uint8_t *dyn_glue_mem_data(void) {{ return g_a64_mem ? uk_meta_mem_data(g_a64_mem) : NULL; }}
            \\uint64_t dyn_glue_mem_size(void) {{ return g_a64_mem ? uk_meta_mem_size(g_a64_mem) : 0ULL; }}
            \\uint8_t uk_meta_has_a64_app(void) {{ return 1; }}
            \\uint64_t uk_meta_a64_arena_base(void) {{ return 0x{x}ULL; }}
            \\uint64_t uk_meta_a64_arena_size(void) {{ return 0x{x}ULL; }}
            \\int uk_meta_a64_configure_cow(void *mem) {{
            \\  if (!mem) return -1;
            \\  g_a64_mem = mem;
            \\#ifdef WASM_SMP
            \\  wasm_rt_shared_memory_t *m = (wasm_rt_shared_memory_t *)mem;
            \\#else
            \\  wasm_rt_memory_t *m = (wasm_rt_memory_t *)mem;
            \\#endif
            \\  if (!m->data) return -1;
            \\  uint64_t base = uk_meta_a64_arena_base();
            \\  uint64_t size = uk_meta_a64_arena_size();
            \\  uint64_t end = base + size;
            \\  void *target = (uint8_t *)m->data + base;
            \\  void *mapped = mmap(target, (size_t)size, PROT_READ | PROT_WRITE,
            \\                      MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
            \\  if (mapped != target) return -1;
            \\  if (end > m->size) {{
            \\    m->size = end;
            \\    m->pages = end / m->page_size;
            \\  }}
            \\  return 0;
            \\}}
            \\uint64_t uk_meta_uk_syscall(void *uk_inst, uint64_t nr, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) {{
            \\  return w2c_uk_kw_uk_syscall_host(uk_inst, nr, a0, a1, a2, a3, a4, a5);
            \\}}
            \\uint32_t uk_meta_a64_install_sig_trampoline(void *uk_inst, void (*fn)(void *, uint32_t)) {{
            \\  return w2c_uk_install_sig_trampoline(uk_inst, fn);
            \\}}
            \\uint32_t uk_meta_a64_enter(void *env, uint32_t argc, uint64_t argv, uint64_t envp) {{
            \\  if (!g_a64_inst_inited) {{
            \\    wasm2c_a64app_instantiate(&g_a64_inst, (struct w2c_env *)env);
            \\    g_a64_inst_inited = 1;
            \\  }}
            \\  return w2c_a64app_kw_unikernel_entry(&g_a64_inst, argc, argv, envp);
            \\}}
            \\void uk_meta_a64_signal_call(uint64_t handler_pc, uint32_t sig) {{
            \\  if (!g_a64_inst_inited) return;
            \\  w2c_a64app_kw_a64_signal_call(&g_a64_inst, handler_pc, sig);
            \\}}
            \\
        , .{ a64_arena_base, a64_arena_size }) else
            \\uint8_t uk_meta_has_a64_app(void) { return 0; }
            \\uint64_t uk_meta_a64_arena_base(void) { return 0; }
            \\uint64_t uk_meta_a64_arena_size(void) { return 0; }
            \\int uk_meta_a64_configure_cow(void *mem) { (void)mem; return -1; }
            \\uint64_t uk_meta_uk_syscall(void *uk_inst, uint64_t nr, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) {
            \\  (void)uk_inst; (void)nr; (void)a0; (void)a1; (void)a2; (void)a3; (void)a4; (void)a5; return (uint64_t)-38LL;
            \\}
            \\uint32_t uk_meta_a64_install_sig_trampoline(void *uk_inst, void (*fn)(void *, uint32_t)) {
            \\  (void)uk_inst; (void)fn; return 0;
            \\}
            \\uint32_t uk_meta_a64_enter(void *env, uint32_t argc, uint64_t argv, uint64_t envp) {
            \\  (void)env; (void)argc; (void)argv; (void)envp; return 1;
            \\}
            \\void uk_meta_a64_signal_call(uint64_t handler_pc, uint32_t sig) {
            \\  (void)handler_pc; (void)sig;
            \\}
            \\
        ;
        const combined = try std.fmt.allocPrint(a, "{s}\n#define REKERNEL_INST_ARGS {s}\n{s}\n{s}\n{s}", .{ existing, inst_call_args, zig_host_bridge, jit_glue, a64_glue });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_c, .data = combined });
    }

    // 3. Collect all shard .c files generated by wasm2c.
    var shard_files: std.ArrayList([]const u8) = .empty;
    {
        var dir = try std.Io.Dir.cwd().openDir(io, tmp, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |ent| {
            if (std.mem.endsWith(u8, ent.name, ".c")) {
                const is_uk_shard = (std.mem.eql(u8, ent.name, "uk.c") or std.mem.startsWith(u8, ent.name, "uk_")) and
                    !std.mem.eql(u8, ent.name, "uk_embedded_meta.c");
                const is_a64_shard = has_a64_app and (std.mem.eql(u8, ent.name, "a64app.c") or std.mem.startsWith(u8, ent.name, "a64app_"));
                if (is_uk_shard or is_a64_shard) {
                    try shard_files.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ tmp, ent.name }));
                }
            }
        }
    }
    std.mem.sort([]const u8, shard_files.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);

    // 4. Build compile job list (runtime, host, embedded assets, shards).
    var base_flags: std.ArrayList([]const u8) = .empty;
    try base_flags.append(a, try std.fmt.allocPrint(a, "-{s}", .{opts.opt}));
    if (!std.mem.eql(u8, opts.opt, "O0")) {
        // Unlock ARMv8.1+ LSE atomics (casal/ldaddal) and host microarch tuning.
        // Inside Nix sandbox builds (`NIX_BUILD_TOP`), stay portable instead of `-mcpu=native`.
        const in_nix = c.getenv("NIX_BUILD_TOP") != null;
        if (!in_nix) {
            if (builtin.cpu.arch == .aarch64) {
                try base_flags.append(a, "-mcpu=native");
            } else if (builtin.cpu.arch == .x86_64) {
                try base_flags.append(a, "-march=native");
            }
        } else if (builtin.cpu.arch == .aarch64) {
            try base_flags.append(a, "-march=armv8.2-a+lse");
        }
    }
    var host_harden_flags: std.ArrayList([]const u8) = .empty;
    try host_harden_flags.append(a, "-fstack-protector-strong");
    try host_harden_flags.append(a, "-ftrivial-auto-var-init=zero");
    if (is_zig_host) {
        try base_flags.append(a, "-DWASM_RT_TRAP_HANDLER=uk_meta_trap_handler");
    }
    if (has_start) try base_flags.append(a, "-DREKERNEL_HAS_START=1");
    if (has_resume) try base_flags.append(a, "-DREKERNEL_HAS_RESUME=1");
    if (has_sec_entry) try base_flags.append(a, "-DREKERNEL_HAS_SEC_ENTRY=1");
    if (has_sec_resume) try base_flags.append(a, "-DREKERNEL_HAS_SEC_RESUME=1");
    if (has_init_flag) try base_flags.append(a, "-DREKERNEL_HAS_INIT_FLAG=1");
    if (has_ret_from_fork) try base_flags.append(a, "-DREKERNEL_HAS_RET_FROM_FORK=1");
    if (has_host_irqs) try base_flags.append(a, "-DREKERNEL_HAS_HOST_IRQS=1");
    if (has_env_mem) try base_flags.append(a, "-DREKERNEL_HAS_ENV_MEM=1");
    if (has_jit_table) try base_flags.append(a, "-DREKERNEL_HAS_JIT_TABLE=1");
    if (opts.lib) {
        try base_flags.append(a, "-DKW_W2C_LIB=1");
        try base_flags.append(a, "-DWASM_RT_SKIP_SIGNAL_RECOVERY=1");
        // wasm2c would count the depth of calls instead, for each host thread, which runs many
        // of the guest's tasks. The page below each task's stack ends one that overflows.
        try base_flags.append(a, "-DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1");
    }
    if (is_smp) {
        try base_flags.append(a, "-DWASM_SMP=1");
        try base_flags.append(a, "-DWASM_RT_FAST_SHARED_MEM=1");
        try base_flags.append(a, "-DWASM_RT_MEM64_GUARD_PAGES=1");
        try base_flags.append(a, "-DWASM_RT_MEM64_VIRTUAL_GUARD=1");
        try base_flags.append(a, "-DWASM_RT_SINGLE_GLOBAL_MEM_BASE=1");
        try base_flags.append(a, "-DWASM_RT_SINGLE_THREAD_UNWIND=1");
        try base_flags.append(a, "-DWASM_RT_FIXED_MEMORY_SIZE=1");
        if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) {
            try base_flags.append(a, "-DWASM_RT_ALLOW_SEGUE=1");
            try base_flags.append(a, "-DWASM_RT_SEGUE_FREE_SEGMENT=1");
            try base_flags.append(a, "-mfsgsbase");
        }
    }
    try base_flags.append(a, try std.fmt.allocPrint(a, "-I{s}", .{runtime_dir}));
    try base_flags.append(a, try std.fmt.allocPrint(a, "-I{s}", .{include_dir}));
    try base_flags.append(a, try std.fmt.allocPrint(a, "-I{s}", .{tmp}));
    if (fileExists(io, simde_dir)) {
        try base_flags.append(a, try std.fmt.allocPrint(a, "-I{s}", .{simde_dir}));
    }

    var c_only_flags: std.ArrayList([]const u8) = .empty;
    var link_flags: std.ArrayList([]const u8) = .empty;
    const is_clang = isClang(a, io, cc);
    const max_jobs = maxJobs();
    if (opts.lto) {
        try c_only_flags.append(a, "-flto=thin");
        try link_flags.append(a, "-flto=thin");
    }
    if (builtin.os.tag == .linux and is_clang and !std.mem.eql(u8, opts.opt, "O0")) {
        // Use ld.lld on Linux when available so LLVM PGO `.llvm.call-graph-profile`
        // (hot-function contiguous layout), `--icf=safe`, and `-z keep-text-section-prefix`
        // all take effect (GNU ld ignores `.llvm.call-graph-profile`).
        if (findLld(a, io, cc)) |lld_path| {
            try link_flags.append(a, try std.fmt.allocPrint(a, "--ld-path={s}", .{lld_path}));
            try link_flags.append(a, "-Wl,--icf=safe");
            try link_flags.append(a, "-Wl,-z,keep-text-section-prefix");
            if (opts.lto) {
                try link_flags.append(a, try std.fmt.allocPrint(a, "-Wl,--thinlto-jobs={d}", .{max_jobs}));
                if (std.mem.eql(u8, opts.opt, "O3")) try link_flags.append(a, "-Wl,--lto-O3");
                // Code generation happens in the linker, which keeps its own cache of it.
                if (opts.obj_cache_dir) |dir| {
                    try link_flags.append(a, try std.fmt.allocPrint(a, "-Wl,--thinlto-cache-dir={s}/thinlto", .{dir}));
                    try link_flags.append(a, try std.fmt.allocPrint(a, "-Wl,--thinlto-cache-policy=cache_size_bytes={d}", .{obj_cache.default_max_bytes}));
                }
            }
            if (opts.lto and opts.pgo_use != null and builtin.cpu.arch == .x86_64) {
                try link_flags.append(a, "-Wl,-mllvm,-split-machine-functions");
            }
        }
    }
    if (opts.pgo_generate) |pg| {
        try std.Io.Dir.cwd().createDirPath(io, pg);
        // Use bare `-fprofile-generate` (without `=dir`) so `__llvm_profile_set_file_object`
        // can write directly into pre-opened FILE* slots inside Seatbelt/seccomp-bpf.
        try c_only_flags.append(a, "-fprofile-generate");
        try c_only_flags.append(a, "-DREKERNEL_PGO_GEN=1");
        try link_flags.append(a, "-fprofile-generate");
    } else if (opts.pgo_use) |pu| {
        const f = try std.fmt.allocPrint(a, "-fprofile-use={s}", .{pu});
        try c_only_flags.append(a, f);
        try c_only_flags.append(a, "-Wno-profile-instr-out-of-date");
        try c_only_flags.append(a, "-Wno-profile-instr-unprofiled");
        try link_flags.append(a, f);
    }

    var jobs: std.ArrayList(CompileJob) = .empty;
    var objs: std.ArrayList([]const u8) = .empty;

    // A source in `dir` is compiled there, by its name, where the caller gives `dir`: its path is in
    // the names that profiles have for its static functions, and in the keys of ThinLTO's cache,
    // where one such file on another path makes every module miss.
    const addJob = struct {
        fn add(
            alloc: std.mem.Allocator,
            jlist: *std.ArrayList(CompileJob),
            olist: *std.ArrayList([]const u8),
            compiler: []const u8,
            bflags: []const []const u8,
            extra: []const []const u8,
            dir: ?[]const u8,
            src: []const u8,
            obj: []const u8,
            cacheable: bool,
        ) !void {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.append(alloc, compiler);
            try argv.appendSlice(alloc, bflags);
            try argv.appendSlice(alloc, extra);
            try argv.appendSlice(alloc, &.{ "-c", if (dir != null) std.fs.path.basename(src) else src, "-o", obj });
            try jlist.append(alloc, .{ .argv = try argv.toOwnedSlice(alloc), .cwd = dir, .cacheable = cacheable });
            try olist.append(alloc, obj);
        }
    }.add;

    const rt_files = [_][]const u8{
        try std.fmt.allocPrint(a, "{s}/wasm-rt-impl.c", .{runtime_dir}),
        try std.fmt.allocPrint(a, "{s}/wasm-rt-mem-impl.c", .{runtime_dir}),
        try std.fmt.allocPrint(a, "{s}/wasm-rt-exceptions-impl.c", .{runtime_dir}),
    };
    const darwin_warn: []const []const u8 = if (builtin.os.tag == .macos) &.{"-Wno-deprecated-declarations"} else &.{};

    for (rt_files, 0..) |src, i| {
        var extra: std.ArrayList([]const u8) = .empty;
        try extra.appendSlice(a, c_only_flags.items);
        try extra.appendSlice(a, host_harden_flags.items);
        try extra.appendSlice(a, &wasm_rt_defines);
        try extra.appendSlice(a, darwin_warn);
        try addJob(a, &jobs, &objs, cc, base_flags.items, extra.items, null, src, try std.fmt.allocPrint(a, "{s}/rt_{d}.o", .{ tmp, i }), true);
    }
    if (is_zig_host) {
        const zig_bin = try findZig(a, io);
        const uk_cfg_path = try std.fmt.allocPrint(a, "{s}/uk_cfg.zig", .{tmp});
        const cfg_src = try std.fmt.allocPrint(a, "pub const is_smp: bool = {s};\npub const is_lib: bool = {s};\npub const is_snapshot: bool = {s};\n", .{
            if (is_smp) "true" else "false",
            if (opts.lib) "true" else "false",
            if (opts.snapshot_blob != null) "true" else "false",
        });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = uk_cfg_path, .data = cfg_src });
        const host_obj = try std.fmt.allocPrint(a, "{s}/host.o", .{tmp});
        const mroot = try std.fmt.allocPrint(a, "-Mroot={s}", .{opts.host_src});
        const mcfg = try std.fmt.allocPrint(a, "-Muk_cfg={s}", .{uk_cfg_path});
        const femit = try std.fmt.allocPrint(a, "-femit-bin={s}", .{host_obj});
        const zopt: []const u8 = if (std.mem.eql(u8, opts.opt, "O0")) "-ODebug" else "-OReleaseFast";
        var zargv: std.ArrayList([]const u8) = .empty;
        // Note: in Zig 0.17.1, `-O*` applies per-module to the *following* `-M...` flag!
        try zargv.appendSlice(a, &.{ zig_bin, "build-obj", "-fllvm", "-fno-stack-check", "-fstack-protector" });
        if (!std.mem.eql(u8, opts.opt, "O0") and c.getenv("NIX_BUILD_TOP") == null) {
            try zargv.append(a, "-mcpu=native");
        }
        try zargv.appendSlice(a, &.{ zopt, "--dep", "uk_cfg", mroot, zopt, mcfg, "-lc", femit });
        try jobs.append(a, .{ .argv = try zargv.toOwnedSlice(a) });
        try objs.append(a, host_obj);
        if (has_a64_app) {
            const step_src = try std.fmt.allocPrint(a, "{s}/runtime/a64_step.zig", .{opts.repo_root});
            const step_obj = try std.fmt.allocPrint(a, "{s}/a64_step.o", .{tmp});
            const step_mroot = try std.fmt.allocPrint(a, "-Mroot={s}", .{step_src});
            const step_femit = try std.fmt.allocPrint(a, "-femit-bin={s}", .{step_obj});
            var sargv: std.ArrayList([]const u8) = .empty;
            try sargv.appendSlice(a, &.{ zig_bin, "build-obj", "-fllvm", "-fno-stack-check", "-fstack-protector" });
            if (!std.mem.eql(u8, opts.opt, "O0") and c.getenv("NIX_BUILD_TOP") == null) {
                try sargv.append(a, "-mcpu=native");
            }
            try sargv.appendSlice(a, &.{ zopt, step_mroot, "-lc", step_femit });
            try jobs.append(a, .{ .argv = try sargv.toOwnedSlice(a) });
            try objs.append(a, step_obj);
        }
        if (builtin.os.tag == .macos and !opts.lib) {
            const disp_m = try std.fmt.allocPrint(a, "{s}/runtime/rekernel_display_macos.m", .{opts.repo_root});
            if (fileExists(io, disp_m)) {
                const disp_o = try std.fmt.allocPrint(a, "{s}/display_macos.o", .{tmp});
                const rt_inc = try std.fmt.allocPrint(a, "-I{s}/runtime", .{opts.repo_root});
                try jobs.append(a, .{ .argv = try a.dupe([]const u8, &.{
                    cc, "-O2", "-fobjc-arc", "-fstack-protector-strong", "-Wno-deprecated-declarations", rt_inc, "-c", disp_m, "-o", disp_o,
                }) });
                try objs.append(a, disp_o);
            }
        }
    } else {
        var extra: std.ArrayList([]const u8) = .empty;
        try extra.appendSlice(a, c_only_flags.items);
        try extra.appendSlice(a, host_harden_flags.items);
        try extra.appendSlice(a, darwin_warn);
        try addJob(a, &jobs, &objs, cc, base_flags.items, extra.items, null, opts.host_src, try std.fmt.allocPrint(a, "{s}/host.o", .{tmp}), false);
    }
    for (extra_sources.items, 0..) |src, i| {
        var extra: std.ArrayList([]const u8) = .empty;
        if (std.mem.endsWith(u8, src, ".c")) {
            try extra.appendSlice(a, c_only_flags.items);
            try extra.appendSlice(a, host_harden_flags.items);
        }
        try addJob(a, &jobs, &objs, cc, base_flags.items, extra.items, tmp, src, try std.fmt.allocPrint(a, "{s}/emb_{d}.o", .{ tmp, i }), false);
    }
    for (shard_files.items, 0..) |src, i| {
        var extra: std.ArrayList([]const u8) = .empty;
        try extra.appendSlice(a, c_only_flags.items);
        if (!std.mem.eql(u8, opts.opt, "O0")) {
            try extra.append(a, "-fomit-frame-pointer");
            try extra.append(a, "-fno-math-errno");
            // With PGO profiles on x86_64 Linux, split cold TRAP(OOB)/error blocks
            // into `.text.split` so hot functions stay compact in L1i & iTLB.
            if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64 and is_clang and opts.pgo_use != null) {
                try extra.append(a, "-fsplit-machine-functions");
            }
        }
        try extra.append(a, "-w");
        try addJob(a, &jobs, &objs, cc, base_flags.items, extra.items, tmp, src, try std.fmt.allocPrint(a, "{s}/shard_{d}.o", .{ tmp, i }), true);
    }

    // Schedule compilation of any uncached kw_host_jit AOT modules into the
    // persistent object cache (or temp PGO objects when PGO is active so baked
    // JIT blocks are also profile-guided without polluting the clean cache).
    if (jit_prep.modules.len > 0) {
        const jit_inc_flag = try std.fmt.allocPrint(a, "-I{s}", .{jit_prep.work_dir});
        for (jit_prep.modules) |mod| {
            if (mod.c_path) |c_src| {
                const tmp_obj = mod.tmp_obj_path.?;
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.append(a, cc);
                try argv.appendSlice(a, base_flags.items);
                if (!jit_use_obj_cache) {
                    try argv.appendSlice(a, c_only_flags.items);
                } else if (opts.lto) {
                    try argv.append(a, "-flto=thin");
                }
                if (!std.mem.eql(u8, opts.opt, "O0")) {
                    try argv.append(a, "-fomit-frame-pointer");
                    try argv.append(a, "-fno-math-errno");
                }
                try argv.append(a, "-w");
                try argv.append(a, jit_inc_flag);
                // Compile from cwd=jit_work with relative basename so Clang IR PGO
                // keys match deterministically across temp directories.
                const rel_c = std.fs.path.basename(c_src);
                try argv.appendSlice(a, &.{ "-c", rel_c, "-o", tmp_obj });
                // PGO builds keep JIT objects out of the per-ABI JIT object cache
                // (they depend on the profile), so let the general object cache
                // serve them instead: its key includes the profile's content.
                try jobs.append(a, .{ .argv = try argv.toOwnedSlice(a), .cwd = jit_prep.work_dir, .cacheable = !jit_use_obj_cache });
            }
        }
    }

    // 5. Compile all C/S files in parallel across CPU cores.
    timer.lap(a, "prep");
    const worker_count = @min(max_jobs, jobs.items.len);
    const durations_ns = try a.alloc(i96, jobs.items.len);
    @memset(durations_ns, 0);
    var cache_state: ?obj_cache.ObjCache = null;
    if (opts.obj_cache_dir) |dir| {
        var target_flags: std.ArrayList([]const u8) = .empty;
        for (base_flags.items) |f| if (std.mem.startsWith(u8, f, "-m")) try target_flags.append(a, f);
        cache_state = obj_cache.ObjCache.init(a, io, dir, .{
            .cc = cc,
            .target_flags = target_flags.items,
            .include_dirs = &.{ runtime_dir, simde_dir, include_dir },
            .tool_files = &.{wasm2c_bin},
            .profile = opts.pgo_use,
        }) catch |err| blk: {
            const msg = try std.fmt.allocPrint(a, "rekernel: object cache disabled ({s}: {t})\n", .{ dir, err });
            _ = std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
            break :blk null;
        };
        timer.lap(a, "obj-cache-init");
    }
    var pool_ctx: PoolCtx = .{
        .gpa = gpa,
        .io = io,
        .jobs = jobs.items,
        .durations_ns = durations_ns,
        .cache = if (cache_state) |*cs| cs else null,
        .tmp_dir = tmp,
        .next_idx = std.atomic.Value(usize).init(0),
        .failed = std.atomic.Value(bool).init(false),
    };
    const threads = try a.alloc(std.Thread, worker_count);
    for (0..worker_count) |ti| {
        threads[ti] = try std.Thread.spawn(.{}, workerFn, .{&pool_ctx});
    }
    for (threads) |t| t.join();
    if (pool_ctx.failed.load(.acquire)) return error.CompileFailed;
    timer.lap(a, "compile");
    if (opts.timings and jobs.items.len > 0) {
        var sum_ns: i96 = 0;
        var slowest: usize = 0;
        for (durations_ns, 0..) |d, i| {
            sum_ns += d;
            if (d > durations_ns[slowest]) slowest = i;
        }
        timer.note(a, "(jobs={d} workers={d} cpu={d}ms slowest={s}:{d}ms)", .{
            jobs.items.len, worker_count, nsToMs(sum_ns), jobs.items[slowest].label(), nsToMs(durations_ns[slowest]),
        });
    }
    if (cache_state) |*cs| {
        timer.note(a, "(obj-cache {d} hits/{d} misses)", .{ cs.hits.load(.monotonic), cs.misses.load(.monotonic) });
        cs.prune(a, io, obj_cache.default_max_bytes) catch {};
    }

    if (jit_prep.modules.len > 0) {
        try jit_cache.commitCompiledObjects(io, jit_prep.modules);
        if (!opts.lib) {
            // Bundle cached JIT objects into a static archive in bounded batches so
            // linking scales to thousands of blocks without hitting ARG_MAX.
            const jit_archive = try std.fmt.allocPrint(a, "{s}/libuk_jit_cache.a", .{tmp});
            std.Io.Dir.cwd().deleteFile(io, jit_archive) catch {};
            var idx: usize = 0;
            const batch_size: usize = 256;
            while (idx < jit_prep.modules.len) : (idx += batch_size) {
                const end = @min(idx + batch_size, jit_prep.modules.len);
                var ar_argv: std.ArrayList([]const u8) = .empty;
                try ar_argv.appendSlice(a, &.{ "ar", "rcs", jit_archive });
                for (jit_prep.modules[idx..end]) |mod| {
                    try ar_argv.append(a, mod.obj_path);
                }
                try runChecked(a, io, ar_argv.items);
            }
            try objs.append(a, jit_archive);
        }
        timer.lap(a, "jit-archive");
    }

    // 6. Link executable or archive static library (.a + unkernel_w2c.h).
    if (std.fs.path.dirname(opts.output_path)) |parent| {
        if (parent.len > 0) std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    var header_out: ?[]u8 = null;
    if (opts.lib) {
        std.Io.Dir.cwd().deleteFile(io, opts.output_path) catch {};
        var ar_argv: std.ArrayList([]const u8) = .empty;
        try ar_argv.appendSlice(a, &.{ "ar", "rcs", opts.output_path });
        try ar_argv.appendSlice(a, objs.items);
        try runChecked(a, io, ar_argv.items);
        if (jit_prep.modules.len > 0) {
            var idx: usize = 0;
            const batch_size: usize = 256;
            while (idx < jit_prep.modules.len) : (idx += batch_size) {
                const end = @min(idx + batch_size, jit_prep.modules.len);
                var jar_argv: std.ArrayList([]const u8) = .empty;
                try jar_argv.appendSlice(a, &.{ "ar", "rcs", opts.output_path });
                for (jit_prep.modules[idx..end]) |mod| {
                    try jar_argv.append(a, mod.obj_path);
                }
                try runChecked(a, io, jar_argv.items);
            }
        }

        const pub_hdr = try std.fmt.allocPrint(a, "{s}/unkernel_w2c.h", .{include_dir});
        const out_dir = std.fs.path.dirname(opts.output_path) orelse ".";
        const dst_hdr = try std.fmt.allocPrint(gpa, "{s}/unkernel_w2c.h", .{out_dir});
        const hdr_bytes = std.Io.Dir.cwd().readFileAlloc(io, pub_hdr, a, .unlimited) catch |err| {
            std.debug.print("rekernel: the header of the library, {s}: {s}\n", .{ pub_hdr, @errorName(err) });
            return err;
        };
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst_hdr, .data = hdr_bytes });
        header_out = dst_hdr;
    } else {
        var link_argv: std.ArrayList([]const u8) = .empty;
        try link_argv.append(a, cc);
        try link_argv.append(a, try std.fmt.allocPrint(a, "-{s}", .{opts.opt}));
        try link_argv.appendSlice(a, link_flags.items);
        try link_argv.appendSlice(a, objs.items);
        if (builtin.os.tag == .macos and is_zig_host) {
            const disp_m = try std.fmt.allocPrint(a, "{s}/runtime/rekernel_display_macos.m", .{opts.repo_root});
            if (fileExists(io, disp_m)) {
                try link_argv.appendSlice(a, &.{ "-framework", "Cocoa", "-framework", "CoreGraphics", "-framework", "QuartzCore" });
            }
        }
        if (builtin.os.tag == .linux) {
            try link_argv.append(a, "-ldl");
        }
        try link_argv.appendSlice(a, &.{ "-lm", "-lpthread", "-o", opts.output_path });
        try runChecked(a, io, link_argv.items);
        timer.lap(a, "link");

        if (opts.strip) {
            if (findInPath(a, io, "strip")) |strip_bin| {
                const strip_argv: []const []const u8 = if (builtin.os.tag == .macos)
                    &.{ strip_bin, "-x", opts.output_path }
                else
                    &.{ strip_bin, "--strip-unneeded", opts.output_path };
                runChecked(a, io, strip_argv) catch {};
            }
        }
    }

    const out_stat = try std.Io.Dir.cwd().statFile(io, opts.output_path, .{});
    timer.emit(a, opts.output_path);
    return .{
        .output_path = try gpa.dupe(u8, opts.output_path),
        .header_path = header_out,
        .binary_bytes = out_stat.size,
        .shards = shards,
        .jit_baked = jit_prep.modules.len,
        .jit_obj_hits = jit_prep.cache_hits,
        .jit_obj_compiled = jit_prep.compiled_new,
    };
}

test "a relative path is made absolute" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    const here = try std.process.currentPathAlloc(io, a);

    try std.testing.expectEqualStrings("/p/merged.profdata", try absolutePath(a, io, "/p/merged.profdata"));
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s}/merged.profdata", .{here}),
        try absolutePath(a, io, "merged.profdata"),
    );
}

test "a compiler is a Clang by what it defines, not by its path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "clang");
    const compilers = [_]struct { path: []const u8, defines: []const u8, clang: bool }{
        .{ .path = "clang/gcc", .defines = "__GNUC__ 15", .clang = false },
        .{ .path = "cc", .defines = "__clang__ 1", .clang = true },
    };
    for (compilers) |compiler| {
        try tmp.dir.writeFile(io, .{
            .sub_path = compiler.path,
            .data = try std.fmt.allocPrint(a, "#!/bin/sh\necho '#define {s}'\n", .{compiler.defines}),
            .flags = .{ .permissions = .executable_file },
        });
        const cc = try tmp.dir.realPathFileAlloc(io, compiler.path, a);
        try std.testing.expectEqual(compiler.clang, isClang(a, io, cc));
        try std.testing.expectEqualStrings(cc, try findCompiler(a, io, cc));
    }
    try std.testing.expectError(error.NoCompilerFound, findCompiler(a, io, "no-such-compiler"));
}

test "a large module is split into more C files" {
    const mib = 1024 * 1024;
    try std.testing.expectEqual(8, defaultShards(1 * mib));
    try std.testing.expectEqual(16, defaultShards(4 * mib));
    try std.testing.expectEqual(32, defaultShards(12 * mib));
    try std.testing.expectEqual(32, defaultShards(96 * mib));
    try std.testing.expectEqual(132, defaultShards(396 * mib));
    try std.testing.expectEqual(240, defaultShards(4096 * mib));
}
