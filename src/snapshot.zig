// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Images that start with the memory of a machine that has started already (`rekernel seal --snapshot`): its kernel
//! is up, and about to run the image's command. The host's side of it is `runtime/snapshot.zig`.
//!
//! No program from a file has run by then, so it is the same for images of both modes.

const std = @import("std");
const native = @import("native.zig");
const wasm_codec = @import("wasm_codec.zig");
const wasm_opt = @import("wasm_opt.zig");

pub const Options = struct {
    /// For files on the way.
    directory: []const u8,
    /// How much of a disk that is memory (`--dax`) the kernel has pages for already when it goes on.
    dax_mib: u32 = 0,
    /// The `wasm-opt` to use, if any.
    wasm_opt: ?[]const u8 = null,
};

/// `image` as one that does not start its kernel any more, as that is done here and now.
pub fn started(a: std.mem.Allocator, io: std.Io, image: native.NativeBuildOptions, options: Options) !native.NativeBuildOptions {
    const cwd = std.Io.Dir.cwd();
    const memory = try cwd.readFileAlloc(io, try capture(a, io, image, options), a, .unlimited);

    const kernel = try std.fmt.allocPrint(a, "{s}/started.wasm", .{options.directory});
    const module = try cwd.readFileAlloc(io, image.wasm_path, a, .unlimited);
    try cwd.writeFile(io, .{ .sub_path = kernel, .data = try withoutStart(a, module) });

    var result = image;
    result.wasm_path = kernel;
    if (options.wasm_opt) |program| {
        const smaller = try std.fmt.allocPrint(a, "{s}/started-used.wasm", .{options.directory});
        if (wasm_opt.removeUnused(a, io, program, kernel, smaller)) result.wasm_path = smaller else |_| {}
    }
    result.initrd_bytes = null;
    result.snapshot_blob = try encode(a, try Raw.parse(memory));
    return result;
}

/// Start the machine of `image` until its kernel is about to run a program. The file with its memory.
fn capture(a: std.mem.Allocator, io: std.Io, image: native.NativeBuildOptions, options: Options) ![]const u8 {
    const program = try std.fmt.allocPrint(a, "{s}/starting", .{options.directory});
    const memory = try std.fmt.allocPrint(a, "{s}/memory", .{options.directory});
    const cmdline = try std.fmt.allocPrint(a, "mem={d}M maxcpus=1 {s} kw.snap=1", .{ image.memory_mib, image.cmdline });
    _ = try native.buildNative(a, io, .{
        .wasm_path = image.wasm_path,
        .page_size = image.page_size,
        .output_path = program,
        .repo_root = image.repo_root,
        .initrd_bytes = image.initrd_bytes,
        .cmdline = cmdline,
        .memory_mib = image.memory_mib,
        // It runs once, and for a moment.
        .opt = "O1",
        .shards = image.shards,
        .wasm2c_override = image.wasm2c_override,
        .cc_override = image.cc_override,
        .timings = image.timings,
        .obj_cache_dir = image.obj_cache_dir,
    });

    var argv: std.ArrayList([]const u8) = .empty;
    // The kernel has what it needs for each CPU that it may ever have.
    try argv.appendSlice(a, &.{ program, "--cpus", "32", "--no-ports", "--snapshot-out", memory });
    if (options.dax_mib > 0) {
        const disk = try std.fmt.allocPrint(a, "{s}/dax", .{options.directory});
        const file = try std.Io.Dir.cwd().createFile(io, disk, .{});
        defer file.close(io);
        try file.setLength(io, @as(u64, options.dax_mib) << 20);
        try argv.appendSlice(a, &.{ "--dax", disk });
    }
    try native.runChecked(a, io, argv.items);
    return memory;
}

/// `module` without all that starts it from nothing: the function that fills its memory, and `_start`.
pub fn withoutStart(gpa: std.mem.Allocator, module: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, module, wasm_codec.header)) return error.InvalidWasmMagic;
    var r: wasm_codec.Reader = .{ .buf = module, .pos = wasm_codec.header.len };
    var w: wasm_codec.Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.bytes(wasm_codec.header);
    while (!r.atEnd()) {
        const first = r.pos;
        const id: wasm_codec.Section = @fromBackingInt(@intCast(try r.byte()));
        const body = try r.name();
        switch (id) {
            .start => {},
            .@"export" => try writeExportsButStart(&w, body),
            else => try w.bytes(module[first..r.pos]),
        }
    }
    return w.out.toOwnedSlice(gpa);
}

