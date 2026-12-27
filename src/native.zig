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
const program = @import("program.zig");
const program_glue = @import("program_glue.zig");
const wasm = @import("wasm.zig");

/// `span_log2` in `runtime/fibers.zig`: a stack of a guest's task starts at a multiple of 1 << this.
const stack_align_log2 = 24;

/// A program of the guest that is compiled with the image, and which runs in a window of the host's MMU.
pub const Program = struct {
    /// As the guest's file for it says (`writeProgramFile` in `host_wire.zig`).
    name: []const u8,
    /// Finished for a window (`program.zig`).
    wasm: []const u8,
};

pub const NativeBuildOptions = struct {
    wasm_path: []const u8,
    /// The kernel has to be linked for them (`LinkUnikernelOptions.runs_programs`).
    programs: []const Program = &.{},
    /// Of the kernel's pages, in bytes.
    page_size: u32 = 4096,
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

/// The host CPUs that an image is for, as the C compiler and Zig are told.
const CpuFlags = struct {
    /// Null for the compiler's own default, which is portable.
    cc: ?[]const u8,
    /// Never left out: Zig's own default is the CPU that it runs on.
    zig: []const u8,

    const For = enum {
        /// The one that builds it.
        this,
        /// Any of its architecture: what Nix builds is copied to other machines.
        any,
    };

    fn of(arch: std.Target.Cpu.Arch, cpus: For) CpuFlags {
        return switch (cpus) {
            .this => .{ .cc = if (arch == .x86_64) "-march=native" else "-mcpu=native", .zig = "-mcpu=native" },
            // The atomic instructions of ARMv8.1 are much faster than the loops that they replace.
            .any => if (arch == .aarch64)
                .{ .cc = "-march=armv8.2-a+lse", .zig = "-mcpu=baseline+lse" }
            else
                .{ .cc = null, .zig = "-mcpu=baseline" },
        };
    }

    test of {
        for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
            const portable: CpuFlags = .of(arch, .any);
            try std.testing.expect(std.mem.startsWith(u8, portable.zig, "-mcpu=baseline"));
            if (portable.cc) |flag| try std.testing.expect(std.mem.indexOf(u8, flag, "native") == null);
            try std.testing.expect(std.mem.endsWith(u8, CpuFlags.of(arch, .this).cc.?, "=native"));
        }
    }
};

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

/// Run `jobs`, `at_once` of them at a time. Returns how long each took, in ns.
fn runJobs(gpa: std.mem.Allocator, a: std.mem.Allocator, io: std.Io, jobs: []const CompileJob, at_once: usize, cache: ?*obj_cache.ObjCache, tmp_dir: []const u8) ![]const i96 {
    const durations_ns = try a.alloc(i96, jobs.len);
    @memset(durations_ns, 0);
    var ctx: PoolCtx = .{
        .gpa = gpa,
        .io = io,
        .jobs = jobs,
        .durations_ns = durations_ns,
        .cache = cache,
        .tmp_dir = tmp_dir,
        .next_idx = .init(0),
        .failed = .init(false),
    };
    const threads = try a.alloc(std.Thread, @min(at_once, jobs.len));
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, workerFn, .{&ctx});
    for (threads) |t| t.join();
    if (ctx.failed.load(.acquire)) return error.CompileFailed;
    return durations_ns;
}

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
    const at_least: u32 = if (wasm_size >= 12 * mib) 32 else if (wasm_size >= 4 * mib) 16 else @intCast(1 + wasm_size * 2 / mib);
    return @max(at_least, by_size);
}

/// Compilers to run at once: as many as Nix allows (`--cores`), or one per CPU, if `memory` bytes hold them all
/// (`defaultShards` says what one needs; this leaves some for the rest of the machine).
fn maxJobs(memory: u64) usize {
    const compiler_memory = 1280 * 1024 * 1024;
    const allowed: usize = if (c.getenv("NIX_BUILD_CORES")) |cores| std.fmt.parseInt(usize, std.mem.span(cores), 10) catch 0 else 0;
    const cpus = if (allowed > 0) allowed else std.Thread.getCpuCount() catch 4;
    return @intCast(std.math.clamp(memory / compiler_memory, 1, cpus));
}

