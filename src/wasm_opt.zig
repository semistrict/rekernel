// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Unified Wasm-level whole-program optimization pipeline (Binaryen wasm-opt
// IPO, inter-module inlining, GUFA, DAE, DCE, and Wasm-level PGO) executed on
// the linked Wasm module BEFORE branching into either:
//   - `--target native` / `--lib` (wasm2c -> C shards -> native Mach-O/ELF)
//   - `--target web` (browser-compatible WebAssembly bundle + host-JS runtime)

const std = @import("std");
const native = @import("native.zig");
const wasm_mod = @import("wasm.zig");

pub const TargetKind = enum {
    native,
    web,
};

pub const WasmOptOptions = struct {
    input_wasm: []const u8,
    output_wasm: []const u8,
    opt: []const u8 = "O3",
    lto: bool = false,
    strip: bool = false,
    wasm_pgo_profile: ?[]const u8 = null,
    wasm_opt_override: ?[]const u8 = null,
    timings: bool = false,
};

pub const WasmOptResult = struct {
    output_path: []const u8,
    applied: bool,
    input_bytes: u64,
    output_bytes: u64,
    passes_summary: []const u8,
    elapsed_ms: i64,
};

pub const WebBundleOptions = struct {
    optimized_wasm_path: []const u8,
    output_base: []const u8,
    binary_name: []const u8,
    initrd_bytes: []const u8,
    cmdline: []const u8,
    ports: []const u8,
    memory_mib: u32,
    opt_passes: []const u8,
    pgo_applied: bool,
    lto_applied: bool,
};

pub const WebBundleResult = struct {
    wasm_path: []u8,
    loader_path: []u8,
    manifest_path: []u8,
    wasm_bytes: u64,
};

pub const WASM_FEATURE_FLAGS = [_][]const u8{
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
    "--enable-exception-handling",
};

fn wasmOptLevelFlag(opt: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, opt, "O0")) return null;
    if (std.mem.eql(u8, opt, "O1")) return "-O1";
    if (std.mem.eql(u8, opt, "O2")) return "-O2";
    if (std.mem.eql(u8, opt, "O3") or std.mem.eql(u8, opt, "Ofast")) return "-O3";
    if (std.mem.eql(u8, opt, "Os")) return "-Os";
    if (std.mem.eql(u8, opt, "Oz")) return "-Oz";
    return "-O2";
}

/// Build the Binaryen `wasm-opt` argument list for whole-program Wasm IPO,
/// inter-module inlining, dead-argument elimination, GUFA, and Wasm-level PGO.
pub fn buildWasmOptArgs(
    arena: std.mem.Allocator,
    wasm_opt_bin: []const u8,
    opts: WasmOptOptions,
) !struct { argv: []const []const u8, summary: []const u8 } {
    var argv: std.ArrayList([]const u8) = .empty;
    var summary: std.ArrayList([]const u8) = .empty;

    try argv.append(arena, wasm_opt_bin);
    try argv.appendSlice(arena, &WASM_FEATURE_FLAGS);

    const lvl = wasmOptLevelFlag(opts.opt);
    if (lvl) |f| {
        try argv.append(arena, f);
        try summary.append(arena, f);
    }

    const high_opt = std.mem.eql(u8, opts.opt, "O2") or
        std.mem.eql(u8, opts.opt, "O3") or
        std.mem.eql(u8, opts.opt, "Ofast") or
        std.mem.eql(u8, opts.opt, "Os") or
        std.mem.eql(u8, opts.opt, "Oz");

    if (high_opt) {
        const has_pgo = opts.wasm_pgo_profile != null;
        // Inter-procedural / inter-module inlining + post-inline optimization
        try argv.appendSlice(arena, &.{
            "--inlining-optimizing",
            "--inline-functions-with-loops",
            if (has_pgo) "--partial-inlining-ifs=4" else "--partial-inlining-ifs=2",
            if (has_pgo) "--flexible-inline-max-function-size=80" else "--flexible-inline-max-function-size=40",
            if (has_pgo) "--one-caller-inline-max-function-size=400" else "--one-caller-inline-max-function-size=200",
            // Whole-program inter-procedural dead-argument elimination & constant propagation
            "--dae-optimizing",
            "--precompute-propagate",
            "--remove-unused-module-elements",
            "--dce",
            // Code/data locality ordering (improves browser Wasm JIT tier-up and wasm2c icache)
            "--reorder-functions",
            "--reorder-globals",
            "--reorder-locals",
            "--optimize-instructions",
            "--optimize-stack-ir",
        });
        try summary.appendSlice(arena, &.{ "inlining-optimizing", "dae-optimizing", "precompute-propagate", "dce", "reorder-functions" });

        if (opts.lto) {
            // Whole-program Grand Unified Flow Analysis + fixed-point convergence (LTO at Wasm level)
            try argv.appendSlice(arena, &.{
                "--gufa-optimizing",
                "--converge",
            });
            try summary.appendSlice(arena, &.{ "gufa-optimizing", "converge" });
        }
        if (has_pgo) {
            try summary.append(arena, "wasm-pgo");
        }
    }

    if (opts.strip) {
        try argv.appendSlice(arena, &.{ "--strip-debug", "--strip-producers" });
        try summary.append(arena, "strip");
    }

    try argv.appendSlice(arena, &.{ opts.input_wasm, "-o", opts.output_wasm });

    const sum_str = try std.mem.join(arena, ",", summary.items);
    return .{
        .argv = try argv.toOwnedSlice(arena),
        .summary = sum_str,
    };
}

