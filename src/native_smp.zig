// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
//
// Native Full-SMP (`--mode fast`) Mach-O/ELF sealing backend.
// Links a prebuilt native-SMP Linux 7.3 kernel bitcode kit + musl bitcode +
// native-smp-init multicall runtime + optional user C/bitcode apps with
// Cross-Kernel LTO, splits into contiguous __UKTEXT/__UKKDATA/__UKUDATA
// segments, embeds the initrd, and compiles/links runtime/native-smp-host.c
// into a standalone native Mach-O (macOS arm64) or ELF (Linux x86_64/arm64) binary.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const R_X86_64_RELATIVE: u32 = 8;
pub const R_AARCH64_RELATIVE: u32 = 1027;

pub const NativeSmpArch = enum {
    arm64,
    x86_64,

    pub fn name(self: NativeSmpArch) []const u8 {
        return switch (self) {
            .arm64 => "arm64",
            .x86_64 => "x86_64",
        };
    }

    pub fn parse(s: []const u8) !NativeSmpArch {
        if (std.mem.eql(u8, s, "arm64") or std.mem.eql(u8, s, "aarch64")) return .arm64;
        if (std.mem.eql(u8, s, "x86_64") or std.mem.eql(u8, s, "amd64") or std.mem.eql(u8, s, "x64")) return .x86_64;
        return error.UnsupportedArch;
    }
};

pub const NativeSmpPlatform = enum {
    darwin,
    linux,

    pub fn host() NativeSmpPlatform {
        return if (builtin.os.tag == .macos) .darwin else .linux;
    }
};

pub const NativeSmpOpt = enum {
    O0,
    O1,
    O2,
    O3,

    pub fn flag(self: NativeSmpOpt) []const u8 {
        return switch (self) {
            .O0 => "-O0",
            .O1 => "-O1",
            .O2 => "-O2",
            .O3 => "-O3",
        };
    }

    pub fn parse(s: []const u8) !NativeSmpOpt {
        if (std.mem.eql(u8, s, "O0") or std.mem.eql(u8, s, "-O0")) return .O0;
        if (std.mem.eql(u8, s, "O1") or std.mem.eql(u8, s, "-O1")) return .O1;
        if (std.mem.eql(u8, s, "O2") or std.mem.eql(u8, s, "-O2")) return .O2;
        if (std.mem.eql(u8, s, "O3") or std.mem.eql(u8, s, "-O3")) return .O3;
        return error.InvalidOptLevel;
    }
};

pub const EnvPair = struct {
    key: []const u8,
    value: []const u8,
};

pub const NativeSmpKitManifest = struct {
    version: u32 = 1,
    arch: []const u8,
    triple: []const u8,
    kernelBc: []const u8,
    kernelObj: []const u8 = "vmlinux.o",
    builtinsObj: []const u8,
    layoutLd: []const u8,
    sysroot: []const u8,
    libcBc: ?[]const u8 = null,
    libcAsm: ?[]const u8 = null,
};

pub const NativeSmpApp = struct {
    /// Multicall command name (e.g. "smp-verify" or "/usr/local/bin/mytool").
    name: []const u8,
    /// Source file (.c) or precompiled LLVM bitcode (.bc) path.
    source: []const u8,
    /// Entry C symbol name in source (default: "main").
    entry_symbol: []const u8 = "main",
};

pub const NativeSmpSealOptions = struct {
    /// Default guest RAM in MiB.
    memory_mib: u32 = 128,
    /// Baked default environment variables.
    env: []const EnvPair = &.{},
    /// Baked default ENTRYPOINT tokens.
    entrypoint: []const []const u8 = &.{},
    /// Baked default CMD tokens.
    cmd: []const []const u8 = &.{},
    /// Reproducible SVR4 newc initrd bytes to embed.
    initrd_bytes: []const u8,
    /// Destination path for the sealed Mach-O / ELF executable.
    output: []const u8,
    /// Path to the rekernel repo root (containing runtime/native-smp-*.c).
    repo_root: []const u8,
    /// Optional explicit native-SMP kit directory (containing kit.json).
    kit_dir: ?[]const u8 = null,
    /// Optional compiled-in C or LLVM bitcode multicall apps.
    apps: []const NativeSmpApp = &.{},
    /// Optimization level (default: O2).
    opt: NativeSmpOpt = .O2,
    /// Enable cross-kernel LTO codegen (default: true).
    lto: bool = true,
    /// Optional host C compiler override for native-smp-host.c.
    cc: ?[]const u8 = null,
    /// Target architecture override (default: host CPU arch).
    arch: ?NativeSmpArch = null,
    /// Target platform override (default: host OS).
    platform: ?NativeSmpPlatform = null,
};

pub const NativeSmpSealResult = struct {
    output_path: []u8,
    binary_bytes: u64,
    text_bytes: usize,
    kdata_bytes: usize,
    udata_bytes: usize,
    reloc_count: usize,
    elapsed_ms: u64,

    pub fn deinit(self: *NativeSmpSealResult, gpa: std.mem.Allocator) void {
        gpa.free(self.output_path);
    }
};

pub const ElfReloc = struct {
    off: u64,
    add: i64,
};

pub const SplitElfResult = struct {
    image: []u8,
    text_bin: []const u8,
    kdata_bin: []const u8,
    udata_bin: []const u8,
    kdata_off: u64,
    udata_off: u64,
    total_sz: u64,
    relocs: []ElfReloc,
    symbols: std.StringHashMapUnmanaged(u64),
    sym_arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *SplitElfResult, gpa: std.mem.Allocator) void {
        gpa.free(self.image);
        gpa.free(self.relocs);
        self.symbols.deinit(gpa);
        self.sym_arena.deinit();
    }
};

pub fn hostNativeArch() !NativeSmpArch {
    return switch (builtin.cpu.arch) {
        .aarch64 => .arm64,
        .x86_64 => .x86_64,
        else => error.UnsupportedArch,
    };
}

fn pathExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn getenvSlice(name: [*:0]const u8) ?[]const u8 {
    const val = c.getenv(name) orelse return null;
    return std.mem.span(val);
}

fn findInPath(gpa: std.mem.Allocator, io: std.Io, cmd: []const u8) !?[]u8 {
    const path_env = getenvSlice("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const cand = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, cmd });
        if (pathExists(io, cand)) return cand;
        gpa.free(cand);
    }
    return null;
}

pub fn findLlvmTool(gpa: std.mem.Allocator, io: std.Io, name: []const u8) ![]u8 {
    const fixed_prefixes = [_][]const u8{
        "/usr/lib/llvm-22/bin",
        "/opt/homebrew/opt/llvm@22/bin",
        "/opt/homebrew/opt/llvm/bin",
        "/opt/homebrew/opt/lld/bin",
        "/opt/homebrew/bin",
    };
    for (fixed_prefixes) |prefix| {
        const cand = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, name });
        if (pathExists(io, cand)) return cand;
        gpa.free(cand);
    }
    const ver_name = try std.fmt.allocPrint(gpa, "{s}-22", .{name});
    defer gpa.free(ver_name);
    if (try findInPath(gpa, io, ver_name)) |found| return found;
    if (try findInPath(gpa, io, name)) |found| return found;
    return error.LlvmToolNotFound;
}

pub fn findHostCompiler(gpa: std.mem.Allocator, io: std.Io, override: ?[]const u8, platform: NativeSmpPlatform) ![]u8 {
    if (override) |cc| return try gpa.dupe(u8, cc);
    if (getenvSlice("REKERNEL_CC")) |env_cc| {
        if (env_cc.len > 0) return try gpa.dupe(u8, env_cc);
    }
    const preferred: []const u8 = if (platform == .darwin) "/usr/bin/clang" else "/usr/lib/llvm-22/bin/clang";
    if (pathExists(io, preferred)) return try gpa.dupe(u8, preferred);
    if (try findInPath(gpa, io, "clang")) |found| return found;
    if (try findInPath(gpa, io, "cc")) |found| return found;
    return error.HostCompilerNotFound;
}

