// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Coverage-guided fuzz targets for every untrusted-input parser, binary
// rewriter, archive codec, snapshot encoder/decoder, and host wire/policy
// evaluator in the rekernel toolchain.
//
// Run corpus replay deterministically:
//   zig build test
// Run coverage-guided fuzzing (bounded or continuous):
//   zig build fuzz --fuzz=50K
//   zig build fuzz --fuzz

const std = @import("std");
const spec = @import("spec.zig");
const cpio = @import("cpio.zig");
const snapshot = @import("snapshot.zig");
const wasm = @import("wasm.zig");
const wasm_codec = @import("wasm_codec.zig");
const wasm_obj = @import("wasm_obj.zig");
const vsock = @import("vsock.zig");
const xfs = @import("xfs.zig");
const host = @import("host");
const cluster_wire = host.cluster_wire;
const display_wire = host.display_wire;
const host_wire = host.host_wire;
const kwnet_broker = host.kwnet_broker;

fn seedSlice(comptime data: []const u8) []const u8 {
    return comptime blk: {
        var out: [4 + data.len]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
        @memcpy(out[4..], data);
        const final = out;
        break :blk &final;
    };
}

// ---- 1. Declarative manifest & CLI spec parsers ----

fn fuzzSpecOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    if (spec.parseSpecJson(a, input)) |parsed| {
        try std.testing.expect(parsed.memory_mib >= 16);
        for (parsed.ports.items) |ps| {
            try std.testing.expect(ps.host_port > 0 and ps.guest_port > 0);
        }
    } else |_| {}

    if (spec.parsePortSpec(input)) |ps| {
        try std.testing.expect(ps.host_port > 0 and ps.guest_port > 0);
    } else |_| {}

    if (spec.parseEnvArg(input)) |ev| {
        try std.testing.expect(ev.key.len > 0);
    } else |_| {}

    if (spec.parseAssetArg(input)) |as| {
        try std.testing.expect(as.src.len > 0 and as.dest.len > 0);
    } else |_| {}
}

test "fuzz spec manifest and CLI parsers" {
    try std.testing.fuzz({}, fuzzSpecOne, .{
        .corpus = &.{
            seedSlice("{\"name\":\"app\",\"memoryMiB\":128,\"ports\":[\"8080:80/tcp\"],\"apps\":[{\"path\":\"/bin/a.o\"}]}"),
            seedSlice("{\"memoryMiB\":4}"),
            seedSlice("5432"),
            seedSlice("18080:8080/tcp"),
            seedSlice("KEY=VAL=UE"),
            seedSlice("/host/path:/guest/path"),
            seedSlice(""),
        },
    });
}

// ---- 2. SVR4 newc CPIO, gzip decompression, path normalization & overlay ----

const valid_cpio_seed =
    "07070100000001000081a40000000000000000000000010000000000000005000000000000000000000000000000000000000600000000" ++
    "a.txt\x00\x00\x00hello\x00\x00\x00" ++
    "07070100000002000000000000000000000000000000010000000000000000000000000000000000000000000000000000000b00000000" ++
    "TRAILER!!!\x00\x00\x00\x00";

