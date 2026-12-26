// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! The C code between a kernel and the programs of its image that run in windows (`wasm_window.zig`): the table of
//! the programs, for `runtime/programs.zig`, and what they import. A program's imports are the exports of the kernel
//! by the same name, which it calls through `uk_enter_kernel` (`runtime/uk_programs.h`).
//!
//! What there is to write follows from the headers that `wasm2c` writes for each of them.

const std = @import("std");
const wasm_codec = @import("wasm_codec.zig");
const wasm_window = @import("wasm_window.zig");

pub const Program = struct {
    /// By which the guest's file for it knows it.
    name: []const u8,
    /// `wasm2c`'s `--module-name`, a C identifier, and the text of the header that it writes, `MODULE.h`.
    module: []const u8,
    header: []const u8,
    data: wasm_codec.DylinkInfo,
};

const kernel_module = "uk";
const from_kernel = "w2c_" ++ wasm_window.import_module ++ "_";
const import_struct = "struct w2c_" ++ wasm_window.import_module;

/// The exports of a program that the host calls, and the fields of `struct uk_program` for them.
const entries = [_]struct { field: []const u8, name: []const u8 }{
    .{ .field = "entry", .name = "0x5Frk_start" },
    .{ .field = "init_data", .name = "0x5F_rk_init_data" },
    .{ .field = "call_clone", .name = "0x5Frk_call_clone" },
    .{ .field = "call_sighandler", .name = "0x5Frk_call_sighandler" },
    .{ .field = "call_sigaction", .name = "0x5Frk_call_sigaction" },
};
const fork_state = "0x5F_rk_fork_state";

/// Imports that are not the kernel's export of the same name.
const special = [_]struct { name: []const u8, type: []const u8, value: []const u8 }{
    .{ .name = "memory", .type = "wasm_rt_shared_memory_t*", .value = "k->memory" },
    .{ .name = "0x5F_memory_base", .type = "u64*", .value = "&memory_base" },
    .{ .name = "0x5F_table_base", .type = "u64*", .value = "&table_base" },
    .{ .name = "0x5F_stack_pointer", .type = "u64*", .value = "&k->stack_pointer" },
    .{ .name = "kw_uk_tls", .type = "u64*", .value = "&k->thread_pointer" },
};
/// Addresses of weak symbols that nothing defines.
const got_prefix = "GOT0x2E";

/// A function that `wasm2c` declares in a header, or the accessor of a global.
const Declaration = struct {
    /// Without the prefix that says whose it is.
    name: []const u8,
    result: []const u8,
    /// All but the first, the instance.
    params: []const []const u8,

    fn eql(a: Declaration, b: Declaration) bool {
        if (!std.mem.eql(u8, a.result, b.result) or a.params.len != b.params.len) return false;
        for (a.params, b.params) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }
};

const Declarations = std.StringArrayHashMapUnmanaged(Declaration);

/// The programs and the kernel do not fit together: `problem` says how.
pub const Error = error{Misfit} || std.mem.Allocator.Error || std.Io.Writer.Error;