fn isIdentChar(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or
        (ch >= 'A' and ch <= 'Z') or
        (ch >= '0' and ch <= '9') or
        ch == '_' or ch == '.' or ch == '$' or ch == '-';
}

fn isGlobalModifier(tok: []const u8) bool {
    const mods = [_][]const u8{
        "internal",
        "private",
        "dso_local",
        "linkonce",
        "linkonce_odr",
        "weak",
        "weak_odr",
        "common",
        "appending",
        "extern_weak",
        "available_externally",
        "unnamed_addr",
        "local_unnamed_addr",
        "hidden",
        "protected",
    };
    for (mods) |m| {
        if (std.mem.eql(u8, tok, m)) return true;
    }
    if (std.mem.startsWith(u8, tok, "thread_local")) return true;
    if (std.mem.startsWith(u8, tok, "addrspace(")) return true;
    return false;
}

pub const TagResult = struct {
    ir: []u8,
    tagged: usize,
};

/// Pure-Zig LLVM IR pass: move all mutable userland globals into `.udata` /
/// `.ubss` so host COW `fork()` keeps per-process userland state strictly
/// MAP_PRIVATE while Linux kernel globals stay MAP_SHARED.
pub fn tagUserlandGlobalsUdata(gpa: std.mem.Allocator, llvm_ir: []const u8) !TagResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, llvm_ir.len + llvm_ir.len / 16 + 256);

    var tagged: usize = 0;
    var first = true;
    var it = std.mem.splitScalar(u8, llvm_ir, '\n');
    while (it.next()) |raw_line| {
        if (!first) try out.append(gpa, '\n');
        first = false;

        const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
            raw_line[0 .. raw_line.len - 1]
        else
            raw_line;

        var handled = false;
        if (line.len > 1 and line[0] == '@') {
            if (std.mem.indexOfScalar(u8, line, '=')) |eq_idx| {
                const name = std.mem.trim(u8, line[0..eq_idx], " \t");
                if (!std.mem.startsWith(u8, name, "@llvm.")) {
                    var pos: usize = eq_idx + 1;
                    var is_tls = false;
                    var matched_global = false;
                    var global_pos: usize = 0;

                    while (pos < line.len) {
                        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
                        if (pos >= line.len) break;

                        const tok_start = pos;
                        var paren_depth: usize = 0;
                        while (pos < line.len) : (pos += 1) {
                            const ch = line[pos];
                            if (ch == '(') {
                                paren_depth += 1;
                            } else if (ch == ')' and paren_depth > 0) {
                                paren_depth -= 1;
                            } else if ((ch == ' ' or ch == '\t') and paren_depth == 0) {
                                break;
                            }
                        }
                        const tok = line[tok_start..pos];
                        if (std.mem.eql(u8, tok, "global")) {
                            matched_global = true;
                            global_pos = tok_start;
                            break;
                        }
                        if (std.mem.startsWith(u8, tok, "thread_local")) {
                            is_tls = true;
                            break;
                        }
                        if (!isGlobalModifier(tok)) break;
                    }

                    if (matched_global and !is_tls) {
                        const rest = line[global_pos..];
                        if (std.mem.indexOf(u8, rest, ", section \"") == null) {
                            const sec: []const u8 = if (std.mem.indexOf(u8, rest, "zeroinitializer") != null)
                                ".ubss"
                            else
                                ".udata";
                            if (std.mem.indexOf(u8, rest, ", !")) |meta_idx| {
                                try out.appendSlice(gpa, line[0 .. global_pos + meta_idx]);
                                try out.appendSlice(gpa, ", section \"");
                                try out.appendSlice(gpa, sec);
                                try out.append(gpa, '"');
                                try out.appendSlice(gpa, rest[meta_idx..]);
                            } else {
                                try out.appendSlice(gpa, line);
                                try out.appendSlice(gpa, ", section \"");
                                try out.appendSlice(gpa, sec);
                                try out.append(gpa, '"');
                            }
                            tagged += 1;
                            handled = true;
                        }
                    }
                }
            }
        }
        if (!handled) {
            try out.appendSlice(gpa, raw_line);
        }
    }

    return .{
        .ir = try out.toOwnedSlice(gpa),
        .tagged = tagged,
    };
}

fn readU16Le(buf: []const u8, off: usize) !u16 {
    if (off + 2 > buf.len) return error.InvalidElf;
    return std.mem.readInt(u16, buf[off..][0..2], .little);
}

fn readU32Le(buf: []const u8, off: usize) !u32 {
    if (off + 4 > buf.len) return error.InvalidElf;
    return std.mem.readInt(u32, buf[off..][0..4], .little);
}

fn readU64Le(buf: []const u8, off: usize) !u64 {
    if (off + 8 > buf.len) return error.InvalidElf;
    return std.mem.readInt(u64, buf[off..][0..8], .little);
}

fn readI64Le(buf: []const u8, off: usize) !i64 {
    if (off + 8 > buf.len) return error.InvalidElf;
    return std.mem.readInt(i64, buf[off..][0..8], .little);
}

fn readCstr(buf: []const u8, table_off: usize, str_off: usize) ![]const u8 {
    const start = table_off + str_off;
    if (start > buf.len) return error.InvalidElf;
    var end = start;
    while (end < buf.len and buf[end] != 0) : (end += 1) {}
    return buf[start..end];
}

const ElfShdr = struct {
    name_off: u32,
    sh_type: u32,
    flags: u64,
    addr: u64,
    offset: u64,
    size: u64,
    link: u32,
    entsize: u64,
};

fn readShdr(buf: []const u8, e_shoff: usize, e_shentsize: usize, idx: usize) !ElfShdr {
    const o = e_shoff + idx * e_shentsize;
    if (o + 64 > buf.len) return error.InvalidElf;
    return .{
        .name_off = try readU32Le(buf, o + 0),
        .sh_type = try readU32Le(buf, o + 4),
        .flags = try readU64Le(buf, o + 8),
        .addr = try readU64Le(buf, o + 16),
        .offset = try readU64Le(buf, o + 24),
        .size = try readU64Le(buf, o + 32),
        .link = try readU32Le(buf, o + 40),
        .entsize = try readU64Le(buf, o + 56),
    };
}

