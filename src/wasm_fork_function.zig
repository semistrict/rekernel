// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! The two versions of a function that a call of fork() may be behind (`wasm_fork.zig`):
//!
//!   - The *normal* one is the function as it was, but that it looks after each such call whether the call stack is
//!     being unwound. If so, it saves its frame and returns. This is all that fork() costs a program that runs.
//!   - The *resume* one goes on from a saved frame: it restores it, and makes its way to the call where the frame was
//!     left, past all that comes before. From there on it is the function as it was, and calls the normal versions of
//!     others. If the call stack is unwound once more, it saves the same frame.
//!
//! What both agree on is `Frame`: the number of each call, and which local is saved where. The normal version leaves
//! the place of a local empty that nothing reads after the call (`wasm_liveness.zig`): the compiler of the result need
//! not keep one for this alone.

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");
const wasm_liveness = @import("wasm_liveness.zig");
const wasm_ops = @import("wasm_ops.zig");
const BlockType = wasm_ops.BlockType;
const FuncType = wasm_ops.FuncType;
const ParsedOp = wasm_ops.ParsedOp;
const Writer = wasm_codec.Writer;
const op = wasm_codec.op;

/// What the state's global says of the call stack.
pub const State = enum(u8) { running = 0, unwinding = 1, rewinding = 2 };

/// The types of the locals that can be saved in memory.
pub const Storable = enum(u8) {
    i32,
    i64,
    f32,
    f64,
    v128,

    pub fn of(vt: u8) ?Storable {
        return switch (vt) {
            op.val_i32 => .i32,
            op.val_i64 => .i64,
            op.val_f32 => .f32,
            op.val_f64 => .f64,
            op.val_v128 => .v128,
            else => null,
        };
    }

    pub fn size(s: Storable) u32 {
        return switch (s) {
            .i32, .f32 => 4,
            .i64, .f64 => 8,
            .v128 => 16,
        };
    }
};

/// The functions that save and restore a local, and the global that has the state.
pub const Helpers = struct {
    state: u32,
    push: std.EnumArray(Storable, u32),
    pop: std.EnumArray(Storable, u32),
    /// Leaves as many bytes empty as its argument says.
    skip: u32,
};

/// What the functions of a program have in common. Functions have their index in the program as it was.
pub const Program = struct {
    types: []const FuncType,
    /// The type of each function.
    func_types: []const u32,
    global_types: []const u8,
    mem64: bool,
    table64: bool,
    /// Whether a call of each function may get to fork(), and one through the table of a function of each type.
    may_fork: []const bool,
    type_may_fork: []const bool,
    /// The index of each function in the result, and of its resume version, if it has one.
    index: []const u32,
    resume_index: []const ?u32,
    helpers: Helpers,

    fn mayFork(p: *const Program, item: ParsedOp) bool {
        return switch (item.opcode) {
            op.call, op.return_call => p.may_fork[item.imm_u32],
            op.call_indirect, op.return_call_indirect => p.type_may_fork[item.imm_u32],
            else => false,
        };
    }

    fn calleeType(p: *const Program, item: ParsedOp) FuncType {
        return p.types[if (isIndirect(item)) item.imm_u32 else p.func_types[item.imm_u32]];
    }
};

fn isIndirect(call: ParsedOp) bool {
    return call.opcode == op.call_indirect or call.opcode == op.return_call_indirect;
}

fn isTail(call: ParsedOp) bool {
    return call.opcode == op.return_call or call.opcode == op.return_call_indirect;
}

/// A function as it was.
pub const Source = struct {
    type: FuncType,
    /// Its declarations of locals: how many, and all of them encoded.
    decl_count: u32,
    decls: []const u8,
    /// The types of its parameters and locals.
    locals: []const u8,
    code: []const u8,
};

pub const BranchHint = struct {
    /// Of the instruction, from the beginning of the function's body.
    offset: u32,
    likely: bool,
};

pub const Body = struct {
    bytes: []const u8,
    hints: []const BranchHint,
};

/// The calls in a block that may get to fork(), by the first and last of their numbers.
const Calls = struct {
    first: u32 = std.math.maxInt(u32),
    last: u32 = 0,

    fn any(c: Calls) bool {
        return c.first <= c.last;
    }

    fn add(c: *Calls, number: u32) void {
        c.first = @min(c.first, number);
        c.last = @max(c.last, number);
    }
};

const Block = struct {
    start: usize,
    otherwise: ?usize = null,
    calls: Calls = .{},
    calls_in_then: Calls = .{},
    calls_in_else: Calls = .{},
};

