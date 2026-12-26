// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Post-link pass over a position-independent wasm64 program (`wasm-ld -pie`)
// that the guest kernel runs in its own linear memory, as one of its tasks.
//
// Such a program differs from an ELF one in two ways the linker cannot fix:
//
//   - Nothing interrupts it. The kernel polls for its timer, IPIs and signals,
//     so code without system calls would hold its CPU for as long as it runs
//     and could not be killed. Each `loop` counts its iterations in a local
//     and calls the kernel's `kw_uk_preempt` every `poll_interval` of them. For
//     recursion, functions that call others count their calls in a global.
//
//   - wasm-ld keeps the thread's TLS block in `__tls_base`, one global of the
//     instance, but all threads of the program share that instance. Under
//     musl's TLS layout (variant I, as arm64) the block of the running thread
//     is at a constant offset from its thread pointer, which the kernel
//     switches with the task (`kw_uk_tls`), so reads of `__tls_base` become
//     `kw_uk_tls + offset`.
//
// A program that has an address space of its own is always at the same address
// (`Options`), so its reads of `__memory_base` and `__table_base` become constants.
// If a native host runs it there, signals interrupt it, and it need not poll.
//
// A program that uses fork() (link mode `pic-fork`) goes through Binaryen's
// Asyncify after this. It imports the functions that unwind its call stack and
// wind it up again, which Asyncify then puts in it. Here that means:
//
//   - A tail call becomes a call and a return, as Asyncify knows only those.
//
//   - The functions that call those imports do not poll. Whether the program
//     unwinds is state of its instance, which it shares with its children, so
//     no other task may run then. (All others do nothing but unwind meanwhile.)

const std = @import("std");

pub const preempt_import = "kw_uk_preempt";
pub const thread_pointer_import = "kw_uk_tls";
pub const memory_base_import = "__memory_base";
pub const table_base_import = "__table_base";
pub const tls_base_export = "__tls_base";
pub const tls_size_export = "__tls_size";
pub const tls_align_export = "__tls_align";

/// The module that Asyncify's functions are imported from.
const asyncify_module = "asyncify";

/// Between two polls: iterations of the loops of one call of a function, and
/// calls of functions that call others (a power of two).
pub const poll_interval = 65536;

/// musl's GAP_ABOVE_TP (arch/wasm64/pthread_arch.h): bytes between the thread pointer and the TLS block.
const gap_above_tp = 16;

pub const Stats = struct {
    polled_loops: usize = 0,
    polled_functions: usize = 0,
    tls_reads: usize = 0,
    rewritten_catch_all: usize = 0,
    kept_loads: usize = 0,
};

pub const Result = struct {
    bytes: []u8,
    stats: Stats,
};

/// What is known when it is linked about how the program will run.
pub const Options = struct {
    /// Where it is loaded.
    memory_base: ?i64 = null,
    table_base: ?i64 = null,
    /// Whether it must ask for interrupts, as nothing stops its code.
    polls: bool = true,
    /// A load whose value is dropped still has to fault. `wasm2c` leaves it to the C compiler, which removes a
    /// plain load, but not an atomic one.
    keep_dropped_loads: bool = false,
};

pub const Section = enum(u8) {
    custom = 0,
    type = 1,
    import = 2,
    function = 3,
    table = 4,
    memory = 5,
    global = 6,
    @"export" = 7,
    start = 8,
    element = 9,
    code = 10,
    data = 11,
    datacount = 12,
    tag = 13,
    _,
};

pub const ExternalKind = enum(u8) { func = 0, table = 1, memory = 2, global = 3, tag = 4, _ };

pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn atEnd(r: *const Reader) bool {
        return r.pos >= r.buf.len;
    }

    pub fn byte(r: *Reader) !u8 {
        if (r.pos >= r.buf.len) return error.TruncatedWasm;
        defer r.pos += 1;
        return r.buf[r.pos];
    }

    pub fn take(r: *Reader, n: usize) ![]const u8 {
        if (n > r.buf.len - r.pos) return error.TruncatedWasm;
        defer r.pos += n;
        return r.buf[r.pos..][0..n];
    }

    pub fn uleb(r: *Reader, comptime T: type) !T {
        var v: u64 = 0;
        var shift: u32 = 0;
        while (true) : (shift += 7) {
            const b = try r.byte();
            if (shift >= 64) return error.Leb128Overflow;
            v |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) break;
        }
        return std.math.cast(T, v) orelse error.Leb128Overflow;
    }

    pub fn sleb64(r: *Reader) !i64 {
        var v: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const b = try r.byte();
            if (shift >= 64) return error.Leb128Overflow;
            v |= @as(u64, b & 0x7f) << @intCast(shift);
            shift += 7;
            if (b & 0x80 != 0) continue;
            if (shift < 64 and b & 0x40 != 0) v |= ~@as(u64, 0) << @intCast(shift);
            return @bitCast(v);
        }
    }

    /// Skip a LEB128 number of either signedness.
    pub fn skipLeb(r: *Reader) !void {
        while (try r.byte() & 0x80 != 0) {}
    }

    pub fn name(r: *Reader) ![]const u8 {
        return r.take(try r.uleb(usize));
    }

    pub fn skipLimits(r: *Reader) !void {
        const flags = try r.byte();
        try r.skipLeb();
        if (flags & 0x01 != 0) try r.skipLeb();
    }

    pub fn skipMemarg(r: *Reader) !void {
        const alignment = try r.uleb(u32);
        if (alignment & 0x40 != 0) try r.skipLeb();
        try r.skipLeb();
    }
};

pub const Writer = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,

    pub fn bytes(w: *Writer, b: []const u8) !void {
        try w.out.appendSlice(w.gpa, b);
    }

    pub fn uleb(w: *Writer, value: u64) !void {
        var v = value;
        while (true) {
            const low: u8 = @intCast(v & 0x7f);
            v >>= 7;
            try w.out.append(w.gpa, if (v != 0) low | 0x80 else low);
            if (v == 0) return;
        }
    }

    pub fn sleb(w: *Writer, value: i64) !void {
        var v = value;
        while (true) {
            const low: u8 = @intCast(v & 0x7f);
            v >>= 7;
            const done = (v == 0 and low & 0x40 == 0) or (v == -1 and low & 0x40 != 0);
            try w.out.append(w.gpa, if (done) low else low | 0x80);
            if (done) return;
        }
    }

    pub fn section(w: *Writer, id: Section, payload: []const u8) !void {
        try w.bytes(&.{@backingInt(id)});
        try w.uleb(payload.len);
        try w.bytes(payload);
    }
};

