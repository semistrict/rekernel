// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Reproducible SVR4 newc CPIO archive reader (gzip + concatenated + hardlinks),
// overlay merger, delta diff, and deterministic writer.

const std = @import("std");
const c = std.c;

pub const CpioEntry = struct {
    path: []const u8,
    mode: u32,
    uid: u32 = 0,
    gid: u32 = 0,
    rdevmajor: u32 = 0,
    rdevminor: u32 = 0,
    data: []const u8,
};

pub const LayerDelta = struct {
    upserts: []CpioEntry,
    deletes: [][]const u8,
};

fn align4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

fn readHex8(buf: []const u8, off: usize) !u32 {
    return std.fmt.parseInt(u32, buf[off .. off + 8], 16);
}

fn writeHex8(out: *[8]u8, val: u32) void {
    const hex = "0123456789abcdef";
    var v = val;
    var i: usize = 8;
    while (i > 0) {
        i -= 1;
        out[i] = hex[v & 0xf];
        v >>= 4;
    }
}

pub fn isGzip(buf: []const u8) bool {
    return buf.len >= 2 and buf[0] == 0x1f and buf[1] == 0x8b;
}

pub const DEFAULT_MAX_CPIO_BYTES: usize = 256 * 1024 * 1024;

pub fn gunzipAlloc(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    return gunzipAllocWithLimit(gpa, raw, DEFAULT_MAX_CPIO_BYTES);
}

pub fn gunzipAllocWithLimit(gpa: std.mem.Allocator, raw: []const u8, max_bytes: usize) ![]u8 {
    var in_reader = std.Io.Reader.fixed(raw);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp = std.compress.flate.Decompress.init(&in_reader, .gzip, &window);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = try decomp.reader.readSliceShort(&chunk);
        if (n == 0) break;
        if (n > max_bytes - out.items.len) return error.DecompressedTooLarge;
        try out.appendSlice(gpa, chunk[0..n]);
    }
    return try out.toOwnedSlice(gpa);
}

pub fn normalizeCpioPath(gpa: std.mem.Allocator, p: []const u8) ![]u8 {
    // Strip embedded NULs, collapse repeated slashes, resolve `.` and `..`
    // without ever escaping the guest rootfs root.
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);

    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        if (std.mem.indexOfScalar(u8, seg, 0) != null) continue;
        try parts.append(gpa, seg);
    }

    var total: usize = 0;
    for (parts.items, 0..) |seg, i| {
        total += seg.len + @as(usize, if (i > 0) 1 else 0);
    }
    const out = try gpa.alloc(u8, total);
    var pos: usize = 0;
    for (parts.items, 0..) |seg, i| {
        if (i > 0) {
            out[pos] = '/';
            pos += 1;
        }
        @memcpy(out[pos .. pos + seg.len], seg);
        pos += seg.len;
    }
    return out;
}

fn entriesEqual(a: CpioEntry, b: CpioEntry) bool {
    return a.mode == b.mode and
        a.uid == b.uid and
        a.gid == b.gid and
        a.rdevmajor == b.rdevmajor and
        a.rdevminor == b.rdevminor and
        std.mem.eql(u8, a.data, b.data);
}

const HardlinkKey = struct {
    devmajor: u32,
    devminor: u32,
    ino: u32,
};

fn flushHardlinks(
    gpa: std.mem.Allocator,
    entries: []CpioEntry,
    groups: *std.AutoHashMapUnmanaged(HardlinkKey, std.ArrayList(usize)),
    total_bytes: *usize,
    max_bytes: usize,
) !void {
    var it = groups.valueIterator();
    while (it.next()) |idxs| {
        if (idxs.items.len >= 2) {
            var donor: ?[]const u8 = null;
            for (idxs.items) |idx| {
                if (entries[idx].data.len > 0) {
                    donor = entries[idx].data;
                    break;
                }
            }
            if (donor) |d| {
                for (idxs.items) |idx| {
                    if (entries[idx].data.len == 0) {
                        if (d.len > max_bytes - total_bytes.*) return error.DecompressedTooLarge;
                        entries[idx].data = try gpa.dupe(u8, d);
                        total_bytes.* += d.len;
                    }
                }
            }
        }
        idxs.deinit(gpa);
    }
    groups.clearRetainingCapacity();
}

pub fn readCpio(gpa: std.mem.Allocator, raw: []const u8) ![]CpioEntry {
    return readCpioWithLimit(gpa, raw, DEFAULT_MAX_CPIO_BYTES);
}