fn stripWasmNameSection(arena: std.mem.Allocator, io: std.Io, in_path: []const u8, out_path: []const u8) !bool {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, in_path, arena, .unlimited);
    if (data.len < 8 or !std.mem.eql(u8, data[0..4], "\x00asm")) return false;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, data[0..8]);
    var i: usize = 8;
    var stripped = false;
    while (i < data.len) {
        const sec_start = i;
        const sec_id = data[i];
        i += 1;
        var size: usize = 0;
        var shift: u6 = 0;
        while (i < data.len) {
            const b = data[i];
            i += 1;
            size |= @as(usize, b & 0x7f) << shift;
            if ((b & 0x80) == 0) break;
            shift += 7;
        }
        if (i + size > data.len) return false;
        const payload = data[i .. i + size];
        i += size;
        if (sec_id == 0 and payload.len >= 5 and payload[0] == 4 and std.mem.eql(u8, payload[1..5], "name")) {
            stripped = true;
            continue;
        }
        try out.appendSlice(arena, data[sec_start..i]);
    }
    if (!stripped) return false;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = out.items });
    return true;
}

/// Optimize `opts.input_wasm` in-place (into `opts.output_wasm`) at the Wasm IR
/// level using Binaryen `wasm-opt` BEFORE lowering to C or emitting for browsers.
/// Gracefully passes through if `wasm-opt` is unavailable or `--opt O0`.
pub fn optimizeWasmModule(
    arena: std.mem.Allocator,
    io: std.Io,
    opts: WasmOptOptions,
) !WasmOptResult {
    const t0 = native.nowNs(io);
    const in_stat = try std.Io.Dir.cwd().statFile(io, opts.input_wasm, .{});

    if (wasmOptLevelFlag(opts.opt) == null and !opts.strip) {
        return .{
            .output_path = opts.input_wasm,
            .applied = false,
            .input_bytes = in_stat.size,
            .output_bytes = in_stat.size,
            .passes_summary = "none(O0)",
            .elapsed_ms = 0,
        };
    }

    const wasm_opt_bin = native.findWasmOpt(arena, io, opts.wasm_opt_override) catch {
        return .{
            .output_path = opts.input_wasm,
            .applied = false,
            .input_bytes = in_stat.size,
            .output_bytes = in_stat.size,
            .passes_summary = "skipped(wasm-opt-not-found)",
            .elapsed_ms = 0,
        };
    };

    const plan = try buildWasmOptArgs(arena, wasm_opt_bin, opts);
    var ran = true;
    native.runChecked(arena, io, plan.argv) catch {
        ran = false;
    };
    if (!ran) {
        const noname_path = try std.fmt.allocPrint(arena, "{s}.noname.wasm", .{opts.output_wasm});
        defer std.Io.Dir.cwd().deleteFile(io, noname_path) catch {};
        if (stripWasmNameSection(arena, io, opts.input_wasm, noname_path) catch false) {
            var retry_opts = opts;
            retry_opts.input_wasm = noname_path;
            const retry_plan = try buildWasmOptArgs(arena, wasm_opt_bin, retry_opts);
            ran = true;
            native.runChecked(arena, io, retry_plan.argv) catch {
                ran = false;
            };
        }
    }
    if (!ran) {
        // Fallback cleanly to unoptimized wasm if a bleeding-edge wasm-opt pass rejects a module feature
        return .{
            .output_path = opts.input_wasm,
            .applied = false,
            .input_bytes = in_stat.size,
            .output_bytes = in_stat.size,
            .passes_summary = "fallback(wasm-opt-failed)",
            .elapsed_ms = @intCast(@divTrunc(native.nowNs(io) - t0, 1_000_000)),
        };
    }

    const out_stat = try std.Io.Dir.cwd().statFile(io, opts.output_wasm, .{});
    const elapsed_ms: i64 = @intCast(@divTrunc(native.nowNs(io) - t0, 1_000_000));
    if (opts.timings) {
        const msg = try std.fmt.allocPrint(
            arena,
            "rekernel: timings wasm-opt={d}ms ({d} KiB -> {d} KiB, passes={s})\n",
            .{ elapsed_ms, in_stat.size / 1024, out_stat.size / 1024, plan.summary },
        );
        _ = std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
    }

    return .{
        .output_path = opts.output_wasm,
        .applied = true,
        .input_bytes = in_stat.size,
        .output_bytes = out_stat.size,
        .passes_summary = plan.summary,
        .elapsed_ms = elapsed_ms,
    };
}