fn fuzzCpioOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Path normalization must never panic, leave leading/trailing slashes,
    // allow `..` traversal, or contain embedded NUL bytes.
    const norm = try cpio.normalizeCpioPath(a, input);
    if (norm.len > 0) {
        try std.testing.expect(norm[0] != '/');
        try std.testing.expect(norm[norm.len - 1] != '/');
        try std.testing.expect(std.mem.indexOfScalar(u8, norm, 0) == null);
        var segs = std.mem.splitScalar(u8, norm, '/');
        while (segs.next()) |seg| {
            try std.testing.expect(!std.mem.eql(u8, seg, ".."));
            try std.testing.expect(!std.mem.eql(u8, seg, "."));
        }
    }

    // Untrusted CPIO / gzip archive reader + round-trip invariant (1 MiB fuzz cap).
    if (cpio.readCpioWithLimit(a, input, 1024 * 1024)) |entries| {
        if (entries.len <= 256) {
            const reencoded = try cpio.writeCpio(a, entries);
            const reparsed = try cpio.readCpioWithLimit(a, reencoded, 1024 * 1024);
            try std.testing.expectEqual(entries.len, reparsed.len);
        }
    } else |_| {}

    var ov = cpio.RootfsOverlay.init(a);
    if (cpio.readCpioWithLimit(a, input, 1024 * 1024)) |entries| {
        for (entries) |e| try ov.map.put(a, e.path, e);
        if (ov.count() <= 128) {
            const out_cpio = try ov.toCpio(a);
            try std.testing.expect(out_cpio.len >= 110);
        }
    } else |_| {}
}

test "fuzz cpio reader, gzip, path normalization, and overlay round-trip" {
    try std.testing.fuzz({}, fuzzCpioOne, .{
        .corpus = &.{
            seedSlice(valid_cpio_seed),
            seedSlice("/etc//../foo/./bar/"),
            seedSlice("\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\x03\x00\x00\x00\x00\x00\x00\x00\x00\x00"),
            seedSlice("070701ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"),
            seedSlice(""),
        },
    });
}

// ---- 3. Wasm binary parser, snapshot rewriter, data stripper, raw snapshot ----

const minimal_wasm_seed = "\x00asm\x01\x00\x00\x00" ++
    "\x01\x04\x01\x60\x00\x00" ++ // Type: () -> ()
    "\x03\x02\x01\x00" ++ // Function: 1 func of type 0
    "\x07\x0d\x01\x09kw_resume\x00\x00" ++ // Export: kw_resume
    "\x08\x01\x00" ++ // Start: func 0
    "\x0a\x04\x01\x02\x00\x0b"; // Code: empty body

/// That `module` is one, as far as its sections go.
fn expectSections(module: []const u8) !void {
    try std.testing.expectStringStartsWith(module, wasm_codec.header);
    var r: wasm_codec.Reader = .{ .buf = module, .pos = wasm_codec.header.len };
    while (!r.atEnd()) {
        _ = try r.byte();
        _ = try r.name();
    }
}

fn fuzzWasmOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    _ = wasm.readCustomSection(input, "unkernel.initrd");
    if (snapshot.withoutStart(a, input)) |started| try expectSections(started) else |_| {}
    if (snapshot.Raw.parse(input)) |raw| try std.testing.expect(raw.memory.len <= input.len) else |_| {}
}

test "fuzz what reads a module, and the memory of a machine that started" {
    try std.testing.fuzz({}, fuzzWasmOne, .{
        .corpus = &.{
            seedSlice(minimal_wasm_seed),
            seedSlice("\x00asm\x01\x00\x00\x00\x07\x05\xff\xff\xff\xff\x0f"),
            seedSlice("\x00asm\x01\x00\x00\x00\x00\xff\xff\xff\xff\xff\xff\xff\xff\x7f"),
            seedSlice("RKRAW001\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"),
            seedSlice(""),
        },
    });
}

// ---- 4. Relocatable Wasm64 object localizer & symbol inspector ----

const minimal_reloc_obj_seed =
    "\x00asm\x01\x00\x00\x00" ++
    "\x01\x05\x01\x60\x00\x01\x7f" ++ // Type: () -> i32
    "\x03\x03\x02\x00\x00" ++ // Function: 2 funcs
    "\x00\x1c" ++ // Custom section (len=28)
    "\x07linking" ++ // name="linking"
    "\x02" ++ // version=2
    "\x08\x11" ++ // LINKING_SYMBOL_TABLE (len=17)
    "\x02" ++ // count=2
    "\x00\x00\x00\x04main" ++ // func 0 "main"
    "\x00\x00\x01\x06helper"; // func 1 "helper"

