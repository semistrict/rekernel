// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Pure, zero-OS-dependency parsers and policy evaluators shared between
// runtime/rekernel_host.zig (inside every sealed native unikernel) and
// src/fuzz_tests.zig (coverage-guided Zig fuzzing & unit tests).

const std = @import("std");

pub const SnapHeader = struct {
    num_spans: u32,
    mem_bytes: u64,
    mono_ns: u64,
};

pub const EgressReq = extern struct {
    af: u8,
    sock_type: u8,
    nonblock: u8,
    pad0: u8 = 0,
    port_be: u16,
    pad1: u16 = 0,
    addr: [16]u8,
};

pub const EgressResp = extern struct {
    status: i32,
    pad: u32 = 0,
};

pub const EgressRule = struct {
    af: u8 = 0,
    prefix_len: u8 = 0,
    port_be: u16 = 0, // 0 = any port
    addr: [16]u8 = @splat(0),
};

pub const MAX_PORT_MAPPINGS: usize = 16;

pub const PortMapping = struct {
    host_port: u16 = 0,
    guest_port: u16 = 0,
};

pub const HostDnsInfo = struct {
    guest_ips: [3][4]u8 = @splat(.{ 0, 0, 0, 0 }),
    num_guest_ips: usize = 0,
    has_loopback_map: bool = false,
    loopback_target: [4]u8 = .{ 127, 0, 0, 53 },
    cmdline_buf: [128]u8 = @splat(0),
    cmdline_len: usize = 0,
};

pub fn parseRksnap01Header(blob: []const u8) ?SnapHeader {
    if (blob.len < 32) return null;
    if (!std.mem.eql(u8, blob[0..8], "RKSNAP01")) return null;
    const ver = std.mem.readInt(u32, blob[8..12], .little);
    if (ver != 1) return null;
    return .{
        .num_spans = std.mem.readInt(u32, blob[12..16], .little),
        .mem_bytes = std.mem.readInt(u64, blob[16..24], .little),
        .mono_ns = std.mem.readInt(u64, blob[24..32], .little),
    };
}

pub fn lz4DecompressSafe(src: []const u8, dst: []u8) bool {
    var ip: usize = 0;
    var op: usize = 0;
    while (ip < src.len) {
        const tok = src[ip];
        ip += 1;
        var lit_len: usize = tok >> 4;
        if (lit_len == 15) {
            while (true) {
                if (ip >= src.len) return false;
                const b = src[ip];
                ip += 1;
                const add = @addWithOverflow(lit_len, @as(usize, b));
                if (add[1] != 0) return false;
                lit_len = add[0];
                if (lit_len > src.len - ip or lit_len > dst.len - op) return false;
                if (b != 255) break;
            }
        }
        if (lit_len > src.len - ip or lit_len > dst.len - op) return false;
        if (lit_len > 0) {
            @memcpy(dst[op .. op + lit_len], src[ip .. ip + lit_len]);
            ip += lit_len;
            op += lit_len;
        }
        if (ip >= src.len) break;
        if (src.len - ip < 2) return false;
        const off: usize = @as(usize, src[ip]) | (@as(usize, src[ip + 1]) << 8);
        ip += 2;
        if (off == 0 or off > op) return false;
        var ml: usize = (tok & 0x0f) + 4;
        if ((tok & 0x0f) == 15) {
            while (true) {
                if (ip >= src.len) return false;
                const b = src[ip];
                ip += 1;
                const add = @addWithOverflow(ml, @as(usize, b));
                if (add[1] != 0) return false;
                ml = add[0];
                if (ml > dst.len - op) return false;
                if (b != 255) break;
            }
        }
        if (ml > dst.len - op) return false;
        if (off == 1) {
            const fill = dst[op - 1];
            if (fill == 0) {
                // Destination starts as fresh zeroed MAP_ANON pages: skip zero RLE without faulting!
                op += ml;
            } else {
                @memset(dst[op .. op + ml], fill);
                op += ml;
            }
        } else if (off >= ml) {
            @memcpy(dst[op .. op + ml], dst[op - off .. op - off + ml]);
            op += ml;
        } else {
            var k: usize = 0;
            while (k < ml) : (k += 1) {
                dst[op + k] = dst[op + k - off];
            }
            op += ml;
        }
    }
    return op == dst.len;
}

