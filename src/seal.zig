// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Pure-Wasm64 unikernel sealer: links one or more wasm64 apps (e.g. built by
// Nix `pkgsCross.wasm64-unknown-linux-musl`) + musl + built-in wasm64 AF_VSOCK
// port forwarder directly into Linux 7.3 `vmlinux.o`, packs declarative assets
// into a lean CPIO initrd, and compiles via `wasm2c` AOT + `rekernel_host.zig`
// into a standalone sandboxed native Mach-O/ELF executable (or `.a` library).

const std = @import("std");
const c = std.c;
const cpio = @import("cpio.zig");
const native = @import("native.zig");
const spec_mod = @import("spec.zig");
const unikernel = @import("unikernel.zig");

pub const SealOptions = struct {
    spec: spec_mod.UnikernelSpec,
    repo_root: []const u8,
    output: []const u8,
    emit_wasm: ?[]const u8 = null,
    wasm_ld: ?[]const u8 = null,
    wasm_clang: ?[]const u8 = null,
    strip: bool = false,
    lib: bool = false,
    lto: bool = false,
    pgo_generate: ?[]const u8 = null,
    pgo_use: ?[]const u8 = null,
    opt: []const u8 = "O3",
    shards: ?u32 = null,
    wasm2c: ?[]const u8 = null,
    cc: ?[]const u8 = null,
};

pub const SealResult = struct {
    output_path: []u8,
    header_path: ?[]u8 = null,
    binary_bytes: u64,
    initrd_bytes: usize,
    rootfs_entries: usize,
    apps_linked: usize,
    is_smp: bool,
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

pub fn sealUnikernel(gpa: std.mem.Allocator, io: std.Io, opts: SealOptions) !SealResult {
    const t0 = monotonicMs(io);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const spec = opts.spec;
    const output_abs = try std.fs.path.resolve(a, &.{opts.output});
    const ports_str = try formatPortsSpec(a, spec.ports.items);
    const binary_name = spec.name orelse std.fs.path.basename(output_abs);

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
    for (spec.apps.items) |app| {
        if (!asset_overlay.map.contains(app.guest_path)) {
            try asset_overlay.addFile(app.guest_path, "#!rekernel-wasm64\n", 0o100755);
        }
    }
    const initrd_bytes: []const u8 = if (asset_overlay.count() > 0)
        try asset_overlay.toCpio(a)
    else
        &.{};

    var is_smp = false;
    var wasm_to_seal: []const u8 = "";
    var cleanup_tmp_wasm = false;

    if (spec.apps.items.len > 0) {
        const kit_dir = spec.kit_dir orelse return error.MissingUnikernelKit;

        var default_cmd: std.ArrayList([]const u8) = .empty;
        for (spec.entrypoint) |arg| try default_cmd.append(a, arg);
        for (spec.cmd) |arg| try default_cmd.append(a, arg);

        var rand_buf: [6]u8 = undefined;
        io.random(&rand_buf);
        const hex = std.fmt.bytesToHex(rand_buf, .lower);
        const tmp_wasm = if (opts.emit_wasm) |ew|
            try std.fs.path.resolve(a, &.{ew})
        else if (std.mem.endsWith(u8, output_abs, ".wasm"))
            output_abs
        else blk: {
            cleanup_tmp_wasm = true;
            break :blk try std.fmt.allocPrint(a, "{s}/rekernel-fused-{d}-{s}.wasm", .{ native.tempBase(), c.getpid(), hex });
        };

        const linked = try unikernel.linkWasmUnikernel(gpa, io, .{
            .kit_dir = kit_dir,
            .repo_root = opts.repo_root,
            .apps = spec.apps.items,
            .binary_name = binary_name,
            .default_cmd = default_cmd.items,
            .env = spec.env.items,
            .ports = spec.ports.items,
            .output_wasm = tmp_wasm,
            .opt = opts.opt,
            .wasm_ld_override = opts.wasm_ld,
            .clang_override = opts.wasm_clang,
        });
        defer gpa.free(linked.wasm_path);
        is_smp = linked.is_smp;
        wasm_to_seal = tmp_wasm;

        if (std.mem.endsWith(u8, output_abs, ".wasm")) {
            return .{
                .output_path = try gpa.dupe(u8, output_abs),
                .header_path = null,
                .binary_bytes = linked.wasm_bytes,
                .initrd_bytes = initrd_bytes.len,
                .rootfs_entries = asset_overlay.count(),
                .apps_linked = spec.apps.items.len,
                .is_smp = is_smp,
                .elapsed_ms = monotonicMs(io) - t0,
            };
        }
    } else {
        const kw = spec.kernel_wasm orelse return error.MissingAppsOrKernelWasm;
        if (!native.fileExists(io, kw)) return error.KernelNotFound;
        wasm_to_seal = kw;
    }
    defer if (cleanup_tmp_wasm) std.Io.Dir.cwd().deleteFile(io, wasm_to_seal) catch {};

    const host_src = try std.fmt.allocPrint(a, "{s}/runtime/rekernel_host.zig", .{opts.repo_root});
    const built = try native.buildNative(gpa, io, .{
        .wasm_path = wasm_to_seal,
        .output_path = output_abs,
        .repo_root = opts.repo_root,
        .host_src = host_src,
        .initrd_bytes = if (initrd_bytes.len > 0) initrd_bytes else null,
        .cmdline = spec.cmdline,
        .ports = ports_str,
        .memory_mib = spec.memory_mib,
        .binary_name = binary_name,
        .opt = opts.opt,
        .shards = opts.shards,
        .lto = opts.lto,
        .pgo_generate = opts.pgo_generate,
        .pgo_use = opts.pgo_use,
        .lib = opts.lib,
        .strip = opts.strip,
        .harden = true,
        .wasm2c_override = opts.wasm2c,
        .cc_override = opts.cc,
    });

    return .{
        .output_path = built.output_path,
        .header_path = built.header_path,
        .binary_bytes = built.binary_bytes,
        .initrd_bytes = initrd_bytes.len,
        .rootfs_entries = asset_overlay.count(),
        .apps_linked = spec.apps.items.len,
        .is_smp = is_smp,
        .elapsed_ms = monotonicMs(io) - t0,
    };
}