const Glue = struct {
    arena: std.mem.Allocator,
    problem: *[]const u8,

    fn misfit(g: Glue, comptime fmt: []const u8, args: anytype) Error {
        g.problem.* = try std.fmt.allocPrint(g.arena, fmt, args);
        return error.Misfit;
    }

    /// Add what `header` declares with `prefix`, one to a line: `u64 w2c_kernel_kw_sys_read(struct w2c_kernel*, u64);`
    fn collect(g: Glue, header: []const u8, prefix: []const u8, to: *Declarations) Error!void {
        var lines = std.mem.splitScalar(u8, header, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trimEnd(u8, raw, "\r");
            if (std.mem.startsWith(u8, line, "extern ")) line = line["extern ".len..];
            if (!std.mem.endsWith(u8, line, ");")) continue;
            const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            if (!std.mem.startsWith(u8, line[space + 1 ..], prefix)) continue;
            const rest = line[space + 1 + prefix.len .. line.len - ");".len];
            const paren = std.mem.indexOfScalar(u8, rest, '(') orelse continue;
            var params: std.ArrayList([]const u8) = .empty;
            var types = std.mem.splitSequence(u8, rest[paren + 1 ..], ", ");
            _ = types.next(); // the instance
            while (types.next()) |t| try params.append(g.arena, t);
            const declaration: Declaration = .{ .name = rest[0..paren], .result = line[0..space], .params = params.items };
            const known = try to.getOrPut(g.arena, declaration.name);
            if (known.found_existing and !known.value_ptr.eql(declaration)) {
                return g.misfit("programs disagree on the type of what they import as {s}", .{declaration.name});
            }
            known.value_ptr.* = declaration;
        }
    }

    fn writeProgram(g: Glue, w: *std.Io.Writer, p: Program) Error!void {
        var exports: Declarations = .empty;
        try g.collect(p.header, try std.fmt.allocPrint(g.arena, "w2c_{s}_", .{p.module}), &exports);
        try w.writeAll("  {.name = ");
        try writeString(w, p.name);
        try w.print(", .instance_size = sizeof(w2c_{s}), .mem_size = {d}, .mem_align = {d},\n", .{ p.module, p.data.mem_size, p.data.mem_align });
        // They take a pointer to the program's own type, where the table has any.
        try w.print("   .instantiate = (void *)wasm2c_{0s}_instantiate, .deinit = (void *)wasm2c_{0s}_free", .{p.module});
        for (entries) |entry| {
            if (!exports.contains(entry.name)) {
                return g.misfit("{s} is no program: it does not export {s}", .{ p.name, entry.name });
            }
            try w.print(",\n   .{s} = (void *)w2c_{s}_{s}", .{ entry.field, p.module, entry.name });
        }
        if (exports.contains(fork_state)) try w.print(",\n   .fork_state = (void *)w2c_{s}_{s}", .{ p.module, fork_state });
        try w.writeAll("},\n");
    }

    fn writeImport(g: Glue, w: *std.Io.Writer, import: Declaration, exported: ?Declaration) Error!void {
        try w.print("{s} {s}{s}({s} *k", .{ import.result, from_kernel, import.name, import_struct });
        for (import.params, 0..) |t, i| try w.print(", {s} a{d}", .{ t, i });
        try w.writeAll(") {");

        for (special) |s| if (std.mem.eql(u8, s.name, import.name)) {
            if (!std.mem.eql(u8, s.type, import.result)) return g.misfit("programs import {s} as {s}", .{ import.name, import.result });
            return w.print(" return {s}; }}\n", .{s.value});
        };
        if (std.mem.startsWith(u8, import.name, got_prefix)) return w.writeAll(" return &k->none; }\n");
        if (std.mem.endsWith(u8, import.result, "*")) {
            return g.misfit("programs import the global {s}, which the kernel does not have", .{import.name});
        }

        const returns = !std.mem.eql(u8, import.result, "void");
        const callee = exported orelse {
            // A weak function that nothing defines: its address is null.
            return w.writeAll(" (void)k; wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE); }\n");
        };
        if (!callee.eql(import)) {
            return g.misfit("programs import {s} with another type than the kernel exports it with", .{import.name});
        }
        try w.writeAll("\n  uk_enter_kernel(k);\n  ");
        if (returns) try w.print("{s} r = ", .{import.result});
        try w.print("w2c_" ++ kernel_module ++ "_{s}(k->cpu->kernel", .{import.name});
        for (0..import.params.len) |i| try w.print(", a{d}", .{i});
        try w.writeAll(");\n  uk_leave_kernel(k);\n");
        if (returns) try w.writeAll("  return r;\n");
        try w.writeAll("}\n");
    }
};