fn writeExportsButStart(w: *wasm_codec.Writer, section: []const u8) !void {
    var r: wasm_codec.Reader = .{ .buf = section };
    var kept: wasm_codec.Writer = .{ .gpa = w.gpa };
    defer kept.out.deinit(w.gpa);
    var count: usize = 0;
    for (0..try r.uleb(usize)) |_| {
        const first = r.pos;
        const name = try r.name();
        _ = try r.byte();
        try r.skipLeb();
        if (std.mem.eql(u8, name, "_start")) continue;
        try kept.bytes(section[first..r.pos]);
        count += 1;
    }
    var all: wasm_codec.Writer = .{ .gpa = w.gpa };
    defer all.out.deinit(w.gpa);
    try all.uleb(count);
    try all.bytes(kept.out.items);
    try w.section(.@"export", all.out.items);
}

/// What `--snapshot-out` writes: `RKRAW001`, of `runtime/snapshot.zig`.
pub const Raw = struct {
    memory: []const u8,
    monotonic_ns: u64,

    pub fn parse(file: []const u8) !Raw {
        if (file.len < 32 or !std.mem.eql(u8, file[0..8], "RKRAW001")) return error.InvalidRawSnapshot;
        const len = std.mem.readInt(u64, file[8..16], .little);
        if (len > file.len - 32) return error.TruncatedRawSnapshot;
        return .{ .memory = file[32..][0..@intCast(len)], .monotonic_ns = std.mem.readInt(u64, file[16..24], .little) };
    }
};

const page_size = 4096;
const max_span = 4 << 20;
/// Pages that are empty are a part of a span if they are fewer than this.
const max_gap = 4;

/// `RKSNAP01`, which `runtime/host_wire.zig` reads: a header, a table of the spans of memory that are not empty, and
/// their bytes, each as a block of LZ4 if that is shorter.
pub fn encode(gpa: std.mem.Allocator, raw: Raw) ![]u8 {
    var table: std.ArrayList(u8) = .empty;
    defer table.deinit(gpa);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);

    const pages = raw.memory.len / page_size;
    var count: u32 = 0;
    var page: usize = 0;
    while (page < pages) {
        if (isEmpty(raw.memory, page)) {
            page += 1;
            continue;
        }
        const first = page;
        var end = page + 1;
        page = end;
        while (page < pages and page - end < max_gap and (end - first) * page_size < max_span) {
            page += 1;
            if (!isEmpty(raw.memory, page - 1)) end = page;
        }
        const span = raw.memory[first * page_size .. end * page_size];
        const block = try compress(gpa, span);
        defer if (block) |it| gpa.free(it);
        try appendInt(gpa, &table, u64, first * page_size);
        try appendInt(gpa, &table, u32, span.len);
        try appendInt(gpa, &table, u32, if (block) |it| it.len else 0);
        try data.appendSlice(gpa, block orelse span);
        count += 1;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacityPrecise(gpa, 32 + table.items.len + data.items.len);
    try out.appendSlice(gpa, "RKSNAP01");
    try appendInt(gpa, &out, u32, 1);
    try appendInt(gpa, &out, u32, count);
    try appendInt(gpa, &out, u64, raw.memory.len);
    try appendInt(gpa, &out, u64, raw.monotonic_ns);
    try out.appendSlice(gpa, table.items);
    try out.appendSlice(gpa, data.items);
    return out.toOwnedSlice(gpa);
}

fn isEmpty(memory: []const u8, page: usize) bool {
    return std.mem.allEqual(u8, memory[page * page_size ..][0..page_size], 0);
}

fn appendInt(gpa: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: u64) !void {
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(T, @intCast(value))));
}