fn fuzzWasmObjOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    _ = wasm_obj.inspectRelocatableObject(a, input) catch {};

    const renames = [_]wasm_obj.RenamePair{.{ .from = "main", .to = "kw_prog_fuzz_main" }};
    if (wasm_obj.localizeWasmObject(a, input, .{
        .keep = &.{"kw_unikernel_entry"},
        .renames = &renames,
    })) |res| {
        // Output must remain structurally parseable.
        try expectSections(res.bytes);
        _ = try wasm_obj.inspectRelocatableObject(a, res.bytes);
    } else |_| {}
}

test "fuzz relocatable wasm64 object localizer and inspector" {
    try std.testing.fuzz({}, fuzzWasmObjOne, .{
        .corpus = &.{
            seedSlice(minimal_reloc_obj_seed),
            seedSlice("\x00asm\x01\x00\x00\x00\x01\x06\xff\xff\xff\xff\x0f\x60"),
            seedSlice("\x00asm\x01\x00\x00\x00\x00\x0d\x07linking\x02\x08\x02\x05\x00"),
            seedSlice(""),
        },
    });
}

// ---- 5. LZ4 codec + RKSNAP01 encode/restore round-trip ----

fn fuzzLz4AndSnapOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [8192]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // A) Untrusted compressed input into the host's LZ4 decoder must never panic or OOB.
    var dst: [4096]u8 = @splat(0);
    _ = host_wire.lz4DecompressSafe(input, &dst);

    // B) Untrusted RKSNAP01 blob into host runtime restore must never panic or OOB.
    var snap_mem: [8192]u8 = @splat(0);
    _ = host_wire.applyRksnap01ToBuf(input, &snap_mem);

    // C) Compress arbitrary input -> the decoder reproduces exact bytes!
    if (try snapshot.compress(a, input)) |block| {
        try std.testing.expect(block.len < input.len);
        const out = try a.alloc(u8, input.len);
        @memset(out, 0);
        try std.testing.expect(host_wire.lz4DecompressSafe(block, out));
        try std.testing.expectEqualSlices(u8, input, out);
    }

    // D) End-to-end RKSNAP01 encode (pack-time) -> applyRksnap01ToBuf (boot-time) round-trip!
    if (input.len > 0) {
        const padded_len = ((input.len + 4095) / 4096) * 4096;
        const page_mem = try a.alloc(u8, padded_len);
        @memset(page_mem, 0);
        @memcpy(page_mem[0..input.len], input);

        const encoded = try snapshot.encode(a, .{ .memory = page_mem, .monotonic_ns = 123456789 });
        const restored = try a.alloc(u8, padded_len);
        @memset(restored, 0);
        const hdr = host_wire.applyRksnap01ToBuf(encoded, restored);
        try std.testing.expect(hdr != null);
        try std.testing.expectEqual(@as(u64, 123456789), hdr.?.mono_ns);
        try std.testing.expectEqualSlices(u8, page_mem, restored);
    }
}

test "fuzz LZ4 codec and RKSNAP01 snapshot encode/restore" {
    try std.testing.fuzz({}, fuzzLz4AndSnapOne, .{
        .corpus = &.{
            seedSlice("RKSNAP01\x01\x00\x00\x00\x01\x00\x00\x00\x00\x10\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"),
            seedSlice("\xf0\xff\xff\xff\xff\xff\x01\x00\x0f\xff\xff"),
            seedSlice("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"),
            seedSlice("\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"),
            seedSlice(""),
        },
    });
}

// ---- 6. Host runtime wire parsers: vsock header, egress policy, ports ----

