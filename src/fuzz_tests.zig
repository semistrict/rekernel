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
const wasm = @import("wasm.zig");
const wasm_obj = @import("wasm_obj.zig");
const vsock = @import("vsock.zig");
const xfs = @import("xfs.zig");
const a64_aot = @import("a64_aot");
const a64_step = @import("a64_step");
const display_wire = @import("display_wire");
const kwnet_broker = @import("kwnet_broker");
const host_wire = kwnet_broker.wire;
const jit_canon = @import("jit_canon");
const jit_cache = @import("jit_cache.zig");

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

fn fuzzWasmOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    _ = wasm.inspectWasm(input) catch {};

    if (wasm.rewriteWasmForSnapshotOpts(a, input, false)) |rewritten| {
        try std.testing.expect(rewritten.len >= 8);
        try std.testing.expectEqualStrings("\x00asm", rewritten[0..4]);
        _ = wasm.inspectWasm(rewritten) catch {};
    } else |_| {}

    if (wasm.rewriteWasmForSnapshotOpts(a, input, true)) |rewritten| {
        try std.testing.expect(rewritten.len >= 8);
        try std.testing.expectEqualStrings("\x00asm", rewritten[0..4]);
        _ = wasm.inspectWasm(rewritten) catch {};
    } else |_| {}

    if (wasm.stripDataSections(a, input)) |stripped| {
        try std.testing.expect(stripped.len >= 8);
        _ = wasm.inspectWasm(stripped) catch {};
    } else |_| {}

    if (wasm.parseRawSnapshot(a, input)) |snap| {
        try std.testing.expect(snap.memory.len <= input.len);
    } else |_| {}
}

test "fuzz wasm binary inspector, snapshot rewriter, and raw snapshot parser" {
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
    inline for (.{ false, true }) |tag_cow| {
        if (wasm_obj.localizeWasmObject(a, input, .{
            .keep = &.{"kw_unikernel_entry"},
            .renames = &renames,
            .tag_user_cow_segments = tag_cow,
        })) |res| {
            try std.testing.expect(res.bytes.len >= 8);
            try std.testing.expectEqualStrings("\x00asm", res.bytes[0..4]);
            // Output must remain structurally parseable.
            _ = try wasm.inspectWasm(res.bytes);
            _ = try wasm_obj.inspectRelocatableObject(a, res.bytes);
        } else |_| {}
    }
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

// ---- 5. LZ4 differential codec + RKSNAP01 encode/restore round-trip ----

fn fuzzLz4AndSnapOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [8192]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // A) Untrusted compressed input into BOTH LZ4 decoders must never panic or OOB.
    var dst_a: [4096]u8 = @splat(0);
    var dst_b: [4096]u8 = @splat(0);
    _ = wasm.lz4DecompressBlock(input, &dst_a) catch {};
    _ = host_wire.lz4DecompressSafe(input, &dst_b);

    // B) Untrusted RKSNAP01 blob into host runtime restore must never panic or OOB.
    var snap_mem: [8192]u8 = @splat(0);
    _ = host_wire.applyRksnap01ToBuf(input, &snap_mem);

    // C) Differential round-trip: compress arbitrary input -> both decoders reproduce exact bytes!
    if (try wasm.lz4CompressBlock(a, input)) |comp| {
        const out_a = try a.alloc(u8, input.len);
        const n_a = try wasm.lz4DecompressBlock(comp, out_a);
        try std.testing.expectEqual(input.len, n_a);
        try std.testing.expectEqualSlices(u8, input, out_a);

        const out_b = try a.alloc(u8, input.len);
        @memset(out_b, 0);
        try std.testing.expect(host_wire.lz4DecompressSafe(comp, out_b));
        try std.testing.expectEqualSlices(u8, input, out_b);
    }

    // D) End-to-end RKSNAP01 encode (pack-time) -> applyRksnap01ToBuf (boot-time) round-trip!
    if (input.len > 0) {
        const padded_len = ((input.len + 4095) / 4096) * 4096;
        const page_mem = try a.alloc(u8, padded_len);
        @memset(page_mem, 0);
        @memcpy(page_mem[0..input.len], input);

        const encoded = try wasm.encodeSnapshotBlob(a, page_mem, 123456789);
        const restored = try a.alloc(u8, padded_len);
        @memset(restored, 0);
        const hdr = host_wire.applyRksnap01ToBuf(encoded.blob, restored);
        try std.testing.expect(hdr != null);
        try std.testing.expectEqual(@as(u64, 123456789), hdr.?.mono_ns);
        try std.testing.expectEqualSlices(u8, page_mem, restored);
    }
}