pub fn readCpioWithLimit(gpa: std.mem.Allocator, raw: []const u8, max_bytes: usize) ![]CpioEntry {
    const owned_buf: ?[]u8 = if (isGzip(raw)) try gunzipAllocWithLimit(gpa, raw, max_bytes) else null;
    defer if (owned_buf) |b| gpa.free(b);
    const buf = owned_buf orelse raw;

    var entries: std.ArrayList(CpioEntry) = .empty;
    errdefer {
        for (entries.items) |e| {
            gpa.free(e.path);
            gpa.free(e.data);
        }
        entries.deinit(gpa);
    }
    var hardlinks: std.AutoHashMapUnmanaged(HardlinkKey, std.ArrayList(usize)) = .empty;
    defer {
        var it = hardlinks.valueIterator();
        while (it.next()) |l| l.deinit(gpa);
        hardlinks.deinit(gpa);
    }
    var total_bytes: usize = 0;

    var off: usize = 0;
    while (off <= buf.len and buf.len - off >= 110) {
        const magic = buf[off .. off + 6];
        if (!std.mem.eql(u8, magic, "070701") and !std.mem.eql(u8, magic, "070702")) {
            if (buf[off] == 0) {
                off = align4(off + 1);
                continue;
            }
            return error.InvalidCpioMagic;
        }
        const ino = try readHex8(buf, off + 6);
        const mode = try readHex8(buf, off + 14);
        const uid = try readHex8(buf, off + 22);
        const gid = try readHex8(buf, off + 30);
        const nlink = try readHex8(buf, off + 38);
        const filesize = try readHex8(buf, off + 54);
        const devmajor = try readHex8(buf, off + 62);
        const devminor = try readHex8(buf, off + 70);
        const rdevmajor = try readHex8(buf, off + 78);
        const rdevminor = try readHex8(buf, off + 86);
        const namesize = try readHex8(buf, off + 94);

        const name_start = off + 110;
        if (namesize > buf.len - name_start) return error.TruncatedCpio;
        const name_end = name_start + namesize;
        const name_slice = buf[name_start .. if (namesize > 0 and buf[name_end - 1] == 0) name_end - 1 else name_end];
        const data_start = align4(name_end);
        if (data_start > buf.len or filesize > buf.len - data_start) return error.TruncatedCpio;
        const data_end = data_start + filesize;
        off = align4(data_end);

        if (std.mem.eql(u8, name_slice, "TRAILER!!!")) {
            try flushHardlinks(gpa, entries.items, &hardlinks, &total_bytes, max_bytes);
            continue;
        }
        const norm = try normalizeCpioPath(gpa, name_slice);
        if (norm.len == 0 or std.mem.eql(u8, norm, ".")) {
            gpa.free(norm);
            continue;
        }
        if (filesize > max_bytes - total_bytes) {
            gpa.free(norm);
            return error.DecompressedTooLarge;
        }
        const data_copy = try gpa.dupe(u8, buf[data_start..data_end]);
        total_bytes += data_copy.len;
        const entry_idx = entries.items.len;
        try entries.append(gpa, .{
            .path = norm,
            .mode = mode,
            .uid = uid,
            .gid = gid,
            .rdevmajor = rdevmajor,
            .rdevminor = rdevminor,
            .data = data_copy,
        });
        if ((mode & 0o170000) == 0o100000 and nlink > 1) {
            const key: HardlinkKey = .{ .devmajor = devmajor, .devminor = devminor, .ino = ino };
            const gop = try hardlinks.getOrPut(gpa, key);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(gpa, entry_idx);
        }
    }

    try flushHardlinks(gpa, entries.items, &hardlinks, &total_bytes, max_bytes);
    return try entries.toOwnedSlice(gpa);
}

