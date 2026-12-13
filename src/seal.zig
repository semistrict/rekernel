// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Seal a Rekernelfile + Linux 7.3 kernel into a single standalone native
// Mach-O/ELF binary (or static .a library) with ordered COPY/RUN layer
// execution, content-addressed .rekernel/cache, real-disk container init
// (switch_root to ext4 + kwbox tty serve), and --snapshot + kernel DCE
// (with pre-registered kwblk disk slots + AF_VSOCK).

const std = @import("std");
const c = std.c;
const cache_mod = @import("cache.zig");
const cpio = @import("cpio.zig");
const dockerfile = @import("dockerfile.zig");
const native = @import("native.zig");
const runner_mod = @import("runner.zig");
const unikernel = @import("unikernel.zig");
const wasm = @import("wasm.zig");

pub const LayerBuildRecord = struct {
    index: usize,
    kind: []const u8,
    instruction: []const u8,
    key: [64]u8,
    cached: bool,
    upserts: usize,
    deletes: usize,
    elapsed_ms: i64,
};

pub const BuildLayersOptions = struct {
    spec: *const dockerfile.RekernelSpec,
    context_dir: []const u8,
    repo_root: []const u8,
    kernel_wasm: []const u8,
    base_initrd: []const u8,
    cache_dir: ?[]const u8 = null,
    no_cache: bool = false,
    wasm2c_override: ?[]const u8 = null,
    cc_override: ?[]const u8 = null,
};

pub const BuildLayersResult = struct {
    overlay: cpio.RootfsOverlay,
    final_layer_key: [64]u8,
    layers: []LayerBuildRecord,
    cache_hits: usize,
    cache_misses: usize,
    runs_executed: usize,
    elapsed_ms: i64,
};

pub const SealOptions = struct {
    context_dir: []const u8,
    repo_root: []const u8,
    file: ?[]const u8 = null,
    output: []const u8,
    kernel_wasm: ?[]const u8 = null,
    base_initrd: ?[]const u8 = null,
    kit_dir: ?[]const u8 = null,
    apps: []const unikernel.WasmAppInput = &.{},
    emit_wasm: ?[]const u8 = null,
    wasm_ld: ?[]const u8 = null,
    wasm_clang: ?[]const u8 = null,
    cache_dir: ?[]const u8 = null,
    no_cache: bool = false,
    snapshot: bool = false,
    snapshot_disks: u32 = 4,
    warmup: ?[]const u8 = null,
    strip: bool = false,
    lib: bool = false,
    pgo: bool = false,
    lto: bool = false,
    opt: []const u8 = "O3",
    shards: ?u32 = null,
    wasm2c: ?[]const u8 = null,
    wasm_opt: ?[]const u8 = null,
    cc: ?[]const u8 = null,
};

pub const SnapshotStats = struct {
    orig_funcs: usize,
    dce_funcs: usize,
    orig_wasm_bytes: usize,
    dce_wasm_bytes: usize,
    non_zero_pages: usize,
    raw_mem_bytes: usize,
    blob_bytes: usize,
    num_spans: u32,
};

pub const SealResult = struct {
    output_path: []u8,
    header_path: ?[]u8 = null,
    binary_bytes: u64,
    initrd_bytes: usize,
    rootfs_entries: usize,
    snapshot_used: bool,
    snapshot_stats: ?SnapshotStats = null,
    cache_hits: usize,
    cache_misses: usize,
    runs_executed: usize,
    layer_elapsed_ms: i64,
    elapsed_ms: i64,
};

fn monotonicMs(io: std.Io) i64 {
    const ts = std.Io.Clock.awake.now(io);
    return @intCast(@divTrunc(ts.nanoseconds, 1_000_000));
}

fn appendShQuoted(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(gpa, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(gpa, "'\\''");
        } else {
            try out.append(gpa, ch);
        }
    }
    try out.append(gpa, '\'');
}

fn resolveCopyDest(arena: std.mem.Allocator, dest: []const u8, workdir: []const u8) ![]const u8 {
    if (dest.len > 0 and dest[0] == '/') return dest;
    const trailing_slash = (dest.len > 0 and dest[dest.len - 1] == '/') or
        std.mem.eql(u8, dest, ".") or
        std.mem.eql(u8, dest, "./");
    const joined = if (std.mem.eql(u8, workdir, "/"))
        try std.fmt.allocPrint(arena, "/{s}", .{dest})
    else
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ workdir, dest });
    if (trailing_slash and (joined.len == 0 or joined[joined.len - 1] != '/')) {
        return std.fmt.allocPrint(arena, "{s}/", .{joined});
    }
    return joined;
}

fn upsertEnv(arena: std.mem.Allocator, list: *std.ArrayList(dockerfile.EnvPair), pair: dockerfile.EnvPair) !void {
    for (list.items) |*item| {
        if (std.mem.eql(u8, item.key, pair.key)) {
            item.value = pair.value;
            return;
        }
    }
    try list.append(arena, pair);
}

