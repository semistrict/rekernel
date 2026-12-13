// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Native Linux 7.3 builder executor: caches a compiled rekernel-builder native
// binary per kernel SHA-256 and runs RUN layers and post-boot snapshot captures
// directly on macOS and Linux with zero Node.js and zero Docker/VM daemon.

const std = @import("std");
const c = std.c;
const cache_mod = @import("cache.zig");
const cpio = @import("cpio.zig");
const dockerfile = @import("dockerfile.zig");
const native = @import("native.zig");
const wasm = @import("wasm.zig");

const RUN_INIT_PATH = ".rekernel-run-init";
const RUN_CMD_PATH = ".rekernel-run-cmd";
const STATUS_MAGIC = "REKERNEL_RUN_V1";

pub const BUILDER_IGNORED_PATHS = [_][]const u8{
    "dev",
    "proc",
    "sys",
    RUN_INIT_PATH,
    RUN_CMD_PATH,
};

pub const RunResult = struct {
    delta: cpio.LayerDelta,
    output: []u8,
};

pub const BuilderRunner = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    kernel_wasm: []const u8,
    kernel_hash: [64]u8,
    cache_dir: []const u8,
    memory_mib: u32,
    wasm2c_override: ?[]const u8 = null,
    cc_override: ?[]const u8 = null,
    builder_bin: ?[]u8 = null,

    pub fn deinit(self: *BuilderRunner) void {
        if (self.builder_bin) |b| self.gpa.free(b);
    }

    pub fn ensureBuilderBinary(self: *BuilderRunner) ![]const u8 {
        if (self.builder_bin) |b| return b;

        const host_src = try std.fmt.allocPrint(self.gpa, "{s}/runtime/rekernel-builder-host.c", .{self.repo_root});
        defer self.gpa.free(host_src);
        const host_bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, host_src, self.gpa, .unlimited);
        defer self.gpa.free(host_bytes);
        const host_hash = cache_mod.sha256Hex(host_bytes);
        const builder_key = cache_mod.sha256Tuple(&.{ "rekernel-builder-v1", &self.kernel_hash, &host_hash });

        const bin_path = try std.fmt.allocPrint(self.gpa, "{s}/builders/{s}/rekernel-builder", .{
            self.cache_dir,
            builder_key[0..24],
        });
        errdefer self.gpa.free(bin_path);

        if (!native.fileExists(self.io, bin_path)) {
            const built = try native.buildNative(self.gpa, self.io, .{
                .wasm_path = self.kernel_wasm,
                .output_path = bin_path,
                .repo_root = self.repo_root,
                .host_src = host_src,
                .opt = "O1",
                .harden = false,
                .wasm2c_override = self.wasm2c_override,
                .cc_override = self.cc_override,
            });
            self.gpa.free(built.output_path);
            if (built.header_path) |h| self.gpa.free(h);
        }

        self.builder_bin = bin_path;
        return bin_path;
    }

    pub fn executeRun(
        self: *BuilderRunner,
        arena: std.mem.Allocator,
        overlay: *const cpio.RootfsOverlay,
        command: []const u8,
        env: []const dockerfile.EnvPair,
        workdir: []const u8,
    ) !RunResult {
        const builder_bin = try self.ensureBuilderBinary();

        var builder_overlay = try overlay.clone(arena);
        const cmd_script = try buildRunCmdScript(arena, command);
        const init_script = try buildBuilderInitScript(arena, env, workdir);
        try builder_overlay.addFile(RUN_CMD_PATH, cmd_script, 0o755);
        try builder_overlay.addFile(RUN_INIT_PATH, init_script, 0o755);

        const initrd_bytes = try builder_overlay.toCpio(arena);

        var rand_buf: [6]u8 = undefined;
        self.io.random(&rand_buf);
        const hex = std.fmt.bytesToHex(rand_buf, .lower);
        const tmp = try std.fmt.allocPrint(arena, "/tmp/rekernel-run-{d}-{s}", .{ c.getpid(), hex });
        try std.Io.Dir.cwd().createDirPath(self.io, tmp);
        defer std.Io.Dir.cwd().deleteTree(self.io, tmp) catch {};

        const initrd_path = try std.fmt.allocPrint(arena, "{s}/initrd.cpio", .{tmp});
        const status_path = try std.fmt.allocPrint(arena, "{s}/status.raw", .{tmp});
        const export_path = try std.fmt.allocPrint(arena, "{s}/export.raw", .{tmp});

        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = initrd_path, .data = initrd_bytes });
        {
            var sf = try std.Io.Dir.cwd().createFile(self.io, status_path, .{ .truncate = true });
            defer sf.close(self.io);
            try sf.setLength(self.io, 4096);
        }
        {
            var ef = try std.Io.Dir.cwd().createFile(self.io, export_path, .{ .truncate = true });
            defer ef.close(self.io);
            // 256 MiB sparse virtual export disk (uses 0 blocks until written)
            try ef.setLength(self.io, 256 * 1024 * 1024);
        }

        const mem_str = try std.fmt.allocPrint(arena, "{d}", .{self.memory_mib});
        const res = try std.process.run(arena, self.io, .{
            .argv = &.{
                builder_bin,
                "--mem",
                mem_str,
                "--initrd",
                initrd_path,
                "--cmdline",
                "console=hvc0 quiet rdinit=/" ++ RUN_INIT_PATH,
                "--disk",
                status_path,
                "--disk",
                export_path,
            },
        });

        const status_raw = try std.Io.Dir.cwd().readFileAlloc(self.io, status_path, arena, .unlimited);
        const parsed = parseStatusDisk(status_raw) orelse {
            _ = std.Io.File.stderr().writeStreamingAll(self.io, res.stdout) catch {};
            _ = std.Io.File.stderr().writeStreamingAll(self.io, res.stderr) catch {};
            return error.BuilderMissingStatus;
        };
        if (parsed.exit_code != 0) {
            const msg = try std.fmt.allocPrint(arena, "rekernel: RUN failed (exit {d}): {s}\n{s}{s}\n", .{
                parsed.exit_code,
                command,
                res.stdout,
                res.stderr,
            });
            _ = std.Io.File.stderr().writeStreamingAll(self.io, msg) catch {};
            return error.RunCommandFailed;
        }
        if (parsed.export_code != 0 or parsed.export_bytes == 0) {
            return error.BuilderExportFailed;
        }

        // Read only the written prefix of the sparse export disk.
        var ef = try std.Io.Dir.cwd().openFile(self.io, export_path, .{});
        defer ef.close(self.io);
        const export_buf = try arena.alloc(u8, parsed.export_bytes);
        _ = try ef.readPositionalAll(self.io, export_buf, 0);

        var after = cpio.RootfsOverlay.init(arena);
        try after.loadBase(export_buf);
        if (after.count() == 0) return error.BuilderEmptyExport;

        const delta = try cpio.diffRootfs(arena, overlay, &after, &BUILDER_IGNORED_PATHS);
        return .{ .delta = delta, .output = res.stdout };
    }

    pub fn captureSnapshot(
        self: *BuilderRunner,
        arena: std.mem.Allocator,
        initrd_bytes: []const u8,
        cmdline: []const u8,
        placeholder_disks: u32,
        enable_vsock: bool,
    ) !wasm.RawSnapshot {
        const builder_bin = try self.ensureBuilderBinary();

        var rand_buf: [6]u8 = undefined;
        self.io.random(&rand_buf);
        const hex = std.fmt.bytesToHex(rand_buf, .lower);
        const tmp = try std.fmt.allocPrint(arena, "/tmp/rekernel-snap-{d}-{s}", .{ c.getpid(), hex });
        try std.Io.Dir.cwd().createDirPath(self.io, tmp);
        defer std.Io.Dir.cwd().deleteTree(self.io, tmp) catch {};

        const initrd_path = try std.fmt.allocPrint(arena, "{s}/initrd.cpio", .{tmp});
        const snap_path = try std.fmt.allocPrint(arena, "{s}/snap.raw", .{tmp});
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = initrd_path, .data = initrd_bytes });

        const mem_str = try std.fmt.allocPrint(arena, "{d}", .{self.memory_mib});
        const pd_str = try std.fmt.allocPrint(arena, "{d}", .{placeholder_disks});

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{
            builder_bin,
            "--mem",
            mem_str,
            "--initrd",
            initrd_path,
            "--cmdline",
            cmdline,
            "--snapshot-out",
            snap_path,
            "--placeholder-disks",
            pd_str,
        });
        if (enable_vsock) try argv.append(arena, "--enable-vsock");

        const res = try std.process.run(arena, self.io, .{ .argv = argv.items });
        switch (res.term) {
            .exited => |code| if (code != 0) {
                _ = std.Io.File.stderr().writeStreamingAll(self.io, res.stderr) catch {};
                return error.SnapshotCaptureFailed;
            },
            else => return error.SnapshotCaptureFailed,
        }

        const raw_bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, snap_path, arena, .unlimited);
        return wasm.parseRawSnapshot(arena, raw_bytes);
    }
};