/// The operand stack before an instruction.
const Operands = struct {
    /// Those of the blocks outside too, which come first.
    types: []const u8,
    /// How many belong to the blocks outside.
    outside: usize,
    /// No way leads here.
    is_dead: bool,
};

/// Locals that hold what is on the operand stack at a call, or where a block begins or ends that has one. An operand
/// has the same one for as long as it is on the stack.
const OperandLocals = struct {
    const types = [_]u8{ op.val_i32, op.val_i64, op.val_f32, op.val_f64, op.val_v128, op.funcref, op.externref, op.exnref };
    const PerType = [types.len]u32;

    counts: PerType = @splat(0),
    first: PerType = @splat(0),

    fn typeIndex(vt: u8) !usize {
        return std.mem.findScalar(u8, &types, vt) orelse error.UnsupportedStackTypeAcrossFork;
    }

    fn reserve(o: *OperandLocals, operands: []const u8) !void {
        var used: PerType = @splat(0);
        for (operands) |vt| used[try typeIndex(vt)] += 1;
        for (&o.counts, used) |*count, n| count.* = @max(count.*, n);
    }

    /// The local of each operand.
    fn of(o: *const OperandLocals, arena: std.mem.Allocator, operands: []const u8) ![]u32 {
        var used: PerType = @splat(0);
        const locals = try arena.alloc(u32, operands.len);
        for (operands, locals) |vt, *local| {
            const t = try typeIndex(vt);
            std.debug.assert(used[t] < o.counts[t]);
            local.* = o.first[t] + used[t];
            used[t] += 1;
        }
        return locals;
    }

    fn total(o: *const OperandLocals) u32 {
        var n: u32 = 0;
        for (o.counts) |count| n += count;
        return n;
    }
};

const Saved = struct { local: u32, type: Storable };

/// What the two versions of a function agree on.
pub const Frame = struct {
    arena: std.mem.Allocator,
    program: *const Program,
    source: *const Source,
    ops: []const ParsedOp,
    /// The number of each instruction that is a call that may get to fork(), from 1; 0 for all others.
    number: []const u32,
    calls: u32,
    block_at: []const ?u32,
    blocks: []const Block,
    /// Before each instruction.
    operands: []const Operands,
    operand_locals: OperandLocals,
    /// All locals that are saved, in their order.
    saved: []const Saved,
    /// The function's own locals that have references, which cannot be saved.
    references: []const u32,
    live: []const wasm_liveness.Set,

    pub fn init(arena: std.mem.Allocator, program: *const Program, source: *const Source, ops: []const ParsedOp) !Frame {
        const own: u32 = @intCast(source.locals.len);
        const number = try arena.alloc(u32, ops.len);
        const block_at = try arena.alloc(?u32, ops.len);
        const found = try findCalls(arena, program, ops, number, block_at);

        var operand_locals: OperandLocals = .{};
        const operands = try findOperands(arena, program, source, ops, number, block_at, found.blocks, &operand_locals);
        var next = own;
        for (&operand_locals.first, operand_locals.counts) |*first, count| {
            first.* = next;
            next += count;
        }

        var saved: std.ArrayList(Saved) = .empty;
        var references: std.ArrayList(u32) = .empty;
        for (source.locals, 0..) |vt, local| {
            if (Storable.of(vt)) |t| {
                try saved.append(arena, .{ .local = @intCast(local), .type = t });
            } else try references.append(arena, @intCast(local));
        }
        for (OperandLocals.types, operand_locals.first, operand_locals.counts) |vt, first, count| {
            const t = Storable.of(vt) orelse continue;
            for (first..first + count) |local| try saved.append(arena, .{ .local = @intCast(local), .type = t });
        }

        return .{
            .arena = arena,
            .program = program,
            .source = source,
            .ops = ops,
            .number = number,
            .calls = found.calls,
            .block_at = block_at,
            .blocks = found.blocks,
            .operands = operands,
            .operand_locals = operand_locals,
            .saved = saved.items,
            .references = references.items,
            .live = try wasm_liveness.afterCalls(arena, ops, own, number, found.calls),
        };
    }

    /// The block that the instruction begins, if one of the calls is in it.
    fn blockWithCalls(f: *const Frame, idx: usize) ?*const Block {
        const block = &f.blocks[f.block_at[idx] orelse return null];
        return if (block.calls.any()) block else null;
    }

    fn operandLocals(f: *const Frame, operands: Operands) ![]u32 {
        return f.operand_locals.of(f.arena, operands.types);
    }

    /// How many operands the call leaves on the stack, below its arguments and its index in the table.
    fn operandsBelow(f: *const Frame, idx: usize) usize {
        const taken = f.program.calleeType(f.ops[idx]).params.len + @intFromBool(isIndirect(f.ops[idx]));
        return f.operands[idx].types.len - taken;
    }
};