/// Pure-Zig ELF64 PIE splitter: extracts contiguous RX __UKTEXT,
/// MAP_SHARED __UKKDATA, MAP_PRIVATE __UKUDATA slices, relative relocations
/// (R_AARCH64_RELATIVE and R_X86_64_RELATIVE), and kernel entry symbol offsets.
pub fn splitNativeSmpElf(gpa: std.mem.Allocator, elf_data: []const u8) !SplitElfResult {
    if (elf_data.len < 64 or !std.mem.eql(u8, elf_data[0..4], "\x7fELF")) {
        return error.InvalidElf;
    }
    if (elf_data[4] != 2) return error.UnsupportedElfClass;

    const e_shoff: usize = @intCast(try readU64Le(elf_data, 40));
    const e_shentsize: usize = try readU16Le(elf_data, 58);
    const e_shnum: usize = try readU16Le(elf_data, 60);
    const e_shstrndx: usize = try readU16Le(elf_data, 62);
    if (e_shentsize < 64 or e_shstrndx >= e_shnum) return error.InvalidElf;

    const shstr_hdr = try readShdr(elf_data, e_shoff, e_shentsize, e_shstrndx);
    const shstr_off: usize = @intCast(shstr_hdr.offset);

    var sym_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer sym_arena.deinit();

    var syms: std.StringHashMapUnmanaged(u64) = .empty;
    errdefer syms.deinit(gpa);

    var relocs: std.ArrayList(ElfReloc) = .empty;
    errdefer relocs.deinit(gpa);

    var secs: std.ArrayList(ElfShdr) = .empty;
    defer secs.deinit(gpa);

    for (0..e_shnum) |i| {
        const hdr = try readShdr(elf_data, e_shoff, e_shentsize, i);
        const name = try readCstr(elf_data, shstr_off, hdr.name_off);
        try secs.append(gpa, hdr);

        if (std.mem.eql(u8, name, ".rela.dyn")) {
            const off: usize = @intCast(hdr.offset);
            const sz: usize = @intCast(hdr.size);
            const entsz: usize = @intCast(hdr.entsize);
            if (entsz < 24) return error.InvalidElf;
            var p = off;
            while (p + entsz <= off + sz) : (p += entsz) {
                const r_off = try readU64Le(elf_data, p);
                const r_info = try readU64Le(elf_data, p + 8);
                const r_add = try readI64Le(elf_data, p + 16);
                const r_type: u32 = @truncate(r_info);
                if (r_type != R_AARCH64_RELATIVE and r_type != R_X86_64_RELATIVE) {
                    return error.UnsupportedRelocation;
                }
                try relocs.append(gpa, .{ .off = r_off, .add = r_add });
            }
        } else if (std.mem.eql(u8, name, ".symtab")) {
            if (hdr.link >= e_shnum) return error.InvalidElf;
            const str_hdr = try readShdr(elf_data, e_shoff, e_shentsize, hdr.link);
            const strtab_off: usize = @intCast(str_hdr.offset);
            const off: usize = @intCast(hdr.offset);
            const sz: usize = @intCast(hdr.size);
            const entsz: usize = @intCast(hdr.entsize);
            if (entsz < 24) return error.InvalidElf;
            var p = off;
            while (p + entsz <= off + sz) : (p += entsz) {
                const st_name = try readU32Le(elf_data, p);
                if (st_name == 0) continue;
                const st_val = try readU64Le(elf_data, p + 8);
                const sname = try readCstr(elf_data, strtab_off, st_name);
                const owned_name = try sym_arena.allocator().dupe(u8, sname);
                try syms.put(gpa, owned_name, st_val);
            }
        }
    }

    const kdata_off = syms.get("__kdata_start") orelse return error.MissingLayoutSymbol;
    const udata_off = syms.get("__udata_start") orelse return error.MissingLayoutSymbol;
    const total_sz = syms.get("__udata_end") orelse return error.MissingLayoutSymbol;
    if (kdata_off > udata_off or udata_off > total_sz) return error.InvalidLayout;

    for (relocs.items) |r| {
        if (r.off < kdata_off) return error.RelocationInTextSegment;
    }

    const img = try gpa.alloc(u8, @intCast(total_sz));
    errdefer gpa.free(img);
    @memset(img, 0);

    const SHF_ALLOC: u64 = 2;
    const SHT_NOBITS: u32 = 8;
    for (secs.items) |hdr| {
        if ((hdr.flags & SHF_ALLOC) != 0 and hdr.sh_type != SHT_NOBITS and hdr.size > 0 and hdr.addr < total_sz) {
            const dst: usize = @intCast(hdr.addr);
            const src: usize = @intCast(hdr.offset);
            const len: usize = @intCast(hdr.size);
            if (src + len > elf_data.len or dst + len > img.len) return error.InvalidElf;
            @memcpy(img[dst .. dst + len], elf_data[src .. src + len]);
        }
    }

    const k_off: usize = @intCast(kdata_off);
    const u_off: usize = @intCast(udata_off);
    const t_sz: usize = @intCast(total_sz);

    return .{
        .image = img,
        .text_bin = img[0..k_off],
        .kdata_bin = img[k_off..u_off],
        .udata_bin = img[u_off..t_sz],
        .kdata_off = kdata_off,
        .udata_off = udata_off,
        .total_sz = total_sz,
        .relocs = try relocs.toOwnedSlice(gpa),
        .symbols = syms,
        .sym_arena = sym_arena,
    };
}

fn appendCStringLiteral(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '"' => try out.appendSlice(gpa, "\\\""),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => {
                if (ch < 0x20 or ch >= 0x7f) {
                    var buf: [8]u8 = undefined;
                    const esc = std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{ch}) catch unreachable;
                    try out.appendSlice(gpa, esc);
                } else {
                    try out.append(gpa, ch);
                }
            },
        }
    }
    try out.append(gpa, '"');
}

pub const UkMetaOpts = struct {
    default_mem_mib: u32,
    default_cmdline: []const u8,
    binary_name: []const u8,
};

pub fn generateUkMetaHeader(gpa: std.mem.Allocator, split: *const SplitElfResult, opts: UkMetaOpts) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "#pragma once\n#include <stdint.h>\n");
    var num_buf: [128]u8 = undefined;
    try out.appendSlice(gpa, try std.fmt.bufPrint(&num_buf, "#define UK_DEFAULT_MEM_MIB {d}ULL\n", .{opts.default_mem_mib}));
    try out.appendSlice(gpa, "#define UK_DEFAULT_CMDLINE ");
    try appendCStringLiteral(gpa, &out, opts.default_cmdline);
    try out.appendSlice(gpa, "\n#define UK_BINARY_NAME ");
    try appendCStringLiteral(gpa, &out, opts.binary_name);
    try out.append(gpa, '\n');

    const req_syms = [_]struct { macro: []const u8, sym: []const u8 }{
        .{ .macro = "UK_OFF_START_KERNEL", .sym = "kw_native_start_kernel" },
        .{ .macro = "UK_OFF_SECONDARY_ENTRY", .sym = "kw_native_secondary_entry" },
        .{ .macro = "UK_OFF_FORK_SECONDARY_ENTRY", .sym = "kw_native_fork_secondary_entry" },
        .{ .macro = "UK_OFF_RET_FROM_FORK", .sym = "kw_native_ret_from_fork" },
        .{ .macro = "UK_OFF_USER_IPI_POLL", .sym = "kw_native_user_ipi_poll" },
    };
    for (req_syms) |entry| {
        const val = split.symbols.get(entry.sym) orelse return error.MissingKernelSymbol;
        try out.appendSlice(gpa, try std.fmt.bufPrint(&num_buf, "#define {s} 0x{x}ULL\n", .{ entry.macro, val }));
    }

    const opt_syms = [_]struct { macro: []const u8, sym: []const u8 }{
        .{ .macro = "UK_OFF_FORK_STARTED_CPU", .sym = "kw_fork_started_cpu" },
        .{ .macro = "UK_OFF_HOST_IRQS", .sym = "wasm_host_irqs" },
    };
    for (opt_syms) |entry| {
        const val = split.symbols.get(entry.sym) orelse 0;
        try out.appendSlice(gpa, try std.fmt.bufPrint(&num_buf, "#define {s} 0x{x}ULL\n", .{ entry.macro, val }));
    }

    try out.appendSlice(gpa, try std.fmt.bufPrint(&num_buf, "#define UK_KDATA_OFF 0x{x}ULL\n", .{split.kdata_off}));
    try out.appendSlice(gpa, try std.fmt.bufPrint(&num_buf, "#define UK_UDATA_OFF 0x{x}ULL\n", .{split.udata_off}));
    try out.appendSlice(gpa, try std.fmt.bufPrint(&num_buf, "#define UK_TOTAL_SZ  0x{x}ULL\n", .{split.total_sz}));
    try out.appendSlice(gpa, try std.fmt.bufPrint(&num_buf, "#define UK_NUM_RELOCS {d}ULL\n", .{split.relocs.len}));
    try out.appendSlice(gpa, "static const struct { uint64_t off; int64_t add; } uk_relocs[] = {\n");
    for (split.relocs) |r| {
        if (r.add < 0) {
            const mag: u64 = @intCast(-r.add);
            try out.appendSlice(gpa, try std.fmt.bufPrint(&num_buf, "  {{ 0x{x}ULL, -0x{x}LL }},\n", .{ r.off, mag }));
        } else {
            const mag: u64 = @intCast(r.add);
            try out.appendSlice(gpa, try std.fmt.bufPrint(&num_buf, "  {{ 0x{x}ULL, 0x{x}LL }},\n", .{ r.off, mag }));
        }
    }
    try out.appendSlice(gpa, "};\n");
    return try out.toOwnedSlice(gpa);
}

