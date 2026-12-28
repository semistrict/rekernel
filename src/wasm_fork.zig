// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Post-link pass that gives a wasm64 program fork(). It does what Binaryen's `wasm-opt --asyncify` would.
//!
//! The kernel copies the memory of a process, but nothing can copy its call stack: only the engine that runs the
//! program knows it, or for a native image the C compiler. So fork() unwinds it. Each function on it saves its frame
//! and returns, back to `crt0_fork.c`, which clones the process there. Then parent and child each wind the call stack
//! up again from what was saved, down to where fork() was called.
//!
//! For this, each function that a call of fork() may be behind gets a second version, which goes on from a saved
//! frame (`wasm_fork_function.zig`). What the program was stays as fast as it can be, and what is seldom needed is
//! in other functions, after all others, which are marked as rarely called (`cold_section`).
//!
//! A frame is saved with one short call for each local, so `wasm_mmu.zig` has only these few functions to translate.
//! The pass goes through the program function by function: its memory does not grow with their number.

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");
const wasm_fork_function = @import("wasm_fork_function.zig");
const wasm_ops = @import("wasm_ops.zig");
const ExternalKind = wasm_codec.ExternalKind;
const FuncType = wasm_ops.FuncType;
const Helpers = wasm_fork_function.Helpers;
const Reader = wasm_codec.Reader;
const Section = wasm_codec.Section;
const State = wasm_fork_function.State;
const Storable = wasm_fork_function.Storable;
const Writer = wasm_codec.Writer;
const op = wasm_codec.op;

pub const Result = struct {
    bytes: []u8,
    /// The global that has the state of the call stack: 0 but while it is unwound or wound up again. Null if the
    /// program does not use fork(), and so is what it was.
    state_global: ?u32,
};

const branch_hints_section = wasm_codec.branch_hints_section;
const cold_section = wasm_codec.cold_section;

/// What `crt0_fork.c` imports to unwind the call stack and wind it up. The pass has functions for these.
const Driver = enum {
    start_unwind,
    stop_unwind,
    start_rewind,
    stop_rewind,
    get_state,

    fn imported(module: []const u8, field: []const u8) ?Driver {
        if (!std.mem.eql(u8, module, "asyncify")) return null;
        return std.meta.stringToEnum(Driver, field);
    }
};

/// Whether the program can get to fork(): then it still imports what `crt0_fork.c` needs for that.
pub fn importsStartUnwind(wasm: []const u8) !bool {
    var sections = try sectionsOf(wasm);
    while (try nextSection(&sections)) |section| {
        if (section.id != .import) continue;
        var r: Reader = .{ .buf = section.payload };
        for (0..try r.uleb(usize)) |_| {
            const import: Import = try .read(&r);
            if (import.driver == .start_unwind) return true;
        }
        return false;
    }
    return false;
}

const RawSection = struct { id: Section, payload: []const u8 };

fn sectionsOf(wasm: []const u8) !Reader {
    if (!std.mem.startsWith(u8, wasm, wasm_codec.header)) return error.InvalidWasmMagic;
    return .{ .buf = wasm, .pos = wasm_codec.header.len };
}

fn nextSection(r: *Reader) !?RawSection {
    if (r.atEnd()) return null;
    const id: Section = @fromBackingInt(@intCast(try r.byte()));
    return .{ .id = id, .payload = try r.take(try r.uleb(usize)) };
}

const Import = struct {
    /// All of it, encoded.
    raw: []const u8,
    kind: ExternalKind,
    /// Of a function or a tag its type, of a global the type of its value.
    type: u32 = 0,
    is_64: bool = false,
    driver: ?Driver = null,

    fn read(r: *Reader) !Import {
        const start = r.pos;
        const module = try r.name();
        const field = try r.name();
        var import: Import = .{ .raw = &.{}, .kind = @fromBackingInt(@intCast(try r.byte())) };
        switch (import.kind) {
            .func => {
                import.type = try r.uleb(u32);
                import.driver = Driver.imported(module, field);
            },
            .table => {
                _ = try r.byte();
                import.is_64 = try skipLimits(r);
            },
            .memory => import.is_64 = try skipLimits(r),
            .global => {
                import.type = try r.byte();
                _ = try r.byte();
            },
            .tag => {
                _ = try r.byte();
                import.type = try r.uleb(u32);
            },
            _ => return error.UnsupportedImportKind,
        }
        import.raw = r.buf[start..r.pos];
        return import;
    }
};

/// Whether they are those of something with 64-bit addresses.
fn skipLimits(r: *Reader) !bool {
    const flags = if (r.atEnd()) 0 else r.buf[r.pos];
    try r.skipLimits();
    return flags & 0x04 != 0;
}

/// Write a constant expression with the functions' new indices.
fn copyConstant(r: *Reader, w: *Writer, index: []const u32) !void {
    while (true) {
        const item = try wasm_ops.readOp(r);
        if (item.opcode == op.ref_func) {
            try w.byte(op.ref_func);
            try w.uleb(index[item.imm_u32]);
        } else try w.bytes(r.buf[item.start..item.end]);
        if (item.opcode == op.end) return;
    }
}