pub fn buildRootfsLayers(
    arena: std.mem.Allocator,
    io: std.Io,
    opts: BuildLayersOptions,
    runner_out: ?*runner_mod.BuilderRunner,
) !BuildLayersResult {
    const t0 = monotonicMs(io);
    const context_dir = try std.fs.path.resolve(arena, &.{opts.context_dir});
    const base_bytes = try std.Io.Dir.cwd().readFileAlloc(io, opts.base_initrd, arena, .unlimited);
    const kernel_bytes = try std.Io.Dir.cwd().readFileAlloc(io, opts.kernel_wasm, arena, .unlimited);

    const base_hash = cache_mod.sha256Hex(base_bytes);
    const kernel_hash = cache_mod.sha256Hex(kernel_bytes);

    var overlay = cpio.RootfsOverlay.init(arena);
    try overlay.loadBase(base_bytes);

    const cache_dir = if (opts.cache_dir) |cd|
        try std.fs.path.resolve(arena, &.{cd})
    else
        try std.fmt.allocPrint(arena, "{s}/.rekernel/cache", .{context_dir});

    var layer_cache = try cache_mod.LayerCache.init(arena, io, cache_dir);
    var local_runner: runner_mod.BuilderRunner = .{
        .gpa = arena,
        .io = io,
        .repo_root = opts.repo_root,
        .kernel_wasm = opts.kernel_wasm,
        .kernel_hash = kernel_hash,
        .cache_dir = cache_dir,
        .memory_mib = opts.spec.memory_mib,
        .wasm2c_override = opts.wasm2c_override,
        .cc_override = opts.cc_override,
    };
    const runner: *runner_mod.BuilderRunner = runner_out orelse &local_runner;

    var parent_key = cache_mod.computeBaseLayerKey(&base_hash, opts.spec.from);
    var active_env: std.ArrayList(dockerfile.EnvPair) = .empty;
    var active_workdir: []const u8 = "/";
    var records: std.ArrayList(LayerBuildRecord) = .empty;
    var cache_hits: usize = 0;
    var cache_misses: usize = 0;
    var runs_executed: usize = 0;

    for (opts.spec.steps.items, 0..) |step, idx| {
        const ts = monotonicMs(io);
        switch (step) {
            .env => |pairs| {
                for (pairs) |kv| try upsertEnv(arena, &active_env, kv);
                const env_hash = try cache_mod.hashCanonicalEnv(arena, pairs);
                const key = cache_mod.computeLayerKey(&parent_key, "ENV", &env_hash);
                parent_key = key;
                try records.append(arena, .{
                    .index = idx,
                    .kind = "env",
                    .instruction = "ENV",
                    .key = key,
                    .cached = true,
                    .upserts = 0,
                    .deletes = 0,
                    .elapsed_ms = monotonicMs(io) - ts,
                });
            },
            .workdir => |dir| {
                active_workdir = dir;
                try overlay.ensureDir(dir, 0o040755);
                const instr = try std.fmt.allocPrint(arena, "WORKDIR {s}", .{dir});
                const key = cache_mod.computeLayerKey(&parent_key, instr, "");
                parent_key = key;
                try records.append(arena, .{
                    .index = idx,
                    .kind = "workdir",
                    .instruction = instr,
                    .key = key,
                    .cached = true,
                    .upserts = 0,
                    .deletes = 0,
                    .elapsed_ms = monotonicMs(io) - ts,
                });
            },
            .copy => |cp| {
                const resolved_dest = try resolveCopyDest(arena, cp.dest, active_workdir);
                var instr_buf: std.ArrayList(u8) = .empty;
                try instr_buf.appendSlice(arena, "COPY");
                for (cp.sources) |s| {
                    try instr_buf.append(arena, ' ');
                    try instr_buf.appendSlice(arena, s);
                }
                try instr_buf.append(arena, ' ');
                try instr_buf.appendSlice(arena, resolved_dest);
                const instr = try instr_buf.toOwnedSlice(arena);

                const input_hash = try cache_mod.hashCopyInputs(arena, io, context_dir, cp.sources);
                const key = cache_mod.computeLayerKey(&parent_key, instr, &input_hash);

                const cached_opt = if (opts.no_cache) null else layer_cache.get(arena, &key);
                if (cached_opt) |delta| {
                    try overlay.applyDelta(delta);
                    cache_hits += 1;
                    try records.append(arena, .{
                        .index = idx,
                        .kind = "copy",
                        .instruction = instr,
                        .key = key,
                        .cached = true,
                        .upserts = delta.upserts.len,
                        .deletes = delta.deletes.len,
                        .elapsed_ms = monotonicMs(io) - ts,
                    });
                } else {
                    var before = try overlay.clone(arena);
                    for (cp.sources) |src_rel| {
                        const src_abs = try std.fs.path.resolve(arena, &.{ context_dir, src_rel });
                        try overlay.copyHostPath(io, src_abs, resolved_dest);
                    }
                    const delta = try cpio.diffRootfs(arena, &before, &overlay, &.{});
                    try layer_cache.put(&key, &parent_key, "copy", instr, delta);
                    cache_misses += 1;
                    try records.append(arena, .{
                        .index = idx,
                        .kind = "copy",
                        .instruction = instr,
                        .key = key,
                        .cached = false,
                        .upserts = delta.upserts.len,
                        .deletes = delta.deletes.len,
                        .elapsed_ms = monotonicMs(io) - ts,
                    });
                }
                parent_key = key;
            },
            .run => |cmd| {
                const instr = try std.fmt.allocPrint(arena, "RUN {s}", .{cmd});
                const env_hash = try cache_mod.hashCanonicalEnv(arena, active_env.items);
                const input_hash = cache_mod.sha256Tuple(&.{ &kernel_hash, &env_hash, active_workdir });
                const key = cache_mod.computeLayerKey(&parent_key, instr, &input_hash);

                const cached_opt = if (opts.no_cache) null else layer_cache.get(arena, &key);
                if (cached_opt) |delta| {
                    try overlay.applyDelta(delta);
                    cache_hits += 1;
                    try records.append(arena, .{
                        .index = idx,
                        .kind = "run",
                        .instruction = instr,
                        .key = key,
                        .cached = true,
                        .upserts = delta.upserts.len,
                        .deletes = delta.deletes.len,
                        .elapsed_ms = monotonicMs(io) - ts,
                    });
                } else {
                    const res = try runner.executeRun(arena, &overlay, cmd, active_env.items, active_workdir);
                    try overlay.applyDelta(res.delta);
                    try layer_cache.put(&key, &parent_key, "run", instr, res.delta);
                    cache_misses += 1;
                    runs_executed += 1;
                    try records.append(arena, .{
                        .index = idx,
                        .kind = "run",
                        .instruction = instr,
                        .key = key,
                        .cached = false,
                        .upserts = res.delta.upserts.len,
                        .deletes = res.delta.deletes.len,
                        .elapsed_ms = monotonicMs(io) - ts,
                    });
                }
                parent_key = key;
            },
        }
    }

    return .{
        .overlay = overlay,
        .final_layer_key = parent_key,
        .layers = try records.toOwnedSlice(arena),
        .cache_hits = cache_hits,
        .cache_misses = cache_misses,
        .runs_executed = runs_executed,
        .elapsed_ms = monotonicMs(io) - t0,
    };
}