pub const op = struct {
    pub const block = 0x02;
    pub const loop = 0x03;
    pub const @"if" = 0x04;
    pub const @"else" = 0x05;
    pub const @"try" = 0x06;
    pub const end = 0x0b;
    pub const br = 0x0c;
    pub const br_if = 0x0d;
    pub const br_table = 0x0e;
    pub const @"return" = 0x0f;
    pub const call = 0x10;
    pub const call_indirect = 0x11;
    pub const return_call = 0x12;
    pub const return_call_indirect = 0x13;
    pub const drop = 0x1a;
    pub const try_table = 0x1f;
    pub const local_get = 0x20;
    pub const local_set = 0x21;
    pub const local_tee = 0x22;
    pub const global_get = 0x23;
    pub const global_set = 0x24;
    pub const i32_const = 0x41;
    pub const i64_const = 0x42;
    pub const i32_eqz = 0x45;
    pub const i32_add = 0x6a;
    pub const i32_and = 0x71;
    pub const i64_add = 0x7c;
    pub const ref_null = 0xd0;
    pub const void_block = 0x40;
    pub const exnref = 0x69;
};

/// Skip the immediates of the instruction whose first byte was `opcode`.
pub fn skipImmediates(r: *Reader, opcode: u8) !void {
    switch (opcode) {
        // block, loop, if, try: a block type
        0x02, 0x03, 0x04, 0x06 => try r.skipLeb(),
        // catch, throw, rethrow, br, br_if, delegate; call, return_call; ref.func; locals, globals, table.get/set; memory.size/grow
        0x07, 0x08, 0x09, 0x0c, 0x0d, 0x18, 0x10, 0x12, 0xd2, 0x20...0x26, 0x3f, 0x40 => try r.skipLeb(),
        // unreachable, nop, else, throw_ref, end, return, catch_all, drop, select; ref.is_null
        0x00, 0x01, 0x05, 0x0a, 0x0b, 0x0f, 0x19, 0x1a, 0x1b, 0xd1 => {},
        // br_table
        0x0e => for (0..try r.uleb(usize) + 1) |_| try r.skipLeb(),
        // call_indirect, return_call_indirect
        0x11, 0x13 => {
            try r.skipLeb();
            try r.skipLeb();
        },
        // select t*
        0x1c => for (0..try r.uleb(usize)) |_| try r.skipLeb(),
        // try_table: a block type and its catch clauses
        0x1f => {
            try r.skipLeb();
            for (0..try r.uleb(usize)) |_| {
                const kind = try r.byte();
                if (kind > 3) return error.UnknownWasmInstruction;
                if (kind < 2) try r.skipLeb();
                try r.skipLeb();
            }
        },
        // loads and stores
        0x28...0x3e => try r.skipMemarg(),
        // i32.const, i64.const, ref.null
        0x41, 0x42, 0xd0 => try r.skipLeb(),
        0x43 => _ = try r.take(4),
        0x44 => _ = try r.take(8),
        // comparisons, arithmetic, conversions, sign extension
        0x45...0xc4 => {},
        // saturating truncation, bulk memory, tables
        0xfc => switch (try r.uleb(u32)) {
            0...7 => {},
            9, 11, 13, 15, 16, 17 => try r.skipLeb(),
            8, 10, 12, 14 => {
                try r.skipLeb();
                try r.skipLeb();
            },
            else => return error.UnknownWasmInstruction,
        },
        // SIMD
        0xfd => switch (try r.uleb(u32)) {
            0...11, 92, 93 => try r.skipMemarg(),
            12, 13 => _ = try r.take(16),
            21...34 => _ = try r.byte(),
            84...91 => {
                try r.skipMemarg();
                _ = try r.byte();
            },
            else => {},
        },
        // atomics
        0xfe => switch (try r.uleb(u32)) {
            0x03 => _ = try r.byte(),
            0x00...0x02, 0x10...0x4e => try r.skipMemarg(),
            else => return error.UnknownWasmInstruction,
        },
        else => return error.UnknownWasmInstruction,
    }
}

const BlockType = union(enum) {
    single: u8,
    type_idx: u32,

    fn write(bt: BlockType, w: *Writer) !void {
        switch (bt) {
            .single => |b| try w.bytes(&.{b}),
            .type_idx => |idx| try w.sleb(@as(i64, idx)),
        }
    }
};

