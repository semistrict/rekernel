// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Pure-Zig relocatable WebAssembly (.o) object localizer & analyzer for
// CONFIG_KW_UNIKERNEL native wasm64 userspace linking:
//   - Localizes all defined symbols except an explicit keep/rename set so
//     multiple user apps + musl link into one Linux 7.3 vmlinux.o with zero
//     symbol collisions.
//   - Detects `main` parameter arity (0, 2, or 3) from Wasm Type + Function sections.
//   - Defers LINKING_INIT_FUNCS (__attribute__((constructor))) to named symbols
//     invoked after Linux boots.
//   - Tags userland mutable data segments (.data*/.bss*/.tdata*/.tbss*/custom)
//     into `.uk.user.data` / `.uk.user.bss` so they land in a contiguous
//     page-aligned region before `_end` (ready for MAP_PRIVATE COW fork()).

const std = @import("std");

pub const WASM_SYM_BINDING_WEAK: u32 = 0x01;
pub const WASM_SYM_BINDING_LOCAL: u32 = 0x02;
pub const WASM_SYM_VISIBILITY_HIDDEN: u32 = 0x04;
pub const WASM_SYM_UNDEFINED: u32 = 0x10;
pub const WASM_SYM_EXPLICIT_NAME: u32 = 0x40;

const SYMTAB_FUNCTION: u8 = 0;
const SYMTAB_DATA: u8 = 1;
const SYMTAB_GLOBAL: u8 = 2;
const SYMTAB_SECTION: u8 = 3;
const SYMTAB_EVENT: u8 = 4;
const SYMTAB_TABLE: u8 = 5;

const LINKING_SEGMENT_INFO: u8 = 5;
const LINKING_INIT_FUNCS: u8 = 6;
const LINKING_SYMBOL_TABLE: u8 = 8;

const WASM_SEG_FLAG_TLS: u32 = 0x02;

const SECTION_TYPE: u8 = 1;
const SECTION_IMPORT: u8 = 2;
const SECTION_FUNCTION: u8 = 3;

pub const MainArity = enum(u8) {
    zero = 0,
    two = 2,
    three = 3,
};

pub const RenamePair = struct {
    from: []const u8,
    to: []const u8,
};

pub const LocalizeOptions = struct {
    keep: []const []const u8 = &.{"kw_unikernel_entry"},
    renames: []const RenamePair = &.{},
    ctor_prefix: []const u8 = "__uk_ctor_",
    tag_user_cow_segments: bool = false,
};

pub const LocalizeResult = struct {
    bytes: []u8,
    localized_count: usize,
    init_func_count: usize,
    ctor_names: [][]u8,
    main_arity: MainArity,
};

fn readUleb(buf: []const u8, pos: *usize) !u64 {
    var v: u64 = 0;
    var shift: u6 = 0;
    while (true) {
        if (pos.* >= buf.len) return error.TruncatedLeb128;
        const b = buf[pos.*];
        pos.* += 1;
        v |= @as(u64, b & 0x7f) << shift;
        if ((b & 0x80) == 0) return v;
        if (shift >= 63) return error.Leb128Overflow;
        shift += 7;
    }
}

fn skipLeb(buf: []const u8, pos: *usize) !void {
    while (true) {
        if (pos.* >= buf.len) return error.TruncatedLeb128;
        const b = buf[pos.*];
        pos.* += 1;
        if ((b & 0x80) == 0) return;
    }
}

fn appendUleb(gpa: std.mem.Allocator, out: *std.ArrayList(u8), val: u64) !void {
    var n = val;
    while (true) {
        var b: u8 = @intCast(n & 0x7f);
        n >>= 7;
        if (n != 0) b |= 0x80;
        try out.append(gpa, b);
        if (n == 0) break;
    }
}

fn readUlebU32(buf: []const u8, pos: *usize) !u32 {
    const v = try readUleb(buf, pos);
    if (v > std.math.maxInt(u32)) return error.Leb128Overflow;
    return @intCast(v);
}

fn readUlebUsize(buf: []const u8, pos: *usize) !usize {
    const v = try readUleb(buf, pos);
    if (v > std.math.maxInt(usize)) return error.Leb128Overflow;
    return @intCast(v);
}

