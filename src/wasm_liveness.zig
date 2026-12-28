// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! Which locals a function still needs after a call: those that some way on from there reads before it writes them.
//!
//! Control flow is structured, so one walk from the last instruction to the first knows what is live at the target
//! of every branch but those back to the beginning of a loop. The walk is repeated until these no longer grow.

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");
const wasm_ops = @import("wasm_ops.zig");
const op = wasm_codec.op;
const ParsedOp = wasm_ops.ParsedOp;

/// A set of locals, by their index.
pub const Set = struct {
    words: []u64,

    fn initEmpty(arena: std.mem.Allocator, locals: usize) !Set {
        const words = try arena.alloc(u64, std.math.divCeil(usize, locals, 64) catch unreachable);
        @memset(words, 0);
        return .{ .words = words };
    }

    pub fn has(s: Set, local: u32) bool {
        return s.words[local / 64] & bit(local) != 0;
    }

    fn bit(local: u32) u64 {
        return @as(u64, 1) << @intCast(local % 64);
    }

    fn add(s: Set, local: u32) void {
        s.words[local / 64] |= bit(local);
    }

    fn remove(s: Set, local: u32) void {
        s.words[local / 64] &= ~bit(local);
    }

    fn clear(s: Set) void {
        @memset(s.words, 0);
    }

    fn copy(s: Set, from: Set) void {
        @memcpy(s.words, from.words);
    }

    /// Returns whether `s` did not have all of `other`.
    fn unite(s: Set, other: Set) bool {
        var grew: u64 = 0;
        for (s.words, other.words) |*w, o| {
            grew |= o & ~w.*;
            w.* |= o;
        }
        return grew != 0;
    }
};

/// A block that the walk is in. Its sets are allocated once for each depth, and used again.
const Open = struct {
    /// What is live where a branch to the block goes.
    label: Set,
    /// What is live where the `else` begins, once the walk is before it.
    otherwise: Set,
    has_else: bool,
    /// What is live where an exception from here is caught.
    caught: Set,
};

const Walk = struct {
    arena: std.mem.Allocator,
    locals: usize,
    live: Set,
    open: std.ArrayList(Open) = .empty,
    depth: usize = 0,

    fn enter(w: *Walk) !*Open {
        if (w.depth == w.open.items.len) try w.open.append(w.arena, .{
            .label = try .initEmpty(w.arena, w.locals),
            .otherwise = try .initEmpty(w.arena, w.locals),
            .has_else = false,
            .caught = try .initEmpty(w.arena, w.locals),
        });
        const block = &w.open.items[w.depth];
        block.has_else = false;
        if (w.depth > 0) block.caught.copy(w.open.items[w.depth - 1].caught) else block.caught.clear();
        w.depth += 1;
        return block;
    }

    /// The set of the label that a branch in the innermost of `depth` blocks names.
    fn label(w: *const Walk, depth: usize, relative: u32) !Set {
        if (relative >= depth) return error.InvalidBranchTarget;
        return w.open.items[depth - 1 - relative].label;
    }

    fn top(w: *const Walk) *Open {
        return &w.open.items[w.depth - 1];
    }
};