pub fn generateUkEmbedAsm(
    gpa: std.mem.Allocator,
    platform: NativeSmpPlatform,
    text_bin: []const u8,
    kdata_bin: []const u8,
    udata_bin: []const u8,
    initrd_bin: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (platform == .darwin) {
        try out.appendSlice(gpa, ".section __UKTEXT,__uktext,regular,pure_instructions\n.p2align 14\n.globl _uk_text_bin\n_uk_text_bin:\n.incbin ");
        try appendCStringLiteral(gpa, &out, text_bin);
        try out.appendSlice(gpa, "\n\n.section __UKKDATA,__ukkdata\n.p2align 14\n.globl _uk_kdata_bin\n_uk_kdata_bin:\n.incbin ");
        try appendCStringLiteral(gpa, &out, kdata_bin);
        try out.appendSlice(gpa, "\n\n.section __UKUDATA,__ukudata\n.p2align 14\n.globl _uk_udata_bin\n_uk_udata_bin:\n.incbin ");
        try appendCStringLiteral(gpa, &out, udata_bin);
        try out.appendSlice(gpa, "\n\n.section __DATA,__ukinitrd\n.p2align 4\n.globl _uk_initrd_bin\n_uk_initrd_bin:\n.incbin ");
        try appendCStringLiteral(gpa, &out, initrd_bin);
        try out.appendSlice(gpa, "\n.globl _uk_initrd_bin_end\n_uk_initrd_bin_end:\n");
    } else {
        try out.appendSlice(gpa, ".section .rodata\n.p2align 14\n.globl uk_text_bin\nuk_text_bin:\n.incbin ");
        try appendCStringLiteral(gpa, &out, text_bin);
        try out.appendSlice(gpa, "\n\n.p2align 14\n.globl uk_kdata_bin\nuk_kdata_bin:\n.incbin ");
        try appendCStringLiteral(gpa, &out, kdata_bin);
        try out.appendSlice(gpa, "\n\n.p2align 14\n.globl uk_udata_bin\nuk_udata_bin:\n.incbin ");
        try appendCStringLiteral(gpa, &out, udata_bin);
        try out.appendSlice(gpa, "\n\n.p2align 4\n.globl uk_initrd_bin\nuk_initrd_bin:\n.incbin ");
        try appendCStringLiteral(gpa, &out, initrd_bin);
        try out.appendSlice(gpa, "\n.globl uk_initrd_bin_end\nuk_initrd_bin_end:\n.section .note.GNU-stack,\"\",@progbits\n");
    }
    return try out.toOwnedSlice(gpa);
}

const AppEntryMeta = struct {
    name: []const u8,
    wrapper_sym: []const u8,
    main_sym: []const u8,
};

fn generateCollectionMetaC(
    gpa: std.mem.Allocator,
    env: []const EnvPair,
    entrypoint: []const []const u8,
    cmd: []const []const u8,
    apps: []const AppEntryMeta,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa,
        \\#include <stddef.h>
        \\extern int kw_uk_run_app(int (*main_fn)(int, char **), int argc, char **argv, char **envp);
        \\
        \\
    );
    for (apps) |app| {
        const decl = try std.fmt.allocPrint(gpa,
            "extern int {s}(int argc, char **argv);\n" ++
                "static int {s}(int argc, char **argv, char **envp) {{\n" ++
                "\treturn kw_uk_run_app({s}, argc, argv, envp);\n" ++
                "}}\n\n",
            .{ app.main_sym, app.wrapper_sym, app.main_sym },
        );
        defer gpa.free(decl);
        try out.appendSlice(gpa, decl);
    }

    try out.appendSlice(gpa, "__attribute__((visibility(\"default\")))\nconst char *const rekernel_default_env[] = {\n");
    for (env) |kv| {
        const pair = try std.fmt.allocPrint(gpa, "{s}={s}", .{ kv.key, kv.value });
        defer gpa.free(pair);
        try out.append(gpa, '\t');
        try appendCStringLiteral(gpa, &out, pair);
        try out.appendSlice(gpa, ",\n");
    }
    try out.appendSlice(gpa, "\tNULL\n};\n\n");

    try out.appendSlice(gpa, "__attribute__((visibility(\"default\")))\nconst char *const rekernel_default_argv[] = {\n");
    for (entrypoint) |a| {
        try out.append(gpa, '\t');
        try appendCStringLiteral(gpa, &out, a);
        try out.appendSlice(gpa, ",\n");
    }
    for (cmd) |a| {
        try out.append(gpa, '\t');
        try appendCStringLiteral(gpa, &out, a);
        try out.appendSlice(gpa, ",\n");
    }
    try out.appendSlice(gpa, "\tNULL\n};\n\n");

    try out.appendSlice(gpa,
        \\struct uk_app_entry { const char *name; int (*entry)(int, char **, char **); };
        \\__attribute__((visibility("default")))
        \\const struct uk_app_entry kw_uk_app_table[] = {
        \\
    );
    for (apps) |app| {
        try out.appendSlice(gpa, "\t{ ");
        try appendCStringLiteral(gpa, &out, app.name);
        try out.appendSlice(gpa, ", ");
        try out.appendSlice(gpa, app.wrapper_sym);
        try out.appendSlice(gpa, " },\n");
        const base = std.fs.path.basenamePosix(app.name);
        if (!std.mem.eql(u8, base, app.name)) {
            try out.appendSlice(gpa, "\t{ ");
            try appendCStringLiteral(gpa, &out, base);
            try out.appendSlice(gpa, ", ");
            try out.appendSlice(gpa, app.wrapper_sym);
            try out.appendSlice(gpa, " },\n");
        }
    }
    try out.appendSlice(gpa, "\t{ NULL, NULL }\n};\n");
    return try out.toOwnedSlice(gpa);
}

pub const ResolvedKit = struct {
    dir: []u8,
    manifest: NativeSmpKitManifest,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *ResolvedKit, gpa: std.mem.Allocator) void {
        gpa.free(self.dir);
        self.arena.deinit();
    }
};