/// What the pass knows of the program as it was.
const Module = struct {
    arena: std.mem.Allocator,
    sections: std.ArrayList(RawSection) = .empty,
    types: std.ArrayList(FuncType) = .empty,
    /// The type of each function, those that are imported first.
    func_types: std.ArrayList(u32) = .empty,
    imports: std.ArrayList(Import) = .empty,
    /// What each imported function is for `crt0_fork.c`, if anything.
    drivers: std.ArrayList(?Driver) = .empty,
    global_types: std.ArrayList(u8) = .empty,
    mem64: bool = true,
    table64: bool = true,
    /// Functions that a call through the table may be of: those that are in it, or get there by a reference. And those
    /// that something else than a function of the program may call.
    in_table: std.DynamicBitSetUnmanaged = .{},
    is_entry: std.DynamicBitSetUnmanaged = .{},
    /// The functions of the program, from the first that is not imported.
    bodies: []wasm_fork_function.Source = &.{},

    fn read(arena: std.mem.Allocator, wasm: []const u8) !Module {
        var m: Module = .{ .arena = arena };
        var raw = try sectionsOf(wasm);
        while (try nextSection(&raw)) |section| {
            try m.sections.append(arena, section);
            var r: Reader = .{ .buf = section.payload };
            switch (section.id) {
                .type => for (0..try r.uleb(usize)) |_| {
                    if (try r.byte() != 0x60) return error.UnsupportedWasmType;
                    const params = try r.take(try r.uleb(usize));
                    try m.types.append(arena, .{ .params = params, .results = try r.take(try r.uleb(usize)) });
                },
                .import => for (0..try r.uleb(usize)) |_| {
                    const import: Import = try .read(&r);
                    try m.imports.append(arena, import);
                    switch (import.kind) {
                        .func => {
                            try m.func_types.append(arena, import.type);
                            try m.drivers.append(arena, import.driver);
                        },
                        .table => m.table64 = import.is_64,
                        .memory => m.mem64 = import.is_64,
                        .global => try m.global_types.append(arena, @intCast(import.type)),
                        else => {},
                    }
                },
                .function => {
                    for (0..try r.uleb(usize)) |_| try m.func_types.append(arena, try r.uleb(u32));
                    m.in_table = try .initEmpty(arena, m.func_types.items.len);
                    m.is_entry = try .initEmpty(arena, m.func_types.items.len);
                },
                .table => if (try r.uleb(usize) > 0) {
                    _ = try r.byte();
                    m.table64 = try skipLimits(&r);
                },
                .memory => if (try r.uleb(usize) > 0) {
                    m.mem64 = try skipLimits(&r);
                },
                .global => for (0..try r.uleb(usize)) |_| {
                    try m.global_types.append(arena, try r.byte());
                    _ = try r.byte();
                    try m.readConstant(&r);
                },
                .@"export" => for (0..try r.uleb(usize)) |_| {
                    _ = try r.name();
                    const kind: ExternalKind = @fromBackingInt(@intCast(try r.byte()));
                    const index = try r.uleb(u32);
                    if (kind == .func) try setChecked(&m.is_entry, index);
                },
                .start => try setChecked(&m.is_entry, try r.uleb(u32)),
                .element => for (0..try r.uleb(usize)) |_| {
                    if (try r.uleb(u32) != 0) return error.UnsupportedElementFlags;
                    try m.readConstant(&r);
                    for (0..try r.uleb(usize)) |_| try setChecked(&m.in_table, try r.uleb(u32));
                },
                .code => try m.readBodies(&r),
                else => {},
            }
        }
        if (m.bodies.len != m.func_types.items.len - m.imported()) return error.MalformedWasmCode;
        return m;
    }

    fn readConstant(m: *Module, r: *Reader) !void {
        while (true) {
            const item = try wasm_ops.readOp(r);
            if (item.opcode == op.ref_func) try setChecked(&m.in_table, item.imm_u32);
            if (item.opcode == op.end) return;
        }
    }

    fn setChecked(set: *std.DynamicBitSetUnmanaged, index: u32) !void {
        if (index >= set.bit_length) return error.MalformedWasmIndex;
        set.set(index);
    }

    /// Maximum locals per function (matching standard WebAssembly engine limits).
    const max_locals: usize = 50_000;

    fn readBodies(m: *Module, r: *Reader) !void {
        const body_count = try r.uleb(usize);
        if (body_count > r.buf.len - r.pos) return error.TruncatedWasm;
        m.bodies = try m.arena.alloc(wasm_fork_function.Source, body_count);
        if (m.imported() + m.bodies.len != m.func_types.items.len) return error.MalformedWasmCode;
        for (m.bodies, m.func_types.items[m.imported()..]) |*body, func_type| {
            const bytes = try r.take(try r.uleb(usize));
            var b: Reader = .{ .buf = bytes };
            const ft = m.types.items[func_type];
            if (ft.params.len > max_locals) return error.TooManyLocals;
            var locals: std.ArrayList(u8) = .empty;
            try locals.appendSlice(m.arena, ft.params);
            const decl_count = try b.uleb(u32);
            if (decl_count > bytes.len - b.pos) return error.TruncatedWasm;
            const start = b.pos;
            for (0..decl_count) |_| {
                const count = try b.uleb(u32);
                const vt = try b.byte();
                if (count > max_locals - locals.items.len) return error.TooManyLocals;
                try locals.appendNTimes(m.arena, vt, count);
            }
            body.* = .{
                .type = ft,
                .decl_count = decl_count,
                .decls = bytes[start..b.pos],
                .locals = locals.items,
                .code = bytes[b.pos..],
            };
        }
    }

    fn imported(m: *const Module) usize {
        return m.drivers.items.len;
    }

    fn driverCount(m: *const Module) u32 {
        var count: u32 = 0;
        for (m.drivers.items) |driver| count += @intFromBool(driver != null);
        return count;
    }

    fn typeIndex(m: *Module, params: []const u8, results: []const u8) !u32 {
        for (m.types.items, 0..) |t, i| {
            if (std.mem.eql(u8, t.params, params) and std.mem.eql(u8, t.results, results)) return @intCast(i);
        }
        try m.types.append(m.arena, .{ .params = try m.arena.dupe(u8, params), .results = try m.arena.dupe(u8, results) });
        return @intCast(m.types.items.len - 1);
    }
};

