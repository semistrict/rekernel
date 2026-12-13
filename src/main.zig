// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Native Zig CLI for rekernel: build/seal, real-disk containers (run/exec/ps/stop/start/rm),
// sparse ext2/ext4 disk creation (mkdisk), and Rekernelfile inspection.

const std = @import("std");
const c = std.c;

pub const dockerfile = @import("dockerfile.zig");
pub const cpio = @import("cpio.zig");
pub const ext2 = @import("ext2.zig");
pub const cache = @import("cache.zig");
pub const wasm = @import("wasm.zig");
pub const wasm_obj = @import("wasm_obj.zig");
pub const multicall = @import("multicall.zig");
pub const unikernel = @import("unikernel.zig");
pub const native = @import("native.zig");
pub const runner = @import("runner.zig");
pub const vsock = @import("vsock.zig");
pub const container = @import("container.zig");
pub const seal = @import("seal.zig");

const USAGE =
    \\Usage:
    \\  rekernel build [context-dir] -o <out> --kernel <vmlinux> --initrd <base.cpio> [options]
    \\  rekernel run [-d] --name <name> [--cpus N] [-p [HOST:]GUEST] [--root-size MiB] [--disk PATH[:ro]] [--sandbox] <binary>
    \\  rekernel exec [-e K=V] [-w DIR] <name> <cmd> [args...]
    \\  rekernel ps
    \\  rekernel stop <name>
    \\  rekernel start <name>
    \\  rekernel rm [-f] <name>
    \\  rekernel mkdisk <out.img> [--size MiB] [--label NAME]
    \\  rekernel inspect [context-dir|Rekernelfile]
    \\
    \\Build options:
    \\  -f, --file PATH         Path to Rekernelfile/Dockerfile
    \\  -o, --output PATH       Output executable (or .a archive with --lib)
    \\  --kernel PATH           Wasm64 Linux kernel (vmlinux or pre-linked unikernel.wasm) [REKERNEL_KERNEL]
    \\  --kit PATH              Native wasm64 unikernel link kit (kernel/vmlinux.o + sysroot/) [REKERNEL_KIT]
    \\  --app NAME=PATH         Native wasm64 app source/object (.c/.zig/.o/.a) to fuse into kernel (repeatable)
    \\  --emit-wasm PATH        Also write the linked wasm64 unikernel .wasm module
    \\  --initrd PATH           Base initrd cpio archive (optional for --kit / native wasm64) [REKERNEL_INITRD]
    \\  --cache-dir PATH        Layer cache dir (default: <context>/.rekernel/cache)
    \\  --no-cache              Bypass layer cache and re-execute COPY/RUN layers
    \\  --snapshot              Capture post-boot snapshot, bake into binary + kernel DCE
    \\  --snapshot-disks N      Pre-registered kwblk disk slots in snapshot (default: 4)
    \\  --warmup CMD            Optional warmup command before snapshot capture
    \\  --strip                 Strip symbols from output binary
    \\  --lib                   Emit static C library (.a + unkernel_w2c.h)
    \\  --lto                   Enable ThinLTO across wasm2c shards
    \\  --opt O0|O1|O2|O3       C compiler optimization level (default: O3)
    \\  --shards N              Number of wasm2c C shards
    \\  --wasm2c PATH           Path to wasm2c binary [REKERNEL_WASM2C]
    \\  --wasm-opt PATH         Path to Binaryen wasm-opt [REKERNEL_WASM_OPT]
    \\  --cc PATH               Host C compiler [REKERNEL_CC]
    \\
;

