// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Content-addressed native object cache for `buildNative` C compile jobs
// (wasm2c kernel shards + wasm2c runtime). Re-sealing an unchanged kernel with
// a different initrd or cmdline then skips the multi-second shard
// compiles entirely.
//
// Key = BLAKE3(context, normalized argv, cwd, source bytes, local headers).
// `context` covers the compiler identity (`cc --version`), the resolved target
// (`cc -### <-m flags>`, so `-mcpu=native` keys by the actual CPU and SDK),
// the tools that generated the sources (wasm2c), and every file under the
// include directories rekernel controls (wasm2c runtime, simde, unkernel
// headers). Local headers are those of `-include` and every `#include "x"` reachable from the source
// through its own directory and `-I` directories outside those trees (wasm2c's
// `uk-impl.h` -> `uk.h`, which defines the instance layout). Temp-directory
// paths are normalized out of argv; `-fprofile-use=PATH` is replaced by the
// profile's content hash so PGO objects are reused only for the same profile.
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

pub const Profile = struct { path: []const u8, digest: Key };

pub const ContextInputs = struct {
    cc: []const u8,
    /// Target-selecting flags (`-m*`), resolved through `cc -###`.
    target_flags: []const []const u8 = &.{},
    /// Directory trees hashed whole into the context.
    include_dirs: []const []const u8 = &.{},
    /// Tools whose output the compiled sources are (e.g. wasm2c).
    tool_files: []const []const u8 = &.{},
    /// The `-fprofile-use` profile of this build, hashed once up front.
    profile: ?[]const u8 = null,
};

