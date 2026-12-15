// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Content-addressed native object cache for `buildNative` C compile jobs
// (wasm2c kernel shards + wasm2c runtime). Re-sealing an unchanged kernel with
// a different JIT cache, initrd, or cmdline then skips the multi-second shard
// compiles entirely.
//
// Key = BLAKE3(context, normalized argv, cwd, source bytes, quoted-include
// headers next to the source). `context` covers the compiler identity
// (`cc --version`), the host target, and every file under the include
// directories rekernel controls (wasm2c runtime, simde, unkernel headers), so
// any header change invalidates all objects. Temp-directory paths are
// normalized out of argv; `-fprofile-use=PATH` is replaced by the profile's
// content hash so PGO-optimized objects are reused only for the same profile.
//
// Objects live flat in `<dir>/<hex>.o`, are published atomically via rename,
// get their mtime bumped on every hit, and are pruned least-recently-used
// first once the directory exceeds its byte budget.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

const Blake3 = std.crypto.hash.Blake3;
pub const Key = [32]u8;

pub const default_max_bytes: u64 = 8 * 1024 * 1024 * 1024;

/// Version of the key derivation; bump to invalidate every cached object.
const key_version = "rekernel-objcache-v1";
const tmp_placeholder = "@TMP@";

pub const ObjCache = struct {
    dir: []const u8,
    context: Key,
    hits: std.atomic.Value(usize) = .init(0),
    misses: std.atomic.Value(usize) = .init(0),

    /// Prepares `dir` and computes the context digest shared by every key.
    pub fn init(
        a: std.mem.Allocator,
        io: std.Io,
        dir: []const u8,
        cc: []const u8,
        include_dirs: []const []const u8,
    ) !ObjCache {
        try std.Io.Dir.cwd().createDirPath(io, dir);
        var h = Blake3.init(.{});
        hashField(&h, key_version);
        hashField(&h, @tagName(builtin.cpu.arch));
        hashField(&h, @tagName(builtin.os.tag));
        hashField(&h, cc);
        const ver = std.process.run(a, io, .{ .argv = &.{ cc, "--version" } }) catch return error.CompilerVersionUnavailable;
        hashField(&h, ver.stdout);
        hashField(&h, ver.stderr);
        for (include_dirs) |inc| try hashTree(a, io, &h, inc);
        var context: Key = undefined;
        h.final(&context);
        return .{ .dir = dir, .context = context };
    }

    /// Derives the cache key for one compile `argv` run from `cwd`. The source
    /// is the argument after `-c`, the output (after `-o`) is excluded, and
    /// every occurrence of `tmp_dir` is normalized.
    pub fn key(
        self: *const ObjCache,
        a: std.mem.Allocator,
        io: std.Io,
        argv: []const []const u8,
        cwd: ?[]const u8,
        tmp_dir: []const u8,
    ) !Key {
        var h = Blake3.init(.{});
        hashField(&h, &self.context);
        hashField(&h, if (cwd) |d| try normalizeTmp(a, d, tmp_dir) else "");
        var src: ?[]const u8 = null;
        var i: usize = 0;
        while (i < argv.len) : (i += 1) {
            const arg = argv[i];
            if (std.mem.eql(u8, arg, "-o")) {
                i += 1;
                continue;
            }
            if (std.mem.eql(u8, arg, "-c") and i + 1 < argv.len) src = argv[i + 1];
            if (std.mem.startsWith(u8, arg, "-fprofile-use=")) {
                const prof = try std.Io.Dir.cwd().readFileAlloc(io, arg["-fprofile-use=".len..], a, .unlimited);
                var ph: Key = undefined;
                Blake3.hash(prof, &ph, .{});
                hashField(&h, "-fprofile-use=");
                hashField(&h, &ph);
                continue;
            }
            hashField(&h, try normalizeTmp(a, arg, tmp_dir));
        }
        const src_rel = src orelse return error.NoCompileSource;
        const src_path = try resolveIn(a, cwd, src_rel);
        const src_bytes = try std.Io.Dir.cwd().readFileAlloc(io, src_path, a, .unlimited);
        hashField(&h, src_bytes);

        // Local headers the generated source pulls in by `#include "x.h"` (e.g.
        // wasm2c's `uk.h` / `uk-impl.h`) live next to it and are not part of
        // `context`, so hash them here.
        const src_dir = std.fs.path.dirname(src_path) orelse ".";
        var incs = QuotedIncludes{ .src = src_bytes };
        while (incs.next()) |name| {
            const p = try std.fs.path.join(a, &.{ src_dir, name });
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, p, a, .unlimited) catch continue;
            hashField(&h, name);
            hashField(&h, bytes);
        }
        var out: Key = undefined;
        h.final(&out);
        return out;
    }

    fn objPath(self: *const ObjCache, a: std.mem.Allocator, k: Key) ![]u8 {
        const hex = std.fmt.bytesToHex(k, .lower);
        return std.fmt.allocPrint(a, "{s}/{s}.o", .{ self.dir, hex });
    }

    /// Copies a cached object for `k` to `out_path`; returns false on a miss.
    pub fn fetch(self: *ObjCache, a: std.mem.Allocator, io: std.Io, k: Key, out_path: []const u8) !bool {
        const p = try self.objPath(a, k);
        const cwd = std.Io.Dir.cwd();
        cwd.copyFile(p, cwd, out_path, io, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                _ = self.misses.fetchAdd(1, .monotonic);
                return false;
            },
            else => return err,
        };
        // Bump mtime so pruning evicts least-recently-used objects first.
        cwd.setTimestamps(io, p, .{ .modify_timestamp = .now }) catch {};
        _ = self.hits.fetchAdd(1, .monotonic);
        return true;
    }

    /// Atomically publishes `obj_path` as the object for `k`.
    pub fn store(self: *const ObjCache, a: std.mem.Allocator, io: std.Io, k: Key, obj_path: []const u8) !void {
        const final = try self.objPath(a, k);
        const tmp = try std.fmt.allocPrint(a, "{s}.tmp.{d}.{x}", .{ final, c.getpid(), @intFromPtr(obj_path.ptr) });
        const cwd = std.Io.Dir.cwd();
        try cwd.copyFile(obj_path, cwd, tmp, io, .{});
        cwd.rename(tmp, cwd, final, io) catch |err| {
            cwd.deleteFile(io, tmp) catch {};
            return err;
        };
    }

    /// Deletes least-recently-used objects until the cache fits in `max_bytes`.
    pub fn prune(self: *const ObjCache, a: std.mem.Allocator, io: std.Io, max_bytes: u64) !void {
        const Ent = struct { name: []const u8, size: u64, mtime: i96 };
        var ents: std.ArrayList(Ent) = .empty;
        var total: u64 = 0;
        var dir = try std.Io.Dir.cwd().openDir(io, self.dir, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |ent| {
            if (ent.kind != .file or !std.mem.endsWith(u8, ent.name, ".o")) continue;
            const st = dir.statFile(io, ent.name, .{}) catch continue;
            try ents.append(a, .{ .name = try a.dupe(u8, ent.name), .size = st.size, .mtime = st.mtime.nanoseconds });
            total += st.size;
        }
        if (total <= max_bytes) return;
        std.mem.sort(Ent, ents.items, {}, struct {
            fn lt(_: void, x: Ent, y: Ent) bool {
                return x.mtime < y.mtime;
            }
        }.lt);
        for (ents.items) |e| {
            if (total <= max_bytes) break;
            dir.deleteFile(io, e.name) catch continue;
            total -= e.size;
        }
    }
};