fn findRepoRoot(gpa: std.mem.Allocator, io: std.Io, self_exe: []const u8) ![]u8 {
    // Check cwd first, then walk up from self_exe (e.g. zig-out/bin/rekernel -> repo root).
    if (native.fileExists(io, "runtime/rekernel-builder-host.c")) {
        return std.fs.path.resolve(gpa, &.{"."});
    }
    var cur = try std.fs.path.resolve(gpa, &.{self_exe});
    for (0..6) |_| {
        const parent = std.fs.path.dirname(cur) orelse break;
        const probe = try std.fmt.allocPrint(gpa, "{s}/runtime/rekernel-builder-host.c", .{parent});
        defer gpa.free(probe);
        if (native.fileExists(io, probe)) {
            const found = try gpa.dupe(u8, parent);
            gpa.free(cur);
            return found;
        }
        const next = try gpa.dupe(u8, parent);
        gpa.free(cur);
        cur = next;
    }
    return cur;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const env_map = init.environ_map;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    const self_exe = if (args.len > 0) try std.fs.path.resolve(arena, &.{args[0]}) else "rekernel";

    if (args.len < 2 or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help")) {
        try std.Io.File.stdout().writeStreamingAll(io, USAGE);
        return;
    }

    const sub = args[1];
    const rest = args[2..];

    if (std.mem.eql(u8, sub, "inspect")) {
        const target = if (rest.len > 0) rest[0] else ".";
        const rk = try std.fmt.allocPrint(arena, "{s}/Rekernelfile", .{target});
        const df = try std.fmt.allocPrint(arena, "{s}/Dockerfile", .{target});
        const file_path = if (native.fileExists(io, rk)) rk else if (native.fileExists(io, df)) df else target;
        const spec = try dockerfile.loadRekernelfile(arena, io, file_path);

        const InspectOut = struct {
            from: []const u8,
            memoryMiB: u32,
            workdir: ?[]const u8,
            env: []const dockerfile.EnvPair,
            ports: []const dockerfile.PortSpec,
            copies: []const dockerfile.CopyStep,
            runs: []const []const u8,
            entrypoint: []const []const u8,
            cmd: []const []const u8,
        };
        const json = try std.json.Stringify.valueAlloc(arena, InspectOut{
            .from = spec.from,
            .memoryMiB = spec.memory_mib,
            .workdir = spec.workdir,
            .env = spec.env.items,
            .ports = spec.ports.items,
            .copies = spec.copies.items,
            .runs = spec.runs.items,
            .entrypoint = spec.entrypoint,
            .cmd = spec.cmd,
        }, .{ .whitespace = .indent_2 });
        try std.Io.File.stdout().writeStreamingAll(io, json);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
        return;
    }

    if (std.mem.eql(u8, sub, "mkdisk")) {
        if (rest.len < 1) {
            try std.Io.File.stderr().writeStreamingAll(io, "usage: rekernel mkdisk <out.img> [--size MiB] [--label NAME]\n");
            c._exit(1);
        }
        const out_path = rest[0];
        var size_mib: u32 = 256;
        var label: []const u8 = "rekernel-data";
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--size") and i + 1 < rest.len) {
                i += 1;
                size_mib = try std.fmt.parseInt(u32, rest[i], 10);
            } else if (std.mem.eql(u8, rest[i], "--label") and i + 1 < rest.len) {
                i += 1;
                label = rest[i];
            } else {
                try std.Io.File.stderr().writeStreamingAll(io, "rekernel mkdisk: unknown option\n");
                c._exit(1);
            }
        }
        try ext2.mkfsExt2(gpa, io, out_path, size_mib, label);
        const msg = try std.fmt.allocPrint(arena, "rekernel: created {d} MiB sparse ext2/ext4 disk {s} (label={s})\n", .{ size_mib, out_path, label });
        try std.Io.File.stdout().writeStreamingAll(io, msg);
        return;
    }

    if (std.mem.eql(u8, sub, "_supervise")) {
        var home: []const u8 = "";
        var name: []const u8 = "";
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--home") and i + 1 < rest.len) {
                i += 1;
                home = rest[i];
            } else {
                name = rest[i];
            }
        }
        try container.runSuperviseEntry(gpa, io, home, name);
        return;
    }

    if (std.mem.eql(u8, sub, "run")) {
        var name: []const u8 = "";
        var binary: []const u8 = "";
        var root_size_mib: u32 = 256;
        var memory_mib: u32 = 128;
        var cpus: u32 = 0;
        var detach = false;
        var sandbox = false;
        var home_override: ?[]const u8 = null;
        var extra_disks: std.ArrayList([]const u8) = .empty;
        var run_ports: std.ArrayList([]const u8) = .empty;

        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "--detach")) {
                detach = true;
            } else if (std.mem.eql(u8, a, "--sandbox")) {
                sandbox = true;
            } else if (std.mem.eql(u8, a, "--cpus") and i + 1 < rest.len) {
                i += 1;
                cpus = try std.fmt.parseInt(u32, rest[i], 10);
            } else if ((std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--port")) and i + 1 < rest.len) {
                i += 1;
                _ = try dockerfile.parsePortSpec(rest[i]);
                try run_ports.append(arena, rest[i]);
            } else if (std.mem.eql(u8, a, "--name") and i + 1 < rest.len) {
                i += 1;
                name = rest[i];
            } else if (std.mem.eql(u8, a, "--root-size") and i + 1 < rest.len) {
                i += 1;
                root_size_mib = try std.fmt.parseInt(u32, rest[i], 10);
            } else if (std.mem.eql(u8, a, "--mem") and i + 1 < rest.len) {
                i += 1;
                memory_mib = try std.fmt.parseInt(u32, rest[i], 10);
            } else if (std.mem.eql(u8, a, "--disk") and i + 1 < rest.len) {
                i += 1;
                try extra_disks.append(arena, rest[i]);
            } else if (std.mem.eql(u8, a, "--home") and i + 1 < rest.len) {
                i += 1;
                home_override = rest[i];
            } else if (!std.mem.startsWith(u8, a, "-")) {
                binary = a;
            } else {
                const msg = try std.fmt.allocPrint(arena, "rekernel run: unknown option {s}\n", .{a});
                try std.Io.File.stderr().writeStreamingAll(io, msg);
                c._exit(1);
            }
        }
        if (name.len == 0 or binary.len == 0) {
            try std.Io.File.stderr().writeStreamingAll(io, "usage: rekernel run [-d] --name <name> [--root-size MiB] [--disk PATH[:ro]] [--sandbox] <binary>\n");
            c._exit(1);
        }
        try container.runContainer(gpa, io, env_map, self_exe, .{
            .name = name,
            .binary = binary,
            .root_size_mib = root_size_mib,
            .extra_disks = extra_disks.items,
            .ports = run_ports.items,
            .sandbox = sandbox,
            .cpus = cpus,
            .detach = detach,
            .memory_mib = memory_mib,
            .home_override = home_override,
        });
        return;
    }

    if (std.mem.eql(u8, sub, "exec")) {
        var name: []const u8 = "";
        var cwd: ?[]const u8 = null;
        var home_override: ?[]const u8 = null;
        var envs: std.ArrayList([]const u8) = .empty;
        var cmd_argv: std.ArrayList([]const u8) = .empty;

        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (name.len == 0) {
                if ((std.mem.eql(u8, a, "-e") or std.mem.eql(u8, a, "--env")) and i + 1 < rest.len) {
                    i += 1;
                    try envs.append(arena, rest[i]);
                } else if ((std.mem.eql(u8, a, "-w") or std.mem.eql(u8, a, "--workdir")) and i + 1 < rest.len) {
                    i += 1;
                    cwd = rest[i];
                } else if (std.mem.eql(u8, a, "--home") and i + 1 < rest.len) {
                    i += 1;
                    home_override = rest[i];
                } else if (std.mem.eql(u8, a, "--")) {
                    continue;
                } else {
                    name = a;
                }
            } else {
                if (cmd_argv.items.len == 0 and std.mem.eql(u8, a, "--")) continue;
                try cmd_argv.append(arena, a);
            }
        }
        if (name.len == 0 or cmd_argv.items.len == 0) {
            try std.Io.File.stderr().writeStreamingAll(io, "usage: rekernel exec [-e K=V] [-w DIR] <name> <cmd> [args...]\n");
            c._exit(1);
        }
        const code = try container.execContainer(gpa, io, env_map, .{
            .name = name,
            .argv = cmd_argv.items,
            .env = envs.items,
            .cwd = cwd,
            .home_override = home_override,
        });
        if (code != 0) c._exit(code);
        return;
    }

    if (std.mem.eql(u8, sub, "ps")) {
        var home_override: ?[]const u8 = null;
        if (rest.len >= 2 and std.mem.eql(u8, rest[0], "--home")) home_override = rest[1];
        try container.listContainers(gpa, io, env_map, home_override);
        return;
    }

    if (std.mem.eql(u8, sub, "stop")) {
        var name: []const u8 = "";
        var home_override: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--home") and i + 1 < rest.len) {
                i += 1;
                home_override = rest[i];
            } else {
                name = rest[i];
            }
        }
        if (name.len == 0) {
            try std.Io.File.stderr().writeStreamingAll(io, "usage: rekernel stop <name>\n");
            c._exit(1);
        }
        try container.stopContainer(gpa, io, env_map, name, home_override);
        return;
    }

    if (std.mem.eql(u8, sub, "start")) {
        var name: []const u8 = "";
        var home_override: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--home") and i + 1 < rest.len) {
                i += 1;
                home_override = rest[i];
            } else {
                name = rest[i];
            }
        }
        if (name.len == 0) {
            try std.Io.File.stderr().writeStreamingAll(io, "usage: rekernel start <name>\n");
            c._exit(1);
        }
        try container.startContainer(gpa, io, env_map, self_exe, name, home_override);
        return;
    }

    if (std.mem.eql(u8, sub, "rm")) {
        var name: []const u8 = "";
        var force = false;
        var home_override: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "-f") or std.mem.eql(u8, rest[i], "--force")) {
                force = true;
            } else if (std.mem.eql(u8, rest[i], "--home") and i + 1 < rest.len) {
                i += 1;
                home_override = rest[i];
            } else {
                name = rest[i];
            }
        }
        if (name.len == 0) {
            try std.Io.File.stderr().writeStreamingAll(io, "usage: rekernel rm [-f] <name>\n");
            c._exit(1);
        }
        try container.removeContainer(gpa, io, env_map, name, force, home_override);
        return;
    }

    if (!std.mem.eql(u8, sub, "build") and !std.mem.eql(u8, sub, "seal")) {
        const msg = try std.fmt.allocPrint(arena, "rekernel: unknown command '{s}'\n", .{sub});
        try std.Io.File.stderr().writeStreamingAll(io, msg);
        c._exit(1);
    }

    // Parse `rekernel build` / `rekernel seal` options.
    var context_dir: []const u8 = ".";
    var file: ?[]const u8 = null;
    var output: []const u8 = "";
    var kernel_wasm: ?[]const u8 = env_map.get("REKERNEL_KERNEL");
    var base_initrd: ?[]const u8 = env_map.get("REKERNEL_INITRD");
    var kit_dir: ?[]const u8 = env_map.get("REKERNEL_KIT");
    var apps: std.ArrayList(unikernel.WasmAppInput) = .empty;
    var emit_wasm: ?[]const u8 = null;
    var wasm_ld: ?[]const u8 = env_map.get("REKERNEL_WASM_LD");
    var wasm_clang: ?[]const u8 = env_map.get("REKERNEL_WASM_CLANG");
    var cache_dir: ?[]const u8 = env_map.get("REKERNEL_CACHE_DIR");
    var no_cache = false;
    var snapshot = false;
    var snapshot_disks: u32 = 4;
    var warmup: ?[]const u8 = null;
    var strip = false;
    var lib = false;
    var pgo = false;
    var lto = false;
    var opt: []const u8 = "O3";
    var shards: ?u32 = null;
    var wasm2c: ?[]const u8 = env_map.get("REKERNEL_WASM2C");
    var wasm_opt: ?[]const u8 = env_map.get("REKERNEL_WASM_OPT");
    var cc: ?[]const u8 = env_map.get("REKERNEL_CC");

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if ((std.mem.eql(u8, a, "-f") or std.mem.eql(u8, a, "--file")) and i + 1 < rest.len) {
            i += 1;
            file = rest[i];
        } else if ((std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--output")) and i + 1 < rest.len) {
            i += 1;
            output = rest[i];
        } else if (std.mem.eql(u8, a, "--kernel") and i + 1 < rest.len) {
            i += 1;
            kernel_wasm = rest[i];
        } else if (std.mem.eql(u8, a, "--kit") and i + 1 < rest.len) {
            i += 1;
            kit_dir = rest[i];
        } else if (std.mem.eql(u8, a, "--app") and i + 1 < rest.len) {
            i += 1;
            const spec_s = rest[i];
            if (std.mem.indexOfScalar(u8, spec_s, '=')) |eq| {
                const app_name = spec_s[0..eq];
                const app_path = spec_s[eq + 1 ..];
                const gpath = if (std.mem.startsWith(u8, app_name, "/"))
                    app_name
                else
                    try std.fmt.allocPrint(arena, "/usr/bin/{s}", .{app_name});
                try apps.append(arena, .{
                    .name = std.fs.path.basename(app_name),
                    .guest_path = gpath,
                    .path = app_path,
                });
            } else {
                const bn = std.fs.path.basename(spec_s);
                const stem = if (std.mem.lastIndexOfScalar(u8, bn, '.')) |dot| bn[0..dot] else bn;
                try apps.append(arena, .{
                    .name = stem,
                    .guest_path = try std.fmt.allocPrint(arena, "/usr/bin/{s}", .{stem}),
                    .path = spec_s,
                });
            }
        } else if (std.mem.eql(u8, a, "--emit-wasm") and i + 1 < rest.len) {
            i += 1;
            emit_wasm = rest[i];
        } else if (std.mem.eql(u8, a, "--wasm-ld") and i + 1 < rest.len) {
            i += 1;
            wasm_ld = rest[i];
        } else if (std.mem.eql(u8, a, "--wasm-clang") and i + 1 < rest.len) {
            i += 1;
            wasm_clang = rest[i];
        } else if (std.mem.eql(u8, a, "--initrd") and i + 1 < rest.len) {
            i += 1;
            base_initrd = rest[i];
        } else if (std.mem.eql(u8, a, "--cache-dir") and i + 1 < rest.len) {
            i += 1;
            cache_dir = rest[i];
        } else if (std.mem.eql(u8, a, "--no-cache")) {
            no_cache = true;
        } else if (std.mem.eql(u8, a, "--snapshot")) {
            snapshot = true;
        } else if (std.mem.eql(u8, a, "--snapshot-disks") and i + 1 < rest.len) {
            i += 1;
            snapshot_disks = try std.fmt.parseInt(u32, rest[i], 10);
        } else if (std.mem.eql(u8, a, "--warmup") and i + 1 < rest.len) {
            i += 1;
            warmup = rest[i];
        } else if (std.mem.eql(u8, a, "--strip")) {
            strip = true;
        } else if (std.mem.eql(u8, a, "--lib")) {
            lib = true;
        } else if (std.mem.eql(u8, a, "--pgo")) {
            pgo = true;
        } else if (std.mem.eql(u8, a, "--lto")) {
            lto = true;
        } else if (std.mem.eql(u8, a, "--no-lto")) {
            lto = false;
        } else if (std.mem.eql(u8, a, "--opt") and i + 1 < rest.len) {
            i += 1;
            opt = rest[i];
        } else if (std.mem.eql(u8, a, "--shards") and i + 1 < rest.len) {
            i += 1;
            shards = try std.fmt.parseInt(u32, rest[i], 10);
        } else if (std.mem.eql(u8, a, "--wasm2c") and i + 1 < rest.len) {
            i += 1;
            wasm2c = rest[i];
        } else if (std.mem.eql(u8, a, "--wasm-opt") and i + 1 < rest.len) {
            i += 1;
            wasm_opt = rest[i];
        } else if (std.mem.eql(u8, a, "--cc") and i + 1 < rest.len) {
            i += 1;
            cc = rest[i];
        } else if (!std.mem.startsWith(u8, a, "-")) {
            context_dir = a;
        } else {
            const msg = try std.fmt.allocPrint(arena, "rekernel build: unknown option {s}\n", .{a});
            try std.Io.File.stderr().writeStreamingAll(io, msg);
            c._exit(1);
        }
    }

    if (output.len == 0) {
        try std.Io.File.stderr().writeStreamingAll(io, "rekernel: missing -o/--output path\n");
        c._exit(1);
    }

    const repo_root = try findRepoRoot(arena, io, self_exe);
    const res = try seal.sealRekernel(gpa, io, .{
        .context_dir = context_dir,
        .repo_root = repo_root,
        .file = file,
        .output = output,
        .kernel_wasm = kernel_wasm,
        .base_initrd = base_initrd,
        .kit_dir = kit_dir,
        .apps = apps.items,
        .emit_wasm = emit_wasm,
        .wasm_ld = wasm_ld,
        .wasm_clang = wasm_clang,
        .cache_dir = cache_dir,
        .no_cache = no_cache,
        .snapshot = snapshot,
        .snapshot_disks = snapshot_disks,
        .warmup = warmup,
        .strip = strip,
        .lib = lib,
        .pgo = pgo,
        .lto = lto,
        .opt = opt,
        .shards = shards,
        .wasm2c = wasm2c,
        .wasm_opt = wasm_opt,
        .cc = cc,
    });
    defer gpa.free(res.output_path);
    defer if (res.header_path) |h| gpa.free(h);

    const bin_mib = @as(f64, @floatFromInt(res.binary_bytes)) / 1048576.0;
    const initrd_mib = @as(f64, @floatFromInt(res.initrd_bytes)) / 1048576.0;
    const summary = try std.fmt.allocPrint(
        arena,
        "rekernel: sealed {s} ({d:.2} MiB, initrd {d:.2} MiB / {d} entries, layers {d} cached/{d} built ({d} RUN, {d} ms){s}, {d} ms)\n",
        .{
            res.output_path,
            bin_mib,
            initrd_mib,
            res.rootfs_entries,
            res.cache_hits,
            res.cache_misses,
            res.runs_executed,
            res.layer_elapsed_ms,
            if (res.snapshot_used) ", snapshot+DCE" else "",
            res.elapsed_ms,
        },
    );
    try std.Io.File.stdout().writeStreamingAll(io, summary);

    if (res.snapshot_stats) |st| {
        const pct = if (st.orig_funcs > 0)
            (1.0 - @as(f64, @floatFromInt(st.dce_funcs)) / @as(f64, @floatFromInt(st.orig_funcs))) * 100.0
        else
            0.0;
        const sline = try std.fmt.allocPrint(
            arena,
            "  snapshot: {d} pages ({d:.2} MiB -> {d:.2} MiB LZ4, {d} spans), dce: {d} -> {d} funcs (-{d:.1}%), {d:.2} -> {d:.2} MiB wasm\n",
            .{
                st.non_zero_pages,
                @as(f64, @floatFromInt(st.raw_mem_bytes)) / 1048576.0,
                @as(f64, @floatFromInt(st.blob_bytes)) / 1048576.0,
                st.num_spans,
                st.orig_funcs,
                st.dce_funcs,
                pct,
                @as(f64, @floatFromInt(st.orig_wasm_bytes)) / 1048576.0,
                @as(f64, @floatFromInt(st.dce_wasm_bytes)) / 1048576.0,
            },
        );
        try std.Io.File.stdout().writeStreamingAll(io, sline);
    }
    if (res.header_path) |h| {
        const hline = try std.fmt.allocPrint(arena, "  header: {s}\n", .{h});
        try std.Io.File.stdout().writeStreamingAll(io, hline);
    }
}

test {
    std.testing.refAllDecls(@This());
}
