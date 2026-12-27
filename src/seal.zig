// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Pure-Wasm64 unikernel sealer: links one or more wasm64 apps (e.g. built by
// Nix `pkgsCross.wasm64-unknown-linux-musl`) + musl + built-in wasm64 AF_VSOCK
// port forwarder directly into Linux 7.3 `vmlinux.o`, packs declarative assets
// into a lean CPIO initrd, and compiles via `wasm2c` AOT + `rekernel_host.zig`
// into a standalone sandboxed native Mach-O/ELF executable (or `.a` library).

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const cpio = @import("cpio.zig");
const GuestCompiler = @import("guest_compiler.zig").GuestCompiler;
const image_apps = @import("image_apps.zig");
const image_programs = @import("image_programs.zig");
const kit_mod = @import("kit.zig");
const native = @import("native.zig");
const spec_mod = @import("spec.zig");
const unikernel = @import("unikernel.zig");
const wasm_mod = @import("wasm.zig");
const wasm_opt = @import("wasm_opt.zig");

pub const TargetKind = wasm_opt.TargetKind;

pub const SealOptions = struct {
    spec: spec_mod.UnikernelSpec,
    repo_root: []const u8,
    output: []const u8,
    target: TargetKind = .native,
    emit_wasm: ?[]const u8 = null,
    wasm_ld: ?[]const u8 = null,
    wasm_clang: ?[]const u8 = null,
    wasm_opt_bin: ?[]const u8 = null,
    no_wasm_opt: bool = false,
    wasm_pgo_profile: ?[]const u8 = null,
    strip: bool = false,
    lib: bool = false,
    lto: bool = false,
    snapshot: bool = false,
    snapshot_dax_mib: u32 = 0,
    pgo_generate: ?[]const u8 = null,
    pgo_use: ?[]const u8 = null,
    pgo_cmd: ?[]const u8 = null,
    deterministic_fuel: bool = false,
    arm64_app_path: ?[]const u8 = null,
    jit_cache: ?[]const u8 = null,
    jit_cmd: ?[]const u8 = null,
    jit_rounds: u32 = 2,
    opt: []const u8 = "O3",
    shards: ?u32 = null,
    wasm2c: ?[]const u8 = null,
    cc: ?[]const u8 = null,
    timings: bool = false,
    obj_cache_dir: ?[]const u8 = null,
};

pub const SealResult = struct {
    output_path: []u8,
    header_path: ?[]u8 = null,
    web_loader_path: ?[]u8 = null,
    web_manifest_path: ?[]u8 = null,
    binary_bytes: u64,
    initrd_bytes: usize,
    snapshot_bytes: usize = 0,
    rootfs_entries: usize,
    apps_linked: usize,
    /// Files that are programs with address spaces of their own.
    programs: usize = 0,
    is_smp: bool,
    wasm_opt_applied: bool = false,
    jit_baked: usize = 0,
    jit_obj_hits: usize = 0,
    jit_obj_compiled: usize = 0,
    elapsed_ms: i64,
};

fn monotonicMs(io: std.Io) i64 {
    const ts = std.Io.Clock.awake.now(io);
    return @intCast(@divTrunc(ts.nanoseconds, 1_000_000));
}

fn formatPortsSpec(arena: std.mem.Allocator, ports: []const spec_mod.PortSpec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ports, 0..) |p, i| {
        if (i > 0) try out.append(arena, ',');
        const item = try std.fmt.allocPrint(arena, "{d}:{d}", .{ p.host_port, p.guest_port });
        try out.appendSlice(arena, item);
    }
    return try out.toOwnedSlice(arena);
}

