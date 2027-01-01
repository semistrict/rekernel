// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//! What the guest's own code (`guest/`) has to know of its image, as C source: `guest/image.h`, `guest/program.h`.

const std = @import("std");
const native = @import("native.zig");
const spec = @import("spec.zig");
const MainArity = @import("wasm_obj.zig").MainArity;

/// The program that is linked to the kernel, by the names that its functions have there.
pub const Program = struct {
    path: []const u8,
    name: []const u8,
    main: []const u8,
    arity: MainArity,
    /// Runs its constructors.
    constructors: []const u8,
};

pub const Options = struct {
    /// Has `image.h` and `program.h`.
    headers: []const u8,
    name: []const u8,
    /// Of the kernel, in bytes.
    page_size: u32,
    command: []const []const u8,
    environment: []const spec.EnvPair,
    /// Of an image that runs programs from files this is its init, if that is its own.
    program: ?Program,
    runs_files: bool,
};

/// `a` is an arena.
pub fn generate(a: std.mem.Allocator, options: Options) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "image.h", "program.h" }) |header|
        try out.print(a, "#include {s}\n", .{try native.cString(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ options.headers, header }))});
    try out.appendSlice(a, "\nstatic const char *const environment[] = {\n");
    for (options.environment) |variable|
        try out.print(a, "    {s},\n", .{try native.cString(a, try std.fmt.allocPrint(a, "{s}={s}", .{ variable.key, variable.value }))});
    try out.appendSlice(a, "    NULL,\n};\n\n");
    if (options.command.len > 0) {
        try out.appendSlice(a, "static char *command[] = {\n");
        for (options.command) |argument| try out.print(a, "    (char *){s},\n", .{try native.cString(a, argument)});
        try out.appendSlice(a, "    NULL,\n};\n\n");
    }
    try out.print(a, "const struct rk_image rk_image = {{ {s}, {d}, environment, {s} }};\n", .{
        try native.cString(a, options.name),
        options.page_size,
        if (options.command.len > 0) "command" else "NULL",
    });
    // Without this, the kernel sets half of the memory aside for programs that are linked to it (setup_arch()).
    if (options.runs_files) try out.appendSlice(a, "\nconst char kw_uk_only_init[1] = { 1 };\n");
    if (options.program) |program| {
        const parameters, const arguments = switch (program.arity) {
            .zero => .{ "void", "" },
            .two => .{ "int, char **", "argc, argv" },
            .three => .{ "int, char **, char **", "argc, argv, envp" },
        };
        try out.print(a,
            \\
            \\extern void {[constructors]s}(void);
            \\extern int {[main]s}({[parameters]s});
            \\
            \\static int run(int argc, char **argv, char **envp)
            \\{{
            \\    (void)argc, (void)argv, (void)envp;
            \\    {[constructors]s}();
            \\    return {[main]s}({[arguments]s});
            \\}}
            \\
            \\const struct rk_program rk_program = {{ {[path]s}, {[name]s}, run }};
            \\
        , .{
            .constructors = program.constructors,
            .main = program.main,
            .parameters = parameters,
            .arguments = arguments,
            .path = try native.cString(a, program.path),
            .name = try native.cString(a, program.name),
        });
    }
    return out.items;
}

test "source of an image" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fused = try generate(a, .{
        .headers = "/rekernel/guest",
        .name = "box",
        .page_size = 4096,
        .command = &.{ "/bin/app", "say \"hi\"" },
        .environment = &.{.{ .key = "HOME", .value = "/root" }},
        .program = .{ .path = "/bin/app", .name = "app", .main = "app_main", .arity = .two, .constructors = "app_constructors" },
        .runs_files = false,
    });
    for ([_][]const u8{
        "#include \"/rekernel/guest/image.h\"\n",
        "    \"HOME=/root\",\n",
        "    (char *)\"say \\\"hi\\\"\",\n",
        "rk_image = { \"box\", 4096, environment, command };",
        "extern int app_main(int, char **);",
        "return app_main(argc, argv);",
        "rk_program = { \"/bin/app\", \"app\", run };",
    }) |part| try std.testing.expect(std.mem.indexOf(u8, fused, part) != null);
    try std.testing.expect(std.mem.indexOf(u8, fused, "kw_uk_only_init") == null);

    const separate = try generate(a, .{ .headers = "/rekernel/guest", .name = "box", .page_size = 16384, .command = &.{}, .environment = &.{}, .program = null, .runs_files = true });
    try std.testing.expect(std.mem.indexOf(u8, separate, "16384, environment, NULL };") != null);
    try std.testing.expect(std.mem.indexOf(u8, separate, "rk_program =") == null);
    try std.testing.expect(std.mem.indexOf(u8, separate, "kw_uk_only_init[1] = { 1 };") != null);
}
