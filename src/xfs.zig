// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Pure-Zig XFS v5 sparse image materializer with zero external xfsprogs/mkfs.xfs dependency.
//
// Embeds a tiny (~1.8 KiB) zlib-compressed sparse 64 MiB XFS v5 (crc=1, reflink=0,
// 4 KiB blocks, 2 x 32 MiB AGs) template generated reproducibly by scripts/gen-xfs-template.py.
// Materializes sparse images of any size >= 64 MiB by writing only the non-zero template
// blocks, stamping a fresh random RFC 4122 UUID + META_UUID + volume label, updating the
// initial unmount log record UUID, and recomputing Castagnoli CRC32C on every AG superblock.
// When mounted inside the Linux 7.3 guest kernel, the guest grows the filesystem online to
// the full block device size via `XFS_IOC_FSGROWFSDATA` in a few milliseconds.

const std = @import("std");

pub const TEMPLATE_COMPRESSED: []const u8 = @embedFile("xfs_template.bin");

pub const TEMPLATE_MAGIC: []const u8 = "RKXFS001";
pub const TEMPLATE_VERSION: u32 = 1;
pub const TEMPLATE_HEADER_SIZE: usize = 32;
pub const BLOCK_SIZE: u32 = 4096;
pub const MIN_SIZE_MIB: u32 = 64;
pub const MAX_SIZE_MIB: u32 = 16 * 1024 * 1024; // 16 TiB
pub const MAX_TEMPLATE_RAW_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_TEMPLATE_BLOCKS: u32 = 1024;

// XFS v5 on-disk superblock (`struct xfs_dsb`) constants (big-endian except sb_crc).
pub const XFS_SB_MAGIC: u32 = 0x58465342; // "XFSB"
pub const XFS_SB_SECTOR_SIZE: usize = 512;
pub const XFS_SB_OFF_MAGIC: usize = 0;
pub const XFS_SB_OFF_BLOCKSIZE: usize = 4;
pub const XFS_SB_OFF_DBLOCKS: usize = 8;
pub const XFS_SB_OFF_UUID: usize = 32;
pub const XFS_SB_OFF_LOGSTART: usize = 48;
pub const XFS_SB_OFF_AGBLOCKS: usize = 84;
pub const XFS_SB_OFF_AGCOUNT: usize = 88;
pub const XFS_SB_OFF_VERSIONNUM: usize = 100;
pub const XFS_SB_OFF_SECTSIZE: usize = 102;
pub const XFS_SB_OFF_FNAME: usize = 108;
pub const XFS_SB_FNAME_LEN: usize = 12;
pub const XFS_SB_OFF_AGBLKLOG: usize = 124;
pub const XFS_SB_OFF_FEATURES_INCOMPAT: usize = 216;
pub const XFS_SB_OFF_CRC: usize = 224;
pub const XFS_SB_OFF_META_UUID: usize = 248;

pub const XFS_SB_FEAT_INCOMPAT_META_UUID: u32 = 1 << 2;

// XFS on-disk log record header (`struct xlog_rec_header`).
pub const XLOG_HEADER_MAGIC: u32 = 0xFEEDBABE;
pub const XLOG_OFF_HLEN: usize = 12;
pub const XLOG_OFF_HCRC: usize = 32;
pub const XLOG_OFF_FS_UUID: usize = 304;

pub const SparseBlock = struct {
    index: u64,
    data: [BLOCK_SIZE]u8,
};

pub const ParsedTemplate = struct {
    block_size: u32,
    template_bytes: u64,
    blocks: []SparseBlock,

    pub fn deinit(self: *ParsedTemplate, gpa: std.mem.Allocator) void {
        gpa.free(self.blocks);
        self.blocks = &.{};
    }

    pub fn findBlock(self: *ParsedTemplate, block_index: u64) ?*SparseBlock {
        for (self.blocks) |*b| {
            if (b.index == block_index) return b;
        }
        return null;
    }
};