fn fuzzHostWireOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [2048]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    // A) Vsock 44-byte header decode/encode lossless round-trip + frame validation.
    if (input.len >= vsock.header_size) {
        const hdr = vsock.decodeHeader(input[0..vsock.header_size]);
        var reenc: [vsock.header_size]u8 = undefined;
        vsock.encodeHeader(hdr, &reenc);
        try std.testing.expectEqualSlices(u8, input[0..vsock.header_size], &reenc);
        if (host_wire.validateVsockFrame(input)) {
            try std.testing.expectEqual(@as(usize, hdr.len), input.len - vsock.header_size);
            try std.testing.expectEqual(@as(u16, 1), hdr.type);
            try std.testing.expect(std.enums.tagName(vsock.Operation, hdr.op) != null);
        }
    } else {
        try std.testing.expect(!host_wire.validateVsockFrame(input));
    }

    // B) Port mapping parsers.
    if (host_wire.parsePortSpec(input)) |pm| {
        try std.testing.expect(pm.host_port > 0 and pm.guest_port > 0);
    }
    var ports: [host_wire.MAX_PORT_MAPPINGS]host_wire.PortMapping = @splat(.{});
    var pcount: usize = 0;
    host_wire.parseEmbeddedPorts(input, &ports, &pcount);
    try std.testing.expect(pcount <= host_wire.MAX_PORT_MAPPINGS);

    // C) IPv4 parser.
    _ = host_wire.parseIpv4Bytes(input);

    // D) Egress broker policy invariants (CRITICAL SECURITY BOUNDARY!).
    if (input.len >= 41) {
        var req: host_wire.EgressReq = .{
            .af = if ((input[0] & 1) == 0) 2 else 10,
            .sock_type = if ((input[1] & 1) == 0) 1 else 2,
            .nonblock = input[2] & 1,
            .port_be = std.mem.readInt(u16, input[3..5], .little),
            .addr = input[5..21].*,
        };
        const rule: host_wire.EgressRule = .{
            .af = if ((input[21] & 1) == 0) 2 else 10,
            .prefix_len = input[22], // intentionally arbitrary 0..255 to stress clamping!
            .port_be = std.mem.readInt(u16, input[23..25], .little),
            .addr = input[25..41].*,
        };
        const empty_rules: []const host_wire.EgressRule = &.{};
        const single_rule = [_]host_wire.EgressRule{rule};

        // Invariant 1: Allowlist active with 0 resolved rules MUST ALWAYS FAIL CLOSED.
        try std.testing.expect(!host_wire.egressAllowed(true, empty_rules, &req));
        // Invariant 2: Default-allow (has_allowlist=false) MUST ALWAYS allow.
        try std.testing.expect(host_wire.egressAllowed(false, empty_rules, &req));
        // Invariant 3: Address family mismatch MUST NEVER match.
        if (rule.af != req.af) {
            try std.testing.expect(!host_wire.egressAllowed(true, &single_rule, &req));
        }
        // Invariant 4: Explicit rule port mismatch MUST NEVER match.
        if (rule.port_be != 0 and rule.port_be != req.port_be) {
            try std.testing.expect(!host_wire.egressAllowed(true, &single_rule, &req));
        }
        // Invariant 5: Exact /32 (or /128) match on same AF and port MUST match.
        const exact_rule: host_wire.EgressRule = .{
            .af = req.af,
            .prefix_len = if (req.af == 2) 32 else 128,
            .port_be = req.port_be,
            .addr = req.addr,
        };
        try std.testing.expect(host_wire.egressAllowed(true, &.{exact_rule}, &req));
        _ = host_wire.egressPrefixMatch(rule.addr, req.addr, rule.prefix_len);
    }
}

test "fuzz host wire parsers, vsock header, and egress policy" {
    try std.testing.fuzz({}, fuzzHostWireOne, .{
        .corpus = &.{
            seedSlice("8080:80/tcp,5432,12345:5432"),
            seedSlice("192.168.1.1"),
            seedSlice("\x02\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\xfe\x03\x00\x00\x00\x00\x00\x00\x01\x00\x01\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\x00\x00\x00"),
            seedSlice(""),
        },
    });
}