/// What the pass needs to know of a module, gathered from the sections before the code.
const Module = struct {
    /// Parameters of each function type.
    type_params: std.ArrayList(u32) = .empty,
    /// Raw encoded param valtype bytes for each function type (used to build catch_ref wrapper block types).
    type_param_bytes: std.ArrayList([]const u8) = .empty,
    /// Type index of each tag (imported tags first, then defined tags from section 13).
    tag_types: std.ArrayList(u32) = .empty,
    /// Synthetic wrapper block types `() -> (<tag_params...>)` and `() -> (<tag_params...>, exnref)`.
    catch_bt: std.ArrayList(BlockType) = .empty,
    catch_ref_bt: std.ArrayList(BlockType) = .empty,
    /// Extra function types to append to section 1 (`type`) for multi-value catch/catch_ref wrappers.
    extra_types: std.ArrayList([]const u8) = .empty,
    /// Type of each function the module defines.
    func_types: std.ArrayList(u32) = .empty,
    imported_globals: u32 = 0,
    /// Constant initialiser of each global the module defines, if it is one.
    global_values: std.ArrayList(?i64) = .empty,
    preempt_func: ?u32 = null,
    asyncify_funcs: std.ArrayList(u32) = .empty,
    thread_pointer: ?u32 = null,
    tls_base: ?u32 = null,
    tls_align: ?u32 = null,
    /// The imported globals that Options makes constants.
    memory_base: ?u32 = null,
    table_base: ?u32 = null,
    options: Options = .{},

    fn constantOf(m: *const Module, global: u32) ?i64 {
        if (m.memory_base == global) return m.options.memory_base;
        if (m.table_base == global) return m.options.table_base;
        return null;
    }

    fn parseTypes(m: *Module, gpa: std.mem.Allocator, r: *Reader) !void {
        for (0..try r.uleb(usize)) |_| {
            if (try r.byte() != 0x60) return error.UnsupportedWasmType;
            const params = try r.uleb(u32);
            const pstart = r.pos;
            for (0..params) |_| try r.skipLeb();
            const pbytes = r.buf[pstart..r.pos];
            for (0..try r.uleb(usize)) |_| try r.skipLeb();
            try m.type_params.append(gpa, params);
            try m.type_param_bytes.append(gpa, pbytes);
        }
    }

    fn parseTagImports(m: *Module, gpa: std.mem.Allocator, r: *Reader) !void {
        for (0..try r.uleb(usize)) |_| {
            _ = try r.name();
            _ = try r.name();
            switch (@as(ExternalKind, @fromBackingInt(@intCast(try r.byte())))) {
                .func => try r.skipLeb(),
                .table => {
                    try r.skipLeb();
                    try r.skipLimits();
                },
                .memory => try r.skipLimits(),
                .global => {
                    try r.skipLeb();
                    _ = try r.byte();
                },
                .tag => {
                    _ = try r.byte();
                    try m.tag_types.append(gpa, try r.uleb(u32));
                },
                _ => return error.UnsupportedWasmImport,
            }
        }
    }

    fn parseTags(m: *Module, gpa: std.mem.Allocator, r: *Reader) !void {
        for (0..try r.uleb(usize)) |_| {
            _ = try r.byte(); // attribute (0x00 = exception)
            try m.tag_types.append(gpa, try r.uleb(u32));
        }
    }

    fn prepareTagWrappers(m: *Module, gpa: std.mem.Allocator) !void {
        for (m.tag_types.items) |tidx| {
            if (tidx >= m.type_params.items.len) return error.MalformedWasmTag;
            const n = m.type_params.items[tidx];
            const pbytes = m.type_param_bytes.items[tidx];

            // catch $tag wrapper block type: () -> (<tag_params...>)
            if (n == 0) {
                try m.catch_bt.append(gpa, .{ .single = op.void_block });
            } else if (n == 1 and pbytes.len == 1) {
                try m.catch_bt.append(gpa, .{ .single = pbytes[0] });
            } else {
                const new_idx: u32 = @intCast(m.type_params.items.len + m.extra_types.items.len);
                var tw: Writer = .{ .gpa = gpa };
                try tw.bytes(&.{ 0x60, 0x00 }); // 0 params
                try tw.uleb(n);
                try tw.bytes(pbytes);
                try m.extra_types.append(gpa, tw.out.items);
                try m.catch_bt.append(gpa, .{ .type_idx = new_idx });
            }

            // catch_ref $tag wrapper block type: () -> (<tag_params...>, exnref)
            if (n == 0) {
                try m.catch_ref_bt.append(gpa, .{ .single = op.exnref });
            } else {
                const new_idx: u32 = @intCast(m.type_params.items.len + m.extra_types.items.len);
                var tw: Writer = .{ .gpa = gpa };
                try tw.bytes(&.{ 0x60, 0x00 }); // 0 params
                try tw.uleb(n + 1);
                try tw.bytes(pbytes);
                try tw.bytes(&.{op.exnref});
                try m.extra_types.append(gpa, tw.out.items);
                try m.catch_ref_bt.append(gpa, .{ .type_idx = new_idx });
            }
        }
    }

    fn parseImports(m: *Module, gpa: std.mem.Allocator, r: *Reader) !void {
        var funcs: u32 = 0;
        for (0..try r.uleb(usize)) |_| {
            const module = try r.name();
            const field = try r.name();
            switch (@as(ExternalKind, @fromBackingInt(@intCast(try r.byte())))) {
                .func => {
                    try r.skipLeb();
                    if (std.mem.eql(u8, field, preempt_import)) m.preempt_func = funcs;
                    if (std.mem.eql(u8, module, asyncify_module)) try m.asyncify_funcs.append(gpa, funcs);
                    funcs += 1;
                },
                .table => {
                    try r.skipLeb();
                    try r.skipLimits();
                },
                .memory => try r.skipLimits(),
                .global => {
                    try r.skipLeb();
                    _ = try r.byte();
                    if (std.mem.eql(u8, field, thread_pointer_import)) m.thread_pointer = m.imported_globals;
                    if (std.mem.eql(u8, field, memory_base_import)) m.memory_base = m.imported_globals;
                    if (std.mem.eql(u8, field, table_base_import)) m.table_base = m.imported_globals;
                    m.imported_globals += 1;
                },
                .tag => {
                    _ = try r.byte();
                    try r.skipLeb();
                },
                _ => return error.UnsupportedWasmImport,
            }
        }
    }

    fn parseGlobals(m: *Module, gpa: std.mem.Allocator, r: *Reader) !void {
        for (0..try r.uleb(usize)) |_| {
            try r.skipLeb();
            _ = try r.byte();
            const first = try r.byte();
            var value: ?i64 = null;
            if (first == op.i32_const or first == op.i64_const) {
                value = try r.sleb64();
                if (try r.byte() != op.end) return error.UnsupportedWasmGlobal;
            } else {
                var opcode = first;
                while (opcode != op.end) : (opcode = try r.byte()) try skipImmediates(r, opcode);
            }
            try m.global_values.append(gpa, value);
        }
    }

    fn parseExports(m: *Module, r: *Reader) !void {
        for (0..try r.uleb(usize)) |_| {
            const field = try r.name();
            const kind: ExternalKind = @fromBackingInt(@intCast(try r.byte()));
            const index = try r.uleb(u32);
            if (kind != .global) continue;
            if (std.mem.eql(u8, field, tls_base_export)) m.tls_base = index;
            if (std.mem.eql(u8, field, tls_align_export)) m.tls_align = index;
        }
    }

    /// The global the pass adds: calls of functions that call others.
    fn callCounter(m: *const Module) u32 {
        return m.imported_globals + @as(u32, @intCast(m.global_values.items.len));
    }

    /// Offset of the running thread's TLS block from its thread pointer.
    fn tlsOffset(m: *const Module) !i64 {
        const index = m.tls_align orelse return error.MissingTlsAlignExport;
        if (index < m.imported_globals) return error.MissingTlsAlignExport;
        const value = m.global_values.items[index - m.imported_globals] orelse return error.MissingTlsAlignExport;
        const alignment: u64 = @intCast(@max(value, 1));
        return @intCast(std.mem.alignForward(u64, gap_above_tp, alignment));
    }
};