pub fn applyRksnap01ToBuf(blob: []const u8, mem: []u8) ?SnapHeader {
    const hdr = parseRksnap01Header(blob) orelse return null;
    if (hdr.mem_bytes > mem.len) return null;

    const tbl_mul = @mulWithOverflow(@as(usize, hdr.num_spans), @as(usize, 16));
    if (tbl_mul[1] != 0) return null;
    const tbl_bytes = tbl_mul[0];
    if (tbl_bytes > blob.len - 32) return null;

    var data_pos: usize = 32 + tbl_bytes;
    for (0..hdr.num_spans) |si| {
        const tp = 32 + si * 16;
        const off = std.mem.readInt(u64, blob[tp..][0..8], .little);
        const raw_len = std.mem.readInt(u32, blob[tp + 8 ..][0..4], .little);
        const comp_len = std.mem.readInt(u32, blob[tp + 12 ..][0..4], .little);
        if (off > hdr.mem_bytes or raw_len > hdr.mem_bytes - off) return null;
        const dst = mem[@intCast(off) .. @intCast(off + raw_len)];
        if (comp_len == 0) {
            if (raw_len > blob.len - data_pos) return null;
            @memcpy(dst, blob[data_pos .. data_pos + raw_len]);
            data_pos += raw_len;
        } else {
            if (comp_len > blob.len - data_pos) return null;
            if (!lz4DecompressSafe(blob[data_pos .. data_pos + comp_len], dst)) return null;
            data_pos += comp_len;
        }
    }
    return hdr;
}

pub fn parseIpv4Bytes(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    var idx: usize = 0;
    while (it.next()) |part| {
        if (idx >= 4 or part.len == 0 or part.len > 3) return null;
        const v = std.fmt.parseInt(u8, part, 10) catch return null;
        out[idx] = v;
        idx += 1;
    }
    if (idx != 4) return null;
    return out;
}

pub fn egressPrefixMatch(rule_addr: [16]u8, req_addr: [16]u8, prefix_len: u8) bool {
    const clamped: u8 = @min(prefix_len, 128);
    const full_bytes: usize = clamped / 8;
    const rem_bits: u3 = @intCast(clamped % 8);
    if (full_bytes > 0 and !std.mem.eql(u8, rule_addr[0..full_bytes], req_addr[0..full_bytes])) return false;
    if (rem_bits > 0 and full_bytes < 16) {
        const mask: u8 = @as(u8, 0xff) << @intCast(@as(u4, 8) - rem_bits);
        if ((rule_addr[full_bytes] & mask) != (req_addr[full_bytes] & mask)) return false;
    }
    return true;
}

/// Evaluate outbound egress allowlist.
/// - When `has_allowlist == false`, default-allow outbound policy applies.
/// - When `has_allowlist == true`, FAIL CLOSED: an empty resolved `rules` slice
///   (e.g. unresolvable hostname in `--allow-host`) MUST deny all requests.
pub fn egressAllowed(has_allowlist: bool, rules: []const EgressRule, req: *const EgressReq) bool {
    if (!has_allowlist) return true;
    for (rules) |r| {
        if (r.af != req.af) continue;
        if (r.port_be != 0 and r.port_be != req.port_be) continue;
        const max_p: u8 = if (r.af == 2) 32 else 128;
        if (egressPrefixMatch(r.addr, req.addr, @min(r.prefix_len, max_p))) return true;
    }
    return false;
}

pub fn parseResolvConfText(text: []const u8) HostDnsInfo {
    var info: HostDnsInfo = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        if (info.num_guest_ips >= 3) break;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "nameserver")) continue;
        const after = std.mem.trim(u8, line["nameserver".len..], " \t\r");
        if (after.len == 0) continue;
        const tok_end = std.mem.indexOfAny(u8, after, " \t\r#") orelse after.len;
        const ip_str = after[0..tok_end];
        if (parseIpv4Bytes(ip_str)) |ip4| {
            if (ip4[0] == 127) {
                if (!info.has_loopback_map) {
                    info.has_loopback_map = true;
                    info.loopback_target = ip4;
                    info.guest_ips[info.num_guest_ips] = .{ 169, 254, 169, 53 };
                    info.num_guest_ips += 1;
                }
            } else if (ip4[0] != 0) {
                info.guest_ips[info.num_guest_ips] = ip4;
                info.num_guest_ips += 1;
            }
        }
    }
    if (info.num_guest_ips == 0) {
        info.guest_ips[0] = .{ 1, 1, 1, 1 };
        info.guest_ips[1] = .{ 8, 8, 8, 8 };
        info.num_guest_ips = 2;
    }
    var pos: usize = 0;
    const prefix = "kw.dns=";
    @memcpy(info.cmdline_buf[0..prefix.len], prefix);
    pos = prefix.len;
    for (0..info.num_guest_ips) |i| {
        if (i > 0 and pos < info.cmdline_buf.len) {
            info.cmdline_buf[pos] = ',';
            pos += 1;
        }
        const ip = info.guest_ips[i];
        const s = std.fmt.bufPrint(info.cmdline_buf[pos..], "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch "";
        pos += s.len;
    }
    info.cmdline_len = pos;
    return info;
}