fn buildCachedNetd(arena: std.mem.Allocator, io: std.Io, repo_root: []const u8, cache_dir: []const u8) !?[]u8 {
    const src_path = try std.fmt.allocPrint(arena, "{s}/runtime/rekernel_netd.zig", .{repo_root});
    if (!native.fileExists(io, src_path)) return null;
    const src_bytes = try std.Io.Dir.cwd().readFileAlloc(io, src_path, arena, .unlimited);
    const hash = cache_mod.sha256Hex(src_bytes);
    const netd_dir = try std.fmt.allocPrint(arena, "{s}/netd", .{cache_dir});
    std.Io.Dir.cwd().createDirPath(io, netd_dir) catch {};
    const cached_bin = try std.fmt.allocPrint(arena, "{s}/rekernel-netd-{s}", .{ netd_dir, hash[0..16] });
    if (native.fileExists(io, cached_bin)) {
        return try std.Io.Dir.cwd().readFileAlloc(io, cached_bin, arena, .unlimited);
    }
    const zig_bin = try native.findZig(arena, io);
    const tmp_out = try std.fmt.allocPrint(arena, "{s}.tmp-{d}", .{ cached_bin, c.getpid() });
    const emit_arg = try std.fmt.allocPrint(arena, "-femit-bin={s}", .{tmp_out});
    try native.runChecked(arena, io, &.{
        zig_bin,
        "build-exe",
        src_path,
        "-target",
        "aarch64-linux-musl",
        "-OReleaseSmall",
        "-fstrip",
        emit_arg,
    });
    std.Io.Dir.cwd().rename(tmp_out, std.Io.Dir.cwd(), cached_bin, io) catch {
        // Fallback if rename fails across races.
        const data = try std.Io.Dir.cwd().readFileAlloc(io, tmp_out, arena, .unlimited);
        std.Io.Dir.cwd().deleteFile(io, tmp_out) catch {};
        return data;
    };
    return try std.Io.Dir.cwd().readFileAlloc(io, cached_bin, arena, .unlimited);
}

fn formatPortsSpec(arena: std.mem.Allocator, ports: []const dockerfile.PortSpec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ports, 0..) |p, i| {
        if (i > 0) try out.append(arena, ',');
        const item = try std.fmt.allocPrint(arena, "{d}:{d}", .{ p.host_port, p.guest_port });
        try out.appendSlice(arena, item);
    }
    return try out.toOwnedSlice(arena);
}