fn pushCpioRecord(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    ino: u32,
    name: []const u8,
    mode: u32,
    uid: u32,
    gid: u32,
    rdevmajor: u32,
    rdevminor: u32,
    data: []const u8,
) !void {
    var hdr: [110]u8 = undefined;
    @memcpy(hdr[0..6], "070701");
    writeHex8(hdr[6..14], ino);
    writeHex8(hdr[14..22], mode);
    writeHex8(hdr[22..30], uid);
    writeHex8(hdr[30..38], gid);
    writeHex8(hdr[38..46], 1); // nlink
    writeHex8(hdr[46..54], 0); // mtime (reproducible)
    writeHex8(hdr[54..62], @intCast(data.len));
    writeHex8(hdr[62..70], 0); // devmajor
    writeHex8(hdr[70..78], 0); // devminor
    writeHex8(hdr[78..86], rdevmajor);
    writeHex8(hdr[86..94], rdevminor);
    writeHex8(hdr[94..102], @intCast(name.len + 1));
    writeHex8(hdr[102..110], 0); // check

    try out.appendSlice(gpa, &hdr);
    try out.appendSlice(gpa, name);
    try out.append(gpa, 0);
    const hpad = (4 - ((110 + name.len + 1) % 4)) % 4;
    if (hpad > 0) try out.appendNTimes(gpa, 0, hpad);
    if (data.len > 0) {
        try out.appendSlice(gpa, data);
        const dpad = (4 - (data.len % 4)) % 4;
        if (dpad > 0) try out.appendNTimes(gpa, 0, dpad);
    }
}

pub fn writeCpio(gpa: std.mem.Allocator, entries: []const CpioEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var ino: u32 = 1;
    for (entries) |e| {
        try pushCpioRecord(gpa, &out, ino, e.path, e.mode, e.uid, e.gid, e.rdevmajor, e.rdevminor, e.data);
        ino += 1;
    }
    try pushCpioRecord(gpa, &out, ino, "TRAILER!!!", 0, 0, 0, 0, 0, &.{});
    return try out.toOwnedSlice(gpa);
}

fn isIgnoredPath(p: []const u8, ignore_prefixes: []const []const u8) bool {
    for (ignore_prefixes) |prefix| {
        if (std.mem.eql(u8, p, prefix)) return true;
        if (p.len > prefix.len and std.mem.startsWith(u8, p, prefix) and p[prefix.len] == '/') return true;
    }
    return false;
}