pub const SuperblockInfo = struct {
    magic: u32,
    block_size: u32,
    dblocks: u64,
    agblocks: u32,
    agcount: u32,
    version: u4,
    sectsize: u16,
    uuid: [16]u8,
    meta_uuid: [16]u8,
    fname: [XFS_SB_FNAME_LEN]u8,
    agblklog: u8,
    features_incompat: u32,
    crc: u32,
    crc_valid: bool,

    pub fn labelSlice(self: *const SuperblockInfo) []const u8 {
        const nul = std.mem.indexOfScalar(u8, &self.fname, 0) orelse self.fname.len;
        return self.fname[0..nul];
    }
};

/// Compute XFS v5 Castagnoli CRC32C over `buf` treating the 4-byte checksum field
/// at `crc_off` as zeros. XFS stores the resulting 32-bit value in little-endian.
pub fn computeXfsCrc(buf: []const u8, crc_off: usize) !u32 {
    if (crc_off > buf.len or buf.len - crc_off < 4) return error.InvalidCrcOffset;
    var hasher = std.hash.crc.@"CRC-32/ISCSI".init();
    hasher.update(buf[0..crc_off]);
    const zeros = [_]u8{ 0, 0, 0, 0 };
    hasher.update(&zeros);
    hasher.update(buf[crc_off + 4 ..]);
    return hasher.final();
}

/// Verify an XFS v5 Castagnoli CRC32C stored little-endian at `crc_off`.
pub fn verifyXfsCrc(buf: []const u8, crc_off: usize) bool {
    if (crc_off > buf.len or buf.len - crc_off < 4) return false;
    const stored = std.mem.readInt(u32, buf[crc_off..][0..4], .little);
    const calc = computeXfsCrc(buf, crc_off) catch return false;
    return stored == calc;
}

/// Inspect an XFS v5 superblock sector (512 bytes).
pub fn inspectSuperblock(sb: []const u8) !SuperblockInfo {
    if (sb.len < XFS_SB_SECTOR_SIZE) return error.InvalidSuperblock;
    const magic = std.mem.readInt(u32, sb[XFS_SB_OFF_MAGIC..][0..4], .big);
    if (magic != XFS_SB_MAGIC) return error.InvalidXfsMagic;
    const versionnum = std.mem.readInt(u16, sb[XFS_SB_OFF_VERSIONNUM..][0..2], .big);
    const version: u4 = @truncate(versionnum & 0xF);
    const sectsize = std.mem.readInt(u16, sb[XFS_SB_OFF_SECTSIZE..][0..2], .big);
    const crc = std.mem.readInt(u32, sb[XFS_SB_OFF_CRC..][0..4], .little);
    const crc_ok = sectsize >= XFS_SB_SECTOR_SIZE and sectsize <= sb.len and verifyXfsCrc(sb[0..sectsize], XFS_SB_OFF_CRC);

    return .{
        .magic = magic,
        .block_size = std.mem.readInt(u32, sb[XFS_SB_OFF_BLOCKSIZE..][0..4], .big),
        .dblocks = std.mem.readInt(u64, sb[XFS_SB_OFF_DBLOCKS..][0..8], .big),
        .agblocks = std.mem.readInt(u32, sb[XFS_SB_OFF_AGBLOCKS..][0..4], .big),
        .agcount = std.mem.readInt(u32, sb[XFS_SB_OFF_AGCOUNT..][0..4], .big),
        .version = version,
        .sectsize = sectsize,
        .uuid = sb[XFS_SB_OFF_UUID..][0..16].*,
        .meta_uuid = sb[XFS_SB_OFF_META_UUID..][0..16].*,
        .fname = sb[XFS_SB_OFF_FNAME..][0..XFS_SB_FNAME_LEN].*,
        .agblklog = sb[XFS_SB_OFF_AGBLKLOG],
        .features_incompat = std.mem.readInt(u32, sb[XFS_SB_OFF_FEATURES_INCOMPAT..][0..4], .big),
        .crc = crc,
        .crc_valid = crc_ok,
    };
}