fn readStr(buf: []const u8, pos: *usize) ![]const u8 {
    const len = try readUlebUsize(buf, pos);
    if (len > buf.len - pos.*) return error.TruncatedWasmString;
    const s = buf[pos.* .. pos.* + len];
    pos.* += len;
    return s;
}

fn appendStr(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try appendUleb(gpa, out, s.len);
    try out.appendSlice(gpa, s);
}

fn skipLimits(buf: []const u8, pos: *usize) !void {
    if (pos.* >= buf.len) return error.TruncatedWasm;
    const flags = buf[pos.*];
    pos.* += 1;
    try skipLeb(buf, pos); // min
    if ((flags & 0x01) != 0) try skipLeb(buf, pos); // max
}

const ImportInfo = struct {
    func_count: usize = 0,
    func_type_indices: std.ArrayList(u32) = .empty,
    func_names: std.ArrayList([]const u8) = .empty,
    global_names: std.ArrayList([]const u8) = .empty,
    table_names: std.ArrayList([]const u8) = .empty,
    event_names: std.ArrayList([]const u8) = .empty,

    /// Of a kind that has imports.
    fn names(info: *const ImportInfo, kind: u8) []const []const u8 {
        return switch (kind) {
            SYMTAB_FUNCTION => info.func_names.items,
            SYMTAB_GLOBAL => info.global_names.items,
            SYMTAB_TABLE => info.table_names.items,
            SYMTAB_EVENT => info.event_names.items,
            else => &.{},
        };
    }
};

fn parseTypeSection(gpa: std.mem.Allocator, buf: []const u8, start: usize, end: usize) ![]u32 {
    const sec = buf[0..end];
    var p = start;
    const count = try readUlebUsize(sec, &p);
    if (count > end - p) return error.TruncatedWasm;
    var param_counts = try gpa.alloc(u32, count);
    @memset(param_counts, 2);
    for (0..count) |i| {
        if (p >= end) return error.TruncatedWasm;
        const tag = sec[p];
        p += 1;
        if (tag == 0x60) { // func type
            const nparams = try readUlebU32(sec, &p);
            if (nparams > end - p) return error.TruncatedWasm;
            p += nparams;
            const nresults = try readUlebUsize(sec, &p);
            if (nresults > end - p) return error.TruncatedWasm;
            p += nresults;
            param_counts[i] = nparams;
        } else {
            param_counts[i] = 2;
            break;
        }
    }
    return param_counts;
}

fn parseImportSection(gpa: std.mem.Allocator, buf: []const u8, start: usize, end: usize) !ImportInfo {
    const sec = buf[0..end];
    var info: ImportInfo = .{};
    var p = start;
    const count = try readUlebUsize(sec, &p);
    if (count > end - p) return error.TruncatedWasm;
    for (0..count) |_| {
        if (p >= end) break;
        _ = try readStr(sec, &p); // module
        const field = try readStr(sec, &p); // field
        if (p >= end) return error.TruncatedWasm;
        const kind = sec[p];
        p += 1;
        switch (kind) {
            0x00 => { // func
                const tidx = try readUlebU32(sec, &p);
                try info.func_type_indices.append(gpa, tidx);
                try info.func_names.append(gpa, field);
                info.func_count += 1;
            },
            0x01 => { // table
                try info.table_names.append(gpa, field);
                if (p >= end) return error.TruncatedWasm;
                p += 1;
                try skipLimits(sec, &p);
            },
            0x02 => { // memory
                try skipLimits(sec, &p);
            },
            0x03 => { // global
                try info.global_names.append(gpa, field);
                if (end - p < 2) return error.TruncatedWasm;
                p += 2;
            },
            0x04 => { // tag/event
                try info.event_names.append(gpa, field);
                if (p >= end) return error.TruncatedWasm;
                p += 1;
                try skipLeb(sec, &p);
            },
            else => return error.UnknownWasmImportKind,
        }
    }
    return info;
}

fn parseFunctionSection(gpa: std.mem.Allocator, buf: []const u8, start: usize, end: usize) ![]u32 {
    const sec = buf[0..end];
    var p = start;
    const count = try readUlebUsize(sec, &p);
    if (count > end - p) return error.TruncatedWasm;
    var out = try gpa.alloc(u32, count);
    for (0..count) |i| {
        if (p >= end) return error.TruncatedWasm;
        out[i] = try readUlebU32(sec, &p);
    }
    return out;
}