fn formatGuestPorts(arena: std.mem.Allocator, ports: []const dockerfile.PortSpec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ports, 0..) |p, i| {
        if (i > 0) try out.append(arena, ',');
        const item = try std.fmt.allocPrint(arena, "{d}", .{p.guest_port});
        try out.appendSlice(arena, item);
    }
    return try out.toOwnedSlice(arena);
}

fn appendNetdBootstrap(arena: std.mem.Allocator, out: *std.ArrayList(u8), spec: *const dockerfile.RekernelSpec) !void {
    const guest_ports = try formatGuestPorts(arena, spec.ports.items);
    try out.appendSlice(arena, "__rk_ports=\"${REKERNEL_PORTS-");
    try out.appendSlice(arena, guest_ports);
    try out.appendSlice(arena,
        \\}"
        \\if [ -n "$__rk_ports" ] && [ -x /sbin/rekernel-netd ]; then
        \\  /sbin/rekernel-netd $(echo "$__rk_ports" | tr ',' ' ') >/dev/null 2>&1 &
        \\fi
        \\
    );
}

fn generateContainerMainScript(arena: std.mem.Allocator, spec: *const dockerfile.RekernelSpec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena,
        \\#!/bin/sh
        \\export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        \\mkdir -p /proc /sys /dev /dev/pts /tmp /mnt
        \\mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
        \\mount -t proc proc /proc 2>/dev/null || true
        \\mount -t sysfs sysfs /sys 2>/dev/null || true
        \\mount -t devpts devpts /dev/pts 2>/dev/null || true
        \\
    );
    for (spec.env.items) |kv| {
        try out.appendSlice(arena, "export ");
        try out.appendSlice(arena, kv.key);
        try out.append(arena, '=');
        try appendShQuoted(arena, &out, kv.value);
        try out.append(arena, '\n');
    }
    if (spec.workdir) |wd| {
        if (wd.len > 0 and !std.mem.eql(u8, wd, "/")) {
            try out.appendSlice(arena, "mkdir -p ");
            try appendShQuoted(arena, &out, wd);
            try out.appendSlice(arena, " 2>/dev/null || true\ncd ");
            try appendShQuoted(arena, &out, wd);
            try out.appendSlice(arena, " 2>/dev/null || true\n");
        }
    }
    try appendNetdBootstrap(arena, &out, spec);
    try out.appendSlice(arena,
        \\if [ -x /kw/layer/usr/bin/kwbox ]; then
        \\  /kw/layer/usr/bin/kwbox tty serve &
        \\elif [ -x /usr/bin/kwbox ]; then
        \\  /usr/bin/kwbox tty serve &
        \\fi
        \\
    );
    if (spec.entrypoint.len > 0 or spec.cmd.len > 0) {
        var first = true;
        for (spec.entrypoint) |arg| {
            if (!first) try out.append(arena, ' ');
            first = false;
            try appendShQuoted(arena, &out, arg);
        }
        for (spec.cmd) |arg| {
            if (!first) try out.append(arena, ' ');
            first = false;
            try appendShQuoted(arena, &out, arg);
        }
        try out.appendSlice(arena, " &\n");
    }
    try out.appendSlice(arena,
        \\while true; do
        \\  sleep 3600
        \\done
        \\
    );
    return try out.toOwnedSlice(arena);
}

/// Real-disk container daemon entrypoint (/sbin/rekernel-daemon):
/// Mounts persistent ext4/ext2 root disk (/dev/wda), seeds it once from the
/// image rootfs if empty, then switch_root (or chroot fallback) onto the real
/// disk and starts kwbox tty serve (AF_VSOCK port 1022) for `rekernel exec`.
fn generateDaemonScript(arena: std.mem.Allocator) ![]u8 {
    return arena.dupe(u8,
        \\#!/bin/sh
        \\export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        \\mkdir -p /proc /sys /dev /dev/pts /mnt/root
        \\mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
        \\mount -t proc proc /proc 2>/dev/null || true
        \\mount -t sysfs sysfs /sys 2>/dev/null || true
        \\mount -t devpts devpts /dev/pts 2>/dev/null || true
        \\if [ -b /dev/wda ]; then
        \\  if mount -t ext4 /dev/wda /mnt/root 2>/dev/null || mount -t ext2 /dev/wda /mnt/root 2>/dev/null; then
        \\    if [ ! -f /mnt/root/.rekernel-seeded ]; then
        \\      cd /
        \\      find . -xdev \( -path ./proc -o -path ./sys -o -path ./dev -o -path ./mnt/root \) -prune -o -print | cpio -pdmu /mnt/root 2>/dev/null
        \\      mkdir -p /mnt/root/proc /mnt/root/sys /mnt/root/dev /mnt/root/dev/pts /mnt/root/tmp /mnt/root/mnt
        \\      touch /mnt/root/.rekernel-seeded
        \\      sync
        \\    fi
        \\    if [ "$$" -eq 1 ]; then
        \\      umount /dev/pts 2>/dev/null || true
        \\      umount /dev 2>/dev/null || true
        \\      umount /proc 2>/dev/null || true
        \\      umount /sys 2>/dev/null || true
        \\      exec switch_root /mnt/root /sbin/rekernel-container-main
        \\    else
        \\      mount -t devtmpfs devtmpfs /mnt/root/dev 2>/dev/null || true
        \\      mount -t proc proc /mnt/root/proc 2>/dev/null || true
        \\      mount -t sysfs sysfs /mnt/root/sys 2>/dev/null || true
        \\      mount -t devpts devpts /mnt/root/dev/pts 2>/dev/null || true
        \\      exec chroot /mnt/root /sbin/rekernel-container-main
        \\    fi
        \\  fi
        \\fi
        \\exec /sbin/rekernel-container-main
        \\
    );
}