fn findCalls(
    arena: std.mem.Allocator,
    program: *const Program,
    ops: []const ParsedOp,
    number: []u32,
    block_at: []?u32,
) !struct { calls: u32, blocks: []const Block } {
    @memset(number, 0);
    @memset(block_at, null);
    var blocks: std.ArrayList(Block) = .empty;
    var open: std.ArrayList(u32) = .empty;
    var calls: u32 = 0;
    for (ops, 0..) |item, idx| switch (item.opcode) {
        op.block, op.loop, op.@"if", op.try_table => {
            const block: u32 = @intCast(blocks.items.len);
            block_at[idx] = block;
            try open.append(arena, block);
            try blocks.append(arena, .{ .start = idx });
        },
        op.@"else" => blocks.items[open.getLast()].otherwise = idx,
        op.end => _ = open.pop(), // or the function's
        else => if (program.mayFork(item)) {
            calls += 1;
            number[idx] = calls;
            for (open.items) |i| {
                const block = &blocks.items[i];
                block.calls.add(calls);
                (if (block.otherwise == null) &block.calls_in_then else &block.calls_in_else).add(calls);
            }
        },
    };
    return .{ .calls = calls, .blocks = blocks.items };
}

/// The operand stack before each instruction. Reserves the locals for those that one of the versions needs there.
/// Only snapshots `types` at block/stretch boundaries and forking calls rather than copying the full stack for every
/// instruction, keeping memory bounded on large functions with deep stacks.
fn findOperands(
    arena: std.mem.Allocator,
    program: *const Program,
    source: *const Source,
    ops: []const ParsedOp,
    number: []const u32,
    block_at: []const ?u32,
    blocks: []const Block,
    locals: *OperandLocals,
) ![]Operands {
    const max_stack_depth: usize = 16_384;
    const Open = struct { type: BlockType, outside: usize, is_dead: bool = false, has_calls: bool };
    const result = try arena.alloc(Operands, ops.len);
    var stack: std.ArrayList(u8) = .empty;
    var open: std.ArrayList(Open) = .empty;
    try open.append(arena, .{ .type = .{ .kind = .void_bt }, .outside = 0, .has_calls = true });

    var plain_depth: usize = 0;
    var after_boundary = true;

    for (ops, result, 0..) |item, *operands, idx| {
        const block = &open.items[open.items.len - 1];
        const is_block_start = block_at[idx] != null;
        const is_block_with_calls = if (block_at[idx]) |bi| blocks[bi].calls.any() else false;
        const is_fork_call = number[idx] != 0;
        const is_last = idx + 1 == ops.len;
        const needs_types = is_last or (plain_depth == 0 and (after_boundary or is_fork_call or is_block_with_calls or item.opcode == op.@"else" or item.opcode == op.end));
        operands.* = .{
            .types = if (needs_types) try arena.dupe(u8, stack.items) else &.{},
            .outside = block.outside,
            .is_dead = block.is_dead,
        };
        if (plain_depth == 0) {
            after_boundary = is_fork_call or is_block_with_calls or item.opcode == op.@"else" or item.opcode == op.end;
        }
        switch (item.opcode) {
            op.block, op.loop, op.@"if", op.try_table => {
                const has_calls = blocks[block_at[idx].?].calls.any();
                if (plain_depth > 0 or !has_calls) plain_depth += 1;
                const params = item.bt.params(program.types);
                const is_dead = block.is_dead;
                if (is_dead) {
                    try open.append(arena, .{ .type = item.bt, .outside = stack.items.len, .is_dead = true, .has_calls = has_calls });
                    if (stack.items.len + params.len > max_stack_depth) return error.StackTooDeep;
                    try stack.appendSlice(arena, params);
                    continue;
                }
                if (has_calls) try locals.reserve(stack.items);
                if (item.opcode == op.@"if") {
                    if (stack.items.len == 0) return error.MalformedWasmCode;
                    _ = stack.pop();
                }
                if (stack.items.len < params.len) return error.MalformedWasmCode;
                try open.append(arena, .{ .type = item.bt, .outside = stack.items.len - params.len, .has_calls = has_calls });
            },
            op.@"else" => {
                if (block.has_calls and !block.is_dead) try locals.reserve(stack.items);
                stack.items.len = block.outside;
                const params = block.type.params(program.types);
                if (stack.items.len + params.len > max_stack_depth) return error.StackTooDeep;
                try stack.appendSlice(arena, params);
                block.is_dead = open.items[open.items.len - 2].is_dead;
            },
            op.end => {
                const ended = open.pop().?;
                if (plain_depth > 0) plain_depth -= 1;
                if (ended.has_calls and !ended.is_dead) try locals.reserve(stack.items);
                if (open.items.len == 0) break;
                stack.items.len = ended.outside;
                if (open.items[open.items.len - 1].is_dead) continue;
                var single: [1]u8 = undefined;
                const res = ended.type.results(program.types, &single);
                if (stack.items.len + res.len > max_stack_depth) return error.StackTooDeep;
                try stack.appendSlice(arena, res);
                if (ended.has_calls) try locals.reserve(stack.items);
            },
            else => if (!block.is_dead) switch (item.opcode) {
                op.br, op.br_table => block.is_dead = true,
                op.br_if => {
                    if (stack.items.len == 0) return error.MalformedWasmCode;
                    _ = stack.pop();
                },
                op.call, op.return_call, op.call_indirect, op.return_call_indirect => {
                    const callee = program.calleeType(item);
                    if (number[idx] != 0) try locals.reserve(stack.items);
                    if (isTail(item)) {
                        block.is_dead = true;
                        continue;
                    }
                    const pops = callee.params.len + @intFromBool(isIndirect(item));
                    if (stack.items.len < pops) return error.MalformedWasmCode;
                    stack.items.len -= pops;
                    if (stack.items.len + callee.results.len > max_stack_depth) return error.StackTooDeep;
                    try stack.appendSlice(arena, callee.results);
                    if (number[idx] != 0) try locals.reserve(stack.items);
                },
                op.select, op.select_t => {
                    if (stack.items.len < 2) return error.MalformedWasmCode;
                    stack.items.len -= 2;
                },
                else => {
                    const effect = try wasm_ops.scalarOpEffect(item, source.locals, program.global_types, program.mem64, program.table64);
                    if (effect.unconditional_transfer) {
                        block.is_dead = true;
                        continue;
                    }
                    if (stack.items.len < effect.pops) return error.MalformedWasmCode;
                    stack.items.len -= effect.pops;
                    if (effect.push) |t| {
                        if (stack.items.len >= max_stack_depth) return error.StackTooDeep;
                        try stack.append(arena, t);
                    }
                },
            },
        }
        _ = is_block_start;
    }
    return result;
}