/// An entry of the symbol table of the section "linking".
const Symbol = struct {
    kind: u8,
    flags: u32,
    /// Of a function, global, table or tag: among all of them, the imported ones first.
    index: usize = 0,
    /// Null for an import that is called what its import is called, and for a section.
    name: ?[]const u8 = null,
    /// It is an import. The flags may not say so (`wasm-ld -r`, of what a weak reference did not find in an archive).
    is_undefined: bool,
    /// What the table has of it, in which the flags are.
    bytes: []const u8,
    flags_start: usize,
    flags_end: usize,

    fn flag(symbol: Symbol, mask: u32) bool {
        return symbol.flags & mask != 0;
    }
};

const SymbolTable = struct {
    /// The subsection.
    buf: []const u8,
    pos: usize,
    count: usize,
    left: usize,
    imports: *const ImportInfo,

    fn init(buf: []const u8, imports: *const ImportInfo) !SymbolTable {
        var pos: usize = 0;
        const count = try readUlebUsize(buf, &pos);
        if (count > buf.len - pos) return error.TruncatedLinkingSubsection;
        return .{ .buf = buf, .pos = pos, .count = count, .left = count, .imports = imports };
    }

    fn next(table: *SymbolTable) !?Symbol {
        if (table.left == 0) return null;
        table.left -= 1;
        const start = table.pos;
        if (start >= table.buf.len) return error.TruncatedLinkingSubsection;
        const kind = table.buf[start];
        table.pos += 1;
        const flags_start = table.pos - start;
        const flags = try readUlebU32(table.buf, &table.pos);
        var symbol: Symbol = .{
            .kind = kind,
            .flags = flags,
            .is_undefined = flags & WASM_SYM_UNDEFINED != 0,
            .bytes = undefined,
            .flags_start = flags_start,
            .flags_end = table.pos - start,
        };
        switch (kind) {
            SYMTAB_FUNCTION, SYMTAB_GLOBAL, SYMTAB_EVENT, SYMTAB_TABLE => {
                symbol.index = try readUlebUsize(table.buf, &table.pos);
                if (symbol.index < table.imports.names(kind).len) symbol.is_undefined = true;
                if (!symbol.is_undefined or symbol.flag(WASM_SYM_EXPLICIT_NAME)) symbol.name = try readStr(table.buf, &table.pos);
            },
            SYMTAB_DATA => {
                symbol.name = try readStr(table.buf, &table.pos);
                // Its segment, and the offset and size there.
                if (!symbol.is_undefined) for (0..3) |_| try skipLeb(table.buf, &table.pos);
            },
            SYMTAB_SECTION => try skipLeb(table.buf, &table.pos),
            else => return error.UnknownWasmSymbolKind,
        }
        symbol.bytes = table.buf[start..table.pos];
        return symbol;
    }
};

/// What is known of a module's functions before its section "linking".
const Functions = struct {
    /// How many parameters each type has.
    type_params: []const u32 = &.{},
    /// The type of each function that the module defines.
    types: []const u32 = &.{},

    /// Null for an import, and where the module makes no sense.
    fn arity(functions: Functions, imports: *const ImportInfo, index: usize) ?MainArity {
        const defined = std.math.sub(usize, index, imports.func_count) catch return null;
        if (defined >= functions.types.len) return null;
        const of_type = functions.types[defined];
        if (of_type >= functions.type_params.len) return null;
        return switch (functions.type_params[of_type]) {
            0 => .zero,
            3 => .three,
            else => .two,
        };
    }
};

fn findRename(renames: []const RenamePair, name: []const u8) ?[]const u8 {
    for (renames) |r| {
        if (std.mem.eql(u8, r.from, name)) return r.to;
    }
    return null;
}

fn isKept(keep: []const []const u8, name: []const u8) bool {
    for (keep) |k| {
        if (std.mem.eql(u8, k, name)) return true;
    }
    return false;
}

fn isReadonlySegment(name: []const u8) bool {
    return std.mem.eql(u8, name, ".rodata") or std.mem.startsWith(u8, name, ".rodata.");
}