pub const ObjCache = struct {
    dir: []const u8,
    context: Key,
    /// Trees already in `context`; local-header scanning skips them.
    covered_dirs: []const []const u8 = &.{},
    profile: ?Profile = null,
    hits: std.atomic.Value(usize) = .init(0),
    misses: std.atomic.Value(usize) = .init(0),

    /// Prepares `dir` and computes the context digest shared by every key.
    pub fn init(a: std.mem.Allocator, io: std.Io, dir: []const u8, in: ContextInputs) !ObjCache {
        try std.Io.Dir.cwd().createDirPath(io, dir);
        var h = Blake3.init(.{});
        hashField(&h, key_version);
        hashField(&h, @tagName(builtin.cpu.arch));
        hashField(&h, @tagName(builtin.os.tag));
        hashField(&h, in.cc);
        const ver = std.process.run(a, io, .{ .argv = &.{ in.cc, "--version" } }) catch return error.CompilerVersionUnavailable;
        hashField(&h, ver.stdout);
        hashField(&h, ver.stderr);
        // The driver's cc1 invocation names the resolved CPU, target features,
        // and sysroot, so objects never cross CPUs or SDKs via a shared cache.
        var probe: std.ArrayList([]const u8) = .empty;
        try probe.append(a, in.cc);
        try probe.appendSlice(a, in.target_flags);
        try probe.appendSlice(a, &.{ "-###", "-x", "c", "-c", "/dev/null", "-o", "/dev/null" });
        const target = std.process.run(a, io, .{ .argv = probe.items }) catch return error.CompilerTargetUnavailable;
        hashField(&h, target.stdout);
        hashField(&h, target.stderr);
        for (in.tool_files) |tool| {
            hashField(&h, tool);
            hashField(&h, try std.Io.Dir.cwd().readFileAlloc(io, tool, a, .unlimited));
        }
        for (in.include_dirs) |inc| try hashTree(a, io, &h, inc);
        var context: Key = undefined;
        h.final(&context);
        var profile: ?Profile = null;
        if (in.profile) |pp| {
            profile = .{ .path = pp, .digest = try hashFile(a, io, pp) };
        }
        return .{ .dir = dir, .context = context, .covered_dirs = in.include_dirs, .profile = profile };
    }

    fn profileDigest(self: *const ObjCache, a: std.mem.Allocator, io: std.Io, path: []const u8) !Key {
        if (self.profile) |p| if (std.mem.eql(u8, p.path, path)) return p.digest;
        return hashFile(a, io, path);
    }

    fn isCovered(self: *const ObjCache, path: []const u8) bool {
        for (self.covered_dirs) |d| {
            if (std.mem.startsWith(u8, path, d) and (path.len == d.len or path[d.len] == '/')) return true;
        }
        return false;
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
        var inc_dirs: std.ArrayList([]const u8) = .empty;
        var forced: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < argv.len) : (i += 1) {
            const arg = argv[i];
            if (std.mem.eql(u8, arg, "-o")) {
                i += 1;
                continue;
            }
            if (std.mem.eql(u8, arg, "-c") and i + 1 < argv.len) src = argv[i + 1];
            if (std.mem.eql(u8, arg, "-include") and i + 1 < argv.len) try forced.append(a, try resolveIn(a, cwd, argv[i + 1]));
            if (std.mem.startsWith(u8, arg, "-I") and arg.len > 2) try inc_dirs.append(a, try resolveIn(a, cwd, arg[2..]));
            if (std.mem.startsWith(u8, arg, "-fprofile-use=")) {
                const ph = try self.profileDigest(a, io, arg["-fprofile-use=".len..]);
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

        // Local headers reachable by `#include "x"` (wasm2c's `uk-impl.h` ->
        // `uk.h`) are not part of `context`, so hash them here, transitively.
        var visited: std.StringHashMapUnmanaged(void) = .empty;
        for (forced.items) |path| {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
            hashField(&h, bytes);
            try self.hashLocalIncludes(a, io, &h, path, bytes, inc_dirs.items, &visited);
        }
        try self.hashLocalIncludes(a, io, &h, src_path, src_bytes, inc_dirs.items, &visited);
        var out: Key = undefined;
        h.final(&out);
        return out;
    }

    /// Resolves each quoted include of `file` like the preprocessor (the
    /// including file's directory, then `-I` dirs) and hashes it and its own
    /// includes once. Files inside `covered_dirs` are already in `context`.
    fn hashLocalIncludes(
        self: *const ObjCache,
        a: std.mem.Allocator,
        io: std.Io,
        h: *Blake3,
        file: []const u8,
        bytes: []const u8,
        inc_dirs: []const []const u8,
        visited: *std.StringHashMapUnmanaged(void),
    ) !void {
        var incs = QuotedIncludes{ .src = bytes };
        while (incs.next()) |name| {
            const own_dir = std.fs.path.dirname(file) orelse ".";
            var found: ?[]const u8 = null;
            var data: []const u8 = undefined;
            var di: usize = 0;
            while (di <= inc_dirs.len and found == null) : (di += 1) {
                const dir = if (di == 0) own_dir else inc_dirs[di - 1];
                const p = try std.fs.path.join(a, &.{ dir, name });
                data = std.Io.Dir.cwd().readFileAlloc(io, p, a, .unlimited) catch continue;
                found = p;
            }
            const path = found orelse continue; // a system header reached by quotes
            if (self.isCovered(path)) continue;
            const gop = try visited.getOrPut(a, path);
            if (gop.found_existing) continue;
            hashField(h, name);
            hashField(h, data);
            try self.hashLocalIncludes(a, io, h, path, data, inc_dirs, visited);
        }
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
            if (ent.kind != .file) continue;
            const st = dir.statFile(io, ent.name, .{}) catch continue;
            if (std.mem.indexOf(u8, ent.name, ".o.tmp.") != null) {
                // Left by an interrupted store; live ones are seconds old.
                if (std.Io.Clock.real.now(io).nanoseconds - st.mtime.nanoseconds > stale_tmp_ns) dir.deleteFile(io, ent.name) catch {};
                continue;
            }
            if (!std.mem.endsWith(u8, ent.name, ".o")) continue;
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

const stale_tmp_ns: i96 = 3600 * std.time.ns_per_s;

fn hashFile(a: std.mem.Allocator, io: std.Io, path: []const u8) !Key {
    var out: Key = undefined;
    Blake3.hash(try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited), &out, .{});
    return out;
}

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

test "key tracks headers reached transitively (shard -> uk-impl.h -> uk.h)" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const put = struct {
        fn f(al: std.mem.Allocator, dir: []const u8, name: []const u8, data: []const u8) !void {
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(al, &.{ dir, name }), .data = data });
        }
    }.f;
    try put(a, root, "uk_0.c", "#include \"uk-impl.h\"\nint g(void){return Y;}\n");
    try put(a, root, "uk-impl.h", "#include \"uk.h\"\n");
    try put(a, root, "uk.h", "#define Y 1\n");

    const cache: ObjCache = .{ .dir = root, .context = @splat(3) };
    const argv: []const []const u8 = &.{ "cc", "-c", "uk_0.c", "-o", "x.o" };
    const k1 = try cache.key(a, io, argv, root, root);
    try put(a, root, "uk.h", "#define Y 2\n");
    const k2 = try cache.key(a, io, argv, root, root);
    try std.testing.expect(!std.mem.eql(u8, &k1, &k2));

    try put(a, root, "first.h", "#define Z 1\n");
    const with_first: []const []const u8 = &.{ "cc", "-include", "first.h", "-c", "uk_0.c", "-o", "x.o" };
    const k3 = try cache.key(a, io, with_first, root, root);
    try put(a, root, "first.h", "#define Z 2\n");
    const k4 = try cache.key(a, io, with_first, root, root);
    try std.testing.expect(!std.mem.eql(u8, &k3, &k4));
}