/// Which functions a call of fork() may be behind.
const Forking = struct {
    /// Those, `__uk_fork` among them; and the types of those in the table.
    may_fork: []bool,
    type_may_fork: []bool,
    /// Those that have two versions.
    has_versions: []bool,

    /// `scratch` is for one function at a time.
    fn find(m: *Module, scratch: *std.heap.ArenaAllocator) !Forking {
        const arena = m.arena;
        const count = m.func_types.items.len;
        // Types that are the same have the same number.
        const same_type = try arena.alloc(u32, m.types.items.len);
        for (m.types.items, same_type, 0..) |t, *number, i| {
            number.* = for (m.types.items[0..i], 0..) |other, j| {
                if (std.mem.eql(u8, t.params, other.params) and std.mem.eql(u8, t.results, other.results)) break @intCast(j);
            } else @intCast(i);
        }

        const callers = try arena.alloc(std.ArrayList(u32), count);
        @memset(callers, .empty);
        const callers_of_type = try arena.alloc(std.ArrayList(u32), m.types.items.len);
        @memset(callers_of_type, .empty);
        // `crt0_fork.c`: `__uk_fork`, which starts to unwind, and the functions that the call stack is unwound to.
        const unwinds = try arena.alloc(bool, count);
        @memset(unwinds, false);
        const is_driver = try arena.alloc(bool, count);
        @memset(is_driver, false);
        for (m.bodies, m.imported()..) |body, i| {
            const function: u32 = @intCast(i);
            _ = scratch.reset(.retain_capacity);
            for (try wasm_ops.parseOps(scratch.allocator(), body.code)) |item| switch (item.opcode) {
                op.call, op.return_call => {
                    if (item.imm_u32 >= count) return error.MalformedWasmIndex;
                    if (item.imm_u32 < m.imported()) if (m.drivers.items[item.imm_u32]) |driver| switch (driver) {
                        .start_unwind => unwinds[function] = true,
                        .stop_unwind, .start_rewind, .stop_rewind => is_driver[function] = true,
                        .get_state => {},
                    };
                    try callers[item.imm_u32].append(arena, function);
                },
                op.call_indirect, op.return_call_indirect => {
                    try callers_of_type[same_type[item.imm_u32]].append(arena, function);
                },
                op.ref_func => try Module.setChecked(&m.in_table, item.imm_u32),
                else => {},
            };
        }

        var f: Forking = .{
            .may_fork = try arena.dupe(bool, unwinds),
            .type_may_fork = try arena.alloc(bool, m.types.items.len),
            .has_versions = try arena.alloc(bool, count),
        };
        @memset(f.type_may_fork, false);
        var work: std.ArrayList(u32) = .empty;
        for (unwinds, 0..) |is, function| if (is) try work.append(arena, @intCast(function));
        while (work.pop()) |function| {
            for (callers[function].items) |caller| try f.found(arena, &work, is_driver, caller);
            if (!m.in_table.isSet(function)) continue;
            const t = same_type[m.func_types.items[function]];
            if (f.type_may_fork[t]) continue;
            f.type_may_fork[t] = true;
            for (callers_of_type[t].items) |caller| try f.found(arena, &work, is_driver, caller);
        }
        for (f.type_may_fork, same_type) |*may, t| may.* = f.type_may_fork[t];

        for (f.has_versions, f.may_fork, unwinds, 0..) |*has, may, starts, function| {
            has.* = may and !starts;
            // Its frame is not saved, so it could not get its arguments back.
            if (starts and m.types.items[m.func_types.items[function]].params.len != 0) return error.ForkHasParameters;
            for (callers[function].items) |caller| if (is_driver[caller]) m.is_entry.set(function);
        }
        return f;
    }

    fn found(f: *Forking, arena: std.mem.Allocator, work: *std.ArrayList(u32), is_driver: []const bool, caller: u32) !void {
        if (is_driver[caller] or f.may_fork[caller]) return;
        f.may_fork[caller] = true;
        try work.append(arena, caller);
    }
};