/// Stamp a new `sb_uuid`, `sb_fname` label (up to 12 bytes), preserve the original
/// metadata UUID via `XFS_SB_FEAT_INCOMPAT_META_UUID` + `sb_meta_uuid`, and
/// recompute `sb_crc` in-place on a 512-byte XFS v5 superblock sector.
pub fn stampSuperblock(sb: []u8, uuid: [16]u8, label: []const u8) !void {
    if (sb.len < XFS_SB_SECTOR_SIZE) return error.InvalidSuperblock;
    const magic = std.mem.readInt(u32, sb[XFS_SB_OFF_MAGIC..][0..4], .big);
    if (magic != XFS_SB_MAGIC) return error.InvalidXfsMagic;
    const versionnum = std.mem.readInt(u16, sb[XFS_SB_OFF_VERSIONNUM..][0..2], .big);
    if ((versionnum & 0xF) != 5) return error.UnsupportedXfsVersion;
    const sectsize = std.mem.readInt(u16, sb[XFS_SB_OFF_SECTSIZE..][0..2], .big);
    if (sectsize != XFS_SB_SECTOR_SIZE or sectsize > sb.len) return error.UnsupportedSectorSize;

    // Preserve the original metadata UUID in `sb_meta_uuid` and set META_UUID so
    // existing AGF/AGI/btree/inode metadata blocks stay valid while `sb_uuid` is unique.
    var incompat = std.mem.readInt(u32, sb[XFS_SB_OFF_FEATURES_INCOMPAT..][0..4], .big);
    if ((incompat & XFS_SB_FEAT_INCOMPAT_META_UUID) == 0) {
        @memcpy(sb[XFS_SB_OFF_META_UUID..][0..16], sb[XFS_SB_OFF_UUID..][0..16]);
        incompat |= XFS_SB_FEAT_INCOMPAT_META_UUID;
        std.mem.writeInt(u32, sb[XFS_SB_OFF_FEATURES_INCOMPAT..][0..4], incompat, .big);
    }

    @memcpy(sb[XFS_SB_OFF_UUID..][0..16], &uuid);

    // Stamp NUL-padded volume label (stop at first embedded NUL if present).
    @memset(sb[XFS_SB_OFF_FNAME..][0..XFS_SB_FNAME_LEN], 0);
    const clean_label = if (std.mem.indexOfScalar(u8, label, 0)) |nul| label[0..nul] else label;
    const copy_len = @min(clean_label.len, XFS_SB_FNAME_LEN);
    if (copy_len > 0) {
        @memcpy(sb[XFS_SB_OFF_FNAME..][0..copy_len], clean_label[0..copy_len]);
    }

    const crc = try computeXfsCrc(sb[0..sectsize], XFS_SB_OFF_CRC);
    std.mem.writeInt(u32, sb[XFS_SB_OFF_CRC..][0..4], crc, .little);
}

/// Decompress a zlib-compressed `RKXFS001` sparse template into raw bytes with a hard size bound.
pub fn decompressTemplateWithLimit(gpa: std.mem.Allocator, compressed: []const u8, max_bytes: usize) ![]u8 {
    var in_reader = std.Io.Reader.fixed(compressed);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp = std.compress.flate.Decompress.init(&in_reader, .zlib, &window);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = decomp.reader.readSliceShort(&chunk) catch return error.CorruptTemplate;
        if (n == 0) break;
        if (n > max_bytes - out.items.len) return error.TemplateTooLarge;
        try out.appendSlice(gpa, chunk[0..n]);
    }
    return try out.toOwnedSlice(gpa);
}