fn entryLessThan(_: void, a: CpioEntry, b: CpioEntry) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn strLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub const RootfsOverlay = struct {
    gpa: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(CpioEntry) = .empty,

    pub fn init(gpa: std.mem.Allocator) RootfsOverlay {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *RootfsOverlay) void {
        self.map.deinit(self.gpa);
    }

    pub fn count(self: *const RootfsOverlay) usize {
        return self.map.count();
    }

    pub fn clone(self: *const RootfsOverlay, gpa: std.mem.Allocator) !RootfsOverlay {
        var copy = RootfsOverlay.init(gpa);
        var it = self.map.iterator();
        while (it.next()) |kv| {
            const p = try gpa.dupe(u8, kv.key_ptr.*);
            var e = kv.value_ptr.*;
            e.path = p;
            e.data = try gpa.dupe(u8, e.data);
            try copy.map.put(gpa, p, e);
        }
        return copy;
    }

    pub fn loadBase(self: *RootfsOverlay, cpio_bytes: []const u8) !void {
        const entries = try readCpio(self.gpa, cpio_bytes);
        defer self.gpa.free(entries);
        for (entries) |e| {
            try self.map.put(self.gpa, e.path, e);
        }
    }

    pub fn ensureDir(self: *RootfsOverlay, dir_path: []const u8, mode: u32) !void {
        const norm = try normalizeCpioPath(self.gpa, dir_path);
        defer self.gpa.free(norm);
        if (norm.len == 0) return;
        var cur: std.ArrayList(u8) = .empty;
        defer cur.deinit(self.gpa);
        var it = std.mem.tokenizeScalar(u8, norm, '/');
        while (it.next()) |part| {
            if (cur.items.len > 0) try cur.append(self.gpa, '/');
            try cur.appendSlice(self.gpa, part);
            if (!self.map.contains(cur.items)) {
                const owned = try self.gpa.dupe(u8, cur.items);
                try self.map.put(self.gpa, owned, .{
                    .path = owned,
                    .mode = mode,
                    .data = &.{},
                });
            }
        }
    }

    pub fn setEntry(self: *RootfsOverlay, entry: CpioEntry) !void {
        const norm = try normalizeCpioPath(self.gpa, entry.path);
        if (norm.len == 0 or std.mem.eql(u8, norm, ".")) {
            self.gpa.free(norm);
            return;
        }
        if (std.mem.lastIndexOfScalar(u8, norm, '/')) |slash| {
            try self.ensureDir(norm[0..slash], 0o040755);
        }
        const data_dup = try self.gpa.dupe(u8, entry.data);
        try self.map.put(self.gpa, norm, .{
            .path = norm,
            .mode = entry.mode,
            .uid = entry.uid,
            .gid = entry.gid,
            .rdevmajor = entry.rdevmajor,
            .rdevminor = entry.rdevminor,
            .data = data_dup,
        });
    }

    pub fn addFile(self: *RootfsOverlay, guest_path: []const u8, data: []const u8, perms: u32) !void {
        try self.setEntry(.{
            .path = guest_path,
            .mode = 0o100000 | (perms & 0o7777),
            .data = data,
        });
    }

    pub fn addSymlink(self: *RootfsOverlay, guest_path: []const u8, target: []const u8) !void {
        try self.setEntry(.{
            .path = guest_path,
            .mode = 0o120777,
            .data = target,
        });
    }

    pub fn has(self: *const RootfsOverlay, guest_path: []const u8) bool {
        var stack_buf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
        const norm = normalizeCpioPath(fba.allocator(), guest_path) catch return false;
        return self.map.contains(norm);
    }

    pub fn get(self: *const RootfsOverlay, guest_path: []const u8) ?CpioEntry {
        var stack_buf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
        const norm = normalizeCpioPath(fba.allocator(), guest_path) catch return null;
        return self.map.get(norm);
    }

    /// The regular files, in an order that is the same each time.
    pub fn regularFiles(self: *const RootfsOverlay, a: std.mem.Allocator) ![][]const u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        errdefer paths.deinit(a);
        var entries = self.map.iterator();
        while (entries.next()) |entry| if (entry.value_ptr.mode & 0o170000 == 0o100000) try paths.append(a, entry.key_ptr.*);
        std.mem.sort([]const u8, paths.items, {}, struct {
            fn lessThan(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lessThan);
        return paths.toOwnedSlice(a);
    }

    pub fn deletePath(self: *RootfsOverlay, guest_path: []const u8) bool {
        var stack_buf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
        const norm = normalizeCpioPath(fba.allocator(), guest_path) catch return false;
        return self.map.remove(norm);
    }

    pub fn copyHostPath(self: *RootfsOverlay, io: std.Io, host_path: []const u8, guest_dest: []const u8) !void {
        const host_z = try self.gpa.dupeSentinel(u8, host_path, 0);
        defer self.gpa.free(host_z);
        const st = std.Io.Dir.cwd().statFile(io, host_path, .{ .follow_symlinks = false }) catch return error.FileNotFound;
        const ftype: u32 = switch (st.kind) {
            .directory => 0o040000,
            .sym_link => 0o120000,
            .file => 0o100000,
            else => 0,
        };
        const mode: u32 = ftype | (@as(u32, @intCast(st.permissions.toMode())) & 0o7777);
        const dest_is_dir = guest_dest.len > 0 and guest_dest[guest_dest.len - 1] == '/';

        if (ftype == 0o040000) {
            // Directory
            const base_guest = try normalizeCpioPath(self.gpa, guest_dest);
            defer self.gpa.free(base_guest);
            try self.ensureDir(base_guest, 0o040755);

            var dir = try std.Io.Dir.cwd().openDir(io, host_path, .{ .iterate = true });
            defer dir.close(io);
            var names: std.ArrayList([]u8) = .empty;
            defer {
                for (names.items) |n| self.gpa.free(n);
                names.deinit(self.gpa);
            }
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                try names.append(self.gpa, try self.gpa.dupe(u8, entry.name));
            }
            std.mem.sort([]u8, names.items, {}, struct {
                fn lt(_: void, a: []u8, b: []u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
            for (names.items) |name| {
                const child_host = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ host_path, name });
                defer self.gpa.free(child_host);
                const child_guest = if (base_guest.len > 0)
                    try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ base_guest, name })
                else
                    try self.gpa.dupe(u8, name);
                defer self.gpa.free(child_guest);
                try self.copyHostPath(io, child_host, child_guest);
            }
        } else if (ftype == 0o120000) {
            // Symlink
            var link_buf: [std.fs.max_path_bytes]u8 = undefined;
            const n = c.readlink(host_z.ptr, &link_buf, link_buf.len);
            if (n < 0) return error.ReadLinkFailed;
            const target = link_buf[0..@intCast(n)];
            const target_guest = if (dest_is_dir)
                try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ guest_dest, std.fs.path.basename(host_path) })
            else
                try self.gpa.dupe(u8, guest_dest);
            defer self.gpa.free(target_guest);
            try self.addSymlink(target_guest, target);
        } else if (ftype == 0o100000) {
            // Regular file
            const target_guest = if (dest_is_dir)
                try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ guest_dest, std.fs.path.basename(host_path) })
            else
                try self.gpa.dupe(u8, guest_dest);
            defer self.gpa.free(target_guest);
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, host_path, self.gpa, .unlimited);
            defer self.gpa.free(bytes);
            const perms: u32 = if ((mode & 0o777) != 0) (mode & 0o777) else 0o644;
            try self.addFile(target_guest, bytes, perms);
        }
    }

    pub fn applyDelta(self: *RootfsOverlay, delta: LayerDelta) !void {
        for (delta.deletes) |del_path| {
            _ = self.deletePath(del_path);
        }
        for (delta.upserts) |entry| {
            try self.setEntry(entry);
        }
    }

    pub fn toCpio(self: *const RootfsOverlay, gpa: std.mem.Allocator) ![]u8 {
        var list: std.ArrayList(CpioEntry) = .empty;
        defer list.deinit(gpa);
        var it = self.map.valueIterator();
        while (it.next()) |e| try list.append(gpa, e.*);
        std.mem.sort(CpioEntry, list.items, {}, entryLessThan);
        return writeCpio(gpa, list.items);
    }
};