pub fn parsePortSpec(spec: []const u8) ?PortMapping {
    var trimmed = std.mem.trim(u8, spec, " \t\r\n");
    if (std.mem.endsWith(u8, trimmed, "/tcp")) {
        trimmed = trimmed[0 .. trimmed.len - 4];
    }
    if (trimmed.len == 0) return null;
    if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon| {
        const h = std.fmt.parseInt(u16, trimmed[0..colon], 10) catch return null;
        const g = std.fmt.parseInt(u16, trimmed[colon + 1 ..], 10) catch return null;
        if (h == 0 or g == 0) return null;
        return .{ .host_port = h, .guest_port = g };
    }
    const p = std.fmt.parseInt(u16, trimmed, 10) catch return null;
    if (p == 0) return null;
    return .{ .host_port = p, .guest_port = p };
}

pub fn addOrUpdatePort(ports: *[MAX_PORT_MAPPINGS]PortMapping, count: *usize, m: PortMapping) void {
    for (0..count.*) |k| {
        if (ports[k].guest_port == m.guest_port) {
            ports[k].host_port = m.host_port;
            return;
        }
    }
    if (count.* < MAX_PORT_MAPPINGS) {
        ports[count.*] = m;
        count.* += 1;
    }
}

pub fn parseEmbeddedPorts(s: []const u8, ports: *[MAX_PORT_MAPPINGS]PortMapping, count: *usize) void {
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |tok| {
        if (parsePortSpec(tok)) |m| addOrUpdatePort(ports, count, m);
    }
}

/// Validate a framed virtio-vsock packet before delivering it into the guest
/// kernel's kwvsock driver (prevents hdr.len != payload_len / invalid type/op
/// from triggering guest virtio_transport BUG_ON).
pub fn validateVsockFrame(pkt: []const u8) bool {
    if (pkt.len < 44 or pkt.len > 512 * 1024) return false;
    const claimed_len = std.mem.readInt(u32, pkt[24..28], .little);
    if (claimed_len != pkt.len - 44) return false;
    const vtype = std.mem.readInt(u16, pkt[28..30], .little);
    if (vtype != 1) return false; // VIRTIO_VSOCK_TYPE_STREAM
    const op = std.mem.readInt(u16, pkt[30..32], .little);
    if (op < 1 or op > 7) return false; // REQUEST..CREDIT_REQUEST
    return true;
}

// ---- Programs that were compiled with the image ----
//
// A file of the guest that stands for one is a Wasm module with nothing in it but two custom sections:
// "dylink.0", which every program starts with and the kernel looks for, and the name that the host knows it by.

const program_file_header = "\x00asm\x01\x00\x00\x00";
const program_file_section = "rekernel.program";

/// The file for the program `name`, whose data takes `mem_size` bytes, in `buf`.
pub fn writeProgramFile(buf: []u8, name: []const u8, mem_size: u64, mem_align: u64) error{NoSpaceLeft}![]const u8 {
    var info_buf: [32]u8 = undefined;
    var info: std.Io.Writer = .fixed(&info_buf);
    info.writeUleb128(mem_size) catch return error.NoSpaceLeft;
    info.writeUleb128(std.math.log2_int(u64, @max(mem_align, 1))) catch return error.NoSpaceLeft;
    info.writeAll("\x00\x00") catch return error.NoSpaceLeft; // no table
    var out: std.Io.Writer = .fixed(buf);
    writeProgramFileTo(&out, name, info.buffered()) catch return error.NoSpaceLeft;
    return out.buffered();
}

fn writeProgramFileTo(out: *std.Io.Writer, name: []const u8, info: []const u8) std.Io.Writer.Error!void {
    try out.writeAll(program_file_header);
    // WASM_DYLINK_MEM_INFO
    const dylink = "\x08dylink.0\x01";
    try out.writeByte(0);
    try out.writeUleb128(dylink.len + 1 + info.len);
    try out.writeAll(dylink);
    try out.writeUleb128(info.len);
    try out.writeAll(info);
    try out.writeByte(0);
    try out.writeUleb128(1 + program_file_section.len + name.len);
    try out.writeUleb128(program_file_section.len);
    try out.writeAll(program_file_section);
    try out.writeAll(name);
}