/// Parse an uncompressed `RKXFS001` sparse template stream.
pub fn parseTemplateRaw(gpa: std.mem.Allocator, raw: []const u8) !ParsedTemplate {
    if (raw.len < TEMPLATE_HEADER_SIZE) return error.TruncatedTemplate;
    if (!std.mem.eql(u8, raw[0..8], TEMPLATE_MAGIC)) return error.InvalidTemplateMagic;
    const version = std.mem.readInt(u32, raw[8..12], .little);
    if (version != TEMPLATE_VERSION) return error.UnsupportedTemplateVersion;
    const block_size = std.mem.readInt(u32, raw[12..16], .little);
    if (block_size != BLOCK_SIZE) return error.UnsupportedBlockSize;
    const template_bytes = std.mem.readInt(u64, raw[16..24], .little);
    if (template_bytes < @as(u64, BLOCK_SIZE) * 16 or (template_bytes % BLOCK_SIZE) != 0) {
        return error.InvalidTemplateSize;
    }
    const block_count = std.mem.readInt(u32, raw[24..28], .little);
    if (block_count == 0 or block_count > MAX_TEMPLATE_BLOCKS) return error.InvalidBlockCount;

    const entry_size: usize = 8 + BLOCK_SIZE;
    const expected_payload = std.math.mul(usize, block_count, entry_size) catch return error.TemplateOverflow;
    const expected_total = std.math.add(usize, TEMPLATE_HEADER_SIZE, expected_payload) catch return error.TemplateOverflow;
    if (raw.len != expected_total) return error.TruncatedTemplate;

    const total_blocks = template_bytes / BLOCK_SIZE;
    const blocks = try gpa.alloc(SparseBlock, block_count);
    errdefer gpa.free(blocks);

    var off: usize = TEMPLATE_HEADER_SIZE;
    var prev_idx: ?u64 = null;
    for (0..block_count) |i| {
        const idx = std.mem.readInt(u64, raw[off..][0..8], .little);
        if (idx >= total_blocks) return error.BlockIndexOutOfRange;
        if (prev_idx) |p| {
            if (idx <= p) return error.UnsortedBlockIndices;
        }
        prev_idx = idx;
        blocks[i].index = idx;
        @memcpy(&blocks[i].data, raw[off + 8 .. off + 8 + BLOCK_SIZE]);
        off += entry_size;
    }

    return .{
        .block_size = block_size,
        .template_bytes = template_bytes,
        .blocks = blocks,
    };
}

/// Decompress and parse a zlib-compressed `RKXFS001` template.
pub fn parseTemplateCompressed(gpa: std.mem.Allocator, compressed: []const u8, max_raw_bytes: usize) !ParsedTemplate {
    const raw = try decompressTemplateWithLimit(gpa, compressed, max_raw_bytes);
    defer gpa.free(raw);
    return try parseTemplateRaw(gpa, raw);
}

/// Stamp `uuid` and `label` onto AG 0 superblock, every backup AG superblock,
/// and the initial clean unmount log record header inside `tpl`.
pub fn stampTemplateBlocks(tpl: *ParsedTemplate, uuid: [16]u8, label: []const u8) !void {
    const sb0_blk = tpl.findBlock(0) orelse return error.MissingSuperblock;
    const sb0_info = try inspectSuperblock(sb0_blk.data[0..XFS_SB_SECTOR_SIZE]);
    if (sb0_info.version != 5) return error.UnsupportedXfsVersion;
    if (sb0_info.block_size != BLOCK_SIZE) return error.UnsupportedBlockSize;
    if (sb0_info.agblocks == 0 or sb0_info.agcount == 0 or sb0_info.agcount > 64) return error.InvalidGeometry;
    if (sb0_info.agblklog == 0 or sb0_info.agblklog >= 32) return error.InvalidGeometry;

    const logstart = std.mem.readInt(u64, sb0_blk.data[XFS_SB_OFF_LOGSTART..][0..8], .big);

    // Stamp sector 0 and every backup AG superblock.
    for (0..sb0_info.agcount) |ag_usize| {
        const ag: u64 = @intCast(ag_usize);
        const sb_blk_idx = std.math.mul(u64, ag, @as(u64, sb0_info.agblocks)) catch return error.InvalidGeometry;
        const blk = tpl.findBlock(sb_blk_idx) orelse return error.MissingSuperblock;
        try stampSuperblock(blk.data[0..XFS_SB_SECTOR_SIZE], uuid, label);
    }

    // Update `h_fs_uuid` (and `h_crc` if non-zero) in the initial unmount log record
    // so Linux XFS log recovery matches the newly stamped `sb_uuid`.
    const shift: u6 = @intCast(sb0_info.agblklog);
    const log_ag = logstart >> shift;
    const log_agbno = logstart & ((@as(u64, 1) << shift) - 1);
    const log_ag_base = std.math.mul(u64, log_ag, @as(u64, sb0_info.agblocks)) catch return error.InvalidGeometry;
    const log_blk_idx = std.math.add(u64, log_ag_base, log_agbno) catch return error.InvalidGeometry;

    if (tpl.findBlock(log_blk_idx)) |log_blk| {
        const lmagic = std.mem.readInt(u32, log_blk.data[0..4], .big);
        if (lmagic == XLOG_HEADER_MAGIC) {
            @memcpy(log_blk.data[XLOG_OFF_FS_UUID..][0..16], &uuid);
            const old_hcrc = std.mem.readInt(u32, log_blk.data[XLOG_OFF_HCRC..][0..4], .little);
            if (old_hcrc != 0) {
                const h_len = std.mem.readInt(u32, log_blk.data[XLOG_OFF_HLEN..][0..4], .big);
                const rec_len = std.math.add(usize, XFS_SB_SECTOR_SIZE, @intCast(h_len)) catch return error.InvalidLogRecord;
                if (rec_len <= BLOCK_SIZE) {
                    const new_hcrc = try computeXfsCrc(log_blk.data[0..rec_len], XLOG_OFF_HCRC);
                    std.mem.writeInt(u32, log_blk.data[XLOG_OFF_HCRC..][0..4], new_hcrc, .little);
                }
            }
        }
    }
}