/// `kernel_header` is that of the kernel, `uk.h`.
pub fn generate(arena: std.mem.Allocator, kernel_header: []const u8, programs: []const Program, problem: *[]const u8) Error![]u8 {
    const g: Glue = .{ .arena = arena, .problem = problem };
    var kernel: Declarations = .empty;
    try g.collect(kernel_header, "w2c_" ++ kernel_module ++ "_", &kernel);
    var imports: Declarations = .empty;
    for (programs) |p| try g.collect(p.header, from_kernel, &imports);

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("/* By rekernel's src/program_glue.zig. */\n#include \"uk_programs.h\"\n");
    for (programs) |p| try w.print("#include \"{s}.h\"\n", .{p.module});
    try w.print("\nstatic u64 memory_base = {d}, table_base = {d};\n", .{ wasm_window.memory_base, wasm_window.table_base });
    try w.writeAll("\nconst struct uk_program uk_programs[] = {\n");
    for (programs) |p| try g.writeProgram(w, p);
    try w.print("}};\nconst size_t uk_program_count = {d};\n\n", .{programs.len});
    for (imports.values()) |import| try g.writeImport(w, import, kernel.get(import.name));
    return out.toOwnedSlice();
}

fn writeString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"', '\\' => try w.print("\\{c}", .{ch}),
        // Octal ends after three digits, whatever follows. (And no trigraphs.)
        0...0x1f, 0x7f...0xff, '?' => try w.print("\\{o:0>3}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

// ---------------------------------------------------------------------------

const testing = std.testing;

const test_kernel =
    \\struct w2c_unkernel;
    \\/* export: 'kw_sys_read' */
    \\u64 w2c_uk_kw_sys_read(w2c_uk*, u64, u64, u64);
    \\void w2c_uk_kw_uk_tls_set(w2c_uk*, u64);
    \\u64* w2c_uk_kw_uk_tls(w2c_uk* instance);
    \\
;
const test_exports =
    \\void wasm2c_prog_a_instantiate(w2c_prog_a*, struct w2c_kernel*);
    \\u64 w2c_prog_a_0x5Frk_start(w2c_prog_a*, u64);
    \\void w2c_prog_a_0x5F_rk_init_data(w2c_prog_a*);
    \\u32 w2c_prog_a_0x5Frk_call_clone(w2c_prog_a*, u64, u64);
    \\void w2c_prog_a_0x5Frk_call_sighandler(w2c_prog_a*, u64, u32);
    \\void w2c_prog_a_0x5Frk_call_sigaction(w2c_prog_a*, u64, u32, u64, u64);
    \\
;

fn testGenerate(arena: std.mem.Allocator, header: []const u8, problem: *[]const u8) ![]u8 {
    return generate(arena, test_kernel, &.{.{ .name = "/bin/a\"?", .module = "prog_a", .header = header, .data = .{ .mem_size = 4096, .mem_align = 16 } }}, problem);
}

test "a program calls the kernel's exports" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var problem: []const u8 = "";
    errdefer std.debug.print("{s}\n", .{problem});
    const code = try testGenerate(arena_state.allocator(), test_exports ++
        \\extern wasm_rt_shared_memory_t* w2c_kernel_memory(struct w2c_kernel*);
        \\extern u64* w2c_kernel_0x5F_table_base(struct w2c_kernel*);
        \\extern u64* w2c_kernel_kw_uk_tls(struct w2c_kernel*);
        \\extern u64* w2c_kernel_GOT0x2Emem0x2Eweak(struct w2c_kernel*);
        \\u64 w2c_kernel_kw_sys_read(struct w2c_kernel*, u64, u64, u64);
        \\void wasm_tailcall_w2c_kernel_kw_sys_read(void **instance_ptr, void *tail_call_stack, wasm_rt_tailcallee_t *next);
        \\void w2c_kernel_kw_uk_tls_set(struct w2c_kernel*, u64);
        \\u32 w2c_kernel_weak(struct w2c_kernel*);
    , &problem);
    try testing.expectEqualStrings(
        \\/* By rekernel's src/program_glue.zig. */
        \\#include "uk_programs.h"
        \\#include "prog_a.h"
        \\
        \\static u64 memory_base = 1048576, table_base = 16;
        \\
        \\const struct uk_program uk_programs[] = {
        \\  {.name = "/bin/a\"\077", .instance_size = sizeof(w2c_prog_a), .mem_size = 4096, .mem_align = 16,
        \\   .instantiate = (void *)wasm2c_prog_a_instantiate, .deinit = (void *)wasm2c_prog_a_free,
        \\   .entry = (void *)w2c_prog_a_0x5Frk_start,
        \\   .init_data = (void *)w2c_prog_a_0x5F_rk_init_data,
        \\   .call_clone = (void *)w2c_prog_a_0x5Frk_call_clone,
        \\   .call_sighandler = (void *)w2c_prog_a_0x5Frk_call_sighandler,
        \\   .call_sigaction = (void *)w2c_prog_a_0x5Frk_call_sigaction},
        \\};
        \\const size_t uk_program_count = 1;
        \\
        \\wasm_rt_shared_memory_t* w2c_kernel_memory(struct w2c_kernel *k) { return k->memory; }
        \\u64* w2c_kernel_0x5F_table_base(struct w2c_kernel *k) { return &table_base; }
        \\u64* w2c_kernel_kw_uk_tls(struct w2c_kernel *k) { return &k->thread_pointer; }
        \\u64* w2c_kernel_GOT0x2Emem0x2Eweak(struct w2c_kernel *k) { return &k->none; }
        \\u64 w2c_kernel_kw_sys_read(struct w2c_kernel *k, u64 a0, u64 a1, u64 a2) {
        \\  uk_enter_kernel(k);
        \\  u64 r = w2c_uk_kw_sys_read(k->cpu->kernel, a0, a1, a2);
        \\  uk_leave_kernel(k);
        \\  return r;
        \\}
        \\void w2c_kernel_kw_uk_tls_set(struct w2c_kernel *k, u64 a0) {
        \\  uk_enter_kernel(k);
        \\  w2c_uk_kw_uk_tls_set(k->cpu->kernel, a0);
        \\  uk_leave_kernel(k);
        \\}
        \\u32 w2c_kernel_weak(struct w2c_kernel *k) { (void)k; wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE); }
        \\
    , code);
}