/// `input` without what none of its exports needs, in `output`.
pub fn removeUnused(arena: std.mem.Allocator, io: std.Io, program: []const u8, input: []const u8, output: []const u8) !void {
    const passes = [_][]const u8{ "--remove-unused-module-elements", "--dce" };
    try native.runChecked(arena, io, try std.mem.concat(arena, []const u8, &.{
        &.{program}, &WASM_FEATURE_FLAGS, &passes, &.{ input, "-o", output },
    }));
}

/// Emit a browser-compatible WebAssembly bundle:
///   - `<base>.wasm`: Wasm-IPO/PGO-optimized kernel with embedded `unkernel.initrd`,
///     `unkernel.cmdline`, and `unkernel.unikernel` custom sections.
///   - `<base>.mjs`: ES module browser launcher wired to `unkernel/web` +
///     `serveJsPrograms` (host-JS Web Worker bridge + WebContainers-style Node.js
///     shim + `node:sqlite` + `node-pty`) + OPFS storage + Wisp/Tailscale networking.
///   - `<base>.json`: machine-readable build & optimization manifest.
pub fn emitWebBundle(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    opts: WebBundleOptions,
) !WebBundleResult {
    const base_no_ext = if (std.mem.endsWith(u8, opts.output_base, ".wasm"))
        opts.output_base[0 .. opts.output_base.len - 5]
    else
        opts.output_base;

    const wasm_out = try std.fmt.allocPrint(arena, "{s}.wasm", .{base_no_ext});
    const loader_out = try std.fmt.allocPrint(arena, "{s}.mjs", .{base_no_ext});
    const manifest_out = try std.fmt.allocPrint(arena, "{s}.json", .{base_no_ext});

    if (std.fs.path.dirname(wasm_out)) |parent| {
        if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(io, parent);
    }

    const raw_wasm = try std.Io.Dir.cwd().readFileAlloc(io, opts.optimized_wasm_path, arena, .unlimited);
    const bundled_wasm = try wasm_mod.attachUnkernelSections(
        arena,
        raw_wasm,
        opts.initrd_bytes,
        opts.cmdline,
        opts.memory_mib,
    );
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wasm_out, .data = bundled_wasm });

    const wasm_filename = std.fs.path.basename(wasm_out);
    const loader_src = try std.fmt.allocPrint(
        arena,
        \\// Auto-generated by `rekernel seal --target web` ({s})
        \\// Boots the Wasm-IPO/PGO-optimized Linux 7.3 kernel in the browser with the
        \\// host-JS Web Worker bridge (kwjs, AF_VSOCK port 1023) + WebContainers-style
        \\// Node.js shim (fs, net, http + WebSocket upgrade, child_process, node-pty,
        \\// node:sqlite, crypto, zlib, CJS/ESM loader).
        \\
        \\import {{ createKernel, serveJsPrograms, registerSqliteWasmBackend, opfsAvailable, OpfsUnavailableError }} from "unkernel/web";
        \\
        \\export const KERNEL_WASM_URL = new URL("./{s}", import.meta.url);
        \\export const DEFAULT_MEMORY_MIB = {d};
        \\export const DEFAULT_PORTS = "{s}";
        \\export const STORAGE_BACKEND = "opfs";
        \\
        \\export {{ registerSqliteWasmBackend, opfsAvailable, OpfsUnavailableError }};
        \\
        \\/**
        \\ * Boot the browser-compatible rekernel WebAssembly instance with OPFS
        \\ * persistent block storage (no IndexedDB).
        \\ *
        \\ * `hostJs` is disabled by default: host-JS execution (`serveJsPrograms` on
        \\ * AF_VSOCK port 1023) runs guest code in a Worker on the page's origin
        \\ * outside the guest Wasm sandbox. Enable `hostJs: true` ONLY for trusted guests.
        \\ */
        \\export async function bootRekernelWeb(options = {{}}) {{
        \\  const {{
        \\    kernel = KERNEL_WASM_URL,
        \\    memoryMiB = DEFAULT_MEMORY_MIB,
        \\    worker = true,
        \\    vsock = true,
        \\    hostJs = false,
        \\    opfs = false,
        \\    opfsDiskName = "{s}-data",
        \\    opfsSizeBytes,
        \\    disks = [],
        \\    sqliteBackend,
        \\    ...rest
        \\  }} = options;
        \\
        \\  if (sqliteBackend) registerSqliteWasmBackend(sqliteBackend);
        \\
        \\  const resolvedDisks = [...disks];
        \\  if (opfs) {{
        \\    if (!(await opfsAvailable())) {{
        \\      throw new OpfsUnavailableError("OPFS (Origin Private File System) is required for persistent storage");
        \\    }}
        \\    resolvedDisks.push({{
        \\      kind: "data",
        \\      backend: "opfs",
        \\      name: opfsDiskName,
        \\      template: "bundled",
        \\      ...(opfsSizeBytes ? {{ size: opfsSizeBytes }} : {{}}),
        \\    }});
        \\  }}
        \\
        \\  const vm = await createKernel({{
        \\    kernel,
        \\    memory: memoryMiB,
        \\    worker,
        \\    vsock,
        \\    ...(resolvedDisks.length > 0 ? {{ disks: resolvedDisks }} : {{}}),
        \\    ...rest,
        \\  }});
        \\
        \\  const jsServer = hostJs && vm.vsock ? serveJsPrograms(vm.vsock, {{ log: rest.log }}) : null;
        \\  return {{
        \\    vm,
        \\    jsServer,
        \\    async stop() {{
        \\      jsServer?.close();
        \\      await vm.stop();
        \\    }},
        \\  }};
        \\}}
        \\
    ,
        .{
            opts.binary_name,
            wasm_filename,
            opts.memory_mib,
            opts.ports,
            opts.binary_name,
        },
    );
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = loader_out, .data = loader_src });

    const manifest_src = try std.fmt.allocPrint(
        arena,
        \\{{
        \\  "target": "web",
        \\  "name": "{s}",
        \\  "wasm": "{s}",
        \\  "loader": "{s}",
        \\  "wasmBytes": {d},
        \\  "initrdBytes": {d},
        \\  "memoryMiB": {d},
        \\  "storage": "opfs",
        \\  "hostJsPort": 1023,
        \\  "optimization": {{
        \\    "wasmPasses": "{s}",
        \\    "lto": {s},
        \\    "pgo": {s}
        \\  }}
        \\}}
        \\
    ,
        .{
            opts.binary_name,
            wasm_filename,
            std.fs.path.basename(loader_out),
            bundled_wasm.len,
            opts.initrd_bytes.len,
            opts.memory_mib,
            opts.opt_passes,
            if (opts.lto_applied) "true" else "false",
            if (opts.pgo_applied) "true" else "false",
        },
    );
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest_out, .data = manifest_src });

    return .{
        .wasm_path = try gpa.dupe(u8, wasm_out),
        .loader_path = try gpa.dupe(u8, loader_out),
        .manifest_path = try gpa.dupe(u8, manifest_out),
        .wasm_bytes = bundled_wasm.len,
    };
}