/// The functions that the pass adds for `crt0_fork.c` and for saving locals, and their globals.
const Added = struct {
    helpers: Helpers,
    drivers: std.EnumArray(Driver, u32),
    /// Where `struct call_stack` of `crt0_fork.c` is, and its two members: where the next local goes, and the end.
    data: u32,
    pos: u32,
    end: u32,
    types: std.ArrayList(u32) = .empty,
    bodies: std.ArrayList([]const u8) = .empty,

    const global_count = 4;

    /// The state, then the three others.
    const globals = [_]u8{ op.val_i32, 1, op.i32_const, 0, op.end } ++ pointer ++ pointer ++ pointer;
    const pointer = [_]u8{ op.val_i64, 1, op.i64_const, 0, op.end };

    /// The first function and the first global that is not the program's.
    fn init(m: *Module, first_function: u32) !Added {
        const first_global: u32 = @intCast(m.global_types.items.len);
        var a: Added = .{
            .helpers = .{ .state = first_global, .push = .initUndefined(), .pop = .initUndefined(), .skip = 0 },
            .drivers = .initUndefined(),
            .data = first_global + 1,
            .pos = first_global + 2,
            .end = first_global + 3,
        };
        var next = first_function;
        for (std.enums.values(Driver)) |driver| {
            a.drivers.set(driver, next);
            next += 1;
            const params: []const u8 = if (driver == .start_unwind or driver == .start_rewind) &.{op.val_i64} else &.{};
            const results: []const u8 = if (driver == .get_state) &.{op.val_i32} else &.{};
            try a.types.append(m.arena, try m.typeIndex(params, results));
            try a.bodies.append(m.arena, try a.driverBody(m.arena, driver));
        }
        for (std.enums.values(Storable)) |t| {
            const vt = [_]u8{switch (t) {
                .i32 => op.val_i32,
                .i64 => op.val_i64,
                .f32 => op.val_f32,
                .f64 => op.val_f64,
                .v128 => op.val_v128,
            }};
            a.helpers.push.set(t, next);
            a.helpers.pop.set(t, next + 1);
            next += 2;
            try a.types.appendSlice(m.arena, &.{ try m.typeIndex(&vt, &.{}), try m.typeIndex(&.{}, &vt) });
            try a.bodies.appendSlice(m.arena, &.{ try a.pushBody(m.arena, t), try a.popBody(m.arena, t) });
        }
        a.helpers.skip = next;
        try a.types.append(m.arena, try m.typeIndex(&.{op.val_i64}, &.{}));
        try a.bodies.append(m.arena, try a.skipBody(m.arena));
        return a;
    }

    fn setState(a: *const Added, w: *Writer, state: State) !void {
        try w.bytes(&.{ op.i32_const, @backingInt(state), op.global_set });
        try w.uleb(a.helpers.state);
    }

    fn global(w: *Writer, opcode: u8, index: u32) !void {
        try w.byte(opcode);
        try w.uleb(index);
    }

    fn driverBody(a: *const Added, arena: std.mem.Allocator, driver: Driver) ![]const u8 {
        var w: Writer = .{ .gpa = arena };
        try w.uleb(0);
        switch (driver) {
            .start_unwind, .start_rewind => {
                try w.bytes(&.{ op.local_get, 0 });
                try global(&w, op.global_set, a.data);
                try w.bytes(&.{ op.local_get, 0, op.i64_load, 0, 0 });
                try global(&w, op.global_set, a.pos);
                if (driver == .start_unwind) {
                    try w.bytes(&.{ op.local_get, 0, op.i64_load, 0, 8 });
                    try global(&w, op.global_set, a.end);
                }
                try a.setState(&w, if (driver == .start_unwind) .unwinding else .rewinding);
            },
            .stop_unwind => {
                try global(&w, op.global_get, a.data);
                try global(&w, op.global_get, a.pos);
                try w.bytes(&.{ op.i64_store, 0, 0 });
                try a.setState(&w, .running);
            },
            .stop_rewind => try a.setState(&w, .running),
            .get_state => try global(&w, op.global_get, a.helpers.state),
        }
        try w.byte(op.end);
        return w.out.items;
    }

    /// Have the position in `local`, `size` further in the global, and trap if that is past the end. `size` is on the
    /// operand stack.
    fn advance(a: *const Added, w: *Writer, local: u8) !void {
        try global(w, op.global_get, a.pos);
        try w.bytes(&.{ op.local_tee, local, op.i64_add });
        try global(w, op.global_set, a.pos);
        try global(w, op.global_get, a.pos);
        try global(w, op.global_get, a.end);
        try w.bytes(&.{ op.i64_gt_u, op.@"if", op.void_block, op.@"unreachable", op.end });
    }

    fn pushBody(a: *const Added, arena: std.mem.Allocator, t: Storable) ![]const u8 {
        var w: Writer = .{ .gpa = arena };
        try w.bytes(&.{ 1, 1, op.val_i64, op.i64_const });
        try w.sleb(t.size());
        try a.advance(&w, 1);
        try w.bytes(&.{ op.local_get, 1, op.local_get, 0 });
        // The alignment is 1, as locals of different sizes follow each other.
        try w.bytes(switch (t) {
            .i32 => &.{ op.i32_store, 0, 0 },
            .i64 => &.{ op.i64_store, 0, 0 },
            .f32 => &.{ op.f32_store, 0, 0 },
            .f64 => &.{ op.f64_store, 0, 0 },
            .v128 => &.{ 0xfd, 11, 0, 0 },
        });
        try w.byte(op.end);
        return w.out.items;
    }

    fn popBody(a: *const Added, arena: std.mem.Allocator, t: Storable) ![]const u8 {
        var w: Writer = .{ .gpa = arena };
        try w.bytes(&.{ 1, 1, op.val_i64 });
        try global(&w, op.global_get, a.pos);
        try w.byte(op.i64_const);
        try w.sleb(t.size());
        try w.bytes(&.{ op.i64_sub, op.local_tee, 0 });
        try global(&w, op.global_set, a.pos);
        try w.bytes(&.{ op.local_get, 0 });
        try w.bytes(switch (t) {
            .i32 => &.{ op.i32_load, 0, 0 },
            .i64 => &.{ op.i64_load, 0, 0 },
            .f32 => &.{ op.f32_load, 0, 0 },
            .f64 => &.{ op.f64_load, 0, 0 },
            .v128 => &.{ 0xfd, 0, 0, 0 },
        });
        try w.byte(op.end);
        return w.out.items;
    }

    fn skipBody(a: *const Added, arena: std.mem.Allocator) ![]const u8 {
        var w: Writer = .{ .gpa = arena };
        try w.bytes(&.{ 1, 1, op.val_i64, op.local_get, 0 });
        try a.advance(&w, 1);
        try w.byte(op.end);
        return w.out.items;
    }
};