fn buildFinalOrAutoPgo(
    gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    io: std.Io,
    base_opts_in: native.NativeBuildOptions,
    pgo_cmd: ?[]const u8,
    jit_cmd: ?[]const u8,
    jit_rounds: u32,
) !native.NativeBuildResult {
    var base_opts = base_opts_in;
    var temp_jit_dir: ?[]u8 = null;
    defer if (temp_jit_dir) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};

    // Optional automated JIT cache warmup loop (mirrors --pgo-cmd):
    // builds with current cache, runs `jit_cmd` with $REKERNEL_JIT_BIN &
    // $REKERNEL_JIT_CACHE for `jit_rounds` rounds (default 2 so round 2 captures
    // grown multi-block regions), then proceeds to final build / PGO.
    if (jit_cmd) |jcmd| {
        if (!base_opts.lib) {
            const cache_dir: []const u8 = if (base_opts.jit_cache) |jc| jc else blk: {
                var rbuf: [6]u8 = undefined;
                io.random(&rbuf);
                const hex = std.fmt.bytesToHex(rbuf, .lower);
                const td = try std.fmt.allocPrint(a, "{s}/rekernel-jitcache-{d}-{s}", .{ native.tempBase(), c.getpid(), hex });
                try std.Io.Dir.cwd().createDirPath(io, td);
                temp_jit_dir = td;
                base_opts.jit_cache = td;
                break :blk td;
            };
            try std.Io.Dir.cwd().createDirPath(io, cache_dir);

            var rbuf: [6]u8 = undefined;
            io.random(&rbuf);
            const hex = std.fmt.bytesToHex(rbuf, .lower);
            const jit_tmp = try std.fmt.allocPrint(a, "{s}/rekernel-jitwarm-{d}-{s}", .{ native.tempBase(), c.getpid(), hex });
            try std.Io.Dir.cwd().createDirPath(io, jit_tmp);
            defer std.Io.Dir.cwd().deleteTree(io, jit_tmp) catch {};

            const rounds: u32 = @max(@as(u32, 1), jit_rounds);
            var round: u32 = 0;
            while (round < rounds) : (round += 1) {
                const warm_bin = try std.fmt.allocPrint(a, "{s}/warm-r{d}", .{ jit_tmp, round });
                var warm_opts = base_opts;
                warm_opts.output_path = warm_bin;
                warm_opts.pgo_generate = null;
                warm_opts.pgo_use = null;
                warm_opts.strip = false;
                const wres = try native.buildNative(gpa, io, warm_opts);
                gpa.free(wres.output_path);
                if (wres.header_path) |h| gpa.free(h);

                var wchild = try std.process.spawn(io, .{
                    .argv = &.{
                        "/bin/sh",
                        "-c",
                        "export REKERNEL_JIT_BIN=\"$1\" REKERNEL_JIT_CACHE=\"$2\"; eval \"$3\"",
                        "--",
                        warm_bin,
                        cache_dir,
                        jcmd,
                    },
                    .stdin = .inherit,
                    .stdout = .inherit,
                    .stderr = .inherit,
                });
                const wterm = try wchild.wait(io);
                switch (wterm) {
                    .exited => |code| if (code != 0) return error.JitWorkloadFailed,
                    else => return error.JitWorkloadFailed,
                }
            }
        }
    }

    const cmd = pgo_cmd orelse return native.buildNative(gpa, io, base_opts);
    if (base_opts.pgo_generate != null or base_opts.pgo_use != null or base_opts.lib) {
        return native.buildNative(gpa, io, base_opts);
    }

    const cc = try native.findCompiler(a, io, base_opts.cc_override);
    const profdata_bin = native.findProfdata(a, io, cc) orelse return error.LlvmProfdataNotFound;

    var rand_buf: [6]u8 = undefined;
    io.random(&rand_buf);
    const hex = std.fmt.bytesToHex(rand_buf, .lower);
    const pgo_tmp = try std.fmt.allocPrint(a, "{s}/rekernel-pgo-{d}-{s}", .{ native.tempBase(), c.getpid(), hex });
    const raw_dir = try std.fmt.allocPrint(a, "{s}/raw", .{pgo_tmp});
    try std.Io.Dir.cwd().createDirPath(io, raw_dir);
    defer std.Io.Dir.cwd().deleteTree(io, pgo_tmp) catch {};

    // Stage 1: build instrumented binary
    const gen_bin = try std.fmt.allocPrint(a, "{s}/pgo-gen-bin", .{pgo_tmp});
    var gen_opts = base_opts;
    gen_opts.output_path = gen_bin;
    gen_opts.pgo_generate = raw_dir;
    gen_opts.pgo_use = null;
    gen_opts.strip = false;
    const gen_res = try native.buildNative(gpa, io, gen_opts);
    gpa.free(gen_res.output_path);
    if (gen_res.header_path) |h| gpa.free(h);

    // Stage 2: run user-provided PGO training workload with REKERNEL_PGO_BIN & REKERNEL_PGO_DIR
    var train_child = try std.process.spawn(io, .{
        .argv = &.{
            "/bin/sh",
            "-c",
            "export REKERNEL_PGO_BIN=\"$1\" REKERNEL_PGO_DIR=\"$2\"; eval \"$3\"",
            "--",
            gen_bin,
            raw_dir,
            cmd,
        },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const train_t0 = native.nowNs(io);
    const train_term = try train_child.wait(io);
    switch (train_term) {
        .exited => |code| if (code != 0) return error.PgoWorkloadFailed,
        else => return error.PgoWorkloadFailed,
    }

    // Stage 3: filter valid non-empty .profraw files and merge into .profdata
    const is_xcrun = std.mem.eql(u8, std.fs.path.basename(profdata_bin), "xcrun");
    var valid_raws: std.ArrayList([]const u8) = .empty;
    {
        var dir = try std.Io.Dir.cwd().openDir(io, raw_dir, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |ent| {
            if (!std.mem.endsWith(u8, ent.name, ".profraw")) continue;
            const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ raw_dir, ent.name });
            const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch continue;
            if (st.size == 0) continue;
            var show_argv: std.ArrayList([]const u8) = .empty;
            try show_argv.append(a, profdata_bin);
            if (is_xcrun) try show_argv.append(a, "llvm-profdata");
            try show_argv.appendSlice(a, &.{ "show", full });
            const check = std.process.run(a, io, .{ .argv = show_argv.items }) catch continue;
            switch (check.term) {
                .exited => |code| if (code == 0) try valid_raws.append(a, full),
                else => {},
            }
        }
    }
    if (valid_raws.items.len == 0) return error.NoValidPgoProfiles;

    const merged_path = try std.fmt.allocPrint(a, "{s}/merged.profdata", .{pgo_tmp});
    var merge_argv: std.ArrayList([]const u8) = .empty;
    try merge_argv.append(a, profdata_bin);
    if (is_xcrun) try merge_argv.append(a, "llvm-profdata");
    try merge_argv.appendSlice(a, &.{ "merge", "-o", merged_path });
    try merge_argv.appendSlice(a, valid_raws.items);
    try native.runChecked(a, io, merge_argv.items);
    if (base_opts.timings) {
        const msg = try std.fmt.allocPrint(a, "rekernel: timings pgo-train+merge={d}ms ({d} profraw)\n", .{
            @divTrunc(native.nowNs(io) - train_t0, 1_000_000), valid_raws.items.len,
        });
        _ = std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
    }

    // Stage 4: build final PGO-optimized binary
    var use_opts = base_opts;
    use_opts.pgo_generate = null;
    use_opts.pgo_use = merged_path;
    return native.buildNative(gpa, io, use_opts);
}