// ---- 7. XFS v5 sparse template parser, superblock/log stamper & Castagnoli CRC32C ----

fn fuzzXfsOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [8192]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Derive arbitrary UUID and label from fuzz input.
    var uuid: [16]u8 = @splat(0x5a);
    const ucopy = @min(input.len, uuid.len);
    @memcpy(uuid[0..ucopy], input[0..ucopy]);
    const label = if (input.len > 16) input[16..@min(input.len, 36)] else input;

    // A) Untrusted raw RKXFS001 template parser + stamper.
    if (xfs.parseTemplateRaw(a, input)) |parsed_const| {
        var parsed = parsed_const;
        if (xfs.stampTemplateBlocks(&parsed, uuid, label)) |_| {
            const sb0 = try xfs.inspectSuperblock(parsed.findBlock(0).?.data[0..xfs.XFS_SB_SECTOR_SIZE]);
            try std.testing.expect(sb0.crc_valid);
            try std.testing.expectEqualSlices(u8, &uuid, &sb0.uuid);
        } else |_| {}
    } else |_| {}

    // B) Untrusted zlib-compressed RKXFS001 template parser + stamper (512 KiB cap).
    if (xfs.parseTemplateCompressed(a, input, 512 * 1024)) |parsed_const| {
        var parsed = parsed_const;
        if (xfs.stampTemplateBlocks(&parsed, uuid, label)) |_| {
            const sb0 = try xfs.inspectSuperblock(parsed.findBlock(0).?.data[0..xfs.XFS_SB_SECTOR_SIZE]);
            try std.testing.expect(sb0.crc_valid);
            try std.testing.expectEqualSlices(u8, &uuid, &sb0.uuid);
            try std.testing.expect((sb0.features_incompat & xfs.XFS_SB_FEAT_INCOMPAT_META_UUID) != 0);
        } else |_| {}
    } else |_| {}

    // C) Untrusted 512-byte superblock inspector & in-place stamper invariants.
    _ = xfs.inspectSuperblock(input) catch {};
    if (input.len >= xfs.XFS_SB_SECTOR_SIZE) {
        var sb: [xfs.XFS_SB_SECTOR_SIZE]u8 = input[0..xfs.XFS_SB_SECTOR_SIZE].*;
        if (xfs.stampSuperblock(&sb, uuid, label)) |_| {
            const info = try xfs.inspectSuperblock(&sb);
            try std.testing.expect(info.crc_valid);
            try std.testing.expectEqualSlices(u8, &uuid, &info.uuid);
            try std.testing.expect((info.features_incompat & xfs.XFS_SB_FEAT_INCOMPAT_META_UUID) != 0);
            const clean = if (std.mem.indexOfScalar(u8, label, 0)) |nul| label[0..nul] else label;
            const exp = clean[0..@min(clean.len, xfs.XFS_SB_FNAME_LEN)];
            try std.testing.expectEqualStrings(exp, info.labelSlice());
        } else |_| {}
    }

    // D) Castagnoli CRC32C bit-flip sensitivity invariant.
    if (input.len >= 8) {
        const mut = try a.dupe(u8, input);
        const crc_off: usize = @as(usize, input[0]) % (mut.len - 4);
        const crc = try xfs.computeXfsCrc(mut, crc_off);
        std.mem.writeInt(u32, mut[crc_off..][0..4], crc, .little);
        try std.testing.expect(xfs.verifyXfsCrc(mut, crc_off));
        const flip_idx: usize = if (crc_off > 0) 0 else crc_off + 4;
        mut[flip_idx] ^= 0x80;
        try std.testing.expect(!xfs.verifyXfsCrc(mut, crc_off));
    }
}