/// Rewrite the program. The caller owns the result.
pub fn instrumentProgram(gpa: std.mem.Allocator, wasm: []const u8) !Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // For one function at a time.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    var m: Module = try .read(arena, wasm);
    if (m.driverCount() == 0) return .{ .bytes = try gpa.dupe(u8, wasm), .state_global = null };
    if (!m.mem64) return error.ForkNeedsMemory64;
    const forking: Forking = try .find(&m, &scratch);

    // The functions are: those that are still imported, the program's, those that are added, the resume versions.
    const own_count: u32 = @intCast(m.bodies.len);
    const first_own: u32 = @intCast(m.imported() - m.driverCount());
    const added: Added = try .init(&m, first_own + own_count);
    const index = try arena.alloc(u32, m.func_types.items.len);
    var next: u32 = 0;
    for (index[0..m.imported()], m.drivers.items) |*i, driver| {
        if (driver) |d| {
            i.* = added.drivers.get(d);
        } else {
            i.* = next;
            next += 1;
        }
    }
    for (index[m.imported()..], first_own..) |*i, function| i.* = @intCast(function);

    const first_resume: u32 = first_own + own_count + @as(u32, @intCast(added.bodies.items.len));
    const resume_index = try arena.alloc(?u32, index.len);
    var resume_types: std.ArrayList(u32) = .empty;
    for (resume_index, forking.has_versions, m.func_types.items) |*version, has, t| {
        version.* = if (has) first_resume + @as(u32, @intCast(resume_types.items.len)) else null;
        if (has) try resume_types.append(arena, try m.typeIndex(&.{}, m.types.items[t].results));
    }
    // More types may be there now than the functions of the program use.
    const type_may_fork = try arena.alloc(bool, m.types.items.len);
    @memset(type_may_fork, false);
    @memcpy(type_may_fork[0..forking.type_may_fork.len], forking.type_may_fork);

    const program: wasm_fork_function.Program = .{
        .types = m.types.items,
        .func_types = m.func_types.items,
        .global_types = m.global_types.items,
        .mem64 = m.mem64,
        .table64 = m.table64,
        .may_fork = forking.may_fork,
        .type_may_fork = type_may_fork,
        .index = index,
        .resume_index = resume_index,
        .helpers = added.helpers,
    };

    var code: Writer = .{ .gpa = gpa };
    defer code.out.deinit(gpa);
    var resumes: Writer = .{ .gpa = gpa };
    defer resumes.out.deinit(gpa);
    var hints: Hints = .{ .w = .{ .gpa = arena } };
    var resume_hints: Hints = .{ .w = .{ .gpa = arena } };
    try code.uleb(own_count + added.bodies.items.len + resume_types.items.len);
    for (m.bodies, m.imported()..) |*body, function| {
        _ = scratch.reset(.retain_capacity);
        const ops = try wasm_ops.parseOps(scratch.allocator(), body.code);
        const version = resume_index[function] orelse {
            try copyBody(scratch.allocator(), &code, body, ops, index);
            continue;
        };
        const frame: wasm_fork_function.Frame = try .init(scratch.allocator(), &program, body, ops);
        const is_entry = m.in_table.isSet(function) or m.is_entry.isSet(function);
        const normal = try wasm_fork_function.writeNormal(&frame, if (is_entry) version else null);
        try writeSized(&code, normal.bytes);
        try hints.add(index[function], normal.hints);
        const resumed = try wasm_fork_function.writeResume(&frame);
        try writeSized(&resumes, resumed.bytes);
        try resume_hints.add(version, resumed.hints);
    }
    for (added.bodies.items) |body| try writeSized(&code, body);
    try code.bytes(resumes.out.items);

    var out: Writer = .{ .gpa = gpa };
    errdefer out.out.deinit(gpa);
    try out.bytes(wasm_codec.header);
    var has_globals = false;
    for (m.sections.items) |section| {
        if (!has_globals) switch (section.id) {
            .@"export", .start, .element, .datacount, .code, .data => {
                has_globals = true;
                try out.section(.global, &([_]u8{Added.global_count} ++ Added.globals));
            },
            else => {},
        };
        var w: Writer = .{ .gpa = arena };
        var r: Reader = .{ .buf = section.payload };
        switch (section.id) {
            .type => {
                try w.uleb(m.types.items.len);
                for (m.types.items) |t| {
                    try w.byte(0x60);
                    try w.name(t.params);
                    try w.name(t.results);
                }
            },
            .import => {
                try w.uleb(m.imports.items.len - m.driverCount());
                for (m.imports.items) |import| if (import.driver == null) try w.bytes(import.raw);
            },
            .function => {
                try w.uleb(own_count + added.types.items.len + resume_types.items.len);
                for ([_][]const u32{ m.func_types.items[m.imported()..], added.types.items, resume_types.items }) |types| {
                    for (types) |t| try w.uleb(t);
                }
            },
            .global => {
                has_globals = true;
                const count = try r.uleb(usize);
                try w.uleb(count + Added.global_count);
                for (0..count) |_| {
                    try w.bytes(try r.take(2));
                    try copyConstant(&r, &w, index);
                }
                try w.bytes(&Added.globals);
            },
            .@"export" => {
                const count = try r.uleb(usize);
                try w.uleb(count);
                for (0..count) |_| {
                    try w.name(try r.name());
                    const kind: ExternalKind = @fromBackingInt(@intCast(try r.byte()));
                    try w.byte(@backingInt(kind));
                    const i = try r.uleb(u32);
                    try w.uleb(if (kind == .func) index[i] else i);
                }
            },
            .start => try w.uleb(index[try r.uleb(u32)]),
            .element => {
                const count = try r.uleb(usize);
                try w.uleb(count);
                for (0..count) |_| {
                    try w.uleb(try r.uleb(u32));
                    try copyConstant(&r, &w, index);
                    const functions = try r.uleb(usize);
                    try w.uleb(functions);
                    for (0..functions) |_| try w.uleb(index[try r.uleb(u32)]);
                }
            },
            .code => {
                try writeHints(arena, &out, &.{ hints, resume_hints });
                try writeCold(arena, &out, first_resume, resume_types.items.len);
                try out.section(.code, code.out.items);
                continue;
            },
            .custom => {
                const name = try r.name();
                // Of functions that are no longer the same.
                if (std.mem.startsWith(u8, name, "metadata.code.")) continue;
                if (std.mem.eql(u8, name, "name")) {
                    try writeNames(arena, &w, &r, index, resume_index, m.drivers.items);
                } else try w.bytes(section.payload);
            },
            else => {
                try out.section(section.id, section.payload);
                continue;
            },
        }
        try out.section(section.id, w.out.items);
    }
    return .{ .bytes = try out.out.toOwnedSlice(gpa), .state_global = added.helpers.state };
}