/// What is live after each call that `calls` numbers from 1, by its number less 1. `calls` has a number for each of the
/// function's instructions `ops`, 0 for those that are no such call.
///
/// What is live where an exception of the call is caught counts too.
pub fn afterCalls(arena: std.mem.Allocator, ops: []const ParsedOp, locals: usize, calls: []const u32, count: u32) ![]const Set {
    const result = try arena.alloc(Set, count);
    for (result) |*s| s.* = try .initEmpty(arena, locals);

    // The instruction that opened the block that each `end` closes. The last closes the function.
    const opener = try arena.alloc(?u32, ops.len);
    // What is live where each loop begins, by its instruction.
    var loops: std.AutoHashMapUnmanaged(usize, Set) = .empty;
    var nesting: std.ArrayList(u32) = .empty;
    for (ops, 0..) |item, idx| switch (item.opcode) {
        op.block, op.loop, op.@"if", op.try_table => {
            if (nesting.items.len >= 4096) return error.TooDeep;
            try nesting.append(arena, @intCast(idx));
            if (item.opcode == op.loop) try loops.put(arena, idx, try .initEmpty(arena, locals));
        },
        op.@"try" => return error.LegacyWasmExceptions,
        op.end => opener[idx] = nesting.pop(),
        else => {},
    };

    var w: Walk = .{ .arena = arena, .locals = locals, .live = try .initEmpty(arena, locals) };
    const live = w.live;
    var grew = true;
    while (grew) {
        grew = false;
        live.clear();
        var idx = ops.len;
        while (idx > 0) {
            idx -= 1;
            const item = ops[idx];
            switch (item.opcode) {
                op.end => {
                    const outside = w.depth;
                    const block = try w.enter();
                    const start = opener[idx] orelse {
                        block.label.clear();
                        continue;
                    };
                    if (ops[start].opcode == op.loop) block.label.copy(loops.get(start).?) else block.label.copy(live);
                    // The labels of the catch clauses are those outside of the try_table.
                    var clauses = ops[start].catches.iterate();
                    while (clauses.next()) |clause| _ = block.caught.unite(try w.label(outside, clause.label));
                },
                op.@"else" => {
                    const block = w.top();
                    block.otherwise.copy(live);
                    block.has_else = true;
                    live.copy(block.label);
                },
                op.@"if" => {
                    const block = w.top();
                    _ = live.unite(if (block.has_else) block.otherwise else block.label);
                    w.depth -= 1;
                },
                op.block, op.try_table => w.depth -= 1,
                op.loop => {
                    if (loops.get(idx).?.unite(live)) grew = true;
                    w.depth -= 1;
                },
                op.br => live.copy(try w.label(w.depth, item.imm_u32)),
                op.br_if => _ = live.unite(try w.label(w.depth, item.imm_u32)),
                op.br_table => {
                    live.clear();
                    var labels = item.labels.iterate();
                    while (labels.next()) |l| _ = live.unite(try w.label(w.depth, l));
                },
                op.@"return", op.@"unreachable" => live.clear(),
                op.throw, op.throw_ref => live.copy(w.top().caught),
                op.call, op.call_indirect, op.return_call, op.return_call_indirect => {
                    if (item.opcode == op.return_call or item.opcode == op.return_call_indirect) live.clear();
                    _ = live.unite(w.top().caught);
                    if (calls[idx] != 0) result[calls[idx] - 1].copy(live);
                },
                op.local_get => {
                    if (item.imm_u32 >= locals) return error.MalformedWasmIndex;
                    live.add(item.imm_u32);
                },
                op.local_set, op.local_tee => {
                    if (item.imm_u32 >= locals) return error.MalformedWasmIndex;
                    live.remove(item.imm_u32);
                },
                else => {},
            }
        }
        w.depth = 0;
    }
    return result;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

/// The locals below 8 that are live after each `call`, a bit for each.
fn expectLive(expected: []const u8, code: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = try wasm_ops.parseOps(arena, code);
    const calls = try arena.alloc(u32, ops.len);
    var count: u32 = 0;
    for (ops, calls) |item, *number| {
        const is_call = item.opcode == op.call or item.opcode == op.return_call;
        if (is_call) count += 1;
        number.* = if (is_call) count else 0;
    }
    const sets = try afterCalls(arena, ops, 8, calls, count);
    const got = try arena.alloc(u8, count);
    for (sets, got) |s, *g| g.* = @intCast(s.words[0]);
    try testing.expectEqualSlices(u8, expected, got);
}

test "a local is live until it is written" {
    // The second call comes after the last read of 0, and before a write of 1.
    try expectLive(&.{ 0b101, 0b100 }, &.{
        op.call,      0,
        op.local_get, 0,
        op.drop,      op.call,
        0,            op.i32_const,
        0,            op.local_set,
        1,            op.local_get,
        1,            op.local_get,
        2,            op.drop,
        op.drop,      op.end,
    });
}

test "both arms of an if count, and what comes after one that has no else" {
    try expectLive(&.{0b111}, &.{
        op.call,      0, op.local_get, 0,      op.@"if", op.void_block, op.local_get, 1, op.drop, op.@"else",
        op.local_get, 2, op.drop,      op.end, op.end,
    });
    // An arm that writes 1 does not save it for the other way.
    try expectLive(&.{0b011}, &.{
        op.call,      0, op.local_get, 0,      op.@"if", op.void_block, op.i32_const, 7, op.local_set, 1, op.end,
        op.local_get, 1, op.drop,      op.end,
    });
}

test "what a loop reads at its beginning is live until its end" {
    // loop { read 0; loop { read 1; call; br_if 0 (2) }; write 1; br_if 0 (3) }
    try expectLive(&.{0b1111}, &.{
        op.loop, op.void_block, op.local_get, 0,        op.drop,
        op.loop, op.void_block, op.local_get, 1,        op.drop,
        op.call, 0,             op.local_get, 2,        op.br_if,
        0,       op.end,        op.i32_const, 0,        op.local_set,
        1,       op.local_get,  3,            op.br_if, 0,
        op.end,  op.end,
    });
    // Without a branch back, neither loop is one.
    try expectLive(&.{0b1000}, &.{
        op.loop,      op.void_block, op.local_get, 0,            op.drop,
        op.loop,      op.void_block, op.local_get, 1,            op.drop,
        op.call,      0,             op.end,       op.i32_const, 0,
        op.local_set, 1,             op.local_get, 3,            op.drop,
        op.end,       op.end,
    });
}

test "nothing is live where a branch does not go" {
    // block { block { call; br_table 1 0 (0) } read 1; return } read 2
    try expectLive(&.{0b111}, &.{
        op.block,     op.void_block, op.block, op.void_block, op.call,      0, op.local_get, 0,      op.br_table,  1, 1,       0,      op.end,
        op.local_get, 1,             op.drop,  op.@"return",  op.local_get, 3, op.drop,      op.end, op.local_get, 2, op.drop, op.end,
    });
    try expectLive(&.{0}, &.{ op.return_call, 0, op.local_get, 0, op.drop, op.end });
}

test "what the handler of an exception reads is live, and what it writes first is not" {
    // block { try_table (catch_all 0) { call } return } read 0
    try expectLive(&.{0b1}, &.{
        op.block,     op.void_block, op.try_table, op.void_block, 1, 2, 0, op.call, 0, op.end, op.@"return", op.end,
        op.local_get, 0,             op.drop,      op.end,
    });
    // Clang uses one local for the exceptions of a whole function: it is dead before each handler.
    try expectLive(&.{0}, &.{
        op.block,     op.exnref, op.try_table, op.void_block, 1,            3,      0, op.call, 0, op.end, op.@"return", op.end,
        op.local_set, 0,         op.local_get, 0,             op.throw_ref, op.end,
    });
}