test "fuzz XFS template parser, superblock stamper, and Castagnoli CRC32C" {
    try std.testing.fuzz({}, fuzzXfsOne, .{
        .corpus = &.{
            seedSlice(xfs.TEMPLATE_COMPRESSED),
            seedSlice("RKXFS001\x01\x00\x00\x00\x00\x10\x00\x00\x00\x00\x00\x04\x00\x00\x00\x00\xff\xff\xff\xff\x00\x00\x00\x00"),
            seedSlice("RKXFS001\x01\x00\x00\x00\x00\x10\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00"),
            seedSlice("XFSB\x00\x00\x10\x00"),
            seedSlice(""),
        },
    });
}

// ---- 8. Messages between the nodes of a cluster ----

fn fuzzClusterOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    if (input.len >= @sizeOf(cluster_wire.Hello)) {
        const hello = std.mem.bytesToValue(cluster_wire.Hello, input[0..@sizeOf(cluster_wire.Hello)]);
        if (hello.isValid()) try std.testing.expect(hello.nodes <= cluster_wire.max_nodes and hello.node < hello.nodes);
    }
    if (input.len >= @sizeOf(cluster_wire.FrameHeader)) {
        const header = std.mem.bytesToValue(cluster_wire.FrameHeader, input[0..@sizeOf(cluster_wire.FrameHeader)]);
        if (header.isValid()) try std.testing.expect(header.len <= cluster_wire.max_frame);
    }
    if (input.len >= cluster_wire.ethernet_header) switch (cluster_wire.destination(input[0..cluster_wire.ethernet_header], 8)) {
        .node => |node| {
            try std.testing.expect(node < 8);
            try std.testing.expectEqualSlices(u8, input[0..6], &cluster_wire.deviceAddress(node));
        },
        .all, .nobody => {},
    };
}

test "fuzz the messages between the nodes of a cluster" {
    try std.testing.fuzz({}, fuzzClusterOne, .{
        .corpus = &.{
            seedSlice(std.mem.asBytes(&cluster_wire.Hello{ .nodes = 3 })),
            seedSlice(std.mem.asBytes(&cluster_wire.FrameHeader{ .len = 60 })),
            seedSlice(&cluster_wire.deviceAddress(2) ++ cluster_wire.deviceAddress(1) ++ [2]u8{ 8, 0 }),
            seedSlice(""),
        },
    });
}

test "display_wire parses modes, validates fb_attach bounds, maps macOS keycodes, and encodes PNG" {
    const def = display_wire.parseDisplaySpec("") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1024), def.width);
    try std.testing.expectEqual(@as(u32, 768), def.height);
    const custom = display_wire.parseDisplaySpec("1280x800@144") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1280), custom.width);
    try std.testing.expectEqual(@as(u32, 800), custom.height);
    try std.testing.expectEqual(@as(u32, 144), custom.dpi);
    try std.testing.expect(display_wire.parseDisplaySpec("10x10") == null);
    try std.testing.expect(display_wire.parseDisplaySpec("bogus") == null);

    // Valid XRGB8888 640x480 framebuffer inside 256 MiB RAM
    const mem_sz: u64 = 256 * 1024 * 1024;
    const total = display_wire.validateFbAttach(0x100000, 640, 480, 640 * 4, display_wire.FOURCC_XRGB8888, mem_sz) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 640 * 480 * 4), total);
    // Reject bad fourcc, unaligned pixels, overflow past SHM cap or RAM
    try std.testing.expect(display_wire.validateFbAttach(0x100000, 640, 480, 640 * 4, 0x12345678, mem_sz) == null);
    try std.testing.expect(display_wire.validateFbAttach(0x100001, 640, 480, 640 * 4, display_wire.FOURCC_XRGB8888, mem_sz) == null);
    try std.testing.expect(display_wire.validateFbAttach(0x100000, 2048, 2048, 2048 * 4, display_wire.FOURCC_XRGB8888, mem_sz) == null);
    try std.testing.expect(display_wire.validateFbAttach(mem_sz - 16, 640, 480, 640 * 4, display_wire.FOURCC_XRGB8888, mem_sz) == null);

    // Keycode spot checks (macOS Carbon -> Linux evdev)
    try std.testing.expectEqual(@as(u16, 30), display_wire.macKeyCodeToLinux(0x00)); // A
    try std.testing.expectEqual(@as(u16, 28), display_wire.macKeyCodeToLinux(0x24)); // Return
    try std.testing.expectEqual(@as(u16, 1), display_wire.macKeyCodeToLinux(0x35)); // Escape
    try std.testing.expectEqual(@as(u16, 103), display_wire.macKeyCodeToLinux(0x7E)); // UpArrow

    // Pure-Zig PNG writer produces a valid PNG header + IHDR + IDAT + IEND
    var pipe_fds: [2]std.c.fd_t = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&pipe_fds));
    defer {
        _ = std.c.close(pipe_fds[0]);
        _ = std.c.close(pipe_fds[1]);
    }
    var fb: [4 * 4 * 4]u8 = @splat(0x7f);
    try std.testing.expect(display_wire.writeFramebufferPngFd(pipe_fds[1], &fb, 4, 4, 16));
    var png_buf: [256]u8 = undefined;
    const nr = std.c.read(pipe_fds[0], &png_buf, png_buf.len);
    try std.testing.expect(nr > 64);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a }, png_buf[0..8]);
}