/// The name in such a file. Null if it is something else.
pub fn programFileName(file: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, file, program_file_header)) return null;
    var in: std.Io.Reader = .fixed(file[program_file_header.len..]);
    var name: ?[]const u8 = null;
    while (in.bufferedLen() != 0) {
        const id = in.takeByte() catch return null;
        const len = in.takeLeb128(u32) catch return null;
        const section = in.take(len) catch return null;
        if (id != 0) return null;
        const prefix = std.fmt.comptimePrint("{c}{s}", .{ program_file_section.len, program_file_section });
        if (std.mem.startsWith(u8, section, prefix)) name = section[prefix.len..];
    }
    return name;
}

test "a program's file has its name" {
    var buf: [128]u8 = undefined;
    const file = try writeProgramFile(&buf, "clang", 5 << 20, 64);
    try std.testing.expectEqualStrings("clang", programFileName(file).?);
    try std.testing.expectEqualStrings("\x00asm\x01\x00\x00\x00\x00\x12\x08dylink.0\x01\x07\x80\x80\xc0\x02\x06\x00\x00", file[0..28]);
    for (0..file.len) |len| {
        const name = programFileName(file[0..len]) orelse continue;
        try std.testing.expect(name.len < 5);
    }
    try std.testing.expectError(error.NoSpaceLeft, writeProgramFile(buf[0..40], "clang", 0, 1));
    // A program that is there itself.
    try std.testing.expectEqual(null, programFileName(program_file_header ++ "\x00\x0a\x08dylink.0\x00\x01\x04\x01\x60\x00\x00"));
}

// ---- Opt-in Dynamic Wasm Exec Broker & Shared-Memory Syscall RPC Protocol ----
// Disabled by default (--enable-wasm-exec). Mirrors the pre-sandbox egress
// broker: guest container processes NEVER gain PROT_EXEC, MAP_JIT, execve,
// dlopen, or host FS access. Untrusted .wasm bytes travel over a pre-sandbox
// AF_UNIX socketpair to the broker, are transpiled inside a sealed rekernel
// builder sandbox, linked/signed into a content-addressed AOT executable, and
// run as a fresh Seatbelt/seccomp-bpf child attached ONLY to RkDynShm via mem_fd.

pub const EXEC_REQ_MAGIC: [4]u8 = .{ 'R', 'K', 'E', 'X' };
pub const EXEC_PROTOCOL_VERSION: u32 = 1;
pub const MAX_WASM_EXEC_BYTES: u32 = 32 * 1024 * 1024;
pub const DYN_SHM_MIN_LEN: u32 = 64 * 1024;
pub const DYN_SHM_MAX_LEN: u32 = 16 * 1024 * 1024;

pub const DYN_SHM_MAGIC: u32 = 0x524B4459; // 'RKDY'
pub const DYN_SHM_VERSION: u32 = 1;

pub const DYN_STATE_IDLE: u32 = 0;
pub const DYN_STATE_SYSCALL_REQ: u32 = 1;
pub const DYN_STATE_SYSCALL_DONE: u32 = 2;
pub const DYN_STATE_CHILD_EXITED: u32 = 3;
pub const DYN_STATE_CHILD_TRAPPED: u32 = 4;

pub const DYN_ABI_WASM64_UK: u32 = 1;
pub const DYN_ABI_WASM32_WASIP1: u32 = 2;

pub const DYN_FLAG_CACHE_HIT: u32 = 1 << 0;

pub const EXEC_CAP_WASM: u32 = 1 << 0;
pub const EXEC_CAP_ARM64: u32 = 1 << 1;
pub const EXEC_F_ALLOW_ARM64: u32 = 1 << 0;
pub const BUILDER_F_ALLOW_ARM64: u32 = 1 << 0;

pub const ExecBrokerReqHdr = extern struct {
    magic: [4]u8 = EXEC_REQ_MAGIC,
    version: u32 = EXEC_PROTOCOL_VERSION,
    wasm_len: u32 = 0,
    shm_len: u32 = 0,
    shm_off: u64 = 0,
    cpu_id: u32 = 0,
    flags: u32 = 0,
};

pub const ExecBrokerResp = extern struct {
    status: i32 = -13, // -EACCES default
    child_handle: u32 = 0,
    cache_hit: u8 = 0,
    abi_kind: u8 = 0,
    pad: [2]u8 = .{ 0, 0 },
};