/// What of the options, or of this machine, rules out programs with address spaces of their own. A native image with
/// those is a process whose threads are the guest's CPUs, which leaves out some of what others can do.
fn whyOnlyFused(opts: SealOptions) ?[]const u8 {
    if (opts.target == .web) return null;
    if (opts.lib) return "--lib";
    if (opts.snapshot or opts.spec.snapshot) return "--snapshot";
    if (opts.deterministic_fuel or opts.spec.deterministic_fuel) return "--deterministic-fuel";
    if (opts.arm64_app_path != null) return "--arm64-app";
    if (opts.jit_cache != null or opts.jit_cmd != null) return "--jit-cache";
    if (std.mem.endsWith(u8, opts.output, ".wasm")) return "a .wasm file";
    if (builtin.os.tag == .macos and builtin.cpu.arch != .aarch64) return "a Mac without Apple silicon";
    return null;
}

/// The pages of the kernel for a native image with programs. This host maps them, or others that are like it.
fn hostPageSize() !kit_mod.PageSize {
    return std.enums.fromInt(kit_mod.PageSize, std.heap.pageSize()) orelse {
        std.debug.print("rekernel seal: no kernel has programs for a host with pages of {d} KiB\n", .{std.heap.pageSize() >> 10});
        return error.NotWithPrograms;
    };
}