/// What writes one of the versions.
const Emitter = struct {
    f: *const Frame,
    w: Writer,
    hints: std.ArrayList(BranchHint) = .empty,

    const Extra = struct {
        /// The parameters are locals, as the function itself has none.
        params: []const u8 = &.{},
        /// More locals of type i32.
        i32s: u32 = 0,
    };

    /// Begin a body with the function's own locals and those for operands, then `extra`.
    fn init(f: *const Frame, extra: Extra) !Emitter {
        var w: Writer = .{ .gpa = f.arena };
        var decls = extra.params.len + f.source.decl_count + @intFromBool(extra.i32s > 0);
        for (f.operand_locals.counts) |count| decls += @intFromBool(count > 0);
        try w.uleb(decls);
        for (extra.params) |vt| try w.bytes(&.{ 1, vt });
        try w.bytes(f.source.decls);
        for (OperandLocals.types, f.operand_locals.counts) |vt, count| if (count > 0) {
            try w.uleb(count);
            try w.byte(vt);
        };
        if (extra.i32s > 0) {
            try w.uleb(extra.i32s);
            try w.byte(op.val_i32);
        }
        return .{ .f = f, .w = w };
    }

    fn body(e: *const Emitter) Body {
        return .{ .bytes = e.w.out.items, .hints = e.hints.items };
    }

    /// An instruction with one index.
    fn with(e: *Emitter, opcode: u8, index: u32) !void {
        try e.w.byte(opcode);
        try e.w.uleb(index);
    }

    fn i32Const(e: *Emitter, value: u32) !void {
        try e.w.byte(op.i32_const);
        try e.w.sleb(value);
    }

    fn getAll(e: *Emitter, locals: []const u32) !void {
        for (locals) |local| try e.with(op.local_get, local);
    }

    /// From the operand stack, on which the last is the topmost.
    fn setAll(e: *Emitter, locals: []const u32) !void {
        var i = locals.len;
        while (i > 0) {
            i -= 1;
            try e.with(op.local_set, locals[i]);
        }
    }

    fn zeroes(e: *Emitter, types: []const u8) !void {
        for (types) |vt| try wasm_ops.writeZero(&e.w, vt);
    }

    fn ifHinted(e: *Emitter, block_type: BlockType, likely: bool) !void {
        try e.hints.append(e.f.arena, .{ .offset = @intCast(e.w.out.items.len), .likely = likely });
        try e.w.byte(op.@"if");
        try wasm_ops.writeBlockType(&e.w, block_type);
    }

    const no_result: BlockType = .{ .kind = .void_bt };

    /// Traps if the frame has a reference at the call, for it cannot be saved.
    fn refuseReferences(e: *Emitter, idx: usize) !void {
        const f = e.f;
        const operands = f.operands[idx];
        const below = f.operandsBelow(idx);
        for (operands.types[0..below], (try f.operandLocals(operands))[0..below]) |vt, local| {
            if (Storable.of(vt) == null) try e.refuseReference(local);
        }
        for (f.references) |local| if (f.live[f.number[idx] - 1].has(local)) try e.refuseReference(local);
    }

    fn refuseReference(e: *Emitter, local: u32) !void {
        try e.with(op.local_get, local);
        try e.w.bytes(&.{ op.ref_is_null, op.i32_eqz, op.@"if", op.void_block, op.@"unreachable", op.end });
    }
};