fn generateMulticallInit(arena: std.mem.Allocator, spec: *const dockerfile.RekernelSpec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena,
        \\#!/bin/sh
        \\export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        \\mkdir -p /proc /sys /dev /dev/pts /tmp /mnt
        \\mount -t devtmpfs devtmpfs /dev || true
        \\mount -t proc proc /proc || true
        \\mount -t sysfs sysfs /sys || true
        \\mount -t devpts devpts /dev/pts 2>/dev/null || true
        \\
    );
    for (spec.env.items) |kv| {
        try out.appendSlice(arena, "export ");
        try out.appendSlice(arena, kv.key);
        try out.append(arena, '=');
        try appendShQuoted(arena, &out, kv.value);
        try out.append(arena, '\n');
    }
    if (spec.workdir) |wd| {
        if (wd.len > 0 and !std.mem.eql(u8, wd, "/")) {
            try out.appendSlice(arena, "cd ");
            try appendShQuoted(arena, &out, wd);
            try out.appendSlice(arena, " 2>/dev/null || true\n");
        }
    }
    try out.appendSlice(arena,
        \\if [ "$1" = "/sbin/rekernel-daemon" ]; then
        \\  exec /sbin/rekernel-daemon
        \\fi
        \\
    );
    try appendNetdBootstrap(arena, &out, spec);
    try out.appendSlice(arena,
        \\if [ "$#" -gt 0 ]; then
        \\  "$@"
        \\  rc=$?
        \\else
        \\  
    );
    if (spec.entrypoint.len > 0 or spec.cmd.len > 0) {
        var first = true;
        for (spec.entrypoint) |arg| {
            if (!first) try out.append(arena, ' ');
            first = false;
            try appendShQuoted(arena, &out, arg);
        }
        for (spec.cmd) |arg| {
            if (!first) try out.append(arena, ' ');
            first = false;
            try appendShQuoted(arena, &out, arg);
        }
    } else {
        try out.appendSlice(arena, "/bin/sh");
    }
    try out.appendSlice(arena,
        \\
        \\  rc=$?
        \\fi
        \\sync
        \\exec poweroff -f
        \\
    );
    return try out.toOwnedSlice(arena);
}

fn generateSnapshotInit(arena: std.mem.Allocator, spec: *const dockerfile.RekernelSpec, warmup: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena,
        \\#!/bin/sh
        \\export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        \\mkdir -p /proc /sys /dev /dev/pts /tmp /mnt
        \\mount -t devtmpfs devtmpfs /dev || true
        \\mount -t proc proc /proc || true
        \\mount -t sysfs sysfs /sys || true
        \\mount -t devpts devpts /dev/pts 2>/dev/null || true
        \\
    );
    for (spec.env.items) |kv| {
        try out.appendSlice(arena, "export ");
        try out.appendSlice(arena, kv.key);
        try out.append(arena, '=');
        try appendShQuoted(arena, &out, kv.value);
        try out.append(arena, '\n');
    }
    if (spec.workdir) |wd| {
        if (wd.len > 0 and !std.mem.eql(u8, wd, "/")) {
            try out.appendSlice(arena, "cd ");
            try appendShQuoted(arena, &out, wd);
            try out.appendSlice(arena, " 2>/dev/null || true\n");
        }
    }
    if (warmup) |w| {
        try out.appendSlice(arena, w);
        try out.append(arena, '\n');
    }
    try out.appendSlice(arena,
        \\stty -echo -onlcr 2>/dev/null || true
        \\printf '\033]rekernel:ready\007'
        \\IFS= read -r __rk_cmd
        \\stty echo onlcr 2>/dev/null || true
        \\if [ -n "$__rk_cmd" ]; then
        \\  eval "$__rk_cmd"
        \\  rc=$?
        \\else
        \\  
    );
    if (spec.entrypoint.len > 0 or spec.cmd.len > 0) {
        var first = true;
        for (spec.entrypoint) |arg| {
            if (!first) try out.append(arena, ' ');
            first = false;
            try appendShQuoted(arena, &out, arg);
        }
        for (spec.cmd) |arg| {
            if (!first) try out.append(arena, ' ');
            first = false;
            try appendShQuoted(arena, &out, arg);
        }
    } else {
        try out.appendSlice(arena, "/bin/sh");
    }
    try out.appendSlice(arena,
        \\
        \\  rc=$?
        \\fi
        \\sync
        \\exec poweroff -f
        \\
    );
    return try out.toOwnedSlice(arena);
}

