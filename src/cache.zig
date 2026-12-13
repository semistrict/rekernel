// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Content-addressed layer cache (.rekernel/cache/) keyed by
// sha256(parent_layer_hash + instruction + input_file_hashes).

const std = @import("std");
const c = std.c;
const cpio = @import("cpio.zig");
const dockerfile = @import("dockerfile.zig");

const CACHE_VERSION: u32 = 1;

pub fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn sha256Tuple(parts: []const []const u8) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var len_buf: [32]u8 = undefined;
    for (parts) |part| {
        const len_s = std.fmt.bufPrint(&len_buf, "{d}:", .{part.len}) catch unreachable;
        h.update(len_s);
        h.update(part);
        h.update("\x00");
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn computeBaseLayerKey(base_initrd_hash: []const u8, from_spec: []const u8) [64]u8 {
    return sha256Tuple(&.{ "rekernel-base-v1", base_initrd_hash, from_spec });
}

pub fn computeLayerKey(parent_hash: []const u8, instruction: []const u8, input_hashes: []const u8) [64]u8 {
    return sha256Tuple(&.{ "rekernel-layer-v1", parent_hash, instruction, input_hashes });
}

pub fn hashCanonicalEnv(gpa: std.mem.Allocator, env: []const dockerfile.EnvPair) ![64]u8 {
    const sorted = try gpa.dupe(dockerfile.EnvPair, env);
    defer gpa.free(sorted);
    std.mem.sort(dockerfile.EnvPair, sorted, {}, struct {
        fn lt(_: void, a: dockerfile.EnvPair, b: dockerfile.EnvPair) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);

    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (sorted) |kv| {
        h.update(kv.key);
        h.update("=");
        h.update(kv.value);
        h.update("\x00");
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn hashHostEntry(
    gpa: std.mem.Allocator,
    io: std.Io,
    h: *std.crypto.hash.sha2.Sha256,
    host_path: []const u8,
    rel_label: []const u8,
) !void {
    const host_z = try gpa.dupeSentinel(u8, host_path, 0);
    defer gpa.free(host_z);
    const st = std.Io.Dir.cwd().statFile(io, host_path, .{ .follow_symlinks = false }) catch return error.CopySourceNotFound;
    const ftype: u32 = switch (st.kind) {
        .directory => 0o040000,
        .sym_link => 0o120000,
        .file => 0o100000,
        else => 0,
    };
    const mode: u32 = ftype | (@as(u32, @intCast(st.permissions.toMode())) & 0o7777);

    if (ftype == 0o040000) {
        h.update("D:");
        h.update(rel_label);
        h.update("\x00");
        var dir = try std.Io.Dir.cwd().openDir(io, host_path, .{ .iterate = true });
        defer dir.close(io);
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            try names.append(gpa, try gpa.dupe(u8, entry.name));
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        for (names.items) |name| {
            const child_host = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ host_path, name });
            defer gpa.free(child_host);
            const child_rel = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel_label, name });
            defer gpa.free(child_rel);
            try hashHostEntry(gpa, io, h, child_host, child_rel);
        }
    } else if (ftype == 0o120000) {
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = c.readlink(host_z.ptr, &link_buf, link_buf.len);
        if (n < 0) return error.ReadLinkFailed;
        h.update("L:");
        h.update(rel_label);
        h.update("->");
        h.update(link_buf[0..@intCast(n)]);
        h.update("\x00");
    } else if (ftype == 0o100000) {
        const perms: u32 = if ((mode & 0o777) != 0) (mode & 0o777) else 0o644;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, host_path, gpa, .unlimited);
        defer gpa.free(bytes);
        const content_hex = sha256Hex(bytes);
        var hdr_buf: [64]u8 = undefined;
        const meta = std.fmt.bufPrint(&hdr_buf, ":{o}:{d}:", .{ perms, bytes.len }) catch unreachable;
        h.update("F:");
        h.update(rel_label);
        h.update(meta);
        h.update(&content_hex);
        h.update("\x00");
    }
}