pub fn sealUnikernel(gpa: std.mem.Allocator, io: std.Io, opts: SealOptions) !SealResult {
    const t0 = monotonicMs(io);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const spec = opts.spec;
    const output_abs = try std.fs.path.resolve(a, &.{opts.output});
    const ports_str = try formatPortsSpec(a, spec.ports.items);
    const binary_name = spec.name orelse std.fs.path.basename(output_abs);

    var effective_cmdline: []const u8 = spec.cmdline;
    var embedded_initrd: ?[]const u8 = null;

    var rand_buf: [6]u8 = undefined;
    io.random(&rand_buf);
    const work = try std.fmt.allocPrint(a, "{s}/rekernel-seal-{d}-{s}", .{ native.tempBase(), c.getpid(), std.fmt.bytesToHex(rand_buf, .lower) });
    try std.Io.Dir.cwd().createDirPath(io, work);
    defer std.Io.Dir.cwd().deleteTree(io, work) catch {};

    const mode = spec.mode orelse {
        std.debug.print(
            \\rekernel seal: say how the image has its programs:
            \\  --mode fused     as a part of the kernel
            \\  --mode separate  each with an address space of its own, in which it can fork()
            \\
        , .{});
        return error.NoMode;
    };
    if (mode == .separate) if (whyOnlyFused(opts)) |what| {
        std.debug.print("rekernel seal: {s} is only for --mode fused\n", .{what});
        return error.NotWithPrograms;
    };
    if (mode == .fused and spec.init != null) {
        std.debug.print("rekernel seal: --init is only for --mode separate. The program of a fused image is PID 1 itself.\n", .{});
        return error.InitOfFusedImage;
    }

    // A kernel that is linked already needs none, if there is nothing to link with it.
    const kit: ?kit_mod.Kit = if (spec.kit_dir != null and (spec.apps.items.len > 0 or spec.init != null or spec.kernel_wasm == null))
        try .open(a, io, spec.kit_dir.?)
    else
        null;
    const compiler: ?GuestCompiler = if (kit) |k| try .init(a, io, k, .{
        .repo_root = opts.repo_root,
        .opt = opts.opt,
        .pgo_use = opts.pgo_use,
        .clang = opts.wasm_clang,
        .wasm_ld = opts.wasm_ld,
    }) else null;

    if (spec.apps.items.len == 0) {
        if (spec.kernel_wasm) |kw| {
            if (native.fileExists(io, kw)) {
                const kw_bytes = try std.Io.Dir.cwd().readFileAlloc(io, kw, a, .unlimited);
                if (spec.base_initrd == null) {
                    if (wasm_mod.readCustomSection(kw_bytes, "unkernel.initrd")) |sec| {
                        if (sec.len > 0) embedded_initrd = sec;
                    }
                }
                if (std.mem.eql(u8, spec.cmdline, "console=hvc0 quiet")) {
                    if (wasm_mod.readCustomSection(kw_bytes, "unkernel.cmdline")) |sec| {
                        const trimmed = std.mem.trim(u8, sec, " \t\r\n\x00");
                        if (trimmed.len > 0) effective_cmdline = trimmed;
                    }
                }
            }
        }
    }

    // Pack optional base initrd + declarative assets + guest_path stubs into CPIO.
    var asset_overlay = cpio.RootfsOverlay.init(a);
    if (spec.base_initrd) |bi| {
        const base_bytes = try std.Io.Dir.cwd().readFileAlloc(io, bi, a, .unlimited);
        try asset_overlay.loadBase(base_bytes);
    }
    for (spec.assets.items) |asset| {
        const src_abs = try std.fs.path.resolve(a, &.{asset.src});
        try asset_overlay.copyHostPath(io, src_abs, asset.dest);
    }
    const kernel_apps = try image_apps.place(a, io, spec.apps.items, &asset_overlay, .{
        .kit = kit,
        .compiler = compiler,
        .mode = mode,
        .init = spec.init,
        .directory = work,
    });
    if (mode == .fused) for (kernel_apps) |app| {
        if (!asset_overlay.has(app.guest_path)) {
            try asset_overlay.addFile(app.guest_path, "#!rekernel-wasm64\n", 0o100755);
        }
    };
    // Those of a guest in the browser may all be on its disks.
    const programs: image_programs.Finished = switch (mode) {
        .fused => .{ .files = 0, .to_compile = &.{} },
        .separate => try image_programs.finishAll(a, &asset_overlay, opts.target),
    };
    if (mode == .separate and opts.target == .native and programs.to_compile.len == 0) {
        std.debug.print("rekernel seal: an image made with --mode separate needs a program (--app, or a file)\n", .{});
        return error.NoPrograms;
    }
    const page_size: kit_mod.PageSize = if (programs.to_compile.len > 0) try hostPageSize() else .@"4k";
    const initrd_bytes: []const u8 = blk: {
        if (asset_overlay.count() > 0) {
            if (embedded_initrd) |ei| {
                // Pad bundled initrd to a 4-byte boundary so Linux unpacks the concatenated CPIO archive.
                const ov = try asset_overlay.toCpio(a);
                const pad_len = (4 - (ei.len % 4)) % 4;
                var merged = try a.alloc(u8, ei.len + pad_len + ov.len);
                @memcpy(merged[0..ei.len], ei);
                @memset(merged[ei.len .. ei.len + pad_len], 0);
                @memcpy(merged[ei.len + pad_len ..], ov);
                break :blk merged;
            }
            break :blk try asset_overlay.toCpio(a);
        }
        if (embedded_initrd) |ei| break :blk ei;
        break :blk &.{};
    };

    var is_smp = false;
    var wasm_to_seal: []const u8 = "";

    if (kernel_apps.len > 0 or (programs.files > 0 and spec.kernel_wasm == null)) {
        var default_cmd: std.ArrayList([]const u8) = .empty;
        for (spec.entrypoint) |arg| try default_cmd.append(a, arg);
        for (spec.cmd) |arg| try default_cmd.append(a, arg);
        // An init of the image's own is what the kernel starts, and gets the command as its arguments.
        if (spec.init != null) try default_cmd.insert(a, 0, kernel_apps[0].guest_path);
        if (default_cmd.items.len == 0 and spec.apps.items.len > 0) try default_cmd.append(a, spec.apps.items[0].guest_path);

        const kernel_wasm = if (opts.emit_wasm) |path|
            try std.fs.path.resolve(a, &.{path})
        else if (std.mem.endsWith(u8, output_abs, ".wasm"))
            output_abs
        else
            try std.fmt.allocPrint(a, "{s}/kernel.wasm", .{work});

        const linked = try unikernel.linkWasmUnikernel(gpa, io, .{
            .kit = kit orelse return error.MissingUnikernelKit,
            .compiler = compiler orelse return error.MissingUnikernelKit,
            .repo_root = opts.repo_root,
            .apps = kernel_apps,
            .binary_name = binary_name,
            .default_cmd = default_cmd.items,
            .env = spec.env.items,
            .ports = spec.ports.items,
            .output_wasm = kernel_wasm,
            .lto = opts.lto,
            .runs_programs = opts.target == .web or mode == .separate,
            .page_size = page_size,
            .has_init = mode == .separate and spec.init == null,
        });
        defer gpa.free(linked.wasm_path);
        is_smp = linked.is_smp;
        wasm_to_seal = kernel_wasm;
    } else {
        const kw = spec.kernel_wasm orelse return error.MissingAppsOrKernelWasm;
        if (!native.fileExists(io, kw)) return error.KernelNotFound;
        wasm_to_seal = kw;
    }

    // Unified Wasm-level optimization stage (Binaryen IPO, inter-module inlining,
    // DAE, GUFA, DCE, and Wasm-level PGO) executed BEFORE lowering to wasm2c C
    // shards OR emitting a browser-compatible WebAssembly bundle!
    var wasm_opt_applied = false;
    var wasm_opt_passes: []const u8 = "none";

    if (!opts.no_wasm_opt) {
        const opt_out = try std.fmt.allocPrint(a, "{s}/optimized.wasm", .{work});
        const opt_res = try wasm_opt.optimizeWasmModule(a, io, .{
            .input_wasm = wasm_to_seal,
            .output_wasm = opt_out,
            .opt = opts.opt,
            .lto = opts.lto,
            .strip = opts.strip,
            .wasm_pgo_profile = opts.wasm_pgo_profile orelse opts.pgo_use,
            .wasm_opt_override = opts.wasm_opt_bin,
            .timings = opts.timings,
        });
        wasm_opt_applied = opt_res.applied;
        wasm_opt_passes = opt_res.passes_summary;
        if (opt_res.applied) wasm_to_seal = opt_out;
    }

    // Raw `.wasm` emission (when output ends with .wasm and target is native)
    if (opts.target == .native and std.mem.endsWith(u8, output_abs, ".wasm")) {
        if (!std.mem.eql(u8, wasm_to_seal, output_abs)) {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, wasm_to_seal, a, .unlimited);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = output_abs, .data = bytes });
        }
        const st = try std.Io.Dir.cwd().statFile(io, output_abs, .{});
        return .{
            .output_path = try gpa.dupe(u8, output_abs),
            .header_path = null,
            .binary_bytes = st.size,
            .initrd_bytes = initrd_bytes.len,
            .rootfs_entries = asset_overlay.count(),
            .apps_linked = kernel_apps.len,
            .programs = programs.files,
            .is_smp = is_smp,
            .wasm_opt_applied = wasm_opt_applied,
            .elapsed_ms = monotonicMs(io) - t0,
        };
    }

    // Browser-compatible WebAssembly bundle target (`--target web`):
    // emits the Wasm-IPO/PGO-optimized `.wasm` (with custom sections) + `.mjs`
    // host-JS/Node.js-shim browser launcher + `.json` manifest.
    if (opts.target == .web) {
        const web_res = try wasm_opt.emitWebBundle(gpa, a, io, .{
            .optimized_wasm_path = wasm_to_seal,
            .output_base = output_abs,
            .binary_name = binary_name,
            .initrd_bytes = initrd_bytes,
            .cmdline = effective_cmdline,
            .ports = ports_str,
            .memory_mib = spec.memory_mib,
            .is_smp = is_smp,
            .opt_passes = wasm_opt_passes,
            .pgo_applied = (opts.wasm_pgo_profile != null or opts.pgo_use != null),
            .lto_applied = opts.lto,
        });
        return .{
            .output_path = web_res.wasm_path,
            .web_loader_path = web_res.loader_path,
            .web_manifest_path = web_res.manifest_path,
            .binary_bytes = web_res.wasm_bytes,
            .initrd_bytes = initrd_bytes.len,
            .rootfs_entries = asset_overlay.count(),
            .apps_linked = kernel_apps.len,
            .programs = programs.files,
            .is_smp = is_smp,
            .wasm_opt_applied = wasm_opt_applied,
            .elapsed_ms = monotonicMs(io) - t0,
        };
    }

    const host_src = try std.fmt.allocPrint(a, "{s}/runtime/rekernel_host.zig", .{opts.repo_root});
    const do_snapshot = opts.snapshot or spec.snapshot;
    const snap_dax_mib = if (opts.snapshot_dax_mib > 0) opts.snapshot_dax_mib else spec.snapshot_dax_mib;

    if (do_snapshot) {
        var s_rand: [6]u8 = undefined;
        io.random(&s_rand);
        const s_hex = std.fmt.bytesToHex(s_rand, .lower);
        const snap_tmp = try std.fmt.allocPrint(a, "{s}/rekernel-snap-{d}-{s}", .{ native.tempBase(), c.getpid(), s_hex });
        try std.Io.Dir.cwd().createDirPath(io, snap_tmp);
        defer std.Io.Dir.cwd().deleteTree(io, snap_tmp) catch {};

        // 1. Build a fast -O1 capture binary to execute Linux boot + initrd + kwdax init.
        const cap_bin = try std.fmt.allocPrint(a, "{s}/capture-bin", .{snap_tmp});
        const cap_cmdline = try std.fmt.allocPrint(a, "mem={d}M {s} kw.snap=1", .{ spec.memory_mib, effective_cmdline });
        const cap_built = try native.buildNative(gpa, io, .{
            .wasm_path = wasm_to_seal,
            .output_path = cap_bin,
            .repo_root = opts.repo_root,
            .host_src = host_src,
            .initrd_bytes = if (initrd_bytes.len > 0) initrd_bytes else null,
            .cmdline = cap_cmdline,
            .ports = "",
            .memory_mib = spec.memory_mib,
            .binary_name = binary_name,
            .opt = "O1",
            .shards = opts.shards,
            .lto = false,
            .lib = false,
            .strip = false,
            .wasm2c_override = opts.wasm2c,
            .cc_override = opts.cc,
            .timings = opts.timings,
            .obj_cache_dir = opts.obj_cache_dir,
        });
        gpa.free(cap_built.output_path);
        if (cap_built.header_path) |h| gpa.free(h);

        // 2. Run capture binary inside Seatbelt/seccomp-bpf until kw_park_snapshot() writes RKRAW001.
        const raw_snap_path = try std.fmt.allocPrint(a, "{s}/raw.snap", .{snap_tmp});
        const mem_str = try std.fmt.allocPrint(a, "{d}", .{spec.memory_mib});
        var cap_argv: std.ArrayList([]const u8) = .empty;
        try cap_argv.appendSlice(a, &.{
            cap_bin,
            "--mem",
            mem_str,
            "--cpus",
            "32",
            "--no-ports",
            "--cmdline",
            cap_cmdline,
            "--snapshot-out",
            raw_snap_path,
        });

        if (snap_dax_mib > 0) {
            const dax_placeholder = try std.fmt.allocPrint(a, "{s}/dax-slot.img", .{snap_tmp});
            const f = try std.Io.Dir.cwd().createFile(io, dax_placeholder, .{ .truncate = true });
            defer f.close(io);
            try f.setLength(io, @as(u64, snap_dax_mib) * 1024 * 1024);
            try cap_argv.appendSlice(a, &.{ "--dax", dax_placeholder });
        }

        try native.runChecked(a, io, cap_argv.items);

        // 3. Compress RKRAW001 -> sparse LZ4 RKSNAP01 blob.
        const raw_bytes = try std.Io.Dir.cwd().readFileAlloc(io, raw_snap_path, a, .unlimited);
        const parsed_raw = try wasm_mod.parseRawSnapshot(a, raw_bytes);
        const enc = try wasm_mod.encodeSnapshotBlob(a, parsed_raw.memory, parsed_raw.monotonic_ns);

        // 4. Rewrite Wasm module: strip start section, filter exports, optional wasm-opt --dce + data strip.
        const orig_wasm = try std.Io.Dir.cwd().readFileAlloc(io, wasm_to_seal, a, .unlimited);
        const stripped_start = try wasm_mod.rewriteWasmForSnapshotOpts(a, orig_wasm, false);
        const snap_wasm_path = try std.fmt.allocPrint(a, "{s}/post-boot.wasm", .{snap_tmp});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = snap_wasm_path, .data = stripped_start });

        var final_wasm_path = snap_wasm_path;
        if (native.findWasmOpt(a, io, null)) |wasm_opt_bin| {
            const dce_path = try std.fmt.allocPrint(a, "{s}/post-boot-dce.wasm", .{snap_tmp});
            const dce_res = native.runChecked(a, io, &.{
                wasm_opt_bin,
                "--enable-memory64",
                "--enable-threads",
                "--enable-bulk-memory",
                "--enable-simd",
                "--enable-relaxed-simd",
                "--enable-tail-call",
                "--enable-extended-const",
                "--enable-sign-ext",
                "--enable-nontrapping-float-to-int",
                "--enable-mutable-globals",
                "--remove-unused-module-elements",
                "--dce",
                "--strip-debug",
                snap_wasm_path,
                "-o",
                dce_path,
            });
            if (dce_res) |_| {
                final_wasm_path = dce_path;
            } else |_| {}
        } else |_| {}

        // 5. Build final snapshot-baked native binary (enters kw_resume() directly!).
        const built = try buildFinalOrAutoPgo(gpa, a, io, .{
            .wasm_path = final_wasm_path,
            .output_path = output_abs,
            .repo_root = opts.repo_root,
            .host_src = host_src,
            .initrd_bytes = null,
            .snapshot_blob = enc.blob,
            .cmdline = spec.cmdline,
            .ports = ports_str,
            .memory_mib = spec.memory_mib,
            .binary_name = binary_name,
            .opt = opts.opt,
            .shards = opts.shards,
            .lto = opts.lto,
            .pgo_generate = opts.pgo_generate,
            .pgo_use = opts.pgo_use,
            .deterministic_fuel = opts.deterministic_fuel or spec.deterministic_fuel,
            .arm64_app_path = opts.arm64_app_path,
            .jit_cache = opts.jit_cache,
            .lib = opts.lib,
            .strip = opts.strip,
            .wasm2c_override = opts.wasm2c,
            .cc_override = opts.cc,
            .timings = opts.timings,
            .obj_cache_dir = opts.obj_cache_dir,
        }, opts.pgo_cmd, opts.jit_cmd, opts.jit_rounds);

        return .{
            .output_path = built.output_path,
            .header_path = built.header_path,
            .binary_bytes = built.binary_bytes,
            .initrd_bytes = initrd_bytes.len,
            .snapshot_bytes = enc.compressed_bytes,
            .rootfs_entries = asset_overlay.count(),
            .apps_linked = kernel_apps.len,
            .programs = programs.files,
            .is_smp = is_smp,
            .jit_baked = built.jit_baked,
            .jit_obj_hits = built.jit_obj_hits,
            .jit_obj_compiled = built.jit_obj_compiled,
            .elapsed_ms = monotonicMs(io) - t0,
        };
    }

    const built = try buildFinalOrAutoPgo(gpa, a, io, .{
        .wasm_path = wasm_to_seal,
        .programs = programs.to_compile,
        .page_size = @backingInt(page_size),
        .output_path = output_abs,
        .repo_root = opts.repo_root,
        .host_src = host_src,
        .initrd_bytes = if (initrd_bytes.len > 0) initrd_bytes else null,
        .cmdline = effective_cmdline,
        .ports = ports_str,
        .memory_mib = spec.memory_mib,
        .binary_name = binary_name,
        .opt = opts.opt,
        .shards = opts.shards,
        .lto = opts.lto,
        .pgo_generate = opts.pgo_generate,
        .pgo_use = opts.pgo_use,
        .deterministic_fuel = opts.deterministic_fuel or spec.deterministic_fuel,
        .arm64_app_path = opts.arm64_app_path,
        .jit_cache = opts.jit_cache,
        .lib = opts.lib,
        .strip = opts.strip,
        .wasm2c_override = opts.wasm2c,
        .cc_override = opts.cc,
        .timings = opts.timings,
        .obj_cache_dir = opts.obj_cache_dir,
    }, opts.pgo_cmd, opts.jit_cmd, opts.jit_rounds);

    return .{
        .output_path = built.output_path,
        .header_path = built.header_path,
        .binary_bytes = built.binary_bytes,
        .initrd_bytes = initrd_bytes.len,
        .snapshot_bytes = 0,
        .rootfs_entries = asset_overlay.count(),
        .apps_linked = kernel_apps.len,
        .programs = programs.files,
        .is_smp = is_smp,
        .jit_baked = built.jit_baked,
        .jit_obj_hits = built.jit_obj_hits,
        .jit_obj_compiled = built.jit_obj_compiled,
        .elapsed_ms = monotonicMs(io) - t0,
    };
}