/// if (!(<i32 on the stack> & (poll_interval - 1))) kw_uk_preempt();
fn writePoll(m: *const Module, code: *Writer) !void {
    try code.bytes(&.{op.i32_const});
    try code.sleb(poll_interval - 1);
    try code.bytes(&.{ op.i32_and, op.i32_eqz, op.@"if", op.void_block, op.call });
    try code.uleb(m.preempt_func orelse return error.MissingPreemptImport);
    try code.bytes(&.{ op.drop, op.end });
}

fn isCall(opcode: u8) bool {
    return switch (opcode) {
        op.call, op.call_indirect, op.return_call, op.return_call_indirect => true,
        else => false,
    };
}

/// i32.load to i64.load32_u
fn isLoad(opcode: u8) bool {
    return opcode >= 0x28 and opcode <= 0x35;
}

fn drivesAsyncify(m: *const Module, code: []const u8) !bool {
    if (m.asyncify_funcs.items.len == 0) return false;
    var r: Reader = .{ .buf = code };
    while (!r.atEnd()) {
        const opcode = try r.byte();
        const immediates = r;
        try skipImmediates(&r, opcode);
        if (opcode != op.call) continue;
        var callee = immediates;
        if (std.mem.indexOfScalar(u32, m.asyncify_funcs.items, try callee.uleb(u32)) != null) return true;
    }
    return false;
}

const CatchAllScan = struct {
    has_catch_all: bool = false,
    has_catch_all_ref: bool = false,
};

fn scanCatchAll(code: []const u8) !CatchAllScan {
    var res: CatchAllScan = .{};
    var r: Reader = .{ .buf = code };
    while (!r.atEnd()) {
        const opcode = try r.byte();
        if (opcode == op.try_table) {
            try r.skipLeb();
            for (0..try r.uleb(usize)) |_| {
                const kind = try r.byte();
                if (kind > 3) return error.UnknownWasmInstruction;
                if (kind < 2) try r.skipLeb();
                try r.skipLeb();
                if (kind == 2) res.has_catch_all = true;
                if (kind == 3) {
                    res.has_catch_all = true;
                    res.has_catch_all_ref = true;
                }
            }
            continue;
        }
        try skipImmediates(&r, opcode);
    }
    return res;
}

const TryHandler = struct {
    tag: u32,
    n_params: u32,
    is_ref: bool,
    bt: BlockType,
    /// Target label depth in the outer scope (already remapped across outer rewritten try_tables).
    outer_target: u32,
};

const ControlFrame = struct {
    /// Extra wrapper blocks added around this frame (K + 1 for a rewritten try_table with K handlers).
    extra_depth: u32 = 0,
    /// Present only on a rewritten try_table frame whose closing `end` emits the catch trampolines.
    handlers: ?[]const TryHandler = null,
};

fn remapDepth(frames: []const ControlFrame, rel_depth: u32) u32 {
    var extra: u32 = 0;
    var remaining = rel_depth;
    var i = frames.len;
    while (i > 0) {
        i -= 1;
        if (remaining == 0) return rel_depth + extra;
        extra += frames[i].extra_depth;
        remaining -= 1;
    }
    return rel_depth + extra;
}