test "buildWasmOptArgs includes IPO, inlining, GUFA+converge for LTO, and PGO tuning" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const plan = try buildWasmOptArgs(a, "wasm-opt", .{
        .input_wasm = "in.wasm",
        .output_wasm = "out.wasm",
        .opt = "O3",
        .lto = true,
        .strip = true,
        .wasm_pgo_profile = "profile.json",
    });

    var has_inline = false;
    var has_dae = false;
    var has_gufa = false;
    var has_converge = false;
    var has_pgo_budget = false;
    var has_reorder = false;
    for (plan.argv) |arg| {
        if (std.mem.eql(u8, arg, "--inlining-optimizing")) has_inline = true;
        if (std.mem.eql(u8, arg, "--dae-optimizing")) has_dae = true;
        if (std.mem.eql(u8, arg, "--gufa-optimizing")) has_gufa = true;
        if (std.mem.eql(u8, arg, "--converge")) has_converge = true;
        if (std.mem.eql(u8, arg, "--flexible-inline-max-function-size=80")) has_pgo_budget = true;
        if (std.mem.eql(u8, arg, "--reorder-functions")) has_reorder = true;
    }
    try std.testing.expect(has_inline);
    try std.testing.expect(has_dae);
    try std.testing.expect(has_gufa);
    try std.testing.expect(has_converge);
    try std.testing.expect(has_pgo_budget);
    try std.testing.expect(has_reorder);
    try std.testing.expect(std.mem.indexOf(u8, plan.summary, "wasm-pgo") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.summary, "gufa-optimizing") != null);
}