test "kwnet_broker checksum and DNS QNAME parser handle valid and malformed inputs" {
    // RFC 1071 IPv4 header checksum example
    const hdr = [_]u8{ 0x45, 0x00, 0x00, 0x73, 0x00, 0x00, 0x40, 0x00, 0x40, 0x11, 0x00, 0x00, 0xc0, 0xa8, 0x00, 0x01, 0xc0, 0xa8, 0x00, 0xc7 };
    try std.testing.expectEqual(@as(u16, 0xb861), kwnet_broker.ipv4Checksum(&hdr));

    // DNS QNAME "deb.debian.org"
    const dns_pkt = "\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03deb\x06debian\x03org\x00\x00\x01\x00\x01";
    var out: [256]u8 = @splat(0);
    const parsed = kwnet_broker.parseDnsQname(dns_pkt, 12, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("deb.debian.org", out[0..parsed.len]);

    // Compression pointer loop must terminate and return null
    const bad_loop = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xc0\x0c";
    try std.testing.expect(kwnet_broker.parseDnsQname(bad_loop, 12, &out) == null);

    // PolicyCtx: --allow-host domain:port must preserve port restriction on recordDns and fail closed
    const specs_port = [_][*:0]const u8{"example.com:443"};
    var pol = kwnet_broker.PolicyCtx.initWithResolve(&specs_port, false);
    try std.testing.expect(pol.isDomainAllowed("example.com"));
    try std.testing.expect(pol.isDomainAllowed("EXAMPLE.COM."));
    try std.testing.expect(!pol.isDomainAllowed("evil.com"));
    pol.recordDns(.{ 93, 184, 216, 34 }, "example.com.");
    try std.testing.expectEqual([4]u8{ 93, 184, 216, 34 }, pol.destination(.{ 93, 184, 216, 34 }, 443));
    try std.testing.expectEqual(null, pol.destination(.{ 93, 184, 216, 34 }, 80));
    // The virtual subnet 10.0.2.0/24 and the host's loopback 127.0.0.0/8 are always denied
    try std.testing.expectEqual(null, pol.destination(.{ 127, 0, 0, 1 }, 443));
    try std.testing.expectEqual(null, pol.destination(.{ 10, 0, 2, 2 }, 443));

    // The gateway is the host itself, for a rule that is for just that address
    const open = kwnet_broker.PolicyCtx.initWithResolve(&.{}, false);
    try std.testing.expectEqual([4]u8{ 1, 1, 1, 1 }, open.destination(.{ 1, 1, 1, 1 }, 443));
    try std.testing.expectEqual(null, open.destination(.{ 10, 0, 2, 2 }, 443));
    // Without --allow-host, cloud metadata (169.254.169.254) and private/CGNAT networks are blocked
    try std.testing.expectEqual(null, open.destination(.{ 169, 254, 169, 254 }, 80));
    try std.testing.expectEqual(null, open.destination(.{ 10, 1, 2, 3 }, 443));
    try std.testing.expectEqual(null, open.destination(.{ 172, 16, 0, 1 }, 443));
    try std.testing.expectEqual(null, open.destination(.{ 192, 168, 1, 1 }, 443));
    try std.testing.expectEqual(null, open.destination(.{ 100, 64, 0, 1 }, 443));
    const wide = kwnet_broker.PolicyCtx.initWithResolve(&.{"10.0.0.0/8"}, false);
    try std.testing.expectEqual([4]u8{ 10, 1, 2, 3 }, wide.destination(.{ 10, 1, 2, 3 }, 443));
    try std.testing.expectEqual(null, wide.destination(.{ 10, 0, 2, 2 }, 443));
    const named = kwnet_broker.PolicyCtx.initWithResolve(&.{"10.0.2.2:5432"}, false);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, named.destination(.{ 10, 0, 2, 2 }, 5432));
    try std.testing.expectEqual(null, named.destination(.{ 10, 0, 2, 2 }, 5433));
    try std.testing.expectEqual(null, named.destination(.{ 10, 0, 2, 3 }, 5432));
    // Not for a name whose address it is, as whoever answers for the name says that, nor for all ports at once
    pol.recordDns(.{ 10, 0, 2, 2 }, "example.com");
    try std.testing.expectEqual(null, pol.destination(.{ 10, 0, 2, 2 }, 443));
    // DNS rebinding to metadata or private networks must also be rejected
    pol.recordDns(.{ 169, 254, 169, 254 }, "example.com");
    pol.recordDns(.{ 192, 168, 1, 1 }, "example.com");
    pol.recordDns(.{ 10, 1, 2, 3 }, "example.com");
    try std.testing.expectEqual(null, pol.destination(.{ 169, 254, 169, 254 }, 443));
    try std.testing.expectEqual(null, pol.destination(.{ 192, 168, 1, 1 }, 443));
    try std.testing.expectEqual(null, pol.destination(.{ 10, 1, 2, 3 }, 443));
    try std.testing.expect(!kwnet_broker.PolicyCtx.isRule("10.0.2.2"));
    try std.testing.expect(!kwnet_broker.PolicyCtx.isRule("10.0.2.2/32"));
    const whole = kwnet_broker.PolicyCtx.initWithResolve(&.{"10.0.2.2"}, false);
    try std.testing.expectEqual(null, whole.destination(.{ 10, 0, 2, 2 }, 5432));
    for ([_][]const u8{ "10.0.2.2:1", "10.0.0.0/8", "example.com", "1.1.1.1", "[bad" }) |text| try std.testing.expect(kwnet_broker.PolicyCtx.isRule(text));
    for ([_][]const u8{ "", ":bad", "example.com:x", "10.0.0.0/x" }) |text| try std.testing.expect(!kwnet_broker.PolicyCtx.isRule(text));

    // Invalid --allow-host spec must fail closed
    const specs_bad = [_][*:0]const u8{":bad"};
    const pol_bad = kwnet_broker.PolicyCtx.initWithResolve(&specs_bad, false);
    try std.testing.expect(!pol_bad.isDomainAllowed("example.com"));
    try std.testing.expectEqual(null, pol_bad.destination(.{ 1, 1, 1, 1 }, 443));

    // Regression (#5876): malformed custom section with unterminated LEB128 name length must return null, not underflow
    const bad_wasm = "\x00asm\x01\x00\x00\x00\x00\x01\x80\x00\x00";
    try std.testing.expect(wasm.readCustomSection(bad_wasm, "unkernel.initrd") == null);
}