fn rewriteBody(gpa: std.mem.Allocator, m: *const Module, params: u32, body: []const u8, out: *Writer, stats: *Stats) !void {
    var r: Reader = .{ .buf = body };
    const groups = try r.uleb(u32);
    const decls_start = r.pos;
    var locals: u32 = params;
    for (0..groups) |_| {
        locals += try r.uleb(u32);
        try r.skipLeb();
    }
    const decls = body[decls_start..r.pos];
    const body_code = body[r.pos..];

    // Rewriting `catch_all` / `catch_all_ref` into explicit per-tag `catch` / `catch_ref`
    // ensures userland C++ EH destructors/catch(...) never intercept host JSPI task-exit
    // exceptions (e.g. STACK_DROPPED on execve/_exit/SIGKILL) while preserving full Wasm EH.
    const ca_scan = try scanCatchAll(body_code);
    const needs_exn_local = ca_scan.has_catch_all_ref and m.tag_types.items.len > 0;
    const exn_tmp = locals;
    const counter = locals + @intFromBool(needs_exn_local);

    var frame_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer frame_arena_state.deinit();
    const frame_arena = frame_arena_state.allocator();
    var frames: std.ArrayList(ControlFrame) = .empty;

    var code: Writer = .{ .gpa = gpa };
    defer code.out.deinit(gpa);
    const polls = m.options.polls and !try drivesAsyncify(m, body_code);
    var has_loop = false;
    var has_call = false;
    while (!r.atEnd()) {
        const start = r.pos;
        const opcode = try r.byte();
        if (opcode == op.global_get or opcode == op.global_set) {
            const index = try r.uleb(u32);
            if (m.tls_base != null and index == m.tls_base.?) {
                if (opcode == op.global_set) {
                    try code.bytes(&.{op.drop});
                    continue;
                }
                stats.tls_reads += 1;
                try code.bytes(&.{op.global_get});
                try code.uleb(m.thread_pointer orelse return error.MissingThreadPointerImport);
                try code.bytes(&.{op.i64_const});
                try code.sleb(try m.tlsOffset());
                try code.bytes(&.{op.i64_add});
                continue;
            }
            if (opcode == op.global_get) {
                if (m.constantOf(index)) |value| {
                    try code.bytes(&.{op.i64_const});
                    try code.sleb(value);
                    continue;
                }
            }
            try code.bytes(body[start..r.pos]);
            continue;
        }

        if (ca_scan.has_catch_all) {
            switch (opcode) {
                op.block, op.loop, op.@"if", op.@"try" => {
                    try r.skipLeb();
                    try frames.append(frame_arena, .{});
                    try code.bytes(body[start..r.pos]);
                    if (opcode == op.loop and polls) {
                        has_loop = true;
                        stats.polled_loops += 1;
                        try code.bytes(&.{op.local_get});
                        try code.uleb(counter);
                        try code.bytes(&.{ op.i32_const, 1, op.i32_add, op.local_tee });
                        try code.uleb(counter);
                        try writePoll(m, &code);
                    }
                    continue;
                },
                op.end => {
                    if (frames.items.len > 0) {
                        const fr = frames.pop().?;
                        try code.bytes(&.{op.end});
                        if (fr.handlers) |handlers| {
                            const k: u32 = @intCast(handlers.len);
                            try code.bytes(&.{op.br});
                            try code.uleb(k); // jump to $done with try_table's results
                            for (handlers, 0..) |h, idx| {
                                try code.bytes(&.{op.end}); // close $h_idx
                                if (h.is_ref) {
                                    try code.bytes(&.{op.local_set});
                                    try code.uleb(exn_tmp);
                                    for (0..h.n_params) |_| try code.bytes(&.{op.drop});
                                    try code.bytes(&.{op.local_get});
                                    try code.uleb(exn_tmp);
                                    // Clear exn_tmp immediately so wasm_fork never sees a stale non-null exnref across a later fork().
                                    try code.bytes(&.{ op.ref_null, op.exnref, op.local_set });
                                    try code.uleb(exn_tmp);
                                } else {
                                    for (0..h.n_params) |_| try code.bytes(&.{op.drop});
                                }
                                try code.bytes(&.{op.br});
                                try code.uleb(h.outer_target + (k - @as(u32, @intCast(idx))));
                            }
                            try code.bytes(&.{op.end}); // close $done
                        }
                    } else {
                        try code.bytes(&.{op.end});
                    }
                    continue;
                },
                op.br, op.br_if, 0x09, 0x18 => { // br, br_if, rethrow, delegate
                    const d = try r.uleb(u32);
                    try code.bytes(&.{opcode});
                    try code.uleb(remapDepth(frames.items, d));
                    continue;
                },
                op.br_table => {
                    const count = try r.uleb(usize);
                    try code.bytes(&.{op.br_table});
                    try code.uleb(count);
                    for (0..count + 1) |_| {
                        const d = try r.uleb(u32);
                        try code.uleb(remapDepth(frames.items, d));
                    }
                    continue;
                },
                op.try_table => {
                    const bt_start = r.pos;
                    const bt_val = try r.sleb64();
                    const bt_raw = body[bt_start..r.pos];
                    const n_clauses = try r.uleb(usize);
                    const RawClause = struct { kind: u8, tag: u32, label: u32 };
                    var raw_clauses = try frame_arena.alloc(RawClause, n_clauses);
                    var any_ca = false;
                    for (0..n_clauses) |ci| {
                        const kind = try r.byte();
                        if (kind > 3) return error.UnknownWasmInstruction;
                        const tag: u32 = if (kind < 2) try r.uleb(u32) else 0;
                        const label = try r.uleb(u32);
                        raw_clauses[ci] = .{ .kind = kind, .tag = tag, .label = label };
                        if (kind >= 2) any_ca = true;
                    }

                    if (!any_ca) {
                        // Remap safe catch labels across any outer rewritten try_tables.
                        try code.bytes(&.{op.try_table});
                        try code.bytes(bt_raw);
                        try code.uleb(n_clauses);
                        for (raw_clauses) |c| {
                            try code.bytes(&.{c.kind});
                            if (c.kind < 2) try code.uleb(c.tag);
                            try code.uleb(remapDepth(frames.items, c.label));
                        }
                        try frames.append(frame_arena, .{});
                        continue;
                    }

                    // Expand catch_all / catch_all_ref across all module-local Wasm tags.
                    var handlers: std.ArrayList(TryHandler) = .empty;
                    for (raw_clauses) |c| {
                        if (c.kind < 2) continue;
                        stats.rewritten_catch_all += 1;
                        const outer_target = remapDepth(frames.items, c.label);
                        const is_ref = (c.kind == 3);
                        for (m.tag_types.items, 0..) |tidx, ti| {
                            try handlers.append(frame_arena, .{
                                .tag = @intCast(ti),
                                .n_params = m.type_params.items[tidx],
                                .is_ref = is_ref,
                                .bt = if (is_ref) m.catch_ref_bt.items[ti] else m.catch_bt.items[ti],
                                .outer_target = outer_target,
                            });
                        }
                    }

                    if (handlers.items.len == 0) {
                        // 0-tag module: drop catch_all/catch_all_ref clauses cleanly (no wrappers).
                        var safe_count: usize = 0;
                        for (raw_clauses) |c| {
                            if (c.kind < 2) safe_count += 1;
                        }
                        try code.bytes(&.{op.try_table});
                        try code.bytes(bt_raw);
                        try code.uleb(safe_count);
                        for (raw_clauses) |c| {
                            if (c.kind >= 2) continue;
                            try code.bytes(&.{c.kind});
                            try code.uleb(c.tag);
                            try code.uleb(remapDepth(frames.items, c.label));
                        }
                        try frames.append(frame_arena, .{});
                        continue;
                    }

                    if (bt_val >= 0) {
                        const bt_idx: usize = @intCast(bt_val);
                        if (bt_idx < m.type_params.items.len and m.type_params.items[bt_idx] != 0) {
                            return error.UnsupportedTryTableParams;
                        }
                    }

                    const k: u32 = @intCast(handlers.items.len);
                    const extra_depth = k + 1;

                    // Outer $done block (matches try_table result type), then $h_{K-1} .. $h_0.
                    try code.bytes(&.{op.block});
                    try code.bytes(bt_raw);
                    var j: usize = handlers.items.len;
                    while (j > 0) {
                        j -= 1;
                        try code.bytes(&.{op.block});
                        try handlers.items[j].bt.write(&code);
                    }

                    // Count total rewritten catch clauses (preserving exact order).
                    var new_clause_count: usize = 0;
                    for (raw_clauses) |c| {
                        new_clause_count += if (c.kind < 2) 1 else m.tag_types.items.len;
                    }
                    try code.bytes(&.{op.try_table});
                    try code.bytes(bt_raw);
                    try code.uleb(new_clause_count);
                    var h_idx: u32 = 0;
                    for (raw_clauses) |c| {
                        if (c.kind < 2) {
                            try code.bytes(&.{c.kind});
                            try code.uleb(c.tag);
                            try code.uleb(remapDepth(frames.items, c.label) + extra_depth);
                        } else {
                            const new_kind: u8 = if (c.kind == 3) 1 else 0;
                            for (0..m.tag_types.items.len) |ti| {
                                try code.bytes(&.{new_kind});
                                try code.uleb(ti);
                                try code.uleb(h_idx);
                                h_idx += 1;
                            }
                        }
                    }

                    try frames.append(frame_arena, .{
                        .extra_depth = extra_depth,
                        .handlers = handlers.items,
                    });
                    continue;
                },
                else => {},
            }
        }

        try skipImmediates(&r, opcode);
        if (m.options.keep_dropped_loads and isLoad(opcode) and r.pos < body.len and body[r.pos] == op.drop) {
            var memarg: Reader = .{ .buf = body[start + 1 .. r.pos] };
            try memarg.skipLeb();
            // i32.atomic.load8_u, as a byte is always aligned
            try code.bytes(&.{ 0xfe, 0x12, 0 });
            try code.bytes(memarg.buf[memarg.pos..]);
            stats.kept_loads += 1;
            continue;
        }
        if (isCall(opcode)) has_call = true;
        if (m.asyncify_funcs.items.len > 0 and (opcode == op.return_call or opcode == op.return_call_indirect)) {
            try code.bytes(&.{if (opcode == op.return_call) op.call else op.call_indirect});
            try code.bytes(body[start + 1 .. r.pos]);
            try code.bytes(&.{op.@"return"});
            continue;
        }
        try code.bytes(body[start..r.pos]);
        if (opcode != op.loop or !polls) continue;

        has_loop = true;
        stats.polled_loops += 1;
        try code.bytes(&.{op.local_get});
        try code.uleb(counter);
        try code.bytes(&.{ op.i32_const, 1, op.i32_add, op.local_tee });
        try code.uleb(counter);
        try writePoll(m, &code);
    }

    var func: Writer = .{ .gpa = gpa };
    defer func.out.deinit(gpa);
    try func.uleb(groups + @intFromBool(needs_exn_local) + @intFromBool(has_loop));
    try func.bytes(decls);
    if (needs_exn_local) try func.bytes(&.{ 1, op.exnref });
    if (has_loop) try func.bytes(&.{ 1, 0x7f }); // one i32
    if (has_call and polls) {
        stats.polled_functions += 1;
        try func.bytes(&.{op.global_get});
        try func.uleb(m.callCounter());
        try func.bytes(&.{ op.i32_const, 1, op.i32_add, op.global_set });
        try func.uleb(m.callCounter());
        try func.bytes(&.{op.global_get});
        try func.uleb(m.callCounter());
        try writePoll(m, &func);
    }
    try func.bytes(code.out.items);
    try out.uleb(func.out.items.len);
    try out.bytes(func.out.items);
}