fn writeSized(w: *Writer, body: []const u8) !void {
    try w.uleb(body.len);
    try w.bytes(body);
}

/// A function that is as it was, but for the indices of others.
fn copyBody(
    arena: std.mem.Allocator,
    to: *Writer,
    body: *const wasm_fork_function.Source,
    ops: []const wasm_ops.ParsedOp,
    index: []const u32,
) !void {
    var w: Writer = .{ .gpa = arena };
    try w.uleb(body.decl_count);
    try w.bytes(body.decls);
    var copied: usize = 0;
    for (ops) |item| switch (item.opcode) {
        op.call, op.return_call, op.ref_func => {
            try w.bytes(body.code[copied..item.start]);
            try w.byte(item.opcode);
            try w.uleb(index[item.imm_u32]);
            copied = item.end;
        },
        else => {},
    };
    try w.bytes(body.code[copied..]);
    try writeSized(to, w.out.items);
}

/// Of many functions, by their index.
const Hints = struct {
    w: Writer,
    functions: usize = 0,

    fn add(h: *Hints, function: u32, hints: []const wasm_fork_function.BranchHint) !void {
        if (hints.len == 0) return;
        h.functions += 1;
        try h.w.uleb(function);
        try h.w.uleb(hints.len);
        for (hints) |hint| {
            try h.w.uleb(hint.offset);
            try h.w.bytes(&.{ 1, @intFromBool(hint.likely) });
        }
    }
};

fn writeHints(arena: std.mem.Allocator, out: *Writer, all: []const Hints) !void {
    var w: Writer = .{ .gpa = arena };
    var functions: usize = 0;
    for (all) |h| functions += h.functions;
    if (functions == 0) return;
    try w.uleb(functions);
    for (all) |h| try w.bytes(h.w.out.items);
    try out.customSection(branch_hints_section, w.out.items);
}

fn writeCold(arena: std.mem.Allocator, out: *Writer, first: u32, count: usize) !void {
    if (count == 0) return;
    var w: Writer = .{ .gpa = arena };
    try w.uleb(count);
    for (first..first + count) |function| {
        try w.uleb(function);
        // One entry: at offset 0, with 0 bytes of data.
        try w.bytes(&.{ 1, 0, 0 });
    }
    try out.customSection(cold_section, w.out.items);
}

/// The names of the module and its functions, from after the name of the section on.
fn writeNames(
    arena: std.mem.Allocator,
    w: *Writer,
    r: *Reader,
    index: []const u32,
    resume_index: []const ?u32,
    drivers: []const ?Driver,
) !void {
    const of_module = 0;
    const of_functions = 1;
    try w.name("name");
    while (!r.atEnd()) {
        const kind = try r.byte();
        const payload = try r.take(try r.uleb(usize));
        if (kind == of_module) {
            try w.byte(kind);
            try writeSized(w, payload);
        }
        if (kind != of_functions) continue;
        var names: Reader = .{ .buf = payload };
        var functions: Writer = .{ .gpa = arena };
        var resumes: Writer = .{ .gpa = arena };
        var count: usize = 0;
        for (0..try names.uleb(usize)) |_| {
            const function = try names.uleb(u32);
            const name = try names.name();
            if (function >= index.len) continue;
            if (function < drivers.len and drivers[function] != null) continue;
            count += 1;
            try functions.uleb(index[function]);
            try functions.name(name);
            const version = resume_index[function] orelse continue;
            count += 1;
            try resumes.uleb(version);
            try resumes.uleb(name.len + resume_suffix.len);
            try resumes.bytes(name);
            try resumes.bytes(resume_suffix);
        }
        var all: Writer = .{ .gpa = arena };
        try all.uleb(count);
        try all.bytes(functions.out.items);
        try all.bytes(resumes.out.items);
        try w.byte(kind);
        try writeSized(w, all.out.items);
    }
}

const resume_suffix = ".resume";

// ---------------------------------------------------------------------------

const testing = std.testing;

/// A program of which `caller` is a function, of type (i64) -> i64:
///   __uk_fork is function 4, () -> i64, and starts to unwind;
///   the caller is 5;
///   6 is (i64) -> i64 and has no way to fork();
///   _rk_start is 7, () -> (), and calls the caller, to which the call stack is unwound.
fn testProgram(caller: []const u8) ![]u8 {
    const gpa = testing.allocator;
    var w: Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.bytes(wasm_codec.header);
    // Types: (i64) -> (), () -> (), () -> i64, (i64) -> i64, and () -> i64 again.
    try w.section(.type, "\x05" ++ "\x60\x01\x7e\x00" ++ "\x60\x00\x00" ++ "\x60\x00\x01\x7e" ++ "\x60\x01\x7e\x01\x7e" ++ "\x60\x00\x01\x7e");
    try w.section(.import, "\x05" ++ "\x08asyncify\x0cstart_unwind\x00\x00" ++ "\x08asyncify\x0bstop_unwind\x00\x01" ++
        "\x08asyncify\x0cstart_rewind\x00\x00" ++ "\x08asyncify\x0bstop_rewind\x00\x01" ++ "\x03env\x06memory\x02\x07\x01\x10");
    try w.section(.function, &.{ 4, 2, 3, 3, 1 });
    try w.section(.table, &.{ 1, op.funcref, 0, 2 });
    try w.section(.start, &.{7});
    try w.section(.element, &.{ 1, 0, op.i32_const, 0, op.end, 2, 4, 6 });
    var code: Writer = .{ .gpa = gpa };
    defer code.out.deinit(gpa);
    try code.uleb(4);
    try writeSized(&code, &.{ 0, op.i64_const, 0, op.call, 0, op.call, 3, op.i64_const, 0, op.end });
    try code.uleb(caller.len + 1);
    try code.byte(0);
    try code.bytes(caller);
    try writeSized(&code, &.{ 0, op.local_get, 0, op.end });
    try writeSized(&code, &.{ 0, op.i64_const, 1, op.call, 5, op.drop, op.call, 1, op.i64_const, 0, op.call, 2, op.end });
    try w.section(.code, code.out.items);
    return w.out.toOwnedSlice(gpa);
}