fn isTlsSegment(name: []const u8, flags: u64) bool {
    return (flags & WASM_SEG_FLAG_TLS) != 0 or
        std.mem.eql(u8, name, ".tdata") or std.mem.startsWith(u8, name, ".tdata.") or
        std.mem.eql(u8, name, ".tbss") or std.mem.startsWith(u8, name, ".tbss.");
}

fn isBssSegment(name: []const u8) bool {
    return std.mem.eql(u8, name, ".bss") or std.mem.startsWith(u8, name, ".bss.");
}

fn sanitizeIdent(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try gpa.alloc(u8, s.len);
    for (s, 0..) |ch, i| {
        out[i] = if (std.ascii.isAlphanumeric(ch) or ch == '_') ch else '_';
    }
    return out;
}

const InitEntry = struct {
    prio: u32,
    sym_idx: u32,
    order: usize,
};

pub fn localizeWasmObject(arena: std.mem.Allocator, input: []const u8, opts: LocalizeOptions) !LocalizeResult {
    if (input.len < 8 or !std.mem.eql(u8, input[0..4], "\x00asm")) {
        return error.NotWasmObject;
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, input[0..8]);

    var functions: Functions = .{};
    var imports: ImportInfo = .{};
    var ctor_names: std.ArrayList([]u8) = .empty;
    var localized_count: usize = 0;
    var init_func_count: usize = 0;
    var main_arity: MainArity = .two;
    var saw_linking = false;

    var p: usize = 8;
    while (p < input.len) {
        const sec_start = p;
        const id = input[p];
        p += 1;
        const size = try readUlebUsize(input, &p);
        const body_start = p;
        if (size > input.len - body_start) return error.TruncatedWasmSection;
        const body_end = body_start + size;
        const sec_slice = input[0..body_end];

        if (id == SECTION_TYPE) {
            functions.type_params = try parseTypeSection(arena, input, body_start, body_end);
        } else if (id == SECTION_IMPORT) {
            imports = try parseImportSection(arena, input, body_start, body_end);
        } else if (id == SECTION_FUNCTION) {
            functions.types = try parseFunctionSection(arena, input, body_start, body_end);
        } else if (id == 0) {
            var sp = body_start;
            const sec_name = try readStr(sec_slice, &sp);
            if (std.mem.eql(u8, sec_name, "name")) {
                // Drop optional debug `name` section: `wasm-ld -r` on C++ COMDATs can emit
                // duplicate function indices here; linking names live in the `linking` section.
                p = body_end;
                continue;
            }
            if (std.mem.eql(u8, sec_name, "linking")) {
                saw_linking = true;
                const ver = try readUleb(sec_slice, &sp);
                if (ver != 2) return error.UnsupportedLinkingVersion;
                const sub_start0 = sp;

                const Subsec = struct { start: usize, id: u8, body: usize, end: usize };
                var subsecs: std.ArrayList(Subsec) = .empty;
                var init_entries: std.ArrayList(InitEntry) = .empty;

                var q = sub_start0;
                while (q < body_end) {
                    const sub_start = q;
                    const sub_id = sec_slice[q];
                    q += 1;
                    const sub_size = try readUlebUsize(sec_slice, &q);
                    const sub_body = q;
                    if (sub_size > body_end - sub_body) return error.TruncatedLinkingSubsection;
                    const sub_end = sub_body + sub_size;
                    const sub_slice = input[0..sub_end];
                    try subsecs.append(arena, .{ .start = sub_start, .id = sub_id, .body = sub_body, .end = sub_end });

                    if (sub_id == LINKING_INIT_FUNCS) {
                        var r = sub_body;
                        const cnt = try readUlebUsize(sub_slice, &r);
                        if (cnt > sub_end - r) return error.TruncatedLinkingSubsection;
                        init_func_count = cnt;
                        for (0..cnt) |k| {
                            const prio = try readUlebU32(sub_slice, &r);
                            const sym_idx = try readUlebU32(sub_slice, &r);
                            try init_entries.append(arena, .{ .prio = prio, .sym_idx = sym_idx, .order = k });
                        }
                    }
                    q = sub_end;
                }

                std.mem.sort(InitEntry, init_entries.items, {}, struct {
                    fn lt(_: void, a: InitEntry, b: InitEntry) bool {
                        if (a.prio != b.prio) return a.prio < b.prio;
                        return a.order < b.order;
                    }
                }.lt);

                var sym_to_ctor = std.AutoHashMapUnmanaged(u32, []u8).empty;
                for (init_entries.items) |e| {
                    if (sym_to_ctor.get(e.sym_idx)) |existing| {
                        try ctor_names.append(arena, existing);
                    } else {
                        const cname = try std.fmt.allocPrint(arena, "{s}{d}", .{ opts.ctor_prefix, sym_to_ctor.count() });
                        try sym_to_ctor.put(arena, e.sym_idx, cname);
                        try ctor_names.append(arena, cname);
                    }
                }

                var new_sec: std.ArrayList(u8) = .empty;
                try new_sec.appendSlice(arena, input[body_start..sub_start0]);

                for (subsecs.items) |sub| {
                    if (sub.id == LINKING_INIT_FUNCS) continue; // Deferred to post-boot runner.

                    if (sub.id == LINKING_SEGMENT_INFO) {
                        const sub_slice = input[0..sub.end];
                        var r = sub.body;
                        const seg_cnt = try readUlebUsize(sub_slice, &r);
                        if (seg_cnt > sub.end - r) return error.TruncatedLinkingSubsection;
                        var seg_body: std.ArrayList(u8) = .empty;
                        try appendUleb(arena, &seg_body, seg_cnt);
                        for (0..seg_cnt) |_| {
                            const seg_name = try readStr(sub_slice, &r);
                            const align_p2 = try readUleb(sub_slice, &r);
                            const seg_flags = try readUleb(sub_slice, &r);
                            const is_tls = isTlsSegment(seg_name, seg_flags);
                            const out_name: []const u8 = blk: {
                                // Normalize all TLS segments (.tdata*, .tbss*) to ".tdata" with
                                // WASM_SEG_FLAG_TLS so final `wasm-ld --no-merge-data-segments`
                                // places them in the single TLS OutputSegment (".tdata").
                                if (is_tls) break :blk ".tdata";
                                if (opts.tag_user_cow_segments) {
                                    if (isReadonlySegment(seg_name)) break :blk seg_name;
                                    if (isBssSegment(seg_name)) break :blk ".uk.user.bss";
                                    break :blk ".uk.user.data";
                                }
                                const is_std = std.mem.eql(u8, seg_name, ".data") or std.mem.startsWith(u8, seg_name, ".data.") or
                                    std.mem.eql(u8, seg_name, ".rodata") or std.mem.startsWith(u8, seg_name, ".rodata.") or
                                    std.mem.eql(u8, seg_name, ".bss") or std.mem.startsWith(u8, seg_name, ".bss.");
                                if (!is_std) {
                                    const clean = try sanitizeIdent(arena, seg_name);
                                    break :blk try std.fmt.allocPrint(arena, ".data.uk_{s}", .{clean});
                                }
                                break :blk seg_name;
                            };
                            try appendStr(arena, &seg_body, out_name);
                            try appendUleb(arena, &seg_body, align_p2);
                            const out_flags: u64 = if (is_tls) (seg_flags | WASM_SEG_FLAG_TLS) else seg_flags;
                            try appendUleb(arena, &seg_body, out_flags);
                        }
                        try new_sec.append(arena, sub.id);
                        try appendUleb(arena, &new_sec, seg_body.items.len);
                        try new_sec.appendSlice(arena, seg_body.items);
                        continue;
                    }

                    if (sub.id == LINKING_SYMBOL_TABLE) {
                        var symbols: SymbolTable = try .init(input[sub.body..sub.end], &imports);
                        var sym_body: std.ArrayList(u8) = .empty;
                        try appendUleb(arena, &sym_body, symbols.count);
                        var used_rename_targets = std.StringHashMapUnmanaged(void).empty;

                        var i: u32 = 0;
                        while (try symbols.next()) |symbol| : (i += 1) {
                            if (!symbol.is_undefined and symbol.kind == SYMTAB_FUNCTION) {
                                const new_name: ?[]const u8 = sym_to_ctor.get(i) orelse renamed: {
                                    const to = findRename(opts.renames, symbol.name.?) orelse break :renamed null;
                                    if ((try used_rename_targets.getOrPut(arena, to)).found_existing) break :renamed null;
                                    // Of the function that is renamed: clang can emit both `main` and `__main_void`
                                    // for `int main(void)`.
                                    if (functions.arity(&imports, symbol.index)) |arity| main_arity = arity;
                                    break :renamed to;
                                };
                                if (new_name) |name| {
                                    try sym_body.append(arena, symbol.kind);
                                    try appendUleb(arena, &sym_body, 0);
                                    try appendUleb(arena, &sym_body, symbol.index);
                                    try appendStr(arena, &sym_body, name);
                                    continue;
                                }
                            }

                            var flags = symbol.flags;
                            if (symbol.is_undefined) {
                                flags |= WASM_SYM_UNDEFINED;
                            } else if (symbol.kind != SYMTAB_SECTION and !isKept(opts.keep, symbol.name.?)) {
                                flags = (flags & ~WASM_SYM_BINDING_WEAK) | WASM_SYM_BINDING_LOCAL | WASM_SYM_VISIBILITY_HIDDEN;
                                localized_count += 1;
                            }
                            try sym_body.appendSlice(arena, symbol.bytes[0..symbol.flags_start]);
                            try appendUleb(arena, &sym_body, flags);
                            try sym_body.appendSlice(arena, symbol.bytes[symbol.flags_end..]);
                        }

                        try new_sec.append(arena, sub.id);
                        try appendUleb(arena, &new_sec, sym_body.items.len);
                        try new_sec.appendSlice(arena, sym_body.items);
                        continue;
                    }

                    try new_sec.appendSlice(arena, input[sub.start..sub.end]);
                }

                try out.append(arena, 0);
                try appendUleb(arena, &out, new_sec.items.len);
                try out.appendSlice(arena, new_sec.items);
                p = body_end;
                continue;
            }
        }

        try out.appendSlice(arena, input[sec_start..body_end]);
        p = body_end;
    }

    if (!saw_linking) return error.NotRelocatableWasmObject;
    return .{
        .bytes = try out.toOwnedSlice(arena),
        .localized_count = localized_count,
        .init_func_count = init_func_count,
        .ctor_names = try ctor_names.toOwnedSlice(arena),
        .main_arity = main_arity,
    };
}