/// Generate a fresh RFC 4122 version 4 random UUID.
pub fn generateUuidV4(io: std.Io) [16]u8 {
    var uuid: [16]u8 = undefined;
    io.random(&uuid);
    uuid[6] = (uuid[6] & 0x0f) | 0x40;
    uuid[8] = (uuid[8] & 0x3f) | 0x80;
    return uuid;
}

/// Materialize a sparse XFS v5 filesystem image at `out_path` with size `size_mib` MiB
/// (`>= MIN_SIZE_MIB` = 64 MiB), fresh random UUID, and `label` (up to 12 bytes).
/// Only the non-zero template blocks (~84 KiB) are written so the output file stays sparse;
/// the Linux 7.3 guest kernel grows the filesystem online to `size_mib` via `XFS_IOC_FSGROWFSDATA`.
pub fn mkfsXfs(
    gpa: std.mem.Allocator,
    io: std.Io,
    out_path: []const u8,
    size_mib: u32,
    label: []const u8,
) !void {
    const uuid = generateUuidV4(io);
    try mkfsXfsWithUuid(gpa, io, out_path, size_mib, label, uuid);
}

/// Deterministic variant of `mkfsXfs` accepting an explicit 16-byte UUID.
pub fn mkfsXfsWithUuid(
    gpa: std.mem.Allocator,
    io: std.Io,
    out_path: []const u8,
    size_mib: u32,
    label: []const u8,
    uuid: [16]u8,
) !void {
    if (size_mib < MIN_SIZE_MIB) return error.ImageTooSmall;
    if (size_mib > MAX_SIZE_MIB) return error.ImageTooLarge;

    var tpl = try parseTemplateCompressed(gpa, TEMPLATE_COMPRESSED, MAX_TEMPLATE_RAW_BYTES);
    defer tpl.deinit(gpa);

    const total_bytes: u64 = @as(u64, size_mib) * 1024 * 1024;
    if (total_bytes < tpl.template_bytes) return error.ImageTooSmall;

    try stampTemplateBlocks(&tpl, uuid, label);

    if (std.fs.path.dirname(out_path)) |dir_name| {
        if (dir_name.len > 0 and !std.mem.eql(u8, dir_name, "/")) {
            std.Io.Dir.cwd().createDirPath(io, dir_name) catch {};
        }
    }

    var file = try std.Io.Dir.cwd().createFile(io, out_path, .{ .truncate = true, .read = true });
    defer file.close(io);
    try file.setLength(io, total_bytes);

    for (tpl.blocks) |*blk| {
        const byte_off = blk.index * @as(u64, BLOCK_SIZE);
        try file.writePositionalAll(io, &blk.data, byte_off);
    }

    try file.sync(io);
}

// ---- Unit Tests ----