/// The normal version. Its type is that of the function.
///
/// `resumes` is for a function that not only resume versions call while the call stack is wound up again: it goes on
/// with its resume version then.
pub fn writeNormal(f: *const Frame, resumes: ?u32) !Body {
    const p = f.program;
    var e: Emitter = try .init(f, .{});
    if (resumes) |version| {
        try e.with(op.global_get, p.helpers.state);
        try e.i32Const(@backingInt(State.rewinding));
        try e.w.byte(op.i32_eq);
        try e.ifHinted(Emitter.no_result, false);
        try e.with(op.call, version);
        try e.w.bytes(&.{ op.@"return", op.end });
    }

    for (f.ops, 0..) |item, idx| {
        const operands = f.operands[idx];
        if (operands.is_dead or f.number[idx] == 0) {
            if (!operands.is_dead) if (f.blockWithCalls(idx)) |_| {
                // No instruction in the block can get at the operands outside of it.
                const taken = item.bt.params(p.types).len + @intFromBool(item.opcode == op.@"if");
                try keepOperands(&e, operands, operands.types.len - taken);
            };
            switch (item.opcode) {
                op.call, op.return_call, op.ref_func => try e.with(item.opcode, p.index[item.imm_u32]),
                else => try e.w.bytes(f.source.code[item.start..item.end]),
            }
            continue;
        }

        const below = f.operandsBelow(idx);
        if (below > operands.outside) {
            try keepOperands(&e, operands, below);
        } else if (isIndirect(item)) {
            const locals = try f.operandLocals(operands);
            try e.with(op.local_tee, locals[locals.len - 1]);
        }
        if (isIndirect(item)) {
            try e.with(op.call_indirect, item.imm_u32);
            try e.w.uleb(item.imm_u32_2);
        } else try e.with(op.call, p.index[item.imm_u32]);

        // A call that returns has either run or been unwound.
        try e.with(op.global_get, p.helpers.state);
        try e.ifHinted(Emitter.no_result, false);
        try e.refuseReferences(idx);
        try saveFrame(&e, idx);
        try e.zeroes(f.source.type.results);
        try e.w.bytes(&.{ op.@"return", op.end });
        if (isTail(item)) try e.w.byte(op.@"return");
    }
    return e.body();
}

/// Have the operands of the innermost block that are below `count` in their locals, and all on the stack still.
fn keepOperands(e: *Emitter, operands: Operands, count: usize) !void {
    if (count <= operands.outside) return;
    const locals = (try e.f.operandLocals(operands))[operands.outside..];
    try e.setAll(locals);
    try e.getAll(locals);
}

/// Save what the call at `idx` needs when it is done, with its number at last.
fn saveFrame(e: *Emitter, idx: usize) !void {
    const f = e.f;
    const own = f.source.locals.len;
    const is_needed = try f.arena.alloc(bool, f.operand_locals.total());
    @memset(is_needed, false);
    const locals = try f.operandLocals(f.operands[idx]);
    for (locals[0..f.operandsBelow(idx)]) |local| is_needed[local - own] = true;
    // The arguments are saved by the function that they are for. But which it is only this one knows.
    if (isIndirect(f.ops[idx])) is_needed[locals[locals.len - 1] - own] = true;

    const live = f.live[f.number[idx] - 1];
    var skipped: u32 = 0;
    for (f.saved) |saved| {
        if (if (saved.local < own) live.has(saved.local) else is_needed[saved.local - own]) {
            try skip(e, &skipped);
            try e.with(op.local_get, saved.local);
            try e.with(op.call, f.program.helpers.push.get(saved.type));
        } else skipped += saved.type.size();
    }
    try skip(e, &skipped);
    try e.i32Const(f.number[idx]);
    try e.with(op.call, f.program.helpers.push.get(.i32));
}