fn rewriteExports(gpa: std.mem.Allocator, payload: []const u8, out: *Writer) !void {
    var r: Reader = .{ .buf = payload };
    var kept: Writer = .{ .gpa = gpa };
    defer kept.out.deinit(gpa);
    var count: u32 = 0;
    for (0..try r.uleb(usize)) |_| {
        const start = r.pos;
        const field = try r.name();
        _ = try r.byte();
        try r.skipLeb();
        // Exported for this pass, or to have wasm-ld define them.
        const internal = [_][]const u8{ tls_base_export, tls_size_export, tls_align_export };
        for (internal) |name| {
            if (std.mem.eql(u8, field, name)) break;
        } else {
            try kept.bytes(payload[start..r.pos]);
            count += 1;
        }
    }
    try out.uleb(count);
    try out.bytes(kept.out.items);
}

/// Rewrite a linked PIC program so that the kernel can preempt it and its
/// threads each see their own TLS. The caller owns `bytes`.
pub fn finalizeProgram(gpa: std.mem.Allocator, wasm: []const u8, options: Options) !Result {
    if (wasm.len < 8 or !std.mem.eql(u8, wasm[0..8], "\x00asm\x01\x00\x00\x00")) return error.InvalidWasmMagic;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var m: Module = .{ .options = options };
    var stats: Stats = .{};
    var out: Writer = .{ .gpa = gpa };
    errdefer out.out.deinit(gpa);
    try out.bytes(wasm[0..8]);

    // Pre-scan type, import, and tag sections so synthetic wrapper block types for
    // `try_table` catch_all/catch_all_ref rewriting are appended to section 1 (type).
    var pre: Reader = .{ .buf = wasm, .pos = 8 };
    while (!pre.atEnd()) {
        const id: Section = @fromBackingInt(@intCast(try pre.byte()));
        const payload = try pre.take(try pre.uleb(usize));
        var pr: Reader = .{ .buf = payload };
        switch (id) {
            .type => try m.parseTypes(arena, &pr),
            .import => try m.parseTagImports(arena, &pr),
            .tag => try m.parseTags(arena, &pr),
            else => {},
        }
    }
    try m.prepareTagWrappers(arena);

    var sections: Reader = .{ .buf = wasm, .pos = 8 };
    while (!sections.atEnd()) {
        const id: Section = @fromBackingInt(@intCast(try sections.byte()));
        const payload = try sections.take(try sections.uleb(usize));
        var r: Reader = .{ .buf = payload };
        switch (id) {
            .type => {
                if (m.extra_types.items.len > 0) {
                    var types_out: Writer = .{ .gpa = arena };
                    const orig_count = try r.uleb(usize);
                    try types_out.uleb(orig_count + m.extra_types.items.len);
                    try types_out.bytes(payload[r.pos..]);
                    for (m.extra_types.items) |et| try types_out.bytes(et);
                    try out.section(id, types_out.out.items);
                    continue;
                }
            },
            .import => try m.parseImports(arena, &r),
            .function => for (0..try r.uleb(usize)) |_| try m.func_types.append(arena, try r.uleb(u32)),
            .global => {
                try m.parseGlobals(arena, &r);
                const count = m.global_values.items.len;
                var globals: Writer = .{ .gpa = arena };
                try globals.uleb(count + 1);
                r = .{ .buf = payload };
                _ = try r.uleb(usize);
                try globals.bytes(payload[r.pos..]);
                try globals.bytes(&.{ 0x7f, 1, op.i32_const, 0, op.end }); // callCounter()
                try out.section(id, globals.out.items);
                continue;
            },
            .@"export" => {
                try m.parseExports(&r);
                var kept: Writer = .{ .gpa = arena };
                try rewriteExports(arena, payload, &kept);
                try out.section(id, kept.out.items);
                continue;
            },
            .code => {
                var code: Writer = .{ .gpa = gpa };
                defer code.out.deinit(gpa);
                const count = try r.uleb(usize);
                if (count != m.func_types.items.len) return error.MalformedWasmCode;
                try code.uleb(count);
                for (m.func_types.items) |type_index| {
                    if (type_index >= m.type_params.items.len) return error.MalformedWasmCode;
                    const body = try r.take(try r.uleb(usize));
                    try rewriteBody(gpa, &m, m.type_params.items[type_index], body, &code, &stats);
                }
                try out.section(id, code.out.items);
                continue;
            },
            else => {},
        }
        try out.section(id, payload);
    }
    return .{ .bytes = try out.out.toOwnedSlice(gpa), .stats = stats };
}

// ---------------------------------------------------------------------------

const testing = std.testing;