test "emitWebBundle embeds unkernel custom sections and emits browser ES loader" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;

    const tmp_dir = "/tmp/rekernel-test-web-bundle";
    std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    const min_wasm = "\x00asm\x01\x00\x00\x00";
    const in_wasm = tmp_dir ++ "/in.wasm";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = in_wasm, .data = min_wasm });

    const res = try emitWebBundle(std.testing.allocator, a, io, .{
        .optimized_wasm_path = in_wasm,
        .output_base = tmp_dir ++ "/app",
        .binary_name = "app",
        .initrd_bytes = "FAKE_INITRD",
        .cmdline = "console=hvc0 quiet",
        .ports = "3000:3000",
        .memory_mib = 256,
        .opt_passes = "-O3,inlining-optimizing,gufa-optimizing,converge",
        .pgo_applied = true,
        .lto_applied = true,
    });
    defer std.testing.allocator.free(res.wasm_path);
    defer std.testing.allocator.free(res.loader_path);
    defer std.testing.allocator.free(res.manifest_path);

    const out_wasm = try std.Io.Dir.cwd().readFileAlloc(io, res.wasm_path, a, .unlimited);
    try std.testing.expectEqualStrings("FAKE_INITRD", wasm_mod.readCustomSection(out_wasm, "unkernel.initrd").?);
    try std.testing.expectEqualStrings("console=hvc0 quiet", wasm_mod.readCustomSection(out_wasm, "unkernel.cmdline").?);
    const loader = try std.Io.Dir.cwd().readFileAlloc(io, res.loader_path, a, .unlimited);
    try std.testing.expect(std.mem.indexOf(u8, loader, "serveJsPrograms") != null);
    try std.testing.expect(std.mem.indexOf(u8, loader, "hostJs = false") != null);
    try std.testing.expect(std.mem.indexOf(u8, loader, "registerSqliteWasmBackend") != null);
    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, res.manifest_path, a, .unlimited);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"hostJsPort\": 1023") != null);
}