pub fn resolveNativeSmpKit(
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    explicit_dir: ?[]const u8,
    arch: NativeSmpArch,
) !ResolvedKit {
    var candidates: [3]?[]const u8 = .{ explicit_dir, getenvSlice("REKERNEL_NATIVE_KIT"), null };
    const default_dir = try std.fmt.allocPrint(gpa, "{s}/build/native-smp-kit/{s}", .{ repo_root, arch.name() });
    defer gpa.free(default_dir);
    candidates[2] = default_dir;

    for (candidates) |maybe_cand| {
        const cand = maybe_cand orelse continue;
        if (cand.len == 0) continue;
        const abs = try std.fs.path.resolve(gpa, &.{cand});
        defer gpa.free(abs);
        const manifest_path = if (std.mem.endsWith(u8, abs, "kit.json"))
            try gpa.dupe(u8, abs)
        else
            try std.fmt.allocPrint(gpa, "{s}/kit.json", .{abs});
        defer gpa.free(manifest_path);

        if (pathExists(io, manifest_path)) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const raw = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, arena.allocator(), .unlimited);
            const parsed = try std.json.parseFromSlice(
                NativeSmpKitManifest,
                arena.allocator(),
                raw,
                .{ .ignore_unknown_fields = true },
            );
            const dir_slice = std.fs.path.dirname(manifest_path) orelse ".";
            return .{
                .dir = try gpa.dupe(u8, dir_slice),
                .manifest = parsed.value,
                .arena = arena,
            };
        }
    }

    return error.NativeSmpKitNotFound;
}

fn runChecked(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]u8 {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .unlimited,
        .stderr_limit = .unlimited,
    });
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| {
            if (code == 0) return res.stdout;
            if (res.stderr.len > 0) {
                std.debug.print("{s}\n", .{res.stderr});
            }
            gpa.free(res.stdout);
            return error.SubprocessFailed;
        },
        else => {
            if (res.stderr.len > 0) {
                std.debug.print("{s}\n", .{res.stderr});
            }
            gpa.free(res.stdout);
            return error.SubprocessFailed;
        },
    }
}

fn renameIrSymbol(gpa: std.mem.Allocator, ir: []const u8, old_sym: []const u8, new_sym: []const u8) ![]u8 {
    const needle = try std.fmt.allocPrint(gpa, "@{s}", .{old_sym});
    defer gpa.free(needle);
    const repl = try std.fmt.allocPrint(gpa, "@{s}", .{new_sym});
    defer gpa.free(repl);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, ir.len + 64);

    var i: usize = 0;
    while (i < ir.len) {
        if (std.mem.startsWith(u8, ir[i..], needle)) {
            const after = i + needle.len;
            const boundary = after >= ir.len or !isIdentChar(ir[after]);
            if (boundary) {
                try out.appendSlice(gpa, repl);
                i = after;
                continue;
            }
        }
        try out.append(gpa, ir[i]);
        i += 1;
    }
    return try out.toOwnedSlice(gpa);
}

fn monotonicNowMs() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    const sec: u64 = @intCast(ts.sec);
    const nsec: u64 = @intCast(ts.nsec);
    return sec * 1000 + nsec / 1_000_000;
}

pub fn buildNativeSmpKit(
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    arch: NativeSmpArch,
    out_dir: ?[]const u8,
    linux_src: ?[]const u8,
) !void {
    const script = try std.fmt.allocPrint(gpa, "{s}/scripts/build-native-smp-kit.sh", .{repo_root});
    defer gpa.free(script);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "bash", script, "--arch", arch.name() });
    if (out_dir) |d| try argv.appendSlice(gpa, &.{ "--out", d });
    if (linux_src) |s| try argv.appendSlice(gpa, &.{ "--linux-src", s });

    const out = try runChecked(gpa, io, argv.items);
    gpa.free(out);
}