test "embedded XFS v5 template decompresses cleanly and passes CRC checks" {
    const gpa = std.testing.allocator;
    try std.testing.expect(TEMPLATE_COMPRESSED.len > 256);
    try std.testing.expect(TEMPLATE_COMPRESSED.len <= 20 * 1024);

    var tpl = try parseTemplateCompressed(gpa, TEMPLATE_COMPRESSED, MAX_TEMPLATE_RAW_BYTES);
    defer tpl.deinit(gpa);

    try std.testing.expectEqual(BLOCK_SIZE, tpl.block_size);
    try std.testing.expectEqual(@as(u64, 64 * 1024 * 1024), tpl.template_bytes);
    try std.testing.expect(tpl.blocks.len >= 10 and tpl.blocks.len <= 64);

    const sb0 = try inspectSuperblock(tpl.findBlock(0).?.data[0..XFS_SB_SECTOR_SIZE]);
    try std.testing.expectEqual(XFS_SB_MAGIC, sb0.magic);
    try std.testing.expectEqual(@as(u4, 5), sb0.version);
    try std.testing.expectEqual(BLOCK_SIZE, sb0.block_size);
    try std.testing.expectEqual(@as(u32, 2), sb0.agcount);
    try std.testing.expectEqual(@as(u32, 8192), sb0.agblocks); // 32 MiB AGs
    try std.testing.expect(sb0.crc_valid);

    const sb1 = try inspectSuperblock(tpl.findBlock(sb0.agblocks).?.data[0..XFS_SB_SECTOR_SIZE]);
    try std.testing.expectEqual(XFS_SB_MAGIC, sb1.magic);
    try std.testing.expect(sb1.crc_valid);
}

test "mkfsXfs enforces size bounds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_buf, "/tmp/rekernel-test-xfs-bounds-{d}.img", .{std.c.getpid()});
    defer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    try std.testing.expectError(error.ImageTooSmall, mkfsXfs(gpa, io, tmp_path, 0, "small"));
    try std.testing.expectError(error.ImageTooSmall, mkfsXfs(gpa, io, tmp_path, 32, "small"));
    try std.testing.expectError(error.ImageTooSmall, mkfsXfs(gpa, io, tmp_path, 63, "small"));
    try std.testing.expectError(error.ImageTooLarge, mkfsXfs(gpa, io, tmp_path, MAX_SIZE_MIB + 1, "huge"));
}