test "a program that can fork() says while it does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var problem: []const u8 = "";
    errdefer std.debug.print("{s}\n", .{problem});
    const code = try testGenerate(arena_state.allocator(), test_exports ++ "u32* w2c_prog_a_0x5F_rk_fork_state(w2c_prog_a* instance);\n", &problem);
    try testing.expect(std.mem.indexOf(u8, code, ".fork_state = (void *)w2c_prog_a_0x5F_rk_fork_state},") != null);
}

test "what does not fit the kernel is an error of the build" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { header: []const u8, problem: []const u8 }{
        .{
            .header = test_exports ++ "u32 w2c_kernel_kw_sys_read(struct w2c_kernel*, u64, u64, u64);\n",
            .problem = "programs import kw_sys_read with another type than the kernel exports it with",
        },
        .{
            .header = test_exports ++ "u64* w2c_kernel_jiffies(struct w2c_kernel*);\n",
            .problem = "programs import the global jiffies, which the kernel does not have",
        },
        .{
            .header = "u64 w2c_prog_a_0x5Frk_start(w2c_prog_a*, u64);\n",
            .problem = "/bin/a\"? is no program: it does not export 0x5F_rk_init_data",
        },
    }) |case| {
        var problem: []const u8 = "";
        try testing.expectError(error.Misfit, testGenerate(arena_state.allocator(), case.header, &problem));
        try testing.expectEqualStrings(case.problem, problem);
    }
}