/// A module with one function (type () -> (), one i64 local) and the imports and exports the pass looks for.
fn testModule(gpa: std.mem.Allocator, body: []const u8, tls_align: u8) ![]u8 {
    return testModuleImporting(gpa, "\x02", "", body, tls_align);
}

/// The same with `count` imports, of which `more` come last.
fn testModuleImporting(gpa: std.mem.Allocator, comptime count: []const u8, comptime more: []const u8, body: []const u8, tls_align: u8) ![]u8 {
    var w: Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.bytes("\x00asm\x01\x00\x00\x00");
    try w.section(.type, "\x02\x60\x00\x00\x60\x00\x01\x7e");
    try w.section(.import, count ++
        "\x03env\x0dkw_uk_preempt\x00\x01" ++
        "\x03env\x09kw_uk_tls\x03\x7e\x01" ++ more);
    try w.section(.function, "\x01\x00");
    // global 1: __tls_base (mut i64) = 0, global 2: __tls_align i64
    try w.section(.global, &[_]u8{ 2, 0x7e, 1, op.i64_const, 0, op.end, 0x7e, 0, op.i64_const, tls_align, op.end });
    try w.section(.@"export", "\x03" ++ "\x0a__tls_base\x03\x01" ++ "\x0b__tls_align\x03\x02" ++ "\x05start\x00\x01");
    var code: Writer = .{ .gpa = gpa };
    defer code.out.deinit(gpa);
    try code.uleb(1);
    try code.uleb(body.len + 3);
    try code.bytes(&.{ 1, 1, 0x7e });
    try code.bytes(body);
    try w.section(.code, code.out.items);
    return w.out.toOwnedSlice(gpa);
}

fn expectBody(body: []const u8, tls_align: u8, want: []const u8, want_stats: Stats) !void {
    const gpa = testing.allocator;
    const module = try testModule(gpa, body, tls_align);
    defer gpa.free(module);
    const res = try finalizeProgram(gpa, module, .{});
    defer gpa.free(res.bytes);
    try testing.expectEqual(want_stats, res.stats);
    // The code section is the last one: section id, sizes and count all fit one byte here.
    const tail = res.bytes[res.bytes.len - want.len ..];
    try testing.expectEqualSlices(u8, want, tail);
}

test "finalizeProgram polls the kernel in every loop" {
    // loop br 0 end end
    try expectBody(&.{ op.loop, op.void_block, 0x0c, 0, op.end, op.end }, 1, &.{
        2,             1,             0x7e,         1,          0x7f, // locals: the i64, and the i32 counter (index 1)
        op.loop,       op.void_block, op.local_get, 1,          op.i32_const,
        1,             op.i32_add,    op.local_tee, 1,          op.i32_const,
        0xff,          0xff,          0x03,         op.i32_and, op.i32_eqz,
        op.@"if",      op.void_block, op.call,      0,          op.drop,
        op.end,        0x0c,          0,            op.end,     op.end,
    }, .{ .polled_loops = 1 });
}

test "finalizeProgram polls the kernel in functions that call others" {
    // call 1 end
    try expectBody(&.{ op.call, 1, op.end }, 1, &.{
        1,             1,             0x7e,
        op.global_get, 3,             op.i32_const,
        1,             op.i32_add,    op.global_set,
        3,             op.global_get, 3,
        op.i32_const,  0xff,          0xff,
        0x03,          op.i32_and,    op.i32_eqz,
        op.@"if",      op.void_block, op.call,
        0,             op.drop,       op.end,
        op.call,       1,             op.end,
    }, .{ .polled_functions = 1 });
}

test "finalizeProgram knows the address of a program that has a window of its own" {
    const gpa = testing.allocator;
    var w: Writer = .{ .gpa = gpa };
    defer w.out.deinit(gpa);
    try w.bytes("\x00asm\x01\x00\x00\x00");
    try w.section(.type, "\x01\x60\x00\x00");
    try w.section(.import, "\x02" ++ "\x03env\x0d__memory_base\x03\x7e\x00" ++ "\x03env\x0c__table_base\x03\x7e\x00");
    try w.section(.function, "\x01\x00");
    const code = [_]u8{ op.i64_add, op.drop, op.end };
    try w.section(.code, &([_]u8{ 1, 8, 0, op.global_get, 0, op.global_get, 1 } ++ code));
    const res = try finalizeProgram(gpa, w.out.items, .{ .memory_base = 0x100000, .table_base = 1 });
    defer gpa.free(res.bytes);
    const want = [_]u8{ 1, 11, 0, op.i64_const, 0x80, 0x80, 0xc0, 0x00, op.i64_const, 1 } ++ code;
    try testing.expectEqualSlices(u8, &want, res.bytes[res.bytes.len - want.len ..]);
}

test "finalizeProgram leaves a program that is interrupted without polls, and its unused loads" {
    const gpa = testing.allocator;
    const module = try testModule(gpa, &.{
        op.loop, op.void_block, op.call, 1, op.i64_const, 0, 0x29, 3, 8, op.drop, 0x0c, 0, op.end, op.end,
    }, 1);
    defer gpa.free(module);
    const res = try finalizeProgram(gpa, module, .{ .polls = false, .keep_dropped_loads = true });
    defer gpa.free(res.bytes);
    try testing.expectEqual(Stats{ .kept_loads = 1 }, res.stats);
    const want = [_]u8{
        1,       1,             0x7e,
        op.loop, op.void_block, op.call,
        1,       op.i64_const,  0,
        0xfe,    0x12,          0,
        8,       op.drop,       0x0c,
        0,       op.end,        op.end,
    };
    try testing.expectEqualSlices(u8, &want, res.bytes[res.bytes.len - want.len ..]);
}

/// Function 1 is Asyncify's start_unwind, 2 the module's own.
fn expectForkingBody(body: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const module = try testModuleImporting(gpa, "\x03", "\x08asyncify\x0cstart_unwind\x00\x00", body, 1);
    defer gpa.free(module);
    const res = try finalizeProgram(gpa, module, .{});
    defer gpa.free(res.bytes);
    try testing.expectEqualSlices(u8, want, res.bytes[res.bytes.len - want.len ..]);
}

test "finalizeProgram takes tail calls out of a program that uses fork()" {
    // block return_call 2 end; return_call_indirect (type 0) (table 0); end
    const body = [_]u8{ 0x02, op.void_block, op.return_call, 2, op.end, op.return_call_indirect, 0, 0, op.end };
    try expectForkingBody(&body, &.{ 0x02, op.void_block, op.call, 2, op.@"return", op.end, op.call_indirect, 0, 0, op.@"return", op.end });
}