pub fn diffRootfs(
    gpa: std.mem.Allocator,
    before: *const RootfsOverlay,
    after: *const RootfsOverlay,
    ignore_prefixes: []const []const u8,
) !LayerDelta {
    var upserts: std.ArrayList(CpioEntry) = .empty;
    var deletes: std.ArrayList([]const u8) = .empty;

    var ait = after.map.iterator();
    while (ait.next()) |kv| {
        const p = kv.key_ptr.*;
        if (isIgnoredPath(p, ignore_prefixes)) continue;
        const ae = kv.value_ptr.*;
        const be_opt = before.map.get(p);
        if (be_opt == null or !entriesEqual(be_opt.?, ae)) {
            try upserts.append(gpa, .{
                .path = try gpa.dupe(u8, ae.path),
                .mode = ae.mode,
                .uid = ae.uid,
                .gid = ae.gid,
                .rdevmajor = ae.rdevmajor,
                .rdevminor = ae.rdevminor,
                .data = try gpa.dupe(u8, ae.data),
            });
        }
    }

    var bit = before.map.keyIterator();
    while (bit.next()) |k| {
        const p = k.*;
        if (isIgnoredPath(p, ignore_prefixes)) continue;
        if (!after.map.contains(p)) {
            try deletes.append(gpa, try gpa.dupe(u8, p));
        }
    }

    std.mem.sort(CpioEntry, upserts.items, {}, entryLessThan);
    std.mem.sort([]const u8, deletes.items, {}, strLessThan);
    return .{
        .upserts = try upserts.toOwnedSlice(gpa),
        .deletes = try deletes.toOwnedSlice(gpa),
    };
}

test "cpio round-trip, concatenated archives, and diffRootfs/applyDelta" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const p1 = try writeCpio(a, &.{
        .{ .path = "bin", .mode = 0o040755, .data = &.{} },
        .{ .path = "bin/a", .mode = 0o100755, .data = "old" },
    });
    const p2 = try writeCpio(a, &.{
        .{ .path = "./etc/extra.txt", .mode = 0o100644, .data = "extra" },
    });
    var concat: std.ArrayList(u8) = .empty;
    try concat.appendSlice(a, p1);
    try concat.appendNTimes(a, 0, 12);
    try concat.appendSlice(a, p2);

    var before = RootfsOverlay.init(a);
    try before.loadBase(concat.items);
    try std.testing.expectEqualStrings("old", before.get("bin/a").?.data);
    try std.testing.expectEqualStrings("extra", before.get("etc/extra.txt").?.data);

    var after = try before.clone(a);
    try after.addFile("/bin/a", "new", 0o755);
    _ = after.deletePath("/etc/extra.txt");
    try after.addSymlink("/etc/link", "/bin/a");

    const delta = try diffRootfs(a, &before, &after, &.{ "dev", "proc", "sys" });
    try std.testing.expectEqual(@as(usize, 1), delta.deletes.len);
    try std.testing.expectEqualStrings("etc/extra.txt", delta.deletes[0]);

    var rebuilt = try before.clone(a);
    try rebuilt.applyDelta(delta);
    try std.testing.expectEqualStrings("new", rebuilt.get("bin/a").?.data);
    try std.testing.expect(!rebuilt.has("etc/extra.txt"));
    try std.testing.expectEqualStrings("/bin/a", rebuilt.get("etc/link").?.data);
}