/// The names clang gives a program's `main`, by its signature.
pub const MAIN_SYMBOLS = [_][]const u8{ "main", "__main_argc_argv", "__main_void" };

/// Inspect a relocatable Wasm object's linking symbol table and return all
/// strong (non-weak) undefined symbol names, plus which `main` entrypoint symbols are defined.
pub const RelocInspectResult = struct {
    strong_undefined: [][]const u8,
    has_main: bool,
    /// Of a function that is called `main`, if there is none by one of the names that say it.
    main_arity: ?MainArity = null,
    defined_functions: [][]const u8 = &.{},
};

pub fn inspectRelocatableObject(arena: std.mem.Allocator, input: []const u8) !RelocInspectResult {
    if (input.len < 8 or !std.mem.eql(u8, input[0..4], "\x00asm")) {
        return error.NotWasmObject;
    }
    var imports: ImportInfo = .{};
    var strong_undefs: std.ArrayList([]const u8) = .empty;
    var defined_functions: std.ArrayList([]const u8) = .empty;
    var functions: Functions = .{};
    var has_main = false;
    var name_says_arity = false;
    var main_arity: ?MainArity = null;
    var p: usize = 8;

    while (p < input.len) {
        const id = input[p];
        p += 1;
        const size = try readUlebUsize(input, &p);
        const body_start = p;
        if (size > input.len - body_start) return error.TruncatedWasmSection;
        const body_end = body_start + size;
        const sec_slice = input[0..body_end];

        if (id == SECTION_TYPE) {
            functions.type_params = try parseTypeSection(arena, input, body_start, body_end);
        } else if (id == SECTION_IMPORT) {
            imports = try parseImportSection(arena, input, body_start, body_end);
        } else if (id == SECTION_FUNCTION) {
            functions.types = try parseFunctionSection(arena, input, body_start, body_end);
        } else if (id == 0) {
            var sp = body_start;
            const sec_name = try readStr(sec_slice, &sp);
            if (std.mem.eql(u8, sec_name, "linking")) {
                const ver = try readUleb(sec_slice, &sp);
                if (ver != 2) return error.UnsupportedLinkingVersion;
                var q = sp;
                while (q < body_end) {
                    const sub_id = sec_slice[q];
                    q += 1;
                    const sub_size = try readUlebUsize(sec_slice, &q);
                    const sub_body = q;
                    if (sub_size > body_end - sub_body) return error.TruncatedLinkingSubsection;
                    const sub_end = sub_body + sub_size;

                    if (sub_id == LINKING_SYMBOL_TABLE) {
                        var symbols: SymbolTable = try .init(input[sub_body..sub_end], &imports);
                        while (try symbols.next()) |symbol| {
                            if (symbol.is_undefined) {
                                if (symbol.flag(WASM_SYM_BINDING_WEAK)) continue;
                                const known = imports.names(symbol.kind);
                                const name = symbol.name orelse if (symbol.index < known.len) known[symbol.index] else continue;
                                try strong_undefs.append(arena, name);
                            } else if (symbol.kind == SYMTAB_FUNCTION) {
                                const name = symbol.name.?;
                                try defined_functions.append(arena, name);
                                for (MAIN_SYMBOLS) |main_name| {
                                    if (!std.mem.eql(u8, name, main_name)) continue;
                                    has_main = true;
                                    if (std.mem.eql(u8, name, "main")) {
                                        main_arity = functions.arity(&imports, symbol.index);
                                    } else name_says_arity = true;
                                }
                            }
                        }
                    }
                    q = sub_end;
                }
            }
        }
        p = body_end;
    }

    return .{
        .strong_undefined = try strong_undefs.toOwnedSlice(arena),
        .has_main = has_main,
        .main_arity = if (name_says_arity) null else main_arity,
        .defined_functions = try defined_functions.toOwnedSlice(arena),
    };
}