fn skip(e: *Emitter, bytes: *u32) !void {
    if (bytes.* == 0) return;
    try e.w.byte(op.i64_const);
    try e.w.sleb(bytes.*);
    try e.with(op.call, e.f.program.helpers.skip);
    bytes.* = 0;
}

/// The resume version. It has no parameters, and the results of the function.
///
/// Its local `at` is the number of the call where the frame was left, until it is there, and then 0. All between the
/// calls is in *stretches*, each in an `if` that is only entered when `at` is 0. What is on the operand stack where
/// a stretch ends is in the operands' locals, so nothing else has to be there when the next begins.
pub fn writeResume(f: *const Frame) !Body {
    var r: Resume = .{
        .e = try .init(f, .{ .params = f.source.type.params, .i32s = 1 }),
        .f = f,
        .at = @as(u32, @intCast(f.source.locals.len)) + f.operand_locals.total(),
    };
    try r.write();
    return r.e.body();
}

const Resume = struct {
    e: Emitter,
    f: *const Frame,
    /// The local.
    at: u32,
    /// How many blocks the output is in, and at which of these depths each block of the function is.
    depth: u32 = 0,
    depths: std.ArrayList(u32) = .empty,
    /// The blocks of the function with calls that the output is in, of which the first is the function's body.
    open: std.ArrayList(Open) = .empty,

    const Open = struct {
        block: ?*const Block = null,
        /// The operands of the blocks outside.
        outside: []const u8 = &.{},
        results: []const u8,
        is_guarded: bool = false,
        in_stretch: bool = false,
    };

    /// The depth of the block that ends where the frame is saved.
    const unwound = 0;

    fn write(r: *Resume) !void {
        const f = r.f;
        const e = &r.e;
        const p = f.program;
        const results = f.source.type.results;

        try e.with(op.call, p.helpers.pop.get(.i32));
        try e.with(op.local_set, r.at);
        var i = f.saved.len;
        while (i > 0) {
            i -= 1;
            try e.with(op.call, p.helpers.pop.get(f.saved[i].type));
            try e.with(op.local_set, f.saved[i].local);
        }

        // block  ;; unwound
        //   block (the function's results)
        //     the function
        //   end
        //   return
        // end
        // save the frame, return anything
        try r.enter(op.block, Emitter.no_result);
        if (results.len > 1) return error.MultiValueFunctionResultNotSupported;
        try r.depths.append(f.arena, r.depth);
        try r.enter(op.block, if (results.len == 0) Emitter.no_result else .{ .kind = .val_bt, .val = results[0] });
        try r.open.append(f.arena, .{ .results = results });
        try r.instructions();
        const last = f.operands[f.ops.len - 1];
        try r.endStretch(last);
        try r.pushResults(last);
        try r.leave();
        try e.w.byte(op.@"return");
        try r.leave();
        for (f.saved) |saved| {
            try e.with(op.local_get, saved.local);
            try e.with(op.call, p.helpers.push.get(saved.type));
        }
        try e.with(op.local_get, r.at);
        try e.with(op.call, p.helpers.push.get(.i32));
        try e.zeroes(results);
        try e.w.byte(op.end);
    }

    /// All but the end of the function.
    fn instructions(r: *Resume) !void {
        const f = r.f;
        // How many blocks without calls the instruction is in, which are part of a stretch; and how many of dead code.
        var plain: usize = 0;
        var dead: usize = 0;
        for (f.ops[0 .. f.ops.len - 1], 0..) |item, idx| {
            const operands = f.operands[idx];
            const begins = f.block_at[idx] != null;
            if (dead > 0) {
                if (begins) dead += 1;
                if (item.opcode == op.end) dead -= 1;
            } else if (plain > 0) {
                if (begins) {
                    try r.copyBlockStart(item);
                    plain += 1;
                } else if (item.opcode == op.end) {
                    try r.leaveBlock();
                    plain -= 1;
                } else try r.copy(item);
            } else if (begins) {
                if (operands.is_dead) {
                    dead = 1;
                } else if (f.blockWithCalls(idx)) |block| {
                    try r.beginBlock(idx, block);
                } else {
                    try r.beginStretch(operands);
                    try r.copyBlockStart(item);
                    plain = 1;
                }
            } else if (item.opcode == op.@"else") {
                try r.otherwise(idx);
            } else if (item.opcode == op.end) {
                try r.endBlock(operands);
            } else if (f.number[idx] != 0) {
                try r.endStretch(operands);
                if (!operands.is_dead) try r.callAgain(idx);
            } else if (!operands.is_dead) {
                try r.beginStretch(operands);
                try r.copy(item);
            }
        }
    }

    fn enter(r: *Resume, opcode: u8, block_type: BlockType) !void {
        try r.e.w.byte(opcode);
        try wasm_ops.writeBlockType(&r.e.w, block_type);
        r.depth += 1;
    }

    fn enterIf(r: *Resume, block_type: BlockType, likely: bool) !void {
        try r.e.ifHinted(block_type, likely);
        r.depth += 1;
    }

    fn leave(r: *Resume) !void {
        try r.e.w.byte(op.end);
        r.depth -= 1;
    }

    fn leaveBlock(r: *Resume) !void {
        try r.leave();
        _ = r.depths.pop();
    }

    fn innermost(r: *Resume) *Open {
        return &r.open.items[r.open.items.len - 1];
    }

    /// Push whether the call where the frame was left is one of `calls`.
    fn pushIsAmong(r: *Resume, calls: Calls) !void {
        const e = &r.e;
        if (!calls.any()) return e.i32Const(0);
        try e.with(op.local_get, r.at);
        try e.i32Const(calls.first);
        if (calls.first == calls.last) return e.w.byte(op.i32_eq);
        try e.w.byte(op.i32_ge_u);
        try e.with(op.local_get, r.at);
        try e.i32Const(calls.last);
        try e.w.bytes(&.{ op.i32_le_u, op.i32_and });
    }

    fn pushIsRunning(r: *Resume) !void {
        try r.e.with(op.local_get, r.at);
        try r.e.w.byte(op.i32_eqz);
    }

    /// What a branch to a block of the function has as its label.
    fn label(r: *const Resume, relative: u32) !u32 {
        if (relative >= r.depths.items.len) return error.InvalidBranchTarget;
        return r.depth - 1 - r.depths.items[r.depths.items.len - 1 - relative];
    }

    fn copy(r: *Resume, item: ParsedOp) !void {
        const e = &r.e;
        switch (item.opcode) {
            op.call, op.return_call, op.ref_func => try e.with(item.opcode, r.f.program.index[item.imm_u32]),
            op.br, op.br_if => try e.with(item.opcode, try r.label(item.imm_u32)),
            op.br_table => {
                try e.w.byte(op.br_table);
                try e.w.uleb(item.labels.len - 1);
                var labels = item.labels.iterate();
                while (labels.next()) |l| try e.w.uleb(try r.label(l));
            },
            else => try e.w.bytes(r.f.source.code[item.start..item.end]),
        }
    }

    fn copyBlockStart(r: *Resume, item: ParsedOp) !void {
        const e = &r.e;
        const depth = r.depth;
        if (item.opcode == op.try_table) {
            try e.w.byte(op.try_table);
            try wasm_ops.writeBlockType(&e.w, item.bt);
            try e.w.uleb(item.catches.len);
            var clauses = item.catches.iterate();
            while (clauses.next()) |clause| {
                try (wasm_ops.CatchClause{ .kind = clause.kind, .tag = clause.tag, .label = try r.label(clause.label) }).write(&e.w);
            }
            r.depth += 1;
        } else try r.enter(item.opcode, item.bt);
        try r.depths.append(r.f.arena, depth);
    }

    fn beginStretch(r: *Resume, operands: Operands) !void {
        const open = r.innermost();
        if (open.in_stretch) return;
        open.in_stretch = true;
        try r.pushIsRunning();
        try r.enterIf(Emitter.no_result, true);
        if (!operands.is_dead) try r.e.getAll((try r.f.operandLocals(operands))[open.outside.len..]);
    }

    fn endStretch(r: *Resume, operands: Operands) !void {
        const open = r.innermost();
        if (!open.in_stretch) return;
        open.in_stretch = false;
        if (!operands.is_dead) try r.e.setAll((try r.f.operandLocals(operands))[open.outside.len..]);
        try r.leave();
    }

    /// Push the results of the innermost block, where it ends.
    fn pushResults(r: *Resume, operands: Operands) !void {
        const open = r.innermost();
        if (open.results.len == 0) return;
        if (operands.is_dead) return r.e.zeroes(open.results);
        try r.e.getAll((try r.f.operandLocals(operands))[open.outside.len..]);
    }

    fn beginBlock(r: *Resume, idx: usize, block: *const Block) !void {
        const f = r.f;
        const e = &r.e;
        const item = f.ops[idx];
        const operands = f.operands[idx];
        const types = f.program.types;
        const params = item.bt.params(types);
        var single: [1]u8 = undefined;
        const results = try f.arena.dupe(u8, item.bt.results(types, &single));
        const is_if = item.opcode == op.@"if";
        const outside = operands.types.len - @intFromBool(is_if) - params.len;
        const locals = try f.operandLocals(operands);
        try r.endStretch(operands);

        // A block with neither parameters nor results can always be entered: all in it is passed over. So there is
        // nothing around the many blocks of a large br_table.
        const is_guarded = params.len > 0 or results.len > 0 or (is_if and block.otherwise != null);
        if (is_guarded) {
            try r.pushIsRunning();
            try r.pushIsAmong(block.calls);
            try e.w.byte(op.i32_or);
            try r.enterIf(Emitter.no_result, true);
        }
        try e.getAll(locals[outside..][0..params.len]);
        if (is_if) {
            // The way to the call, or what the function says.
            try r.pushIsAmong(block.calls_in_then);
            try e.with(op.local_get, locals[locals.len - 1]);
            try e.with(op.local_get, r.at);
            try e.w.byte(op.select);
        }
        try r.copyBlockStart(item);
        try r.open.append(f.arena, .{
            .block = block,
            .outside = operands.types[0..outside],
            .results = results,
            .is_guarded = is_guarded,
        });
        try r.takeParams(idx);
    }

    /// Have the parameters of the innermost block, which `idx` begins (or its `else`), in the operands' locals.
    fn takeParams(r: *Resume, idx: usize) !void {
        const inside = r.f.operands[idx + 1];
        if (!inside.is_dead) try r.e.setAll((try r.f.operandLocals(inside))[r.innermost().outside.len..]);
    }

    fn otherwise(r: *Resume, idx: usize) !void {
        const operands = r.f.operands[idx];
        try r.endStretch(operands);
        try r.pushResults(operands);
        try r.e.w.byte(op.@"else");
        try r.takeParams(idx);
    }

    fn endBlock(r: *Resume, operands: Operands) !void {
        const f = r.f;
        try r.endStretch(operands);
        try r.pushResults(operands);
        try r.leaveBlock();
        const open = r.open.pop().?;
        if (open.results.len > 0) {
            const after = try std.mem.concat(f.arena, u8, &.{ open.outside, open.results });
            try r.e.setAll((try f.operand_locals.of(f.arena, after))[open.outside.len..]);
        }
        if (open.is_guarded) try r.leave();
    }

    /// One of the calls: past it if the frame was left at another, or else make it, be it for the first time or again.
    fn callAgain(r: *Resume, idx: usize) !void {
        const f = r.f;
        const e = &r.e;
        const p = f.program;
        const item = f.ops[idx];
        const number = f.number[idx];
        const callee = p.calleeType(item);
        const operands = f.operands[idx];
        const below = f.operandsBelow(idx);
        const locals = try f.operandLocals(operands);

        try r.pushIsRunning();
        try r.pushIsAmong(.{ .first = number, .last = number });
        try e.w.byte(op.i32_or);
        try r.enterIf(Emitter.no_result, true);

        const resumes = if (isIndirect(item)) null else p.resume_index[item.imm_u32];
        if (resumes) |version| {
            if (callee.results.len > 1) return error.MultiValueFunctionResultNotSupported;
            try e.with(op.local_get, r.at);
            try r.enterIf(if (callee.results.len == 0) Emitter.no_result else .{ .kind = .val_bt, .val = callee.results[0] }, false);
            try r.arrive();
            try e.with(op.call, version);
            try e.w.byte(op.@"else");
        } else try r.arrive();
        // Once the frame was left the arguments are not known, nor are they needed: the function that is called goes
        // on with its own frame.
        try e.getAll(locals[below..]);
        if (isIndirect(item)) {
            try e.with(op.call_indirect, item.imm_u32);
            try e.w.uleb(item.imm_u32_2);
        } else try e.with(op.call, p.index[item.imm_u32]);
        if (resumes != null) try r.leave();

        // Before the results are in locals, which may be those of the arguments.
        try e.with(op.global_get, p.helpers.state);
        try r.enterIf(Emitter.no_result, false);
        try e.refuseReferences(idx);
        try e.i32Const(number);
        try e.with(op.local_set, r.at);
        try e.with(op.br, r.depth - 1 - unwound);
        try r.leave();
        if (isTail(item)) {
            try e.w.byte(op.@"return");
        } else try e.setAll((try f.operandLocals(f.operands[idx + 1]))[below..]);
        try r.leave();
    }

    /// The frame is where it was left. Before the call, for an exception of it may be caught in the function.
    fn arrive(r: *Resume) !void {
        try r.e.i32Const(0);
        try r.e.with(op.local_set, r.at);
    }
};