test "fuzz LZ4 differential codec and RKSNAP01 snapshot encode/restore" {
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

// ---- 6. Host runtime wire parsers: vsock header, egress policy, resolv.conf, ports ----

fn fuzzHostWireOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [2048]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    // A) Vsock 44-byte header decode/encode lossless round-trip + frame validation.
    if (input.len >= vsock.VSOCK_HEADER_SIZE) {
        const hdr = vsock.decodeHeader(input[0..vsock.VSOCK_HEADER_SIZE]);
        var reenc: [vsock.VSOCK_HEADER_SIZE]u8 = undefined;
        vsock.encodeHeader(hdr, &reenc);
        try std.testing.expectEqualSlices(u8, input[0..vsock.VSOCK_HEADER_SIZE], &reenc);
        if (host_wire.validateVsockFrame(input)) {
            try std.testing.expectEqual(@as(usize, hdr.len), input.len - vsock.VSOCK_HEADER_SIZE);
            try std.testing.expectEqual(@as(u16, 1), hdr.type);
            try std.testing.expect(hdr.op >= 1 and hdr.op <= 7);
        }
    } else {
        try std.testing.expect(!host_wire.validateVsockFrame(input));
    }

    // B) Host DNS /etc/resolv.conf parser invariants.
    const dns = host_wire.parseResolvConfText(input);
    try std.testing.expect(dns.num_guest_ips >= 1 and dns.num_guest_ips <= 3);
    try std.testing.expect(dns.cmdline_len <= dns.cmdline_buf.len);
    try std.testing.expect(std.mem.startsWith(u8, dns.cmdline_buf[0..dns.cmdline_len], "kw.dns="));

    // C) Port mapping parsers.
    if (host_wire.parsePortSpec(input)) |pm| {
        try std.testing.expect(pm.host_port > 0 and pm.guest_port > 0);
    }
    var ports: [host_wire.MAX_PORT_MAPPINGS]host_wire.PortMapping = @splat(.{});
    var pcount: usize = 0;
    host_wire.parseEmbeddedPorts(input, &ports, &pcount);
    try std.testing.expect(pcount <= host_wire.MAX_PORT_MAPPINGS);

    // D) IPv4 parser.
    _ = host_wire.parseIpv4Bytes(input);

    // E) Egress broker policy invariants (CRITICAL SECURITY BOUNDARY!).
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

test "fuzz host wire parsers, vsock header, resolv.conf, and egress policy" {
    try std.testing.fuzz({}, fuzzHostWireOne, .{
        .corpus = &.{
            seedSlice("nameserver 127.0.0.53\nnameserver 10.0.2.1 # local\n"),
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

// ---- 8. Dynamic Wasm Exec Broker wire & narrow ABI header validation ----

fn fuzzDynExecWireOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    // A) Untrusted wasm2c dyn.h header validation must NEVER accept unkernel.* or kw_a64_step by default!
    if (host_wire.validateDynWasm2cHeader(input)) |info| {
        try std.testing.expect(info.entry_kind != .none);
        try std.testing.expect(info.imports_env_memory or info.exports_memory);
        try std.testing.expect(std.mem.indexOf(u8, input, "/* import: 'unkernel'") == null);
        try std.testing.expect(std.mem.indexOf(u8, input, "w2c_unkernel") == null);
        try std.testing.expect(std.mem.indexOf(u8, input, "/* import: 'env' 'kw_a64_step' */") == null);
    }

    // B) Untrusted ExecBrokerReqHdr validation must enforce alignment and RAM bounds.
    if (input.len >= @sizeOf(host_wire.ExecBrokerReqHdr)) {
        var req: host_wire.ExecBrokerReqHdr = undefined;
        @memcpy(std.mem.asBytes(&req), input[0..@sizeOf(host_wire.ExecBrokerReqHdr)]);
        const ram_bytes: u64 = 128 * 1024 * 1024;
        if (host_wire.validateExecBrokerReq(&req, ram_bytes, 16384)) {
            try std.testing.expect(req.wasm_len >= 8 and req.wasm_len <= host_wire.MAX_WASM_EXEC_BYTES);
            try std.testing.expect(req.shm_len >= host_wire.DYN_SHM_MIN_LEN and req.shm_len <= host_wire.DYN_SHM_MAX_LEN);
            try std.testing.expectEqual(@as(u64, 0), req.shm_off % 16384);
            try std.testing.expectEqual(@as(u32, 0), req.shm_len % 16384);
            try std.testing.expect(req.shm_off <= ram_bytes and req.shm_len <= ram_bytes - req.shm_off);
        }
    }

    // C) Untrusted RkDynShmHdr validation must enforce non-overlapping/in-bounds slices.
    if (input.len >= @sizeOf(host_wire.RkDynShmHdr)) {
        var hdr: host_wire.RkDynShmHdr = undefined;
        @memcpy(std.mem.asBytes(&hdr), input[0..@sizeOf(host_wire.RkDynShmHdr)]);
        const shm_len: u32 = 2 * 1024 * 1024;
        if (host_wire.validateDynShmHdr(&hdr, shm_len)) {
            try std.testing.expectEqual(host_wire.DYN_SHM_MAGIC, hdr.magic);
            try std.testing.expectEqual(host_wire.DYN_SHM_VERSION, hdr.version);
            try std.testing.expect(hdr.bounce_off + hdr.bounce_cap <= shm_len);
            try std.testing.expect(hdr.argv_off + hdr.argv_len <= shm_len);
            try std.testing.expect(hdr.envp_off + hdr.envp_len <= shm_len);
        }
    }

    // D) Untrusted ClusterHello / ClusterNetEvent validation.
    if (input.len >= @sizeOf(host_wire.ClusterHello)) {
        var ch: host_wire.ClusterHello = undefined;
        @memcpy(std.mem.asBytes(&ch), input[0..@sizeOf(host_wire.ClusterHello)]);
        if (host_wire.validateClusterHello(&ch)) {
            try std.testing.expect(ch.num_nodes > 0 and ch.num_nodes <= host_wire.CLUSTER_MAX_NODES);
            try std.testing.expect(ch.node_id < ch.num_nodes);
            try std.testing.expect(ch.lookahead_ns > 0);
        }
    }
    if (input.len >= @sizeOf(host_wire.ClusterNetEvent)) {
        var ev: host_wire.ClusterNetEvent = undefined;
        @memcpy(std.mem.asBytes(&ev), input[0..@sizeOf(host_wire.ClusterNetEvent)]);
        if (host_wire.validateClusterNetEvent(&ev, 8)) {
            try std.testing.expect(ev.src_node < 8 and ev.dst_node < 8);
            try std.testing.expect(ev.payload_len <= host_wire.CLUSTER_MAX_PAYLOAD);
        }
    }
}

test "dyn wasm2c header allowlist accepts narrow wasm64-uk and wasip1, rejects unkernel" {
    const valid_uk =
        \\extern const u64 wasm2c_dyn_min_env_memory;
        \\extern const u8 wasm2c_dyn_is64_env_memory = 1;
        \\/* import: 'env' 'memory' */
        \\wasm_rt_memory_t* w2c_env_memory(struct w2c_env*);
        \\/* import: 'env' 'kw_uk_syscall' */
        \\u64 w2c_env_kw_uk_syscall(struct w2c_env*, u64, u64, u64, u64, u64, u64, u64);
        \\void wasm2c_dyn_instantiate(w2c_dyn*, struct w2c_env*);
        \\u32 w2c_dyn_kw_unikernel_entry(w2c_dyn*, u32, u64, u64);
    ;
    const uk_info = host_wire.validateDynWasm2cHeader(valid_uk) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(host_wire.DYN_ABI_WASM64_UK, uk_info.abi_kind);
    try std.testing.expectEqual(host_wire.DynEntryKind.kw_unikernel_entry, uk_info.entry_kind);
    try std.testing.expect(uk_info.imports_env_memory);
    try std.testing.expect(uk_info.is_memory64);

    const valid_wasi =
        \\/* import: 'wasi_snapshot_preview1' 'fd_write' */
        \\u32 w2c_wasi__snapshot__preview1_fd_write(struct w2c_wasi__snapshot__preview1*, u32, u32, u32, u32);
        \\/* import: 'wasi_snapshot_preview1' 'proc_exit' */
        \\void w2c_wasi__snapshot__preview1_proc_exit(struct w2c_wasi__snapshot__preview1*, u32);
        \\void wasm2c_dyn_instantiate(w2c_dyn*, struct w2c_wasi__snapshot__preview1*);
        \\wasm_rt_memory_t* w2c_dyn_memory(w2c_dyn* instance);
        \\void w2c_dyn_0x5Fstart(w2c_dyn*);
    ;
    const wasi_info = host_wire.validateDynWasm2cHeader(valid_wasi) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(host_wire.DYN_ABI_WASM32_WASIP1, wasi_info.abi_kind);
    try std.testing.expectEqual(host_wire.DynEntryKind.wasi_start, wasi_info.entry_kind);
    try std.testing.expect(wasi_info.exports_memory);

    const valid_a64 =
        \\extern const u64 wasm2c_dyn_min_env_memory;
        \\extern const u8 wasm2c_dyn_is64_env_memory = 1;
        \\/* import: 'env' 'memory' */
        \\wasm_rt_memory_t* w2c_env_memory(struct w2c_env*);
        \\/* import: 'env' 'kw_uk_syscall' */
        \\u64 w2c_env_kw_uk_syscall(struct w2c_env*, u64, u64, u64, u64, u64, u64, u64);
        \\/* import: 'env' 'kw_a64_step' */
        \\u32 w2c_env_kw_a64_step(struct w2c_env*, u64, u64);
        \\void wasm2c_dyn_instantiate(w2c_dyn*, struct w2c_env*);
        \\u32 w2c_dyn_kw_unikernel_entry(w2c_dyn*, u32, u64, u64);
    ;
    // Plain .wasm jobs MUST reject kw_a64_step (default deny when --enable-arm64-exec is off)!
    try std.testing.expect(host_wire.validateDynWasm2cHeader(valid_a64) == null);
    // Broker-lifted ARM64 jobs explicitly opt in with allow_a64_step = true.
    const a64_info = host_wire.validateDynWasm2cHeaderWithOpts(valid_a64, true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(host_wire.DYN_ABI_WASM64_UK, a64_info.abi_kind);
    try std.testing.expectEqual(host_wire.DynEntryKind.kw_unikernel_entry, a64_info.entry_kind);

    const forbidden_unkernel =
        \\/* import: 'unkernel' 'wasm_exec_spawn' */
        \\u32 w2c_unkernel_wasm_exec_spawn(struct w2c_unkernel*, u64, u32, u64, u32, u32);
        \\void wasm2c_dyn_instantiate(w2c_dyn*, struct w2c_unkernel*);
        \\wasm_rt_memory_t* w2c_dyn_memory(w2c_dyn* instance);
        \\void w2c_dyn_0x5Fstart(w2c_dyn*);
    ;
    try std.testing.expect(host_wire.validateDynWasm2cHeader(forbidden_unkernel) == null);

    const forbidden_env =
        \\/* import: 'env' 'system' */
        \\u32 w2c_env_system(struct w2c_env*, u64);
        \\void wasm2c_dyn_instantiate(w2c_dyn*, struct w2c_env*);
        \\wasm_rt_memory_t* w2c_dyn_memory(w2c_dyn* instance);
        \\u32 w2c_dyn_main(w2c_dyn*);
    ;
    try std.testing.expect(host_wire.validateDynWasm2cHeader(forbidden_env) == null);
}

test "fuzz dynamic wasm exec broker wire and ABI header validator" {
    try std.testing.fuzz({}, fuzzDynExecWireOne, .{
        .corpus = &.{
            seedSlice("void wasm2c_dyn_instantiate(w2c_dyn*, struct w2c_wasi__snapshot__preview1*);\n/* import: 'wasi_snapshot_preview1' 'fd_write' */\nwasm_rt_memory_t* w2c_dyn_memory(w2c_dyn* instance);\nvoid w2c_dyn_0x5Fstart(w2c_dyn*);\n"),
            seedSlice("void wasm2c_dyn_instantiate(w2c_dyn*, struct w2c_unkernel*);\n/* import: 'unkernel' 'wasm_halt' */\n"),
            seedSlice("RKEX0001\x01\x00\x00\x00\x10\x00\x00\x00\x00\x40\x00\x00\x00\x00\x00\x00\x00\x00\x20\x00\x00\x00\x00\x00"),
            seedSlice(""),
        },
    });
}

fn buildMinimalValidA64Elf() [136]u8 {
    var buf: [136]u8 = @splat(0);
    // ELF64 LE ET_EXEC EM_AARCH64, 1 PT_LOAD at 0x400000 containing 4 A64 instructions (movz x0,#7; movz x8,#93; svc #0; ret)
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2; // ELFCLASS64
    buf[5] = 1; // ELFDATA2LSB
    buf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, buf[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, buf[18..20], 183, .little); // EM_AARCH64
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u64, buf[24..32], 0x400000 + 120, .little); // e_entry
    std.mem.writeInt(u64, buf[32..40], 64, .little); // e_phoff
    std.mem.writeInt(u16, buf[52..54], 64, .little); // e_ehsize
    std.mem.writeInt(u16, buf[54..56], 56, .little); // e_phentsize
    std.mem.writeInt(u16, buf[56..58], 1, .little); // e_phnum
    // Program header 0 at offset 64: PT_LOAD PF_R|PF_X
    std.mem.writeInt(u32, buf[64..68], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, buf[68..72], 5, .little); // PF_R | PF_X
    std.mem.writeInt(u64, buf[72..80], 0, .little); // p_offset
    std.mem.writeInt(u64, buf[80..88], 0x400000, .little); // p_vaddr
    std.mem.writeInt(u64, buf[88..96], 0x400000, .little); // p_paddr
    std.mem.writeInt(u64, buf[96..104], 136, .little); // p_filesz
    std.mem.writeInt(u64, buf[104..112], 136, .little); // p_memsz
    std.mem.writeInt(u64, buf[112..120], 4096, .little); // p_align
    // Code at offset 120 (VA 0x400078): movz x0,#7; movz x8,#93; svc #0; ret
    std.mem.writeInt(u32, buf[120..124], 0xd28000e0, .little);
    std.mem.writeInt(u32, buf[124..128], 0xd2800ba8, .little);
    std.mem.writeInt(u32, buf[128..132], 0xd4000001, .little);
    std.mem.writeInt(u32, buf[132..136], 0xd65f03c0, .little);
    return buf;
}

fn fuzzA64ElfLifterOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    const lifted = a64_aot.liftElfToWasm64(std.testing.allocator, input) catch return;
    defer std.testing.allocator.free(lifted);
    try std.testing.expect(lifted.len >= 8);
    try std.testing.expectEqualSlices(u8, "\x00asm\x01\x00\x00\x00", lifted[0..8]);
    const info = try wasm.inspectWasm(lifted);
    try std.testing.expectEqual(@as(usize, 3), info.imports);
    try std.testing.expect(info.functions >= 8);
}

test "a64_aot lifts minimal static aarch64 ELF to valid memory64 wasm and rejects x86_64" {
    const valid = buildMinimalValidA64Elf();
    const lifted = try a64_aot.liftElfToWasm64(std.testing.allocator, &valid);
    defer std.testing.allocator.free(lifted);
    const info = try wasm.inspectWasm(lifted);
    try std.testing.expectEqual(@as(usize, 3), info.imports);
    try std.testing.expect(info.functions >= 8);

    // Reject x86_64 ELF (e_machine = 62)
    var x86 = valid;
    std.mem.writeInt(u16, x86[18..20], 62, .little);
    try std.testing.expectError(error.UnsupportedElf, a64_aot.liftElfToWasm64(std.testing.allocator, &x86));

    // Reject overflowing e_entry = 0xFFFFFFFFFFFFFFFC deterministically without wrapping/panicking
    var bad_entry = valid;
    std.mem.writeInt(u64, bad_entry[24..32], 0xffff_ffff_ffff_fffc, .little);
    try std.testing.expectError(error.NoExecutableCode, a64_aot.liftElfToWasm64(std.testing.allocator, &bad_entry));

    // Also test ET_DYN (PIE load_bias != 0) with overflowing e_entry
    var bad_pie_entry = valid;
    std.mem.writeInt(u16, bad_pie_entry[16..18], 3, .little); // ET_DYN
    std.mem.writeInt(u64, bad_pie_entry[80..88], 0, .little); // p_vaddr = 0 -> triggers PIE_LOAD_BIAS
    std.mem.writeInt(u64, bad_pie_entry[24..32], 0xffff_ffff_ffff_fffc, .little);
    try std.testing.expectError(error.NoExecutableCode, a64_aot.liftElfToWasm64(std.testing.allocator, &bad_pie_entry));
}

test "a64_step LD4R and LD4 single-lane load all 4 registers and advance pointer by 4*esize" {
    var regs: a64_step.A64Regs = std.mem.zeroes(a64_step.A64Regs);
    var mem: [128]u8 = @splat(0);

    // 1) ld4r {v0.16b-v3.16b}, [x0], #4  (Q=1, post=1, L=1, R=1, rm=31, opcode=7, S=0, size=0, rn=0, rt=0)
    mem[16] = 0x11;
    mem[17] = 0x22;
    mem[18] = 0x33;
    mem[19] = 0x44;
    regs.x[0] = 16;
    const ld4r_16b_post: u32 = 0x4dff_e000;
    try std.testing.expectEqual(@as(u32, 0), a64_step.stepInsnForTest(&regs, &mem, ld4r_16b_post));
    try std.testing.expectEqual(@as(u64, 20), regs.x[0]);
    try std.testing.expectEqual(@as(u64, 0x1111_1111_1111_1111), regs.v[0][0]);
    try std.testing.expectEqual(@as(u64, 0x1111_1111_1111_1111), regs.v[0][1]);
    try std.testing.expectEqual(@as(u64, 0x2222_2222_2222_2222), regs.v[1][0]);
    try std.testing.expectEqual(@as(u64, 0x2222_2222_2222_2222), regs.v[1][1]);
    try std.testing.expectEqual(@as(u64, 0x3333_3333_3333_3333), regs.v[2][0]);
    try std.testing.expectEqual(@as(u64, 0x3333_3333_3333_3333), regs.v[2][1]);
    try std.testing.expectEqual(@as(u64, 0x4444_4444_4444_4444), regs.v[3][0]);
    try std.testing.expectEqual(@as(u64, 0x4444_4444_4444_4444), regs.v[3][1]);

    // 2) ld4 {v0.s-v3.s}[1], [x1], #16  (Q=0, post=1, L=1, R=1, rm=31, opcode=5, S=1, size=0, rn=1, rt=0)
    regs = std.mem.zeroes(a64_step.A64Regs);
    std.mem.writeInt(u32, mem[32..36], 0xaaaa_1111, .little);
    std.mem.writeInt(u32, mem[36..40], 0xbbbb_2222, .little);
    std.mem.writeInt(u32, mem[40..44], 0xcccc_3333, .little);
    std.mem.writeInt(u32, mem[44..48], 0xdddd_4444, .little);
    regs.x[1] = 32;
    const ld4_s_lane1_post: u32 = 0x0dff_b020;
    try std.testing.expectEqual(@as(u32, 0), a64_step.stepInsnForTest(&regs, &mem, ld4_s_lane1_post));
    try std.testing.expectEqual(@as(u64, 48), regs.x[1]);
    try std.testing.expectEqual(@as(u64, 0xaaaa_1111_0000_0000), regs.v[0][0]);
    try std.testing.expectEqual(@as(u64, 0xbbbb_2222_0000_0000), regs.v[1][0]);
    try std.testing.expectEqual(@as(u64, 0xcccc_3333_0000_0000), regs.v[2][0]);
    try std.testing.expectEqual(@as(u64, 0xdddd_4444_0000_0000), regs.v[3][0]);
}

test "fuzz a64 elf lifter" {
    const valid = comptime buildMinimalValidA64Elf();
    const ovf_entry = comptime blk: {
        var b = buildMinimalValidA64Elf();
        std.mem.writeInt(u64, b[24..32], 0xffff_ffff_ffff_fffc, .little);
        break :blk b;
    };
    try std.testing.fuzz({}, fuzzA64ElfLifterOne, .{
        .corpus = &.{
            seedSlice(&valid),
            seedSlice(&ovf_entry),
            seedSlice("\x7fELF\x02\x01\x01\x00"),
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
    const wide = kwnet_broker.PolicyCtx.initWithResolve(&.{"10.0.0.0/8"}, false);
    try std.testing.expectEqual([4]u8{ 10, 1, 2, 3 }, wide.destination(.{ 10, 1, 2, 3 }, 443));
    try std.testing.expectEqual(null, wide.destination(.{ 10, 0, 2, 2 }, 443));
    const named = kwnet_broker.PolicyCtx.initWithResolve(&.{"10.0.2.2:5432"}, false);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, named.destination(.{ 10, 0, 2, 2 }, 5432));
    try std.testing.expectEqual(null, named.destination(.{ 10, 0, 2, 2 }, 5433));
    try std.testing.expectEqual(null, named.destination(.{ 10, 0, 2, 3 }, 5432));

    // Invalid --allow-host spec must fail closed
    const specs_bad = [_][*:0]const u8{":bad"};
    const pol_bad = kwnet_broker.PolicyCtx.initWithResolve(&specs_bad, false);
    try std.testing.expect(!pol_bad.isDomainAllowed("example.com"));
    try std.testing.expectEqual(null, pol_bad.destination(.{ 1, 1, 1, 1 }, 443));

    // Regression (#5876): malformed custom section with unterminated LEB128 name length must return null, not underflow
    const bad_wasm = "\x00asm\x01\x00\x00\x00\x00\x01\x80\x00\x00";
    try std.testing.expect(wasm.readCustomSection(bad_wasm, "unkernel.initrd") == null);
}

// ---- 9. kwemu JIT Wasm canonicalizer & cache header validator ----

fn fuzzJitCanonOne(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var buf: [8192]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var out_buf: [16384]u8 = undefined;
    const res = jit_canon.canonicalize(input, &out_buf);
    try std.testing.expect(res.num_params <= jit_canon.MAX_JIT_PARAMS);
    if (res.num_params > 0) {
        try std.testing.expect(res.wasm.len >= 8);
        try std.testing.expectEqualSlices(u8, "\x00asm\x01\x00\x00\x00", res.wasm[0..8]);
        // Canonicalizer must be idempotent on its own output (0 new params).
        var out_buf2: [16384]u8 = undefined;
        const res2 = jit_canon.canonicalize(res.wasm, &out_buf2);
        try std.testing.expectEqual(@as(u32, 0), res2.num_params);
        try std.testing.expectEqualSlices(u8, res.wasm, res2.wasm);
    }
    _ = jit_cache.validateJitWasmHeader(input);
    _ = jit_cache.validateWasm2cJitHeader(input, "jit_test", false);
    _ = jit_cache.validateWasm2cJitHeader(input, "jit_test", true);
}

test "fuzz jit canonicalizer" {
    try std.testing.fuzz({}, fuzzJitCanonOne, .{
        .corpus = &.{
            seedSlice("\x00asm\x01\x00\x00\x00"),
            seedSlice("\x00asm\x01\x00\x00\x00\x0a\x04\x01\x02\x00\x0b"),
            seedSlice(""),
        },
    });
}

test "a64_aot LiftOptions high base_va shared memory and a64_step AdvSIMD widening/scalar" {
    // 1. Verify liftElfToWasm64WithOpts at 14 GiB base_va + shared memory + signal export + O(1) dispatch cache.
    const a = std.testing.allocator;
    // Minimal valid 64-bit little-endian AArch64 static-PIE ELF with 1 PT_LOAD:
    //   movi v0.2d, #0 (0x6f00e400); mov x0, #0 (0xd2800000); ret (0xd65f03c0)
    var elf_buf: [0x200]u8 = @splat(0);
    @memcpy(elf_buf[0..4], "\x7fELF");
    elf_buf[4] = 2; // ELFCLASS64
    elf_buf[5] = 1; // ELFDATA2LSB
    elf_buf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, elf_buf[16..18], 3, .little); // ET_DYN (static-PIE)
    std.mem.writeInt(u16, elf_buf[18..20], 183, .little); // EM_AARCH64
    std.mem.writeInt(u32, elf_buf[20..24], 1, .little);
    std.mem.writeInt(u64, elf_buf[24..32], 0x100, .little); // e_entry
    std.mem.writeInt(u64, elf_buf[32..40], 64, .little); // e_phoff
    std.mem.writeInt(u16, elf_buf[52..54], 64, .little); // e_ehsize
    std.mem.writeInt(u16, elf_buf[54..56], 56, .little); // e_phentsize
    std.mem.writeInt(u16, elf_buf[56..58], 1, .little); // e_phnum
    // PT_LOAD at offset 64
    std.mem.writeInt(u32, elf_buf[64..68], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, elf_buf[68..72], 5, .little); // PF_R | PF_X
    std.mem.writeInt(u64, elf_buf[72..80], 0, .little); // p_offset
    std.mem.writeInt(u64, elf_buf[80..88], 0, .little); // p_vaddr
    std.mem.writeInt(u64, elf_buf[96..104], 0x120, .little); // p_filesz
    std.mem.writeInt(u64, elf_buf[104..112], 0x120, .little); // p_memsz
    std.mem.writeInt(u32, elf_buf[0x100..0x104], 0x6f00_e400, .little); // movi v0.2d, #0
    std.mem.writeInt(u32, elf_buf[0x104..0x108], 0xd280_0000, .little); // mov x0, #0
    std.mem.writeInt(u32, elf_buf[0x108..0x10c], 0xd65f_03c0, .little); // ret

    const wasm_bytes = try a64_aot.liftElfToWasm64WithOpts(a, &elf_buf, .{
        .base_va = 0x3_8000_0000,
        .arena_size = 64 * 1024 * 1024,
        .shared_memory = true,
        .max_region_insns = 4096,
        .max_pages = 262144,
    });
    defer a.free(wasm_bytes);
    try std.testing.expectEqualSlices(u8, "\x00asm\x01\x00\x00\x00", wasm_bytes[0..8]);
    try std.testing.expect(std.mem.indexOf(u8, wasm_bytes, "kw_unikernel_entry") != null);
    try std.testing.expect(std.mem.indexOf(u8, wasm_bytes, "kw_a64_signal_call") != null);
    _ = try wasm.inspectWasm(wasm_bytes);

    // 2. Regression: UMULL v1.2d, v0.2s, v1.2s (0x2ea1c001) must compute widening multiply
    //    and NEVER misdecode as STP writing to [x0]!
    var regs: a64_step.A64Regs = std.mem.zeroes(a64_step.A64Regs);
    var mem_buf: [64]u8 = @splat(0xaa);
    regs.x[0] = 0; // if misdecoded as STP [x0], this would clobber mem_buf[0..8]!
    regs.v[0][0] = (@as(u64, 7) << 32) | 3;
    regs.v[1][0] = (@as(u64, 11) << 32) | 0x0aad71cf;
    try std.testing.expectEqual(@as(u32, 0), a64_step.stepInsnForTest(&regs, &mem_buf, 0x2ea1_c001));
    try std.testing.expectEqual(@as(u64, 3 * @as(u64, 0x0aad71cf)), regs.v[1][0]);
    try std.testing.expectEqual(@as(u64, 7 * 11), regs.v[1][1]);
    try std.testing.expectEqual(@as(u8, 0xaa), mem_buf[0]);

    // 3. Scalar AdvSIMD SCVTF s2, s2 (0x5e21d842) + FABD d0, d1, d2 (0x7ee2d420)
    regs.v[2][0] = @as(u32, @bitCast(@as(i32, -42)));
    try std.testing.expectEqual(@as(u32, 0), a64_step.stepInsnForTest(&regs, &mem_buf, 0x5e21_d842));
    const f_out: f32 = @bitCast(@as(u32, @truncate(regs.v[2][0])));
    try std.testing.expectEqual(@as(f32, -42.0), f_out);
    regs.v[1][0] = @bitCast(@as(f64, 1.5));
    regs.v[2][0] = @bitCast(@as(f64, 4.0));
    try std.testing.expectEqual(@as(u32, 0), a64_step.stepInsnForTest(&regs, &mem_buf, 0x7ee2_d420));
    const d_out: f64 = @bitCast(regs.v[0][0]);
    try std.testing.expectEqual(@as(f64, 2.5), d_out);
}