/// Generate wasm64 assembly defining `runner_symbol` calling each deferred ctor in order.
pub fn generateCtorsAsm(arena: std.mem.Allocator, runner_symbol: []const u8, ctor_names: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "\t.section\t.text.{s},\"\",@\n\t.globl\t{s}\n\t.type\t{s},@function\n", .{ runner_symbol, runner_symbol, runner_symbol }));
    var seen = std.StringHashMapUnmanaged(void).empty;
    for (ctor_names) |name| {
        if (!seen.contains(name)) {
            try seen.put(arena, name, {});
            try out.appendSlice(arena, try std.fmt.allocPrint(arena, "\t.functype\t{s} () -> ()\n", .{name}));
        }
    }
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{s}:\n\t.functype\t{s} () -> ()\n", .{ runner_symbol, runner_symbol }));
    for (ctor_names) |name| {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "\tcall\t{s}\n", .{name}));
    }
    try out.appendSlice(arena, "\tend_function\n");
    return try out.toOwnedSlice(arena);
}

/// For tests: an object with a function of each of `symbols`, of the types () -> i32 and (i32, i64) -> i32.
pub fn testObject(a: std.mem.Allocator, symbols: []const struct { []const u8, enum(u8) { none, two } }) ![]const u8 {
    var obj: std.ArrayList(u8) = .empty;
    try obj.appendSlice(a, "\x00asm\x01\x00\x00\x00");
    try obj.appendSlice(a, &.{ SECTION_TYPE, 11, 2, 0x60, 0, 1, 0x7f, 0x60, 2, 0x7f, 0x7e, 1, 0x7f });
    try obj.appendSlice(a, &.{ SECTION_FUNCTION, @intCast(1 + symbols.len), @intCast(symbols.len) });
    for (symbols) |symbol| try obj.append(a, @backingInt(symbol[1]));

    var symtab: std.ArrayList(u8) = .empty;
    try appendUleb(a, &symtab, symbols.len);
    for (symbols, 0..) |symbol, function| {
        try symtab.append(a, SYMTAB_FUNCTION);
        try appendUleb(a, &symtab, 0); // global
        try appendUleb(a, &symtab, function);
        try appendStr(a, &symtab, symbol[0]);
    }
    var linking: std.ArrayList(u8) = .empty;
    try appendStr(a, &linking, "linking");
    try appendUleb(a, &linking, 2); // version
    try linking.append(a, LINKING_SYMBOL_TABLE);
    try appendUleb(a, &linking, symtab.items.len);
    try linking.appendSlice(a, symtab.items);

    try obj.append(a, 0);
    try appendUleb(a, &obj, linking.items.len);
    try obj.appendSlice(a, linking.items);
    return obj.items;
}