pub const RkDynShmHdr = extern struct {
    magic: u32 = DYN_SHM_MAGIC,
    version: u32 = DYN_SHM_VERSION,
    state: u32 = DYN_STATE_IDLE,
    exit_code: i32 = 0,
    trap_code: i32 = 0,
    abi_kind: u32 = 0,
    flags: u32 = 0,
    bounce_off: u32 = 0,
    bounce_cap: u32 = 0,
    bounce_len: u32 = 0,
    argc: u32 = 0,
    envc: u32 = 0,
    argv_off: u32 = 0,
    argv_len: u32 = 0,
    envp_off: u32 = 0,
    envp_len: u32 = 0,
    sys_nr: i64 = 0,
    sys_a0: i64 = 0,
    sys_a1: i64 = 0,
    sys_a2: i64 = 0,
    sys_a3: i64 = 0,
    sys_a4: i64 = 0,
    sys_a5: i64 = 0,
    sys_ret: i64 = 0,
};

pub const BUILDER_IN_MAGIC: [8]u8 = "RKBLD001".*;
pub const BUILDER_OUT_MAGIC: [8]u8 = "RKOUT001".*;
pub const BUILDER_IN_DATA_OFF: u32 = 4096;
pub const BUILDER_OUT_KIND_C: u32 = 1;
pub const BUILDER_OUT_KIND_OBJ: u32 = 2;

pub const RkBuilderInHdr = extern struct {
    magic: [8]u8 = BUILDER_IN_MAGIC,
    wasm_len: u32 = 0,
    out_off: u32 = 0,
    out_cap: u32 = 0,
    flags: u32 = 0,
};

pub const RkBuilderOutHdr = extern struct {
    magic: [8]u8 = BUILDER_OUT_MAGIC,
    status: i32 = -1,
    kind: u32 = 0,
    abi_kind: u32 = 0,
    hdr_len: u32 = 0,
    code_len: u32 = 0,
    err_len: u32 = 0,
};

pub fn validateExecBrokerReq(hdr: *const ExecBrokerReqHdr, ram_bytes: u64, page_size: u64) bool {
    if (!std.mem.eql(u8, &hdr.magic, &EXEC_REQ_MAGIC)) return false;
    if (hdr.version != EXEC_PROTOCOL_VERSION) return false;
    if (hdr.wasm_len < 8 or hdr.wasm_len > MAX_WASM_EXEC_BYTES) return false;
    if (hdr.shm_len < DYN_SHM_MIN_LEN or hdr.shm_len > DYN_SHM_MAX_LEN) return false;
    if (page_size == 0 or (hdr.shm_off % page_size) != 0 or (hdr.shm_len % page_size) != 0) return false;
    if (hdr.shm_off > ram_bytes or hdr.shm_len > ram_bytes - hdr.shm_off) return false;
    return true;
}

pub fn validateDynShmHdr(hdr: *const RkDynShmHdr, shm_len: u32) bool {
    if (hdr.magic != DYN_SHM_MAGIC or hdr.version != DYN_SHM_VERSION) return false;
    const hdr_sz: u32 = @sizeOf(RkDynShmHdr);
    if (shm_len < hdr_sz) return false;
    if (hdr.argv_off < hdr_sz or hdr.argv_off > shm_len or hdr.argv_len > shm_len - hdr.argv_off) return false;
    if (hdr.envp_off < hdr_sz or hdr.envp_off > shm_len or hdr.envp_len > shm_len - hdr.envp_off) return false;
    if (hdr.bounce_off < hdr_sz or hdr.bounce_off > shm_len or hdr.bounce_cap > shm_len - hdr.bounce_off) return false;
    if (hdr.bounce_len > hdr.bounce_cap) return false;
    return true;
}

pub const DynEntryKind = enum(u8) {
    none = 0,
    kw_unikernel_entry = 1,
    wasi_start = 2,
    main_argc_argv_64 = 3,
    main_argc_argv_32 = 4,
    __main_argc_argv_64 = 5,
    __main_argc_argv_32 = 6,
    main_void = 7,
    __main_void = 8,
};

pub const DynHeaderInfo = struct {
    abi_kind: u32 = 0,
    imports_env: bool = false,
    imports_wasi: bool = false,
    imports_env_memory: bool = false,
    exports_memory: bool = false,
    is_shared_mem: bool = false,
    is_memory64: bool = false,
    entry_kind: DynEntryKind = .none,
    inst_param_count: u8 = 0,
    /// Order of import module params in wasm2c_dyn_instantiate: 1 = env, 2 = wasi
    inst_params: [4]u8 = .{ 0, 0, 0, 0 },
};