pub fn sealNativeSmp(gpa: std.mem.Allocator, io: std.Io, opts: NativeSmpSealOptions) !NativeSmpSealResult {
    const t0 = monotonicNowMs();
    const arch = opts.arch orelse try hostNativeArch();
    const platform = opts.platform orelse NativeSmpPlatform.host();

    var kit = try resolveNativeSmpKit(gpa, io, opts.repo_root, opts.kit_dir, arch);
    defer kit.deinit(gpa);
    if (!std.mem.eql(u8, kit.manifest.arch, arch.name())) {
        return error.KitArchMismatch;
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const host_runtime_src = try std.fmt.allocPrint(a, "{s}/runtime/native-smp-host.c", .{opts.repo_root});
    const init_runtime_src = try std.fmt.allocPrint(a, "{s}/runtime/native-smp-init.c", .{opts.repo_root});

    const kernel_bc_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ kit.dir, kit.manifest.kernelBc });
    const builtins_obj_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ kit.dir, kit.manifest.builtinsObj });
    const layout_ld_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ kit.dir, kit.manifest.layoutLd });
    const sysroot_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ kit.dir, kit.manifest.sysroot });
    const libc_bc_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ kit.dir, kit.manifest.libcBc orelse "sysroot/lib/libc.bc" });
    const libc_asm_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ kit.dir, kit.manifest.libcAsm orelse "sysroot/lib/libc_asm.a" });

    for ([_][]const u8{ kernel_bc_path, builtins_obj_path, layout_ld_path, libc_bc_path }) |req| {
        if (!pathExists(io, req)) return error.NativeSmpKitFileMissing;
    }

    const llvm_clang = try findLlvmTool(a, io, "clang");
    const llvm_link = try findLlvmTool(a, io, "llvm-link");
    const llvm_opt = try findLlvmTool(a, io, "opt");
    const llvm_dis = try findLlvmTool(a, io, "llvm-dis");
    const llvm_as = try findLlvmTool(a, io, "llvm-as");
    const llvm_objcopy = try findLlvmTool(a, io, "llvm-objcopy");
    const ld_lld = try findLlvmTool(a, io, "ld.lld");
    const host_cc = try findHostCompiler(a, io, opts.cc, platform);

    const tmp_root = getenvSlice("TMPDIR") orelse "/tmp";
    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(a, "{s}/rekernel-fast-{d}-{s}", .{
        std.mem.trimEnd(u8, tmp_root, "/"),
        c.getpid(),
        rand_hex,
    });
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    const target_flag = try std.fmt.allocPrint(a, "--target={s}", .{kit.manifest.triple});
    const sysroot_flag = try std.fmt.allocPrint(a, "--sysroot={s}", .{sysroot_dir});
    const sysroot_inc = try std.fmt.allocPrint(a, "{s}/include", .{sysroot_dir});

    var common_user_flags: std.ArrayList([]const u8) = .empty;
    try common_user_flags.appendSlice(a, &.{
        target_flag,
        opts.opt.flag(),
        "-flto=thin",
        "-fPIE",
        "-fvisibility=hidden",
    });
    if (arch == .arm64) {
        try common_user_flags.appendSlice(a, &.{ "-march=armv8.2-a", "-mno-outline-atomics", "-ffixed-x18", "-ffixed-x28" });
    } else {
        try common_user_flags.append(a, "-mno-red-zone");
    }
    try common_user_flags.appendSlice(a, &.{
        "-fno-stack-protector",
        sysroot_flag,
        "-isystem",
        sysroot_inc,
    });

    var user_bcs: std.ArrayList([]const u8) = .empty;

    // 1. Compile native-smp-init.c -> init.bc
    const init_bc = try std.fmt.allocPrint(a, "{s}/native_smp_init.bc", .{tmp_dir});
    {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, llvm_clang);
        try argv.appendSlice(a, common_user_flags.items);
        try argv.appendSlice(a, &.{ "-c", init_runtime_src, "-o", init_bc });
        const o = try runChecked(gpa, io, argv.items);
        gpa.free(o);
    }
    try user_bcs.append(a, init_bc);

    // 2. Compile optional user multicall C / bitcode apps with isolated entry symbols
    var app_entries: std.ArrayList(AppEntryMeta) = .empty;
    for (opts.apps, 0..) |app, i| {
        const src_abs = try std.fs.path.resolve(a, &.{app.source});
        if (!pathExists(io, src_abs)) return error.AppSourceNotFound;

        const main_sym = try std.fmt.allocPrint(a, "rekernel_app_main_{d}", .{i});
        const wrapper_sym = try std.fmt.allocPrint(a, "rekernel_app_entry_{d}", .{i});
        const app_bc = try std.fmt.allocPrint(a, "{s}/app_{d}.bc", .{ tmp_dir, i });

        if (std.mem.endsWith(u8, src_abs, ".bc")) {
            if (!std.mem.eql(u8, app.entry_symbol, main_sym)) {
                const ir = try runChecked(gpa, io, &.{ llvm_dis, src_abs, "-o", "-" });
                defer gpa.free(ir);
                const renamed = try renameIrSymbol(gpa, ir, app.entry_symbol, main_sym);
                defer gpa.free(renamed);
                const renamed_ll = try std.fmt.allocPrint(a, "{s}/app_{d}.ll", .{ tmp_dir, i });
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = renamed_ll, .data = renamed });
                const o = try runChecked(gpa, io, &.{ llvm_as, renamed_ll, "-o", app_bc });
                gpa.free(o);
            } else {
                const raw = try std.Io.Dir.cwd().readFileAlloc(io, src_abs, gpa, .unlimited);
                defer gpa.free(raw);
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = app_bc, .data = raw });
            }
        } else {
            const def_flag = try std.fmt.allocPrint(a, "-D{s}={s}", .{ app.entry_symbol, main_sym });
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.append(a, llvm_clang);
            try argv.appendSlice(a, common_user_flags.items);
            try argv.appendSlice(a, &.{ def_flag, "-c", src_abs, "-o", app_bc });
            const o = try runChecked(gpa, io, argv.items);
            gpa.free(o);
        }

        const app_int_bc = try std.fmt.allocPrint(a, "{s}/app_{d}_int.bc", .{ tmp_dir, i });
        const pub_flag = try std.fmt.allocPrint(a, "-internalize-public-api-list={s}", .{main_sym});
        const o = try runChecked(gpa, io, &.{ llvm_opt, "-passes=internalize", pub_flag, app_bc, "-o", app_int_bc });
        gpa.free(o);

        try user_bcs.append(a, app_int_bc);
        try app_entries.append(a, .{
            .name = app.name,
            .wrapper_sym = wrapper_sym,
            .main_sym = main_sym,
        });
    }

    // 3. Generate & compile collection metadata (ENV, ENTRYPOINT/CMD, kw_uk_app_table[])
    const meta_src = try std.fmt.allocPrint(a, "{s}/rekernel_collection_meta.c", .{tmp_dir});
    const meta_bc = try std.fmt.allocPrint(a, "{s}/rekernel_collection_meta.bc", .{tmp_dir});
    {
        const meta_c = try generateCollectionMetaC(gpa, opts.env, opts.entrypoint, opts.cmd, app_entries.items);
        defer gpa.free(meta_c);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_src, .data = meta_c });

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, llvm_clang);
        try argv.appendSlice(a, common_user_flags.items);
        try argv.appendSlice(a, &.{ "-c", meta_src, "-o", meta_bc });
        const o = try runChecked(gpa, io, argv.items);
        gpa.free(o);
    }
    try user_bcs.append(a, meta_bc);

    // 4. Link userland + musl libc.bc -> internalize + globaldce -> tag .udata/.ubss
    const user_raw_bc = try std.fmt.allocPrint(a, "{s}/user_raw.bc", .{tmp_dir});
    const user_int_bc = try std.fmt.allocPrint(a, "{s}/user_internal.bc", .{tmp_dir});
    const user_udata_bc = try std.fmt.allocPrint(a, "{s}/user_udata.bc", .{tmp_dir});
    {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, llvm_link);
        try argv.appendSlice(a, user_bcs.items);
        try argv.appendSlice(a, &.{ libc_bc_path, "-o", user_raw_bc });
        const o = try runChecked(gpa, io, argv.items);
        gpa.free(o);
    }
    {
        const o = try runChecked(gpa, io, &.{
            llvm_opt,
            "-passes=internalize,globaldce",
            "-internalize-public-api-list=kw_unikernel_entry,kw_uk_app_table,kw_uk_run_app,__sigsetjmp_tail,setjmp,longjmp,_setjmp,_longjmp,sigsetjmp",
            user_raw_bc,
            "-o",
            user_int_bc,
        });
        gpa.free(o);
    }
    {
        const user_ir = try runChecked(gpa, io, &.{ llvm_dis, user_int_bc, "-o", "-" });
        defer gpa.free(user_ir);
        const tagged = try tagUserlandGlobalsUdata(gpa, user_ir);
        defer gpa.free(tagged.ir);
        const tagged_ll = try std.fmt.allocPrint(a, "{s}/user_udata.ll", .{tmp_dir});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tagged_ll, .data = tagged.ir });
        const o = try runChecked(gpa, io, &.{ llvm_as, tagged_ll, "-o", user_udata_bc });
        gpa.free(o);
    }

    // 5. Cross-Kernel LTO merge: Linux 7.3 kernel.bc + user_udata.bc -> merged.o -> PIE ELF
    const merged_bc = try std.fmt.allocPrint(a, "{s}/merged.bc", .{tmp_dir});
    const merged_obj = try std.fmt.allocPrint(a, "{s}/merged.o", .{tmp_dir});
    const merged_clean_obj = try std.fmt.allocPrint(a, "{s}/merged_clean.o", .{tmp_dir});
    const pie_elf = try std.fmt.allocPrint(a, "{s}/sealed.elf", .{tmp_dir});

    {
        const o = try runChecked(gpa, io, &.{ llvm_link, kernel_bc_path, user_udata_bc, "-o", merged_bc });
        gpa.free(o);
    }
    {
        const codegen_opt: NativeSmpOpt = if (!opts.lto) .O1 else opts.opt;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            llvm_clang,
            target_flag,
            codegen_opt.flag(),
            "-fPIE",
            "-fvisibility=hidden",
        });
        if (arch == .arm64) {
            try argv.appendSlice(a, &.{ "-march=armv8.2-a", "-mno-outline-atomics", "-ffixed-x18", "-ffixed-x28" });
        } else {
            try argv.append(a, "-mno-red-zone");
        }
        try argv.appendSlice(a, &.{ "-c", merged_bc, "-o", merged_obj });
        const o = try runChecked(gpa, io, argv.items);
        gpa.free(o);
    }
    {
        const o = try runChecked(gpa, io, &.{ llvm_objcopy, "--remove-section=.export_symbol", merged_obj, merged_clean_obj });
        gpa.free(o);
    }
    {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            ld_lld,
            "-pie",
            "--no-dynamic-linker",
            "-T",
            layout_ld_path,
            "-z",
            "max-page-size=0x4000",
            "-z",
            "common-page-size=0x4000",
            merged_clean_obj,
        });
        if (pathExists(io, libc_asm_path)) try argv.append(a, libc_asm_path);
        try argv.appendSlice(a, &.{ builtins_obj_path, "-o", pie_elf });
        const o = try runChecked(gpa, io, argv.items);
        gpa.free(o);
    }

    // 6. Split PIE ELF into contiguous uk_text.bin / uk_kdata.bin / uk_udata.bin + uk_meta.h
    const elf_bytes = try std.Io.Dir.cwd().readFileAlloc(io, pie_elf, gpa, .unlimited);
    defer gpa.free(elf_bytes);
    var split = try splitNativeSmpElf(gpa, elf_bytes);
    defer split.deinit(gpa);

    const text_bin_path = try std.fmt.allocPrint(a, "{s}/uk_text.bin", .{tmp_dir});
    const kdata_bin_path = try std.fmt.allocPrint(a, "{s}/uk_kdata.bin", .{tmp_dir});
    const udata_bin_path = try std.fmt.allocPrint(a, "{s}/uk_udata.bin", .{tmp_dir});
    const initrd_bin_path = try std.fmt.allocPrint(a, "{s}/uk_initrd.bin", .{tmp_dir});
    const meta_header_path = try std.fmt.allocPrint(a, "{s}/uk_meta.h", .{tmp_dir});
    const embed_asm_path = try std.fmt.allocPrint(a, "{s}/uk_embed.S", .{tmp_dir});

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = text_bin_path, .data = split.text_bin });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = kdata_bin_path, .data = split.kdata_bin });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = udata_bin_path, .data = split.udata_bin });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = initrd_bin_path, .data = opts.initrd_bytes });

    const output_path = try std.fs.path.resolve(gpa, &.{opts.output});
    errdefer gpa.free(output_path);

    {
        const meta_h = try generateUkMetaHeader(gpa, &split, .{
            .default_mem_mib = opts.memory_mib,
            .default_cmdline = "console=hvc0 quiet",
            .binary_name = std.fs.path.basename(output_path),
        });
        defer gpa.free(meta_h);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_header_path, .data = meta_h });
    }
    {
        const embed_s = try generateUkEmbedAsm(gpa, platform, text_bin_path, kdata_bin_path, udata_bin_path, initrd_bin_path);
        defer gpa.free(embed_s);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = embed_asm_path, .data = embed_s });
    }

    // 7. Compile and link native-smp-host.c + uk_embed.S into final Mach-O or ELF executable
    if (std.fs.path.dirname(output_path)) |out_parent| {
        try std.Io.Dir.cwd().createDirPath(io, out_parent);
    }
    {
        const inc_flag = try std.fmt.allocPrint(a, "-I{s}", .{tmp_dir});
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ host_cc, "-O2", "-Wall", "-Wextra" });
        if (arch == .arm64) try argv.append(a, "-ffixed-x28");
        try argv.append(a, inc_flag);
        if (platform == .darwin) {
            try argv.appendSlice(a, &.{ "-Wno-deprecated-declarations", "-Wl,-segprot,__UKTEXT,rx,rx" });
        }
        try argv.appendSlice(a, &.{ host_runtime_src, embed_asm_path, "-o", output_path, "-lpthread" });
        const o = try runChecked(gpa, io, argv.items);
        gpa.free(o);
    }

    const out_z = try gpa.dupeSentinel(u8, output_path, 0);
    defer gpa.free(out_z);
    _ = c.chmod(out_z.ptr, 0o755);

    const st = try std.Io.Dir.cwd().statFile(io, output_path, .{});
    const elapsed = monotonicNowMs() -| t0;

    return .{
        .output_path = output_path,
        .binary_bytes = st.size,
        .text_bytes = split.text_bin.len,
        .kdata_bytes = split.kdata_bin.len,
        .udata_bytes = split.udata_bin.len,
        .reloc_count = split.relocs.len,
        .elapsed_ms = elapsed,
    };
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "tagUserlandGlobalsUdata tags mutable globals into .udata/.ubss and skips constants/specials" {
    const gpa = std.testing.allocator;
    const ir =
        \\@g_counter = internal global i32 42, align 4
        \\@g_zero = dso_local global [64 x i8] zeroinitializer, align 16
        \\@g_meta = global i64 7, !dbg !12
        \\@g_const = private unnamed_addr constant [6 x i8] c"hello\00", align 1
        \\@g_tls = thread_local global i32 0, align 4
        \\@g_pinned = global i32 1, section ".custom", align 4
        \\@llvm.used = appending global [1 x ptr] [ptr @g_counter], section "llvm.metadata"
    ;
    const res = try tagUserlandGlobalsUdata(gpa, ir);
    defer gpa.free(res.ir);

    try std.testing.expectEqual(@as(usize, 3), res.tagged);
    try std.testing.expect(std.mem.indexOf(u8, res.ir, "@g_counter = internal global i32 42, align 4, section \".udata\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.ir, "@g_zero = dso_local global [64 x i8] zeroinitializer, align 16, section \".ubss\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.ir, "@g_meta = global i64 7, section \".udata\", !dbg !12") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.ir, "@g_const = private unnamed_addr constant [6 x i8] c\"hello\\00\", align 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.ir, "@g_tls = thread_local global i32 0, align 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.ir, "@g_pinned = global i32 1, section \".custom\", align 4") != null);
}