/// The bodies of the functions in the result for `testProgram`.
const Bodies = struct {
    program: []u8,
    result: Result,
    all: [32][]const u8,
    count: usize,

    // The indices of the functions there: first those of the program, then those that are added.
    const fork = 0;
    const caller = 1;
    const leaf = 2;
    const push_i32 = 9;
    const pop_i32 = 10;
    const push_i64 = 11;
    const pop_i64 = 12;
    const skip = 19;
    /// The resume version of the caller.
    const resumed = 20;

    fn of(caller_code: []const u8) !Bodies {
        var b: Bodies = undefined;
        b.program = try testProgram(caller_code);
        errdefer testing.allocator.free(b.program);
        b.result = try instrumentProgram(testing.allocator, b.program);
        errdefer testing.allocator.free(b.result.bytes);
        var sections = try sectionsOf(b.result.bytes);
        while (try nextSection(&sections)) |section| if (section.id == .code) {
            var r: Reader = .{ .buf = section.payload };
            b.count = try r.uleb(usize);
            for (b.all[0..b.count]) |*body| body.* = try r.take(try r.uleb(usize));
        };
        return b;
    }

    fn deinit(b: *const Bodies) void {
        testing.allocator.free(b.program);
        testing.allocator.free(b.result.bytes);
    }
};

test "a program that does not use fork() stays as it is" {
    const program = wasm_codec.header ++ "\x02\x0a\x01\x03env\x01g\x03\x7f\x00";
    try testing.expect(!try importsStartUnwind(program));
    const result = try instrumentProgram(testing.allocator, program);
    defer testing.allocator.free(result.bytes);
    try testing.expectEqualSlices(u8, program, result.bytes);
    try testing.expectEqual(null, result.state_global);
}

test "a function that fork() may be behind has two versions" {
    // return arg + fork(), through the leaf
    const b: Bodies = try .of(&.{ op.local_get, 0, op.call, 4, op.i64_add, op.call, 6, op.end });
    defer b.deinit();
    try testing.expect(try importsStartUnwind(b.program));
    try testing.expect(!try importsStartUnwind(b.result.bytes));
    try testing.expectEqual(0, b.result.state_global);
    try testing.expectEqual(Bodies.resumed + 1, b.count);
    try testing.expectEqualSlices(u8, &.{ 0, op.local_get, 0, op.end }, b.all[Bodies.leaf]);

    // Locals 1 and 2 are for the operands. _rk_start calls the function to wind up the call stack too.
    try testing.expectEqualSlices(u8, &([_]u8{ 1, 2, op.val_i64 } ++
        [_]u8{ op.global_get, 0, op.i32_const, 2, op.i32_eq, op.@"if", op.void_block, op.call, Bodies.resumed, op.@"return", op.end } ++
        [_]u8{ op.local_get, 0, op.local_set, 1, op.local_get, 1, op.call, Bodies.fork } ++
        [_]u8{ op.global_get, 0, op.@"if", op.void_block } ++
        // Nothing needs the argument any more, but the sum the operand.
        [_]u8{ op.i64_const, 8, op.call, Bodies.skip, op.local_get, 1, op.call, Bodies.push_i64, op.i64_const, 8, op.call, Bodies.skip } ++
        [_]u8{ op.i32_const, 1, op.call, Bodies.push_i32, op.i64_const, 0, op.@"return", op.end } ++
        [_]u8{ op.i64_add, op.call, Bodies.leaf, op.end }), b.all[Bodies.caller]);

    // The other has the argument as a local, and local 3 for the number of the call.
    try testing.expect(std.mem.startsWith(u8, b.all[Bodies.resumed], &([_]u8{ 3, 1, op.val_i64, 2, op.val_i64, 1, op.val_i32 } ++
        [_]u8{ op.call, Bodies.pop_i32, op.local_set, 3 } ++
        [_]u8{ op.call, Bodies.pop_i64, op.local_set, 2, op.call, Bodies.pop_i64, op.local_set, 1, op.call, Bodies.pop_i64, op.local_set, 0 })));
    try testing.expect(std.mem.endsWith(u8, b.all[Bodies.resumed], &([_]u8{ op.@"return", op.end } ++
        [_]u8{ op.local_get, 0, op.call, Bodies.push_i64, op.local_get, 1, op.call, Bodies.push_i64, op.local_get, 2, op.call, Bodies.push_i64 } ++
        [_]u8{ op.local_get, 3, op.call, Bodies.push_i32, op.i64_const, 0, op.end })));
}