fn appendShSingleQuoted(arena: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(arena, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(arena, "'\\''");
        } else {
            try out.append(arena, ch);
        }
    }
    try out.append(arena, '\'');
}

fn buildRunCmdScript(arena: std.mem.Allocator, command: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '[') {
        if (std.json.parseFromSlice([]const []const u8, arena, trimmed, .{})) |parsed| {
            if (parsed.value.len > 0) {
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(arena, "#!/bin/sh\nexec");
                for (parsed.value) |arg| {
                    try out.append(arena, ' ');
                    try appendShSingleQuoted(arena, &out, arg);
                }
                try out.append(arena, '\n');
                return try out.toOwnedSlice(arena);
            }
        } else |_| {}
    }
    return std.fmt.allocPrint(arena, "#!/bin/sh\n{s}\n", .{command});
}

fn buildBuilderInitScript(arena: std.mem.Allocator, env: []const dockerfile.EnvPair, workdir: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena,
        \\#!/bin/sh
        \\export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        \\mkdir -p /proc /sys /dev
        \\mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
        \\mount -t proc proc /proc 2>/dev/null || true
        \\mount -t sysfs sysfs /sys 2>/dev/null || true
        \\
    );
    for (env) |kv| {
        try out.appendSlice(arena, "export ");
        try out.appendSlice(arena, kv.key);
        try out.append(arena, '=');
        try appendShSingleQuoted(arena, &out, kv.value);
        try out.append(arena, '\n');
    }
    if (workdir.len > 0 and !std.mem.eql(u8, workdir, "/")) {
        try out.appendSlice(arena, "mkdir -p ");
        try appendShSingleQuoted(arena, &out, workdir);
        try out.appendSlice(arena, "\ncd ");
        try appendShSingleQuoted(arena, &out, workdir);
        try out.append(arena, '\n');
    } else {
        try out.appendSlice(arena, "cd /\n");
    }

    try out.appendSlice(arena,
        \\/bin/sh /
    ++ RUN_CMD_PATH ++
        \\
        \\rc=$?
        \\if [ "$rc" -ne 0 ]; then
        \\  printf '
    ++ STATUS_MAGIC ++
        \\\nEXIT=%s\nEXPORT=0\nBYTES=0\n' "$rc" > /dev/wda
        \\  sync
        \\  exec poweroff -f
        \\fi
        \\cd /
        \\if [ ! -b /dev/wdb ]; then
        \\  mkdir -p /dev
        \\  mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
        \\fi
        \\find . -xdev \( -path ./proc -o -path ./sys -o -path ./dev -o -path ./
    ++ RUN_INIT_PATH ++
        \\ -o -path ./
    ++ RUN_CMD_PATH ++
        \\ \) -prune -o -print > /dev/.rekernel-files
        \\find_rc=$?
        \\bytes=0
        \\if [ "$find_rc" -eq 0 ]; then
        \\  cpio -o -H newc < /dev/.rekernel-files > /dev/.rekernel-export.cpio 2>/dev/null
        \\  export_rc=$?
        \\  if [ "$export_rc" -eq 0 ]; then
        \\    bytes=$(wc -c < /dev/.rekernel-export.cpio)
        \\    dd if=/dev/.rekernel-export.cpio of=/dev/wdb bs=65536 2>/dev/null
        \\    export_rc=$?
        \\  fi
        \\else
        \\  export_rc=$find_rc
        \\fi
        \\printf '
    ++ STATUS_MAGIC ++
        \\\nEXIT=0\nEXPORT=%s\nBYTES=%s\n' "$export_rc" "$bytes" > /dev/wda
        \\sync
        \\exec poweroff -f
        \\
    );
    return try out.toOwnedSlice(arena);
}

const StatusInfo = struct {
    exit_code: i32,
    export_code: i32,
    export_bytes: usize,
};

fn parseStatusDisk(raw: []const u8) ?StatusInfo {
    const nul = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
    const text = std.mem.trim(u8, raw[0..nul], " \t\r\n");
    var it = std.mem.splitScalar(u8, text, '\n');
    const first = std.mem.trim(u8, it.next() orelse return null, "\r");
    if (!std.mem.eql(u8, first, STATUS_MAGIC)) return null;

    var exit_code: ?i32 = null;
    var export_code: ?i32 = null;
    var export_bytes: usize = 0;
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "EXIT=")) {
            exit_code = std.fmt.parseInt(i32, line[5..], 10) catch return null;
        } else if (std.mem.startsWith(u8, line, "EXPORT=")) {
            export_code = std.fmt.parseInt(i32, line[7..], 10) catch return null;
        } else if (std.mem.startsWith(u8, line, "BYTES=")) {
            export_bytes = std.fmt.parseInt(usize, line[6..], 10) catch 0;
        }
    }
    if (exit_code == null or export_code == null) return null;
    return .{
        .exit_code = exit_code.?,
        .export_code = export_code.?,
        .export_bytes = export_bytes,
    };
}