fn isAllowedEnvImport(name: []const u8, allow_a64_step: bool) bool {
    if (std.mem.startsWith(u8, name, "kw_sys_") and name.len > 7 and name.len <= 48) {
        for (name[7..]) |ch| {
            const ok = (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '_';
            if (!ok) return false;
        }
        return true;
    }
    const allowed = [_][]const u8{
        "memory",
        "kw_uk_syscall",
        "kw_uk_tls_get",
        "kw_uk_tls_set",
        "kw_uk_poll",
        "kw_uk_unmap_exit",
        "kw_uk_clone",
    };
    for (allowed) |a| {
        if (std.mem.eql(u8, name, a)) return true;
    }
    if (allow_a64_step and std.mem.eql(u8, name, "kw_a64_step")) return true;
    return false;
}

fn isAllowedWasiImport(name: []const u8) bool {
    const allowed = [_][]const u8{
        "args_sizes_get",
        "args_get",
        "environ_sizes_get",
        "environ_get",
        "clock_res_get",
        "clock_time_get",
        "fd_advise",
        "fd_allocate",
        "fd_close",
        "fd_datasync",
        "fd_fdstat_get",
        "fd_fdstat_set_flags",
        "fd_fdstat_set_rights",
        "fd_filestat_get",
        "fd_filestat_set_size",
        "fd_filestat_set_times",
        "fd_pread",
        "fd_prestat_get",
        "fd_prestat_dir_name",
        "fd_pwrite",
        "fd_read",
        "fd_readdir",
        "fd_renumber",
        "fd_seek",
        "fd_sync",
        "fd_tell",
        "fd_write",
        "path_create_directory",
        "path_filestat_get",
        "path_filestat_set_times",
        "path_link",
        "path_open",
        "path_readlink",
        "path_remove_directory",
        "path_rename",
        "path_symlink",
        "path_unlink_file",
        "poll_oneoff",
        "proc_exit",
        "proc_raise",
        "random_get",
        "sched_yield",
        "sock_accept",
        "sock_recv",
        "sock_send",
        "sock_shutdown",
    };
    for (allowed) |a| {
        if (std.mem.eql(u8, name, a)) return true;
    }
    return false;
}

/// Strictly validate a wasm2c-generated `dyn.h` header against the narrow
/// allowed guest syscall ABI (`env.memory` + `env.kw_uk_*` OR `wasi_snapshot_preview1.*`).
/// Rejects `env.kw_a64_step` by default (plain `.wasm` modules cannot invoke the native A64 step fallback).
pub fn validateDynWasm2cHeader(hdr: []const u8) ?DynHeaderInfo {
    return validateDynWasm2cHeaderWithOpts(hdr, false);
}

/// Same as `validateDynWasm2cHeader`, with explicit opt-in `allow_a64_step` for
/// broker-lifted static ARM64 ELF jobs (`--enable-arm64-exec`).
pub fn validateDynWasm2cHeaderWithOpts(hdr: []const u8, allow_a64_step: bool) ?DynHeaderInfo {
    if (hdr.len == 0 or hdr.len > 4 * 1024 * 1024) return null;
    var info: DynHeaderInfo = .{};

    info.is_shared_mem = std.mem.indexOf(u8, hdr, "wasm_rt_shared_memory_t") != null;
    info.imports_env_memory = std.mem.indexOf(u8, hdr, "wasm2c_dyn_min_env_memory") != null;
    info.exports_memory = std.mem.indexOf(u8, hdr, "* w2c_dyn_memory(w2c_dyn* instance);") != null or
        std.mem.indexOf(u8, hdr, "*w2c_dyn_memory(w2c_dyn* instance);") != null;

    if (std.mem.indexOf(u8, hdr, "wasm2c_dyn_is64_env_memory") != null) {
        if (std.mem.indexOf(u8, hdr, "wasm2c_dyn_is64_env_memory = 1;") != null) {
            info.is_memory64 = true;
        }
    }

    // Parse wasm2c_dyn_instantiate(...) signature strictly.
    const sig_needle = "void wasm2c_dyn_instantiate(";
    const sig_pos = std.mem.indexOf(u8, hdr, sig_needle) orelse return null;
    const after_sig = hdr[sig_pos + sig_needle.len ..];
    const close_paren = std.mem.indexOfScalar(u8, after_sig, ')') orelse return null;
    var pit = std.mem.splitScalar(u8, after_sig[0..close_paren], ',');
    var p_idx: usize = 0;
    while (pit.next()) |raw_p| : (p_idx += 1) {
        if (p_idx == 0) continue; // w2c_dyn*
        const p = std.mem.trim(u8, raw_p, " \t\r\n");
        if (p.len == 0) continue;
        if (info.inst_param_count >= info.inst_params.len) return null;
        if (std.mem.indexOf(u8, p, "w2c_env") != null) {
            info.imports_env = true;
            info.inst_params[info.inst_param_count] = 1;
            info.inst_param_count += 1;
        } else if (std.mem.indexOf(u8, p, "w2c_wasi__snapshot__preview1") != null) {
            info.imports_wasi = true;
            info.inst_params[info.inst_param_count] = 2;
            info.inst_param_count += 1;
        } else {
            // Strictly reject unkernel or any non-allowlisted import module!
            return null;
        }
    }

    // Validate EVERY /* import: 'MODULE' 'NAME' */ declaration emitted by wasm2c.
    var pos: usize = 0;
    const imp_prefix = "/* import: '";
    while (std.mem.indexOfPos(u8, hdr, pos, imp_prefix)) |found| {
        const mod_start = found + imp_prefix.len;
        const mod_end = std.mem.indexOfScalarPos(u8, hdr, mod_start, '\'') orelse return null;
        const mod_name = hdr[mod_start..mod_end];
        const sep = "' '";
        if (mod_end + sep.len > hdr.len or !std.mem.eql(u8, hdr[mod_end .. mod_end + sep.len], sep)) return null;
        const sym_start = mod_end + sep.len;
        const sym_end = std.mem.indexOfScalarPos(u8, hdr, sym_start, '\'') orelse return null;
        const sym_name = hdr[sym_start..sym_end];
        if (std.mem.eql(u8, mod_name, "env")) {
            if (!isAllowedEnvImport(sym_name, allow_a64_step)) return null;
        } else if (std.mem.eql(u8, mod_name, "wasi_snapshot_preview1")) {
            if (!isAllowedWasiImport(sym_name)) return null;
        } else {
            return null;
        }
        pos = sym_end + 1;
    }

    // Detect exported entrypoint (narrow allowlist).
    if (std.mem.indexOf(u8, hdr, "u32 w2c_dyn_kw_unikernel_entry(w2c_dyn*, u32, u64, u64);") != null) {
        info.entry_kind = .kw_unikernel_entry;
        info.is_memory64 = true;
    } else if (std.mem.indexOf(u8, hdr, "void w2c_dyn_0x5Fstart(w2c_dyn*);") != null) {
        info.entry_kind = .wasi_start;
    } else if (std.mem.indexOf(u8, hdr, "u32 w2c_dyn_main(w2c_dyn*, u32, u64);") != null) {
        info.entry_kind = .main_argc_argv_64;
        info.is_memory64 = true;
    } else if (std.mem.indexOf(u8, hdr, "u32 w2c_dyn_0x5F_main_argc_argv(w2c_dyn*, u32, u64);") != null) {
        info.entry_kind = .__main_argc_argv_64;
        info.is_memory64 = true;
    } else if (std.mem.indexOf(u8, hdr, "u32 w2c_dyn_main(w2c_dyn*, u32, u32);") != null) {
        info.entry_kind = .main_argc_argv_32;
    } else if (std.mem.indexOf(u8, hdr, "u32 w2c_dyn_0x5F_main_argc_argv(w2c_dyn*, u32, u32);") != null) {
        info.entry_kind = .__main_argc_argv_32;
    } else if (std.mem.indexOf(u8, hdr, "u32 w2c_dyn_main(w2c_dyn*);") != null) {
        info.entry_kind = .main_void;
    } else if (std.mem.indexOf(u8, hdr, "u32 w2c_dyn_0x5F_main_void(w2c_dyn*);") != null) {
        info.entry_kind = .__main_void;
    } else {
        return null;
    }

    // Determine ABI kind.
    if (info.imports_wasi) {
        info.abi_kind = DYN_ABI_WASM32_WASIP1;
    } else {
        info.abi_kind = DYN_ABI_WASM64_UK;
    }

    // Require at least one memory (imported env.memory or exported memory).
    if (!info.imports_env_memory and !info.exports_memory) return null;

    return info;
}

// ---- Parallel Deterministic Cluster Mode Wire Protocol (CMB Lookahead) ----

pub const CLUSTER_MAGIC: u32 = 0x524B434C; // "RKCL"
pub const CLUSTER_VERSION: u32 = 1;
pub const CLUSTER_MAX_NODES: usize = 64;
pub const CLUSTER_MAX_PAYLOAD: usize = 16384;
pub const CLUSTER_MAX_BATCH_EVENTS: usize = 256;

pub const CLUSTER_SYNC_FLAG_BLOCKED: u32 = 1 << 0;
pub const CLUSTER_SYNC_FLAG_EXITING: u32 = 1 << 1;

pub const CLUSTER_RESP_FLAG_SHUTDOWN: u32 = 1 << 0;

pub const CLUSTER_EV_CONNECT: u8 = 1;
pub const CLUSTER_EV_CONN_ACK: u8 = 2;
pub const CLUSTER_EV_DATA: u8 = 3;
pub const CLUSTER_EV_FIN: u8 = 4;
pub const CLUSTER_EV_RST: u8 = 5;

pub const ClusterHello = extern struct {
    magic: u32 = CLUSTER_MAGIC,
    version: u32 = CLUSTER_VERSION,
    node_id: u32 = 0,
    num_nodes: u32 = 1,
    seed: u64 = 1,
    epoch_sec: u64 = 1_704_067_200,
    lookahead_ns: u64 = 1_000_000,
    fuel_quantum: u64 = 100_000,
    fuel_ns_per_unit: u64 = 10,
    schedule: u64 = 0,
    verify_hash: u32 = 0,
    _pad: u32 = 0,
};

pub const ClusterSyncReq = extern struct {
    vtime_ns: u64 = 0,
    want_vtime_ns: u64 = 0,
    flags: u32 = 0,
    exit_code: i32 = 0,
    num_tx: u32 = 0,
    _pad: u32 = 0,
};

pub const ClusterSyncResp = extern struct {
    horizon_ns: u64 = 0,
    jump_vtime_ns: u64 = 0,
    flags: u32 = 0,
    num_rx: u32 = 0,
};

pub const ClusterNetEvent = extern struct {
    emit_vtime_ns: u64 = 0,
    deliver_vtime_ns: u64 = 0,
    conn_id: u64 = 0,
    src_node: u32 = 0,
    dst_node: u32 = 0,
    src_seq: u64 = 0,
    src_port: u16 = 0,
    dst_port: u16 = 0,
    kind: u8 = 0,
    dir: u8 = 0, // 0 = client->server, 1 = server->client
    status: i16 = 0,
    payload_len: u32 = 0,
};

pub fn clusterNodeToIpv4(node_id: u32) [4]u8 {
    return .{ 10, 0, 0, @intCast((node_id % 250) + 1) };
}

pub fn clusterIpv4ToNode(addr: [4]u8, num_nodes: u32) ?u32 {
    if (addr[0] != 10 or addr[1] != 0 or addr[2] != 0) return null;
    if (addr[3] == 0) return null;
    const id: u32 = @as(u32, addr[3]) - 1;
    if (id >= num_nodes or id >= CLUSTER_MAX_NODES) return null;
    return id;
}

pub fn validateClusterHello(h: *const ClusterHello) bool {
    if (h.magic != CLUSTER_MAGIC or h.version != CLUSTER_VERSION) return false;
    if (h.num_nodes == 0 or h.num_nodes > CLUSTER_MAX_NODES) return false;
    if (h.node_id >= h.num_nodes) return false;
    if (h.lookahead_ns == 0) return false;
    return true;
}

pub fn validateClusterNetEvent(ev: *const ClusterNetEvent, num_nodes: u32) bool {
    if (ev.kind < CLUSTER_EV_CONNECT or ev.kind > CLUSTER_EV_RST) return false;
    if (ev.src_node >= num_nodes or ev.dst_node >= num_nodes) return false;
    if (ev.payload_len > CLUSTER_MAX_PAYLOAD) return false;
    if (ev.kind != CLUSTER_EV_DATA and ev.payload_len != 0) return false;
    return true;
}

pub fn clusterEventLessThan(a: *const ClusterNetEvent, b: *const ClusterNetEvent) bool {
    if (a.deliver_vtime_ns != b.deliver_vtime_ns) return a.deliver_vtime_ns < b.deliver_vtime_ns;
    if (a.src_node != b.src_node) return a.src_node < b.src_node;
    return a.src_seq < b.src_seq;
}