test "finalizeProgram has no poll in a function that drives Asyncify" {
    // loop call 1 call 2 br 0 end end, after its one i64 local
    const body = [_]u8{ op.loop, op.void_block, op.call, 1, op.call, 2, 0x0c, 0, op.end, op.end };
    try expectForkingBody(&body, &([_]u8{ 1, 1, 0x7e } ++ body));
}

test "finalizeProgram makes __tls_base relative to the thread pointer" {
    // global.get __tls_base; global.set __tls_base; global.get kw_uk_tls; drop; end
    const body = [_]u8{ op.global_get, 1, op.global_set, 1, op.global_get, 0, op.drop, op.end };
    try expectBody(&body, 8, &.{
        1,             1,          0x7e,
        op.global_get, 0,          op.i64_const,
        16,            op.i64_add, op.drop,
        op.global_get, 0,          op.drop,
        op.end,
    }, .{ .tls_reads = 1 });
    // An alignment above the gap moves the block.
    try expectBody(&body, 32, &.{
        op.global_get, 0, op.i64_const, 32,     op.i64_add, op.drop,
        op.global_get, 0, op.drop,      op.end,
    }, .{ .tls_reads = 1 });
}

test "finalizeProgram leaves immediates that look like instructions alone" {
    // Each immediate below holds the bytes of `loop` or `global.get`.
    const body = [_]u8{
        0x42, 0x03, op.drop, // i64.const 3
        0x44, 0x03, 0x40, 0x03, 0x40, 0x23, 0x01, 0x23, 0x01, op.drop, // f64.const
        0xfd, 12, 3, 0x40, 3, 0x40, 3, 0x40, 3, 0x40, 0x23, 1, 0x23, 1, 0x23, 1, 0x23, 1, op.drop, // v128.const
        0x0e, 2, 0, 0, 0, // br_table 0 0 0
        0x1f, 0x40, 2, 0, 3, 0, 1, 3, 0, op.end, // try_table (catch 3 0) (catch_ref 3 0)
        0xfe,   0x03, 0, // atomic.fence
        op.end,
    };
    try expectBody(&body, 1, &body, .{});
}

test "finalizeProgram rewrites try_table catch_all_ref to explicit module tag catch_ref" {
    const gpa = testing.allocator;
    var w: Writer = .{ .gpa = gpa };
    defer w.out.deinit(gpa);
    try w.bytes("\x00asm\x01\x00\x00\x00");
    // Types: 0: ()->(), 1: ()->(i64), 2: (i64)->() [__cpp_exception tag type]
    try w.section(.type, "\x03\x60\x00\x00\x60\x00\x01\x7e\x60\x01\x7e\x00");
    try w.section(.import, "\x02" ++
        "\x03env\x0dkw_uk_preempt\x00\x01" ++
        "\x03env\x09kw_uk_tls\x03\x7e\x01");
    try w.section(.function, "\x01\x00");
    try w.section(.tag, "\x01\x00\x02"); // tag 0: attribute 0, type 2 (i64)->()
    try w.section(.global, &[_]u8{ 2, 0x7e, 1, op.i64_const, 0, op.end, 0x7e, 0, op.i64_const, 1, op.end });
    try w.section(.@"export", "\x03" ++ "\x0a__tls_base\x03\x01" ++ "\x0b__tls_align\x03\x02" ++ "\x05start\x00\x01");
    // block (result exnref)
    //   try_table (void) (catch_all_ref 0)
    //     br 2  ;; targets function body (outside block)
    //   end
    //   return
    // end
    // drop
    // end
    const body = [_]u8{
        op.block,     op.exnref,
        op.try_table, op.void_block, 1, 3, 0,
        op.br,        2,
        op.end,
        op.@"return",
        op.end,
        op.drop,
        op.end,
    };
    var code: Writer = .{ .gpa = gpa };
    defer code.out.deinit(gpa);
    try code.uleb(1);
    try code.uleb(body.len + 1);
    try code.bytes(&.{0}); // 0 locals
    try code.bytes(&body);
    try w.section(.code, code.out.items);

    const res = try finalizeProgram(gpa, w.out.items, .{});
    defer gpa.free(res.bytes);
    try testing.expectEqual(@as(usize, 1), res.stats.rewritten_catch_all);
    // Expected rewritten body:
    //   1 local group: 1 x exnref (local 0)
    //   block (result exnref)
    //     block void ($done)
    //       block (type 3: ()->(i64, exnref)) ($h0)
    //         try_table void (catch_ref tag=0 label=0)
    //           br 4 (orig 2 + 2 wrapper blocks)
    //         end
    //         br 1 ($done)
    //       end
    //       local.set 0; drop; local.get 0; br 1 (orig 0 + 1)
    //     end
    //     return
    //   end
    //   drop
    //   end
    const want = [_]u8{
        1,            1,             op.exnref,
        op.block,     op.exnref,
        op.block,     op.void_block,
        op.block,     3,
        op.try_table, op.void_block, 1, 1, 0, 0,
        op.br,        4,
        op.end,
        op.br,        1,
        op.end,
        op.local_set, 0,             op.drop, op.local_get, 0, op.ref_null, op.exnref, op.local_set, 0, op.br, 1,
        op.end,
        op.@"return",
        op.end,
        op.drop,
        op.end,
    };
    const tail = res.bytes[res.bytes.len - want.len ..];
    try testing.expectEqualSlices(u8, &want, tail);
}

test "finalizeProgram drops the exports made for it and rejects foreign input" {
    const gpa = testing.allocator;
    const module = try testModule(gpa, &.{op.end}, 1);
    defer gpa.free(module);
    const res = try finalizeProgram(gpa, module, .{});
    defer gpa.free(res.bytes);
    try testing.expect(std.mem.indexOf(u8, res.bytes, tls_base_export) == null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, tls_align_export) == null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "start") != null);

    try testing.expectError(error.InvalidWasmMagic, finalizeProgram(gpa, "\x7fELF0000", .{}));
    try testing.expectError(error.TruncatedWasm, finalizeProgram(gpa, module[0 .. module.len - 2], .{}));
    const unknown = try testModule(gpa, &.{ 0xff, op.end }, 1);
    defer gpa.free(unknown);
    try testing.expectError(error.UnknownWasmInstruction, finalizeProgram(gpa, unknown, .{}));
}