pub fn hashCopyInputs(gpa: std.mem.Allocator, io: std.Io, context_dir: []const u8, sources: []const []const u8) ![64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (sources) |src_rel| {
        const src_abs = try std.fs.path.resolve(gpa, &.{ context_dir, src_rel });
        defer gpa.free(src_abs);
        try hashHostEntry(gpa, io, &h, src_abs, src_rel);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

const CachedMeta = struct {
    version: u32,
    key: []const u8,
    parentKey: []const u8,
    kind: []const u8,
    instruction: []const u8,
    deletes: []const []const u8,
    upsertsCount: usize,
    cpioSha256: []const u8,
};

pub const LayerCache = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    layers_dir: []u8,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, cache_dir: []const u8) !LayerCache {
        return .{
            .gpa = gpa,
            .io = io,
            .layers_dir = try std.fmt.allocPrint(gpa, "{s}/layers", .{cache_dir}),
        };
    }

    pub fn deinit(self: *LayerCache) void {
        self.gpa.free(self.layers_dir);
    }

    pub fn layerDir(self: *const LayerCache, gpa: std.mem.Allocator, key: []const u8) ![]u8 {
        return std.fmt.allocPrint(gpa, "{s}/{s}", .{ self.layers_dir, key });
    }

    pub fn get(self: *const LayerCache, arena: std.mem.Allocator, key: []const u8) ?cpio.LayerDelta {
        const dir = self.layerDir(arena, key) catch return null;
        const meta_path = std.fmt.allocPrint(arena, "{s}/meta.json", .{dir}) catch return null;
        const cpio_path = std.fmt.allocPrint(arena, "{s}/layer.cpio", .{dir}) catch return null;

        const meta_bytes = std.Io.Dir.cwd().readFileAlloc(self.io, meta_path, arena, .unlimited) catch return null;
        const parsed = std.json.parseFromSlice(CachedMeta, arena, meta_bytes, .{ .ignore_unknown_fields = true }) catch return null;
        const meta = parsed.value;
        if (meta.version != CACHE_VERSION) return null;
        if (!std.mem.eql(u8, meta.key, key)) return null;

        const cpio_bytes = std.Io.Dir.cwd().readFileAlloc(self.io, cpio_path, arena, .unlimited) catch return null;
        const actual_hex = sha256Hex(cpio_bytes);
        if (!std.mem.eql(u8, &actual_hex, meta.cpioSha256)) return null;

        const upserts = cpio.readCpio(arena, cpio_bytes) catch return null;
        const dels = arena.dupe([]const u8, meta.deletes) catch return null;
        return .{ .upserts = upserts, .deletes = dels };
    }

    pub fn put(
        self: *const LayerCache,
        key: []const u8,
        parent_key: []const u8,
        kind: []const u8,
        instruction: []const u8,
        delta: cpio.LayerDelta,
    ) !void {
        try std.Io.Dir.cwd().createDirPath(self.io, self.layers_dir);
        const target_dir = try self.layerDir(self.gpa, key);
        defer self.gpa.free(target_dir);

        const pid = c.getpid();
        var rand_buf: [4]u8 = undefined;
        self.io.random(&rand_buf);
        const rand_hex = std.fmt.bytesToHex(rand_buf, .lower);
        const tmp_dir = try std.fmt.allocPrint(self.gpa, "{s}/.tmp-{s}-{d}-{s}", .{
            self.layers_dir,
            key[0..@min(key.len, 16)],
            pid,
            rand_hex,
        });
        defer self.gpa.free(tmp_dir);
        try std.Io.Dir.cwd().createDirPath(self.io, tmp_dir);

        const cpio_bytes = try cpio.writeCpio(self.gpa, delta.upserts);
        defer self.gpa.free(cpio_bytes);
        const cpio_hex = sha256Hex(cpio_bytes);

        const meta: CachedMeta = .{
            .version = CACHE_VERSION,
            .key = key,
            .parentKey = parent_key,
            .kind = kind,
            .instruction = instruction,
            .deletes = delta.deletes,
            .upsertsCount = delta.upserts.len,
            .cpioSha256 = &cpio_hex,
        };
        const meta_json = try std.json.Stringify.valueAlloc(self.gpa, meta, .{ .whitespace = .indent_2 });
        defer self.gpa.free(meta_json);

        const tmp_cpio = try std.fmt.allocPrint(self.gpa, "{s}/layer.cpio", .{tmp_dir});
        defer self.gpa.free(tmp_cpio);
        const tmp_meta = try std.fmt.allocPrint(self.gpa, "{s}/meta.json", .{tmp_dir});
        defer self.gpa.free(tmp_meta);

        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = tmp_cpio, .data = cpio_bytes });
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = tmp_meta, .data = meta_json });

        std.Io.Dir.cwd().deleteTree(self.io, target_dir) catch {};
        std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_dir, std.Io.Dir.cwd(), target_dir, self.io) catch |err| {
            std.Io.Dir.cwd().deleteTree(self.io, tmp_dir) catch {};
            return err;
        };
    }
};

test "LayerCache stores, verifies checksum, and detects corruption" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;

    const tmp_cache = "/tmp/rekernel-test-cache-zig";
    defer std.Io.Dir.cwd().deleteTree(io, tmp_cache) catch {};

    var cache = try LayerCache.init(a, io, tmp_cache);
    const key = computeLayerKey("parent-1", "RUN echo hi", "inputs-1");
    try std.testing.expect(cache.get(a, &key) == null);

    var upserts = [_]cpio.CpioEntry{.{
        .path = "etc/hello.txt",
        .mode = 0o100644,
        .data = "cached-zig!\n",
    }};
    var dels = [_][]const u8{"etc/old.txt"};
    try cache.put(&key, "parent-1", "run", "RUN echo hi", .{ .upserts = &upserts, .deletes = &dels });

    const loaded = cache.get(a, &key).?;
    try std.testing.expectEqual(@as(usize, 1), loaded.upserts.len);
    try std.testing.expectEqualStrings("cached-zig!\n", loaded.upserts[0].data);
    try std.testing.expectEqualStrings("etc/old.txt", loaded.deletes[0]);

    // Corrupt layer.cpio -> cache must reject via SHA-256 mismatch
    const dir = try cache.layerDir(a, &key);
    const cpio_p = try std.fmt.allocPrint(a, "{s}/layer.cpio", .{dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cpio_p, .data = "corrupted" });
    try std.testing.expect(cache.get(a, &key) == null);
}