/// Length-prefixed so adjacent fields can never alias.
fn hashField(h: *Blake3, bytes: []const u8) void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, bytes.len, .little);
    h.update(&len);
    h.update(bytes);
}

/// Hashes every regular file under `root` (relative path + contents) in
/// sorted order. A missing directory hashes as empty.
fn hashTree(a: std.mem.Allocator, io: std.Io, h: *Blake3, root: []const u8) !void {
    hashField(h, root);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |ent| {
        if (ent.kind != .file) continue;
        try paths.append(a, try a.dupe(u8, ent.path));
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    for (paths.items) |p| {
        hashField(h, p);
        hashField(h, try dir.readFileAlloc(io, p, a, .unlimited));
    }
}

fn normalizeTmp(a: std.mem.Allocator, s: []const u8, tmp_dir: []const u8) ![]const u8 {
    if (tmp_dir.len == 0 or std.mem.indexOf(u8, s, tmp_dir) == null) return s;
    return std.mem.replaceOwned(u8, a, s, tmp_dir, tmp_placeholder);
}

fn resolveIn(a: std.mem.Allocator, cwd: ?[]const u8, p: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(p)) return p;
    const base = cwd orelse return p;
    return std.fs.path.join(a, &.{ base, p });
}

/// Iterates `#include "name"` directives at the start of a line.
const QuotedIncludes = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(self: *QuotedIncludes) ?[]const u8 {
        while (self.pos < self.src.len) {
            const end = std.mem.indexOfScalarPos(u8, self.src, self.pos, '\n') orelse self.src.len;
            const line = std.mem.trim(u8, self.src[self.pos..end], " \t\r");
            self.pos = end + 1;
            const prefix = "#include \"";
            if (!std.mem.startsWith(u8, line, prefix)) continue;
            const rest = line[prefix.len..];
            const close = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
            return rest[0..close];
        }
        return null;
    }
};