test "mkfsXfs stamps unique UUIDs, label truncation, META_UUID, log UUID, and valid CRCs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p1_buf: [128]u8 = undefined;
    var p2_buf: [128]u8 = undefined;
    const pid = std.c.getpid();
    const p1_s = try std.fmt.bufPrint(p1_buf[0 .. p1_buf.len - 1], "/tmp/rekernel-test-xfs-1-{d}.img", .{pid});
    p1_buf[p1_s.len] = 0;
    const p1: [:0]const u8 = p1_buf[0..p1_s.len :0];
    const p2_s = try std.fmt.bufPrint(p2_buf[0 .. p2_buf.len - 1], "/tmp/rekernel-test-xfs-2-{d}.img", .{pid});
    p2_buf[p2_s.len] = 0;
    const p2: [:0]const u8 = p2_buf[0..p2_s.len :0];
    defer std.Io.Dir.cwd().deleteFile(io, p1) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, p2) catch {};

    try mkfsXfs(gpa, io, p1, 256, "rekernel-long-label-truncated");
    try mkfsXfs(gpa, io, p2, 64, "short");

    var f1 = try std.Io.Dir.cwd().openFile(io, p1, .{});
    defer f1.close(io);
    try std.testing.expectEqual(@as(u64, 256 * 1024 * 1024), try f1.length(io));

    var f2 = try std.Io.Dir.cwd().openFile(io, p2, .{});
    defer f2.close(io);
    try std.testing.expectEqual(@as(u64, 64 * 1024 * 1024), try f2.length(io));

    var sb1_ag0_buf: [512]u8 = undefined;
    var sb1_ag1_buf: [512]u8 = undefined;
    var sb2_ag0_buf: [512]u8 = undefined;
    _ = try f1.readPositionalAll(io, &sb1_ag0_buf, 0);
    _ = try f1.readPositionalAll(io, &sb1_ag1_buf, 32 * 1024 * 1024);
    _ = try f2.readPositionalAll(io, &sb2_ag0_buf, 0);

    const sb1_0 = try inspectSuperblock(&sb1_ag0_buf);
    const sb1_1 = try inspectSuperblock(&sb1_ag1_buf);
    const sb2_0 = try inspectSuperblock(&sb2_ag0_buf);

    // Valid magic, v5, and Castagnoli CRC32C on both primary and backup superblocks.
    try std.testing.expect(sb1_0.crc_valid);
    try std.testing.expect(sb1_1.crc_valid);
    try std.testing.expect(sb2_0.crc_valid);

    // Distinct random UUIDs across images; identical UUID + META_UUID across AG 0 & AG 1.
    try std.testing.expect(!std.mem.eql(u8, &sb1_0.uuid, &sb2_0.uuid));
    try std.testing.expectEqualSlices(u8, &sb1_0.uuid, &sb1_1.uuid);
    try std.testing.expectEqualSlices(u8, &sb1_0.meta_uuid, &sb1_1.meta_uuid);
    try std.testing.expectEqualSlices(u8, &sb1_0.meta_uuid, &sb2_0.meta_uuid);
    try std.testing.expect((sb1_0.features_incompat & XFS_SB_FEAT_INCOMPAT_META_UUID) != 0);
    try std.testing.expect((sb1_1.features_incompat & XFS_SB_FEAT_INCOMPAT_META_UUID) != 0);

    // Labels stamped accurately (truncated at 12 bytes, NUL-padded for short labels).
    try std.testing.expectEqualStrings("rekernel-lon", sb1_0.labelSlice());
    try std.testing.expectEqualStrings("rekernel-lon", sb1_1.labelSlice());
    try std.testing.expectEqualStrings("short", sb2_0.labelSlice());
    try std.testing.expectEqual(@as(u8, 0), sb2_0.fname[5]);

    // Unmount log record UUID matches stamped sb_uuid.
    const logstart = std.mem.readInt(u64, sb1_ag0_buf[XFS_SB_OFF_LOGSTART..][0..8], .big);
    const shift: u6 = @intCast(sb1_0.agblklog);
    const log_blk = (logstart >> shift) * sb1_0.agblocks + (logstart & ((@as(u64, 1) << shift) - 1));
    var log_hdr: [512]u8 = undefined;
    _ = try f1.readPositionalAll(io, &log_hdr, log_blk * BLOCK_SIZE);
    try std.testing.expectEqual(XLOG_HEADER_MAGIC, std.mem.readInt(u32, log_hdr[0..4], .big));
    try std.testing.expectEqualSlices(u8, &sb1_0.uuid, log_hdr[XLOG_OFF_FS_UUID..][0..16]);

    // Output file is sparse: physical allocated blocks << 256 MiB logical size.
    const allocated_bytes: u64 = blk: {
        const p1_z: [:0]const u8 = p1;
        if (@import("builtin").os.tag == .linux) {
            var stx: std.os.linux.Statx = undefined;
            const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, p1_z.ptr, 0, .{ .BLOCKS = true }, &stx);
            try std.testing.expectEqual(@as(usize, 0), rc);
            break :blk stx.blocks * 512;
        } else {
            var st_buf: std.c.Stat = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.stat(p1_z.ptr, &st_buf));
            break :blk @intCast(st_buf.blocks * 512);
        }
    };
    try std.testing.expect(allocated_bytes < 4 * 1024 * 1024);

    // Tail area beyond template (e.g. at 200 MiB) must read back as zero hole.
    var hole: [4096]u8 = undefined;
    _ = try f1.readPositionalAll(io, &hole, 200 * 1024 * 1024);
    for (hole) |b| try std.testing.expectEqual(@as(u8, 0), b);
}

test "stampSuperblock rejects corrupted CRC detection after bit flip" {
    const gpa = std.testing.allocator;
    var tpl = try parseTemplateCompressed(gpa, TEMPLATE_COMPRESSED, MAX_TEMPLATE_RAW_BYTES);
    defer tpl.deinit(gpa);

    var sb: [512]u8 = tpl.findBlock(0).?.data[0..512].*;
    const uuid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    try stampSuperblock(&sb, uuid, "crc-check");
    try std.testing.expect(verifyXfsCrc(&sb, XFS_SB_OFF_CRC));

    sb[108] ^= 0x01;
    try std.testing.expect(!verifyXfsCrc(&sb, XFS_SB_OFF_CRC));
}