test "localizeWasmObject renames main and localizes symbols" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const obj = try testObject(a, &.{ .{ "main", .none }, .{ "helper", .none } });
    const res = try localizeWasmObject(a, obj, .{
        .keep = &.{},
        .renames = &.{.{ .from = "main", .to = "kw_prog_app_main" }},
    });
    try std.testing.expectEqual(MainArity.zero, res.main_arity);
    try std.testing.expectEqual(@as(usize, 1), res.localized_count);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "kw_prog_app_main") != null);
}

test "localizeWasmObject deduplicates main + __main_void renames" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Simulate Clang compiling `int main(void)`: emits BOTH `__main_void` (0 args)
    // and `main` (2 args) in the same relocatable .o symbol table.
    const obj = try testObject(a, &.{ .{ "__main_void", .none }, .{ "main", .two } });
    const res = try localizeWasmObject(a, obj, .{
        .keep = &.{},
        .renames = &.{
            .{ .from = "main", .to = "kw_prog_synth_main" },
            .{ .from = "__main_void", .to = "kw_prog_synth_main" },
        },
    });
    // Only ONE symbol should be renamed to kw_prog_synth_main; the other is localized!
    try std.testing.expectEqual(MainArity.zero, res.main_arity);
    try std.testing.expectEqual(@as(usize, 1), res.localized_count);
    const first = std.mem.indexOf(u8, res.bytes, "kw_prog_synth_main").?;
    try std.testing.expect(std.mem.indexOfPos(u8, res.bytes, first + 1, "kw_prog_synth_main") == null);
}