fn buildMinimalTestElf(gpa: std.mem.Allocator, reloc_type: u32) ![]u8 {
    // Sections: 0=NULL, 1=.text, 2=.data, 3=.udata, 4=.rela.dyn, 5=.symtab, 6=.strtab, 7=.shstrtab
    const shstrtab = "\x00.text\x00.data\x00.udata\x00.rela.dyn\x00.symtab\x00.strtab\x00.shstrtab\x00";
    const sym_names = [_][]const u8{
        "__kdata_start",
        "__udata_start",
        "__udata_end",
        "kw_native_start_kernel",
        "kw_native_secondary_entry",
        "kw_native_fork_secondary_entry",
        "kw_native_ret_from_fork",
        "kw_native_user_ipi_poll",
        "kw_fork_started_cpu",
        "wasm_host_irqs",
    };
    const sym_vals = [_]u64{
        0x4000,
        0x8000,
        0xc000,
        0x100,
        0x200,
        0x300,
        0x400,
        0x500,
        0x4100,
        0x4200,
    };

    var strtab: std.ArrayList(u8) = .empty;
    defer strtab.deinit(gpa);
    try strtab.append(gpa, 0);
    var name_offs: [sym_names.len]u32 = undefined;
    for (sym_names, 0..) |nm, idx| {
        name_offs[idx] = @intCast(strtab.items.len);
        try strtab.appendSlice(gpa, nm);
        try strtab.append(gpa, 0);
    }

    var symtab: std.ArrayList(u8) = .empty;
    defer symtab.deinit(gpa);
    try symtab.appendNTimes(gpa, 0, 24); // STN_UNDEF
    for (sym_names, 0..) |_, idx| {
        var ent: [24]u8 = @splat(0);
        std.mem.writeInt(u32, ent[0..4], name_offs[idx], .little);
        std.mem.writeInt(u64, ent[8..16], sym_vals[idx], .little);
        try symtab.appendSlice(gpa, &ent);
    }

    var rela: [24]u8 = @splat(0);
    std.mem.writeInt(u64, rela[0..8], 0x4080, .little);
    std.mem.writeInt(u64, rela[8..16], reloc_type, .little);
    std.mem.writeInt(i64, rela[16..24], 0x100, .little);

    const text_bytes = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const data_bytes = [_]u8{ 0xca, 0xfe, 0xba, 0xbe };
    const udata_bytes = [_]u8{ 0x11, 0x22, 0x33, 0x44 };

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendNTimes(gpa, 0, 64); // ELF64 header

    const text_off = buf.items.len;
    try buf.appendSlice(gpa, &text_bytes);
    const data_off = buf.items.len;
    try buf.appendSlice(gpa, &data_bytes);
    const udata_off = buf.items.len;
    try buf.appendSlice(gpa, &udata_bytes);
    const rela_off = buf.items.len;
    try buf.appendSlice(gpa, &rela);
    const symtab_off = buf.items.len;
    try buf.appendSlice(gpa, symtab.items);
    const strtab_off = buf.items.len;
    try buf.appendSlice(gpa, strtab.items);
    const shstrtab_off = buf.items.len;
    try buf.appendSlice(gpa, shstrtab);

    const shoff = buf.items.len;
    const sh_specs = [_]ElfShdr{
        .{ .name_off = 0, .sh_type = 0, .flags = 0, .addr = 0, .offset = 0, .size = 0, .link = 0, .entsize = 0 },
        .{ .name_off = @intCast(std.mem.indexOf(u8, shstrtab, ".text").?), .sh_type = 1, .flags = 6, .addr = 0, .offset = text_off, .size = text_bytes.len, .link = 0, .entsize = 0 },
        .{ .name_off = @intCast(std.mem.indexOf(u8, shstrtab, ".data").?), .sh_type = 1, .flags = 3, .addr = 0x4000, .offset = data_off, .size = data_bytes.len, .link = 0, .entsize = 0 },
        .{ .name_off = @intCast(std.mem.indexOf(u8, shstrtab, ".udata").?), .sh_type = 1, .flags = 3, .addr = 0x8000, .offset = udata_off, .size = udata_bytes.len, .link = 0, .entsize = 0 },
        .{ .name_off = @intCast(std.mem.indexOf(u8, shstrtab, ".rela.dyn").?), .sh_type = 4, .flags = 0, .addr = 0, .offset = rela_off, .size = rela.len, .link = 0, .entsize = 24 },
        .{ .name_off = @intCast(std.mem.indexOf(u8, shstrtab, ".symtab").?), .sh_type = 2, .flags = 0, .addr = 0, .offset = symtab_off, .size = symtab.items.len, .link = 6, .entsize = 24 },
        .{ .name_off = @intCast(std.mem.indexOf(u8, shstrtab, ".strtab").?), .sh_type = 3, .flags = 0, .addr = 0, .offset = strtab_off, .size = strtab.items.len, .link = 0, .entsize = 0 },
        .{ .name_off = @intCast(std.mem.indexOf(u8, shstrtab, ".shstrtab").?), .sh_type = 3, .flags = 0, .addr = 0, .offset = shstrtab_off, .size = shstrtab.len, .link = 0, .entsize = 0 },
    };
    for (sh_specs) |sh| {
        var raw: [64]u8 = @splat(0);
        std.mem.writeInt(u32, raw[0..4], sh.name_off, .little);
        std.mem.writeInt(u32, raw[4..8], sh.sh_type, .little);
        std.mem.writeInt(u64, raw[8..16], sh.flags, .little);
        std.mem.writeInt(u64, raw[16..24], sh.addr, .little);
        std.mem.writeInt(u64, raw[24..32], sh.offset, .little);
        std.mem.writeInt(u64, raw[32..40], sh.size, .little);
        std.mem.writeInt(u32, raw[40..44], sh.link, .little);
        std.mem.writeInt(u64, raw[56..64], sh.entsize, .little);
        try buf.appendSlice(gpa, &raw);
    }

    // Fill ELF64 header
    @memcpy(buf.items[0..4], "\x7fELF");
    buf.items[4] = 2; // ELFCLASS64
    buf.items[5] = 1; // ELFDATA2LSB
    buf.items[6] = 1; // EV_CURRENT
    std.mem.writeInt(u64, buf.items[40..48], shoff, .little);
    std.mem.writeInt(u16, buf.items[58..60], 64, .little);
    std.mem.writeInt(u16, buf.items[60..62], @intCast(sh_specs.len), .little);
    std.mem.writeInt(u16, buf.items[62..64], 7, .little);

    return try buf.toOwnedSlice(gpa);
}