/// `bytes` as a block of LZ4, or null if that is no shorter.
pub fn compress(gpa: std.mem.Allocator, bytes: []const u8) !?[]u8 {
    // The format's rules for the end of a block: the last match starts 12 bytes before it or more, and the last 5
    // are literals.
    if (bytes.len < 16) return null;
    const last_match = bytes.len - 12;
    const match_end = bytes.len - 5;

    // Where four bytes with this hash were last.
    const last_seen = try gpa.alloc(u32, 1 << 16);
    defer gpa.free(last_seen);
    const never = std.math.maxInt(u32);
    @memset(last_seen, never);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var literals: usize = 0;
    var at: usize = 0;
    while (at < last_match) {
        const next = std.mem.readInt(u32, bytes[at..][0..4], .little);
        const seen = &last_seen[(next *% 2654435761) >> 16];
        const zeros = next == 0 and at > 0 and bytes[at - 1] == 0;
        const match = if (zeros) at - 1 else seen.*;
        seen.* = @intCast(at);
        if (match == never or at - match > 0xffff or !std.mem.eql(u8, bytes[match..][0..4], bytes[at..][0..4])) {
            at += 1;
            continue;
        }
        var len: usize = 4;
        while (at + len < match_end and bytes[match + len] == bytes[at + len]) len += 1;
        // Short ones are not worth the time that they take to read.
        if (!zeros and len < 12) {
            at += 1;
            continue;
        }
        try appendSequence(gpa, &out, bytes[literals..at], .{ .offset = @intCast(at - match), .len = len });
        if (out.items.len >= bytes.len) break;
        at += len;
        literals = at;
    }
    try appendSequence(gpa, &out, bytes[literals..], null);
    if (out.items.len >= bytes.len) {
        out.deinit(gpa);
        return null;
    }
    return try out.toOwnedSlice(gpa);
}

const Match = struct { offset: u16, len: usize };

/// Bytes as they are, and then some that were there before. Only the last sequence of a block has none of those.
fn appendSequence(gpa: std.mem.Allocator, out: *std.ArrayList(u8), literals: []const u8, match: ?Match) !void {
    const match_len = if (match) |it| it.len - 4 else 0;
    const lengths: packed struct(u8) { match: u4, literals: u4 } = .{
        .match = @intCast(@min(match_len, 15)),
        .literals = @intCast(@min(literals.len, 15)),
    };
    try out.append(gpa, @bitCast(lengths));
    try appendRestOfLength(gpa, out, literals.len);
    try out.appendSlice(gpa, literals);
    if (match) |it| {
        try appendInt(gpa, out, u16, it.offset);
        try appendRestOfLength(gpa, out, match_len);
    }
}

/// What of a length does not fit in the four bits that it has.
fn appendRestOfLength(gpa: std.mem.Allocator, out: *std.ArrayList(u8), len: usize) !void {
    if (len < 15) return;
    try out.appendNTimes(gpa, 255, (len - 15) / 255);
    try out.append(gpa, @intCast((len - 15) % 255));
}

const testing = std.testing;
const host_wire = @import("host").host_wire;

test "the host reads the memory that was written" {
    const gpa = testing.allocator;
    const memory = try gpa.alloc(u8, 64 * page_size);
    defer gpa.free(memory);
    @memset(memory, 0);
    // A span with a gap in it, one with nothing to compress, and one at the end.
    @memset(memory[2 * page_size ..][0..page_size], 'A');
    memory[5 * page_size + 17] = 1;
    var random: std.Random.DefaultPrng = .init(1);
    random.random().bytes(memory[20 * page_size ..][0..page_size]);
    @memcpy(memory[63 * page_size ..][0..5], "hello");

    const image = try encode(gpa, .{ .memory = memory, .monotonic_ns = 123456789 });
    defer gpa.free(image);
    try testing.expect(image.len < 2 * page_size);

    const restored = try gpa.alloc(u8, memory.len);
    defer gpa.free(restored);
    @memset(restored, 0);
    const header = host_wire.applyRksnap01ToBuf(image, restored).?;
    try testing.expectEqual(3, header.num_spans);
    try testing.expectEqual(123456789, header.mono_ns);
    try testing.expectEqualSlices(u8, memory, restored);
}

test "a module that has started keeps all that others may still call" {
    const gpa = testing.allocator;
    var module: wasm_codec.Writer = .{ .gpa = gpa };
    defer module.out.deinit(gpa);
    try module.bytes(wasm_codec.header);
    try module.section(.@"export", "\x03" ++ "\x09kw_resume\x00\x01" ++ "\x06_start\x00\x02" ++ "\x0ckw_sys_write\x00\x03");
    try module.section(.start, "\x00");
    try module.section(.data, "\x00");

    var want: wasm_codec.Writer = .{ .gpa = gpa };
    defer want.out.deinit(gpa);
    try want.bytes(wasm_codec.header);
    try want.section(.@"export", "\x02" ++ "\x09kw_resume\x00\x01" ++ "\x0ckw_sys_write\x00\x03");
    try want.section(.data, "\x00");

    const got = try withoutStart(gpa, module.out.items);
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, want.out.items, got);
}