test "what a function called main takes, unless its object has a better name for it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    for ([_]?MainArity{ .zero, .two, null, null, null }, [_][]const u8{
        try testObject(a, &.{ .{ "helper", .two }, .{ "main", .none } }),
        try testObject(a, &.{ .{ "helper", .none }, .{ "main", .two } }),
        try testObject(a, &.{.{ "helper", .two }}),
        try testObject(a, &.{.{ "__main_argc_argv", .two }}),
        try testObject(a, &.{ .{ "main", .two }, .{ "__main_void", .none } }),
    }, [_]bool{ true, true, false, true, true }) |arity, object, has_main| {
        const info = try inspectRelocatableObject(a, object);
        try std.testing.expectEqual(arity, info.main_arity);
        try std.testing.expectEqual(has_main, info.has_main);
    }
}

test "localizeWasmObject preserves TLS segments when tagging COW segments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var obj: std.ArrayList(u8) = .empty;
    try obj.appendSlice(a, "\x00asm\x01\x00\x00\x00");

    var seg_info: std.ArrayList(u8) = .empty;
    try appendUleb(a, &seg_info, 3);
    // 0: .data -> .uk.user.data
    try appendStr(a, &seg_info, ".data.foo");
    try appendUleb(a, &seg_info, 3);
    try appendUleb(a, &seg_info, 0);
    // 1: .tdata (TLS flag set) -> normalized to .tdata with WASM_SEG_FLAG_TLS
    try appendStr(a, &seg_info, ".tdata.my_tls");
    try appendUleb(a, &seg_info, 3);
    try appendUleb(a, &seg_info, WASM_SEG_FLAG_TLS);
    // 2: .tbss (even without flag) -> normalized to .tdata with WASM_SEG_FLAG_TLS
    try appendStr(a, &seg_info, ".tbss.my_tbss");
    try appendUleb(a, &seg_info, 3);
    try appendUleb(a, &seg_info, 0);

    var link_body: std.ArrayList(u8) = .empty;
    try appendStr(a, &link_body, "linking");
    try appendUleb(a, &link_body, 2);
    try link_body.append(a, LINKING_SEGMENT_INFO);
    try appendUleb(a, &link_body, seg_info.items.len);
    try link_body.appendSlice(a, seg_info.items);

    try obj.append(a, 0);
    try appendUleb(a, &obj, link_body.items.len);
    try obj.appendSlice(a, link_body.items);

    const res = try localizeWasmObject(a, obj.items, .{
        .tag_user_cow_segments = true,
    });
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, ".uk.user.data") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, ".tdata") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, ".tdata.my_tls") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, ".tbss.my_tbss") == null);
}