test "splitNativeSmpElf handles R_AARCH64_RELATIVE and R_X86_64_RELATIVE and generates uk_meta.h" {
    const gpa = std.testing.allocator;
    for ([_]u32{ R_AARCH64_RELATIVE, R_X86_64_RELATIVE }) |rtype| {
        const elf = try buildMinimalTestElf(gpa, rtype);
        defer gpa.free(elf);

        var split = try splitNativeSmpElf(gpa, elf);
        defer split.deinit(gpa);

        try std.testing.expectEqual(@as(u64, 0x4000), split.kdata_off);
        try std.testing.expectEqual(@as(u64, 0x8000), split.udata_off);
        try std.testing.expectEqual(@as(u64, 0xc000), split.total_sz);
        try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, split.text_bin[0..4]);
        try std.testing.expectEqualSlices(u8, &.{ 0xca, 0xfe, 0xba, 0xbe }, split.kdata_bin[0..4]);
        try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0x44 }, split.udata_bin[0..4]);
        try std.testing.expectEqual(@as(usize, 1), split.relocs.len);
        try std.testing.expectEqual(@as(u64, 0x4080), split.relocs[0].off);
        try std.testing.expectEqual(@as(i64, 0x100), split.relocs[0].add);

        const hdr = try generateUkMetaHeader(gpa, &split, .{
            .default_mem_mib = 256,
            .default_cmdline = "console=hvc0 quiet",
            .binary_name = "demo-fast",
        });
        defer gpa.free(hdr);

        try std.testing.expect(std.mem.indexOf(u8, hdr, "#define UK_DEFAULT_MEM_MIB 256ULL") != null);
        try std.testing.expect(std.mem.indexOf(u8, hdr, "#define UK_BINARY_NAME \"demo-fast\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, hdr, "#define UK_OFF_START_KERNEL 0x100ULL") != null);
        try std.testing.expect(std.mem.indexOf(u8, hdr, "#define UK_OFF_HOST_IRQS 0x4200ULL") != null);
        try std.testing.expect(std.mem.indexOf(u8, hdr, "{ 0x4080ULL, 0x100LL }") != null);
    }
}

test "generateUkEmbedAsm emits Mach-O segments on darwin and .rodata on linux" {
    const gpa = std.testing.allocator;
    const mac_s = try generateUkEmbedAsm(gpa, .darwin, "/tmp/t.bin", "/tmp/k.bin", "/tmp/u.bin", "/tmp/i.bin");
    defer gpa.free(mac_s);
    try std.testing.expect(std.mem.indexOf(u8, mac_s, ".section __UKTEXT,__uktext") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_s, ".globl _uk_initrd_bin_end") != null);

    const lin_s = try generateUkEmbedAsm(gpa, .linux, "/tmp/t.bin", "/tmp/k.bin", "/tmp/u.bin", "/tmp/i.bin");
    defer gpa.free(lin_s);
    try std.testing.expect(std.mem.indexOf(u8, lin_s, ".section .rodata") != null);
    try std.testing.expect(std.mem.indexOf(u8, lin_s, ".note.GNU-stack") != null);
}

test "resolveNativeSmpKit loads valid kit.json and reports error when missing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = "/tmp/rekernel-zig-kit-test";
    try std.Io.Dir.cwd().createDirPath(io, tmp_root);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const kit_json =
        \\{
        \\  "version": 1,
        \\  "arch": "arm64",
        \\  "triple": "aarch64-linux-gnu",
        \\  "kernelBc": "kernel.bc",
        \\  "kernelObj": "vmlinux.o",
        \\  "builtinsObj": "uk_builtins.o",
        \\  "layoutLd": "uk_layout.ld",
        \\  "sysroot": "sysroot",
        \\  "libcBc": "sysroot/lib/libc.bc",
        \\  "libcAsm": "sysroot/lib/libc_asm.a"
        \\}
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_root ++ "/kit.json", .data = kit_json });

    var resolved = try resolveNativeSmpKit(gpa, io, "/nonexistent", tmp_root, .arm64);
    defer resolved.deinit(gpa);
    try std.testing.expectEqualStrings("aarch64-linux-gnu", resolved.manifest.triple);
    try std.testing.expectEqualStrings("kernel.bc", resolved.manifest.kernelBc);

    try std.testing.expectError(
        error.NativeSmpKitNotFound,
        resolveNativeSmpKit(gpa, io, "/nonexistent-root-xyz", "/nonexistent-kit-xyz", .x86_64),
    );
}