test "QuotedIncludes finds only quoted includes" {
    var it = QuotedIncludes{ .src = "#include <stdio.h>\n  #include \"uk.h\"\nint x;\n#include \"uk-impl.h\"" };
    try std.testing.expectEqualStrings("uk.h", it.next().?);
    try std.testing.expectEqualStrings("uk-impl.h", it.next().?);
    try std.testing.expect(it.next() == null);
}

test "key ignores tmp dir and output path but tracks source, flags, and local headers" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const t1 = try std.fs.path.join(a, &.{ root, "t1" });
    const t2 = try std.fs.path.join(a, &.{ root, "t2" });
    for ([_][]const u8{ t1, t2 }) |t| {
        try std.Io.Dir.cwd().createDirPath(io, t);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ t, "s.c" }), .data = "#include \"s.h\"\nint f(void){return X;}\n" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ t, "s.h" }), .data = "#define X 1\n" });
    }

    const cache: ObjCache = .{ .dir = root, .context = @splat(7) };
    const argv = struct {
        fn of(al: std.mem.Allocator, t: []const u8, out: []const u8, opt: []const u8) ![]const []const u8 {
            return al.dupe([]const u8, &.{ "cc", opt, try std.fmt.allocPrint(al, "-I{s}", .{t}), "-c", "s.c", "-o", out });
        }
    }.of;

    const k1 = try cache.key(a, io, try argv(a, t1, "/x/a.o", "-O3"), t1, t1);
    const k2 = try cache.key(a, io, try argv(a, t2, "/y/b.o", "-O3"), t2, t2);
    try std.testing.expectEqual(k1, k2);

    const k_opt = try cache.key(a, io, try argv(a, t1, "/x/a.o", "-O1"), t1, t1);
    try std.testing.expect(!std.mem.eql(u8, &k1, &k_opt));

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ t2, "s.h" }), .data = "#define X 2\n" });
    const k_hdr = try cache.key(a, io, try argv(a, t2, "/y/b.o", "-O3"), t2, t2);
    try std.testing.expect(!std.mem.eql(u8, &k1, &k_hdr));
}

test "fetch, store, and prune round-trip" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const cache_dir = try std.fs.path.join(a, &.{ root, "cache" });
    try std.Io.Dir.cwd().createDirPath(io, cache_dir);
    var cache: ObjCache = .{ .dir = cache_dir, .context = @splat(0) };

    const obj = try std.fs.path.join(a, &.{ root, "x.o" });
    const out = try std.fs.path.join(a, &.{ root, "y.o" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = obj, .data = "object-bytes" });

    const k: Key = @splat(1);
    try std.testing.expect(!try cache.fetch(a, io, k, out));
    try cache.store(a, io, k, obj);
    try std.testing.expect(try cache.fetch(a, io, k, out));
    const got = try std.Io.Dir.cwd().readFileAlloc(io, out, a, .unlimited);
    try std.testing.expectEqualStrings("object-bytes", got);
    try std.testing.expectEqual(@as(usize, 1), cache.hits.load(.monotonic));

    try cache.prune(a, io, 0);
    try std.testing.expect(!try cache.fetch(a, io, k, out));
}