/// Memory that a new process can have without taking any from others, in bytes. Only Linux says; elsewhere it is all that
/// the machine has.
fn availableMemory(io: std.Io) u64 {
    if (builtin.os.tag == .linux) {
        var buffer: [4096]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buffer)) |meminfo| {
            if (memAvailable(meminfo)) |bytes| return bytes;
        } else |_| {}
    }
    return std.process.totalSystemMemory() catch std.math.maxInt(u64);
}

/// What `/proc/meminfo` says is available, in bytes.
fn memAvailable(meminfo: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, meminfo, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, words.next() orelse continue, "MemAvailable:")) continue;
        const kib = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        return kib * 1024;
    }
    return null;
}

/// `path` as a command that runs in another directory finds it.
fn absolutePath(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), path });
}

/// Add the C files that `wasm2c` wrote to `dir` for `modules`, sorted: `MODULE.c` and `MODULE_N.c`.
fn appendShards(a: std.mem.Allocator, io: std.Io, dir_path: []const u8, modules: []const []const u8, to: *std.ArrayList([]const u8)) !void {
    const first = to.items.len;
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (!std.mem.endsWith(u8, ent.name, ".c")) continue;
        const module = ent.name[0 .. std.mem.indexOfScalar(u8, ent.name, '_') orelse ent.name.len - ".c".len];
        for (modules) |m| {
            if (std.mem.eql(u8, m, module)) try to.append(a, try std.fs.path.join(a, &.{ dir_path, ent.name }));
        }
    }
    std.mem.sort([]const u8, to.items[first..], {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
}

/// What to call the module of a program in C: its name in one word, as `wasm2c` would double each `_`, which also
/// ends the name in those of its files. Not one of `taken`.
fn programModule(a: std.mem.Allocator, name: []const u8, taken: []const []const u8) ![]const u8 {
    var word: std.ArrayList(u8) = .empty;
    try word.appendSlice(a, "prog");
    var start = true;
    for (name) |ch| {
        if (std.ascii.isAlphanumeric(ch)) try word.append(a, if (start) std.ascii.toUpper(ch) else ch);
        start = !std.ascii.isAlphanumeric(ch);
    }
    const len = word.items.len;
    var n: usize = 1;
    next: while (true) : (n += 1) {
        for (taken) |t| if (std.mem.eql(u8, t, word.items)) {
            word.shrinkRetainingCapacity(len);
            try word.print(a, "N{d}", .{n});
            continue :next;
        };
        return word.items;
    }
}

/// The C code that connects the programs to the kernel.
fn programGlue(a: std.mem.Allocator, io: std.Io, dir: []const u8, kernel_header: []const u8, programs: []const Program, modules: []const []const u8) ![]const u8 {
    const connected = try a.alloc(program_glue.Program, programs.len);
    for (programs, modules, connected) |p, module, *to| to.* = .{
        .name = p.name,
        .module = module,
        .header = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/{s}.h", .{ dir, module }), a, .unlimited),
        .data = (try program.inspect(p.wasm) orelse return error.NotAProgram).data,
    };
    var problem: []const u8 = "";
    return program_glue.generate(a, kernel_header, connected, &problem) catch |err| {
        if (err == error.Misfit) std.debug.print("rekernel: {s}\n", .{problem});
        return err;
    };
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

    const max_jobs = maxJobs(availableMemory(io));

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
    var translations: std.ArrayList(CompileJob) = .empty;
    try translations.append(a, .{ .argv = wasm2c_argv.items });
    const program_modules = try a.alloc([]const u8, opts.programs.len);
    for (opts.programs, program_modules, 0..) |p, *module, i| {
        module.* = try programModule(a, p.name, program_modules[0..i]);
        const wasm_path = try std.fmt.allocPrint(a, "{s}/{s}.wasm", .{ tmp, module.* });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wasm_path, .data = p.wasm });
        try translations.append(a, .{ .argv = try a.dupe([]const u8, &.{
            wasm2c_bin,
            wasm_path,
            "--enable-threads",
            // What `wasm_fork.zig` says of branches and functions that are rarely taken and called.
            "--enable-code-metadata",
            "--no-debug-names",
            try std.fmt.allocPrint(a, "--module-name={s}", .{module.*}),
            try std.fmt.allocPrint(a, "--num-outputs={d}", .{defaultShards(p.wasm.len)}),
            "-o",
            try std.fmt.allocPrint(a, "{s}/{s}.c", .{ tmp, module.* }),
        }) });
    }
    _ = try runJobs(gpa, a, io, translations.items, max_jobs, null, tmp);
    timer.lap(a, "wasm2c");
    const uk_h_bytes = try std.Io.Dir.cwd().readFileAlloc(io, uk_h, a, .unlimited);
    const is_smp = std.mem.indexOf(u8, uk_h_bytes, "wasm_rt_shared_memory_t") != null;
    const has_programs = opts.programs.len > 0;
    if (has_programs and !is_smp) return error.ProgramsNeedSmpKernel;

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
                try inst_args.appendSlice(a, ", (struct w2c_env *)imports");
            } else if (std.mem.indexOf(u8, p, "w2c_unkernel") != null) {
                try inst_args.appendSlice(a, ", (struct w2c_unkernel *)imports");
            } else if (std.mem.indexOf(u8, p, "w2c_wasi__snapshot__preview1") != null) {
                try inst_args.appendSlice(a, ", (struct w2c_wasi__snapshot__preview1 *)imports");
            } else {
                return error.UnsupportedWasmImportModule;
            }
        }
    }
    const inst_call_args = try inst_args.toOwnedSlice(a);

    // 2. Generate embedded asset C + assembly (.incbin).
    var extra_sources: std.ArrayList([]const u8) = .empty;
    const meta_c = try std.fmt.allocPrint(a, "{s}/embedded_meta.c", .{tmp});
    try extra_sources.append(a, meta_c);

    if (has_programs) {
        const glue_c = try std.fmt.allocPrint(a, "{s}/program_glue.c", .{tmp});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = glue_c, .data = try programGlue(a, io, tmp, uk_h_bytes, opts.programs, program_modules) });
        try extra_sources.append(a, glue_c);
        try extra_sources.append(a, try std.fmt.allocPrint(a, "{s}/runtime/uk_programs.c", .{opts.repo_root}));
    }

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
        const combined = try std.fmt.allocPrint(a, "{s}\n#define REKERNEL_INST_ARGS {s}\n#include \"uk_bridge.c\"\n{s}\n{s}", .{ existing, inst_call_args, jit_glue, a64_glue });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_c, .data = combined });
    }

    // 3. Collect all shard .c files generated by wasm2c.
    var shard_files: std.ArrayList([]const u8) = .empty;
    try appendShards(a, io, tmp, &.{"uk"}, &shard_files);
    if (has_a64_app) try appendShards(a, io, tmp, &.{"a64app"}, &shard_files);
    var program_shards: std.ArrayList([]const u8) = .empty;
    try appendShards(a, io, tmp, program_modules, &program_shards);

    // 4. Build compile job list (runtime, host, embedded assets, shards).
    var base_flags: std.ArrayList([]const u8) = .empty;
    // For all but the programs, whose memory is not the only one of its kind.
    var only_memory_flags: std.ArrayList([]const u8) = .empty;
    // For what reaches its memory through a segment register, and for the runtime, which sets that.
    var segment_flags: std.ArrayList([]const u8) = .empty;
    try base_flags.append(a, try std.fmt.allocPrint(a, "-{s}", .{opts.opt}));
    const cpu_flags: CpuFlags = .of(builtin.cpu.arch, if (c.getenv("NIX_BUILD_TOP") != null) .any else .this);
    if (cpu_flags.cc) |flag| try base_flags.append(a, flag);
    var host_harden_flags: std.ArrayList([]const u8) = .empty;
    try host_harden_flags.append(a, "-fstack-protector-strong");
    try host_harden_flags.append(a, "-ftrivial-auto-var-init=zero");
    if (is_zig_host) {
        try base_flags.append(a, if (has_programs) "-DWASM_RT_TRAP_HANDLER=rekernel_program_trap" else "-DWASM_RT_TRAP_HANDLER=uk_meta_trap_handler");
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
    if (opts.lib) try base_flags.append(a, "-DKW_W2C_LIB=1");
    if (opts.lib or has_programs) {
        // The host has handlers of its own, or the program that it is part of.
        try base_flags.append(a, "-DWASM_RT_SKIP_SIGNAL_RECOVERY=1");
        // wasm2c would count the depth of calls instead, for each host thread, which runs many
        // of the guest's tasks. The page below each task's stack ends one that overflows.
        try base_flags.append(a, "-DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1");
    }
    if (has_programs) try base_flags.append(a, std.fmt.comptimePrint("-DWASM_RT_STACK_ALIGN_LOG2={d}", .{stack_align_log2}));
    if (is_smp) {
        try base_flags.append(a, "-DWASM_SMP=1");
        try base_flags.append(a, "-DWASM_RT_FAST_SHARED_MEM=1");
        try base_flags.append(a, "-DWASM_RT_MEM64_GUARD_PAGES=1");
        try base_flags.append(a, "-DWASM_RT_MEM64_VIRTUAL_GUARD=1");
        try only_memory_flags.append(a, "-DWASM_RT_SINGLE_GLOBAL_MEM_BASE=1");
        // Otherwise the CPUs are threads of one process.
        if (!has_programs) try base_flags.append(a, "-DWASM_RT_SINGLE_THREAD_UNWIND=1");
        try base_flags.append(a, "-DWASM_RT_FIXED_MEMORY_SIZE=1");
        if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) {
            try segment_flags.append(a, "-DWASM_RT_ALLOW_SEGUE=1");
            try segment_flags.append(a, "-DWASM_RT_SEGUE_FREE_SEGMENT=1");
            try base_flags.append(a, "-mfsgsbase");
        }
    }
    try base_flags.append(a, try std.fmt.allocPrint(a, "-I{s}", .{runtime_dir}));
    try base_flags.append(a, try std.fmt.allocPrint(a, "-I{s}", .{include_dir}));
    try base_flags.append(a, try std.fmt.allocPrint(a, "-I{s}", .{tmp}));
    try base_flags.append(a, try std.fmt.allocPrint(a, "-I{s}/runtime", .{opts.repo_root}));
    if (fileExists(io, simde_dir)) {
        try base_flags.append(a, try std.fmt.allocPrint(a, "-I{s}", .{simde_dir}));
    }

    // A frame could be larger than what guards the end of a task's stack.
    if (has_programs and builtin.os.tag == .linux) try base_flags.append(a, "-fstack-clash-protection");
    const program_flags = try std.mem.concat(a, []const u8, &.{ base_flags.items, segment_flags.items });
    const runtime_flags = try std.mem.concat(a, []const u8, &.{ only_memory_flags.items, base_flags.items, segment_flags.items });
    // Writing that register takes as long as much of a short system call. Programs with memories of their own have it to
    // themselves, and the kernel finds its memory without.
    const kernel_flags = if (has_programs)
        try std.mem.concat(a, []const u8, &.{ only_memory_flags.items, base_flags.items })
    else
        runtime_flags;

    var c_only_flags: std.ArrayList([]const u8) = .empty;
    var link_flags: std.ArrayList([]const u8) = .empty;
    const is_clang = isClang(a, io, cc);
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
        try addJob(a, &jobs, &objs, cc, runtime_flags, extra.items, null, src, try std.fmt.allocPrint(a, "{s}/rt_{d}.o", .{ tmp, i }), true);
    }
    if (is_zig_host) {
        const zig_bin = try findZig(a, io);
        const uk_cfg_path = try std.fmt.allocPrint(a, "{s}/uk_cfg.zig", .{tmp});
        const cfg_src = try std.fmt.allocPrint(a,
            \\pub const is_smp: bool = {};
            \\pub const is_lib: bool = {};
            \\pub const is_snapshot: bool = {};
            \\pub const has_programs: bool = {};
            \\pub const page_size: usize = {d};
            \\pub const stack_align_log2 = {d};
            \\
        , .{ is_smp, opts.lib, opts.snapshot_blob != null, has_programs, opts.page_size, stack_align_log2 });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = uk_cfg_path, .data = cfg_src });
        const host_obj = try std.fmt.allocPrint(a, "{s}/host.o", .{tmp});
        const mroot = try std.fmt.allocPrint(a, "-Mroot={s}", .{opts.host_src});
        const mcfg = try std.fmt.allocPrint(a, "-Muk_cfg={s}", .{uk_cfg_path});
        const femit = try std.fmt.allocPrint(a, "-femit-bin={s}", .{host_obj});
        const zopt: []const u8 = if (std.mem.eql(u8, opts.opt, "O0")) "-ODebug" else "-OReleaseFast";
        var zargv: std.ArrayList([]const u8) = .empty;
        // Note: in Zig 0.17.1, `-O*` applies per-module to the *following* `-M...` flag!
        try zargv.appendSlice(a, &.{ zig_bin, "build-obj", "-fllvm", "-fno-stack-check", "-fstack-protector" });
        try zargv.append(a, cpu_flags.zig);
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
            try sargv.append(a, cpu_flags.zig);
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
        try addJob(a, &jobs, &objs, cc, runtime_flags, extra.items, null, opts.host_src, try std.fmt.allocPrint(a, "{s}/host.o", .{tmp}), false);
    }
    for (extra_sources.items, 0..) |src, i| {
        var extra: std.ArrayList([]const u8) = .empty;
        if (std.mem.endsWith(u8, src, ".c")) {
            try extra.appendSlice(a, c_only_flags.items);
            try extra.appendSlice(a, host_harden_flags.items);
        }
        try addJob(a, &jobs, &objs, cc, runtime_flags, extra.items, std.fs.path.dirname(src), src, try std.fmt.allocPrint(a, "{s}/emb_{d}.o", .{ tmp, i }), false);
    }
    var shard_flags: std.ArrayList([]const u8) = .empty;
    try shard_flags.appendSlice(a, c_only_flags.items);
    if (!std.mem.eql(u8, opts.opt, "O0")) {
        try shard_flags.append(a, "-fomit-frame-pointer");
        try shard_flags.append(a, "-fno-math-errno");
        // With PGO profiles on x86_64 Linux, split cold TRAP(OOB)/error blocks
        // into `.text.split` so hot functions stay compact in L1i & iTLB.
        if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64 and is_clang and opts.pgo_use != null) {
            try shard_flags.append(a, "-fsplit-machine-functions");
        }
    }
    try shard_flags.append(a, "-w");
    for (shard_files.items, 0..) |src, i| {
        try addJob(a, &jobs, &objs, cc, kernel_flags, shard_flags.items, tmp, src, try std.fmt.allocPrint(a, "{s}/shard_{d}.o", .{ tmp, i }), true);
    }
    for (program_shards.items) |src| {
        try addJob(a, &jobs, &objs, cc, program_flags, shard_flags.items, tmp, src, try std.fmt.allocPrint(a, "{s}.o", .{src}), true);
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
                try argv.appendSlice(a, runtime_flags);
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
    const durations_ns = try runJobs(gpa, a, io, jobs.items, max_jobs, if (cache_state) |*cs| cs else null, tmp);
    timer.lap(a, "compile");
    if (opts.timings and jobs.items.len > 0) {
        var sum_ns: i96 = 0;
        var slowest: usize = 0;
        for (durations_ns, 0..) |d, i| {
            sum_ns += d;
            if (d > durations_ns[slowest]) slowest = i;
        }
        timer.note(a, "(jobs={d} workers={d} cpu={d}ms slowest={s}:{d}ms)", .{
            jobs.items.len, @min(max_jobs, jobs.items.len), nsToMs(sum_ns), jobs.items[slowest].label(), nsToMs(durations_ns[slowest]),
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
    try std.testing.expectEqual(1, defaultShards(100_000));
    try std.testing.expectEqual(3, defaultShards(1 * mib));
    try std.testing.expectEqual(16, defaultShards(4 * mib));
    try std.testing.expectEqual(32, defaultShards(12 * mib));
    try std.testing.expectEqual(32, defaultShards(96 * mib));
    try std.testing.expectEqual(132, defaultShards(396 * mib));
    try std.testing.expectEqual(240, defaultShards(4096 * mib));
}

test "no more compilers at once than the memory holds" {
    const gib = 1024 * 1024 * 1024;
    try std.testing.expectEqual(1, maxJobs(0));
    try std.testing.expectEqual(1, maxJobs(gib));
    try std.testing.expect(maxJobs(8 * gib) <= 6);
    const meminfo = "MemTotal:       32859640 kB\nMemFree:         1021444 kB\nMemAvailable:   30521444 kB\nBuffers: 0 kB\n";
    try std.testing.expectEqual(30521444 * 1024, memAvailable(meminfo).?);
    try std.testing.expectEqual(null, memAvailable("MemTotal:       32859640 kB\n"));
}

test "the C name of a program's module is one word" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var taken: [4][]const u8 = undefined;
    for ([_][]const u8{ "/usr/bin/x86_64-cc", "/usr/bin/x86/64/cc", "/usr/bin/x86.64.cc", "/usr/bin/x86" }, 0..) |name, i| {
        taken[i] = try programModule(a, name, taken[0..i]);
    }
    for ([_][]const u8{ "progUsrBinX8664Cc", "progUsrBinX8664CcN1", "progUsrBinX8664CcN2", "progUsrBinX86" }, taken) |want, got| {
        try std.testing.expectEqualStrings(want, got);
    }
}