test "a call through the table may fork if a function of its type may" {
    // Type 4 is the same as type 2, which that of __uk_fork is.
    const b: Bodies = try .of(&.{ op.i32_const, 0, op.call_indirect, 4, 0, op.end });
    defer b.deinit();
    try testing.expectEqual(Bodies.resumed + 1, b.count);
    // The index in the table is all that is saved: whose it is only this function knows.
    try testing.expect(std.mem.endsWith(u8, b.all[Bodies.caller], &([_]u8{ op.i32_const, 0, op.local_tee, 1, op.call_indirect, 4, 0 } ++
        [_]u8{ op.global_get, 0, op.@"if", op.void_block, op.i64_const, 8, op.call, Bodies.skip } ++
        [_]u8{ op.local_get, 1, op.call, Bodies.push_i32, op.i64_const, 8, op.call, Bodies.skip } ++
        [_]u8{ op.i32_const, 1, op.call, Bodies.push_i32, op.i64_const, 0, op.@"return", op.end, op.end })));
}

test "a call through the table may fork if a reference to such a function was made" {
    const code = [_]u8{ op.call, 4, op.i32_const, 0, op.call_indirect, 3, 0, op.end };
    const without: Bodies = try .of(&code);
    defer without.deinit();
    try testing.expect(std.mem.endsWith(u8, without.all[Bodies.caller], code[2..]));

    const with: Bodies = try .of(&([_]u8{ op.ref_func, 5, op.drop } ++ code));
    defer with.deinit();
    try testing.expect(std.mem.indexOf(u8, with.all[Bodies.caller], &.{ op.call_indirect, 3, 0, op.global_get, 0, op.@"if" }) != null);
}

test "functions that cannot get to fork() have one version" {
    const b: Bodies = try .of(&.{ op.local_get, 0, op.i32_const, 1, op.call_indirect, 3, 0, op.call, 6, op.end });
    defer b.deinit();
    try testing.expectEqual(Bodies.resumed, b.count);
    try testing.expectEqualSlices(u8, &.{ 0, op.local_get, 0, op.i32_const, 1, op.call_indirect, 3, 0, op.call, Bodies.leaf, op.end }, b.all[Bodies.caller]);
}

test "a call in a block saves the operands outside of it" {
    // arg + (arg ? fork() : 42)
    const b: Bodies = try .of(&.{
        op.local_get, 0,  op.local_get, 0,       op.i64_eqz, op.@"if", op.val_i64,
        op.i64_const, 42, op.@"else",   op.call, 4,          op.end,   op.i64_add,
        op.end,
    });
    defer b.deinit();
    // Local 1 is for the condition, 2 and 3 for the sum's operands.
    try testing.expect(std.mem.endsWith(u8, b.all[Bodies.caller], &([_]u8{ op.local_get, 0, op.local_get, 0, op.i64_eqz } ++
        [_]u8{ op.local_set, 1, op.local_set, 2, op.local_get, 2, op.local_get, 1, op.@"if", op.val_i64, op.i64_const, 42, op.@"else" } ++
        [_]u8{ op.call, Bodies.fork, op.global_get, 0, op.@"if", op.void_block, op.i64_const, 12, op.call, Bodies.skip } ++
        [_]u8{ op.local_get, 2, op.call, Bodies.push_i64, op.i64_const, 8, op.call, Bodies.skip } ++
        [_]u8{ op.i32_const, 1, op.call, Bodies.push_i32, op.i64_const, 0, op.@"return", op.end, op.end, op.i64_add, op.end })));
}

test "calls that nothing leads to need no operands" {
    // if (!arg) { unreachable; fork(1), or a block with it } return fork()
    for ([_][]const u8{
        &.{ op.i64_const, 1, op.call, 4, op.drop, op.drop },
        &.{ op.block, op.val_i64, op.call, 4, op.end, op.drop },
    }) |dead| {
        const code = try std.mem.concat(testing.allocator, u8, &.{
            &.{ op.local_get, 0, op.i64_eqz, op.@"if", op.void_block, op.@"unreachable" }, dead, &.{ op.end, op.call, 4, op.end },
        });
        defer testing.allocator.free(code);
        const b: Bodies = try .of(code);
        defer b.deinit();
        try testing.expectEqual(Bodies.resumed + 1, b.count);
        try testing.expect(std.mem.find(u8, b.all[Bodies.resumed], &.{ op.@"unreachable", op.end }) != null);
    }
}

test "sections are where they must be" {
    const b: Bodies = try .of(&.{ op.call, 4, op.end });
    defer b.deinit();
    var sections = try sectionsOf(b.result.bytes);
    var ids: std.ArrayList(u8) = .empty;
    defer ids.deinit(testing.allocator);
    while (try nextSection(&sections)) |section| {
        try ids.append(testing.allocator, @backingInt(section.id));
        if (section.id != .custom) continue;
        var r: Reader = .{ .buf = section.payload };
        const name = try r.name();
        if (std.mem.eql(u8, name, cold_section)) {
            try testing.expectEqualSlices(u8, &.{ 1, Bodies.resumed, 1, 0, 0 }, r.buf[r.pos..]);
        } else try testing.expectEqualStrings(branch_hints_section, name);
    }
    // The program had no globals. The two custom sections are before the code.
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 6, 8, 9, 0, 0, 10 }, ids.items);
}

test "a tiny program declaring millions of locals is refused before allocating" {
    var w: Writer = .{ .gpa = testing.allocator };
    defer w.out.deinit(testing.allocator);
    try w.bytes("\x00asm\x01\x00\x00\x00");
    try w.section(.type, "\x01\x60\x00\x00");
    try w.section(.function, "\x01\x00");
    // 1 local decl group: 1_000_000 i32 locals (encoded as 3-byte uleb128 0xc0 0x84 0x3d), then `end`.
    try w.section(.code, &.{ 1, 6, 1, 0xc0, 0x84, 0x3d, op.val_i32, op.end });
    try testing.expectError(error.TooManyLocals, instrumentProgram(testing.allocator, w.out.items));
}