pub fn sealRekernel(gpa: std.mem.Allocator, io: std.Io, opts: SealOptions) !SealResult {
    const t0 = monotonicMs(io);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const context_dir = try std.fs.path.resolve(a, &.{opts.context_dir});
    const file_path = if (opts.file) |f|
        try std.fs.path.resolve(a, &.{f})
    else blk: {
        const rk = try std.fmt.allocPrint(a, "{s}/Rekernelfile", .{context_dir});
        if (native.fileExists(io, rk)) break :blk rk;
        const df = try std.fmt.allocPrint(a, "{s}/Dockerfile", .{context_dir});
        if (native.fileExists(io, df)) break :blk df;
        return error.RekernelfileNotFound;
    };
    const spec = try dockerfile.loadRekernelfile(a, io, file_path);
    const output_abs = try std.fs.path.resolve(a, &.{opts.output});
    const ports_str = try formatPortsSpec(a, spec.ports.items);

    // Native wasm64 userspace unikernel mode (CONFIG_KW_UNIKERNEL=y, zero ARM):
    // When --kit + --app are provided, link wasm64 apps + musl + built-in wasm64
    // AF_VSOCK port forwarder directly into Linux 7.3 vmlinux.o, pack any COPY
    // assets into a lean initrd (no arm64 busybox/netd), and seal via wasm2c!
    if (opts.apps.len > 0) {
        const kit_dir = opts.kit_dir orelse return error.MissingUnikernelKit;

        // Build optional asset initrd from Rekernelfile COPY steps (and optional --initrd base).
        var asset_overlay = cpio.RootfsOverlay.init(a);
        if (opts.base_initrd) |bi| {
            const base_bytes = try std.Io.Dir.cwd().readFileAlloc(io, bi, a, .unlimited);
            try asset_overlay.loadBase(base_bytes);
        }
        var active_workdir: []const u8 = "/";
        for (spec.steps.items) |step| {
            switch (step) {
                .workdir => |wd| {
                    active_workdir = wd;
                    try asset_overlay.ensureDir(wd, 0o040755);
                },
                .copy => |cp| {
                    const dest = try resolveCopyDest(a, cp.dest, active_workdir);
                    for (cp.sources) |src_rel| {
                        const src_abs = try std.fs.path.resolve(a, &.{ context_dir, src_rel });
                        try asset_overlay.copyHostPath(io, src_abs, dest);
                    }
                },
                else => {},
            }
        }
        const initrd_bytes: []const u8 = blk: {
            for (opts.apps) |app| {
                if (!asset_overlay.map.contains(app.guest_path)) {
                    try asset_overlay.addFile(app.guest_path, "#!rekernel-wasm64\n", 0o100755);
                }
            }
            break :blk if (asset_overlay.count() > 0) try asset_overlay.toCpio(a) else &.{};
        };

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
        else
            try std.fmt.allocPrint(a, "/tmp/rekernel-fused-{d}-{s}.wasm", .{ c.getpid(), hex });
        defer if (opts.emit_wasm == null and !std.mem.endsWith(u8, output_abs, ".wasm"))
            std.Io.Dir.cwd().deleteFile(io, tmp_wasm) catch {};

        const linked = try unikernel.linkWasmUnikernel(gpa, io, .{
            .kit_dir = kit_dir,
            .repo_root = opts.repo_root,
            .apps = opts.apps,
            .binary_name = std.fs.path.basename(output_abs),
            .default_cmd = default_cmd.items,
            .env = spec.env.items,
            .ports = spec.ports.items,
            .output_wasm = tmp_wasm,
            .opt = opts.opt,
            .wasm_ld_override = opts.wasm_ld,
            .clang_override = opts.wasm_clang,
        });
        defer gpa.free(linked.wasm_path);

        if (std.mem.endsWith(u8, output_abs, ".wasm")) {
            return .{
                .output_path = try gpa.dupe(u8, output_abs),
                .header_path = null,
                .binary_bytes = linked.wasm_bytes,
                .initrd_bytes = initrd_bytes.len,
                .rootfs_entries = asset_overlay.count(),
                .snapshot_used = false,
                .cache_hits = 0,
                .cache_misses = 0,
                .runs_executed = 0,
                .layer_elapsed_ms = 0,
                .elapsed_ms = monotonicMs(io) - t0,
            };
        }

        const host_src = try std.fmt.allocPrint(a, "{s}/runtime/rekernel_host.zig", .{opts.repo_root});
        const built = try native.buildNative(gpa, io, .{
            .wasm_path = tmp_wasm,
            .output_path = output_abs,
            .repo_root = opts.repo_root,
            .host_src = host_src,
            .initrd_bytes = if (initrd_bytes.len > 0) initrd_bytes else null,
            .cmdline = "console=hvc0 quiet",
            .ports = ports_str,
            .memory_mib = spec.memory_mib,
            .opt = opts.opt,
            .shards = opts.shards,
            .lto = opts.lto,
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
            .snapshot_used = false,
            .cache_hits = 0,
            .cache_misses = 0,
            .runs_executed = 0,
            .layer_elapsed_ms = 0,
            .elapsed_ms = monotonicMs(io) - t0,
        };
    }

    const kernel_wasm = opts.kernel_wasm orelse return error.MissingKernelWasm;
    if (!native.fileExists(io, kernel_wasm)) return error.KernelNotFound;

    // Pre-linked CONFIG_KW_UNIKERNEL .wasm without base_initrd: pack COPY assets (if any) and seal directly.
    if (opts.base_initrd == null) {
        var asset_overlay = cpio.RootfsOverlay.init(a);
        var active_workdir: []const u8 = "/";
        for (spec.steps.items) |step| {
            switch (step) {
                .workdir => |wd| {
                    active_workdir = wd;
                    try asset_overlay.ensureDir(wd, 0o040755);
                },
                .copy => |cp| {
                    const dest = try resolveCopyDest(a, cp.dest, active_workdir);
                    for (cp.sources) |src_rel| {
                        const src_abs = try std.fs.path.resolve(a, &.{ context_dir, src_rel });
                        try asset_overlay.copyHostPath(io, src_abs, dest);
                    }
                },
                else => {},
            }
        }
        const initrd_bytes: []const u8 = blk: {
            for (opts.apps) |app| {
                if (!asset_overlay.map.contains(app.guest_path)) {
                    try asset_overlay.addFile(app.guest_path, "#!rekernel-wasm64\n", 0o100755);
                }
            }
            break :blk if (asset_overlay.count() > 0) try asset_overlay.toCpio(a) else &.{};
        };
        const host_src = try std.fmt.allocPrint(a, "{s}/runtime/rekernel_host.zig", .{opts.repo_root});
        const built = try native.buildNative(gpa, io, .{
            .wasm_path = kernel_wasm,
            .output_path = output_abs,
            .repo_root = opts.repo_root,
            .host_src = host_src,
            .initrd_bytes = if (initrd_bytes.len > 0) initrd_bytes else null,
            .cmdline = "console=hvc0 quiet",
            .ports = ports_str,
            .memory_mib = spec.memory_mib,
            .opt = opts.opt,
            .shards = opts.shards,
            .lto = opts.lto,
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
            .snapshot_used = false,
            .cache_hits = 0,
            .cache_misses = 0,
            .runs_executed = 0,
            .layer_elapsed_ms = 0,
            .elapsed_ms = monotonicMs(io) - t0,
        };
    }

    const base_initrd = opts.base_initrd.?;
    if (!native.fileExists(io, base_initrd)) return error.InitrdNotFound;
    const kernel_bytes = try std.Io.Dir.cwd().readFileAlloc(io, kernel_wasm, a, .unlimited);
    const kernel_hash = cache_mod.sha256Hex(kernel_bytes);
    const cache_dir = if (opts.cache_dir) |cd|
        try std.fs.path.resolve(a, &.{cd})
    else
        try std.fmt.allocPrint(a, "{s}/.rekernel/cache", .{context_dir});

    var builder_runner: runner_mod.BuilderRunner = .{
        .gpa = a,
        .io = io,
        .repo_root = opts.repo_root,
        .kernel_wasm = kernel_wasm,
        .kernel_hash = kernel_hash,
        .cache_dir = cache_dir,
        .memory_mib = spec.memory_mib,
        .wasm2c_override = opts.wasm2c,
        .cc_override = opts.cc,
    };

    var built_layers = try buildRootfsLayers(a, io, .{
        .spec = &spec,
        .context_dir = context_dir,
        .repo_root = opts.repo_root,
        .kernel_wasm = kernel_wasm,
        .base_initrd = base_initrd,
        .cache_dir = cache_dir,
        .no_cache = opts.no_cache,
        .wasm2c_override = opts.wasm2c,
        .cc_override = opts.cc,
    }, &builder_runner);

    const release_txt = try std.fmt.allocPrint(a, "REKERNEL_FROM={s}\nREKERNEL_MODE=sandbox\n", .{spec.from});
    try built_layers.overlay.addFile("etc/rekernel-release", release_txt, 0o644);
    if (try buildCachedNetd(a, io, opts.repo_root, cache_dir)) |netd_bytes| {
        try built_layers.overlay.addFile("sbin/rekernel-netd", netd_bytes, 0o755);
    }
    try built_layers.overlay.addFile("sbin/rekernel-container-main", try generateContainerMainScript(a, &spec), 0o755);
    try built_layers.overlay.addFile("sbin/rekernel-daemon", try generateDaemonScript(a), 0o755);
    try built_layers.overlay.addFile(
        "sbin/rekernel-init",
        if (opts.snapshot) try generateSnapshotInit(a, &spec, opts.warmup) else try generateMulticallInit(a, &spec),
        0o755,
    );

    const initrd_bytes = try built_layers.overlay.toCpio(a);
    const cmdline = "console=hvc0 quiet rdinit=/sbin/rekernel-init";

    if (opts.snapshot) {
        // 1. Capture post-boot snapshot natively via cached rekernel-builder with
        //    pre-registered kwblk slots (so --disk works after snapshot resume!)
        //    and AF_VSOCK enabled (so `rekernel exec` works after snapshot resume!).
        const raw_snap = try builder_runner.captureSnapshot(a, initrd_bytes, cmdline, opts.snapshot_disks, true);
        const encoded = try wasm.encodeSnapshotBlob(a, raw_snap.memory, raw_snap.monotonic_ns);

        // 2. Rewrite Wasm exports to kw_resume + run Binaryen wasm-opt whole-module DCE.
        const orig_info = try wasm.inspectWasm(kernel_bytes);
        const rewritten = try wasm.rewriteWasmForSnapshot(a, kernel_bytes);

        var rand_buf: [6]u8 = undefined;
        io.random(&rand_buf);
        const hex = std.fmt.bytesToHex(rand_buf, .lower);
        const tmp = try std.fmt.allocPrint(a, "/tmp/rekernel-dce-{d}-{s}", .{ c.getpid(), hex });
        try std.Io.Dir.cwd().createDirPath(io, tmp);
        defer std.Io.Dir.cwd().deleteTree(io, tmp) catch {};

        const pre_path = try std.fmt.allocPrint(a, "{s}/pre-dce.wasm", .{tmp});
        const post_path = try std.fmt.allocPrint(a, "{s}/post-dce.wasm", .{tmp});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pre_path, .data = rewritten });

        const wasm_opt_bin = try native.findWasmOpt(a, io, opts.wasm_opt);
        try native.runChecked(a, io, &.{
            wasm_opt_bin,
            "-O3",
            "--converge",
            "--remove-unused-module-elements",
            "--dae",
            "--vacuum",
            "--enable-memory64",
            "--enable-bulk-memory",
            "--enable-bulk-memory-opt",
            "--enable-multivalue",
            "--enable-mutable-globals",
            "--enable-nontrapping-float-to-int",
            "--enable-reference-types",
            "--enable-sign-ext",
            pre_path,
            "-o",
            post_path,
        });
        const dce_bytes = try std.Io.Dir.cwd().readFileAlloc(io, post_path, a, .unlimited);
        const dce_info = try wasm.inspectWasm(dce_bytes);

        // 3. Compile DCE'd Wasm + embedded RKSNAP01 blob against rekernel-snapshot-host.c.
        const snap_host = try std.fmt.allocPrint(a, "{s}/runtime/rekernel-snapshot-host.c", .{opts.repo_root});
        const built = try native.buildNative(gpa, io, .{
            .wasm_path = post_path,
            .output_path = output_abs,
            .repo_root = opts.repo_root,
            .host_src = snap_host,
            .snapshot_blob = encoded.blob,
            .memory_mib = spec.memory_mib,
            .binary_name = std.fs.path.basename(output_abs),
            .opt = opts.opt,
            .shards = opts.shards,
            .lto = opts.lto,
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
            .rootfs_entries = built_layers.overlay.count(),
            .snapshot_used = true,
            .snapshot_stats = .{
                .orig_funcs = orig_info.functions,
                .dce_funcs = dce_info.functions,
                .orig_wasm_bytes = orig_info.bytes,
                .dce_wasm_bytes = dce_info.bytes,
                .non_zero_pages = encoded.non_zero_pages,
                .raw_mem_bytes = encoded.raw_bytes,
                .blob_bytes = encoded.compressed_bytes,
                .num_spans = encoded.num_spans,
            },
            .cache_hits = built_layers.cache_hits,
            .cache_misses = built_layers.cache_misses,
            .runs_executed = built_layers.runs_executed,
            .layer_elapsed_ms = built_layers.elapsed_ms,
            .elapsed_ms = monotonicMs(io) - t0,
        };
    }

    // Standard sealed build (embedded initrd + cmdline, compiled against runtime/rekernel_host.zig).
    const host_src = try std.fmt.allocPrint(a, "{s}/runtime/rekernel_host.zig", .{opts.repo_root});
    const built = try native.buildNative(gpa, io, .{
        .wasm_path = kernel_wasm,
        .output_path = output_abs,
        .repo_root = opts.repo_root,
        .host_src = host_src,
        .initrd_bytes = initrd_bytes,
        .cmdline = cmdline,
        .ports = ports_str,
        .memory_mib = spec.memory_mib,
        .opt = opts.opt,
        .shards = opts.shards,
        .lto = opts.lto,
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
        .rootfs_entries = built_layers.overlay.count(),
        .snapshot_used = false,
        .cache_hits = built_layers.cache_hits,
        .cache_misses = built_layers.cache_misses,
        .runs_executed = built_layers.runs_executed,
        .layer_elapsed_ms = built_layers.elapsed_ms,
        .elapsed_ms = monotonicMs(io) - t0,
    };
}
