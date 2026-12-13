// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Parser for Rekernelfile / Dockerfile build recipes.

const std = @import("std");

pub const CopyStep = struct {
    sources: []const []const u8,
    dest: []const u8,
};

pub const EnvPair = struct {
    key: []const u8,
    value: []const u8,
};

pub const PortSpec = struct {
    host_port: u16,
    guest_port: u16,
};

pub fn parsePortSpec(raw: []const u8) !PortSpec {
    var s = trimAscii(raw);
    if (std.mem.indexOfScalar(u8, s, '/')) |slash| {
        const proto = s[slash + 1 ..];
        if (!std.ascii.eqlIgnoreCase(proto, "tcp")) return error.UnsupportedPortProtocol;
        s = s[0..slash];
    }
    if (std.mem.indexOfScalar(u8, s, ':')) |colon| {
        const hp = std.fmt.parseInt(u16, s[0..colon], 10) catch return error.InvalidPort;
        const gp = std.fmt.parseInt(u16, s[colon + 1 ..], 10) catch return error.InvalidPort;
        if (hp == 0 or gp == 0) return error.InvalidPort;
        return .{ .host_port = hp, .guest_port = gp };
    }
    const p = std.fmt.parseInt(u16, s, 10) catch return error.InvalidPort;
    if (p == 0) return error.InvalidPort;
    return .{ .host_port = p, .guest_port = p };
}

pub const BuildStep = union(enum) {
    env: []const EnvPair,
    workdir: []const u8,
    copy: CopyStep,
    run: []const u8,
};

pub const RekernelSpec = struct {
    from: []const u8 = "unkernel/fs-hardened",
    memory_mib: u32 = 128,
    env: std.ArrayList(EnvPair) = .empty,
    ports: std.ArrayList(PortSpec) = .empty,
    workdir: ?[]const u8 = null,
    copies: std.ArrayList(CopyStep) = .empty,
    runs: std.ArrayList([]const u8) = .empty,
    steps: std.ArrayList(BuildStep) = .empty,
    profile: ?[]const u8 = null,
    entrypoint: []const []const u8 = &.{},
    cmd: []const []const u8 = &.{},
    kernel: ?[]const u8 = null,
};

fn trimAscii(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn splitTokens(arena: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (quote != 0) {
            if (ch == '\\' and quote == '"' and i + 1 < s.len) {
                i += 1;
                try cur.append(arena, s[i]);
            } else if (ch == quote) {
                quote = 0;
            } else {
                try cur.append(arena, ch);
            }
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            if (cur.items.len > 0) {
                try out.append(arena, try cur.toOwnedSlice(arena));
            }
        } else {
            try cur.append(arena, ch);
        }
    }
    if (quote != 0) return error.UnterminatedQuote;
    if (cur.items.len > 0) {
        try out.append(arena, try cur.toOwnedSlice(arena));
    }
    return try out.toOwnedSlice(arena);
}

fn parseJsonOrShellArgs(arena: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    const trimmed = trimAscii(raw);
    if (trimmed.len > 0 and trimmed[0] == '[') {
        const parsed = try std.json.parseFromSlice([]const []const u8, arena, trimmed, .{});
        return parsed.value;
    }
    const shell_args = try arena.alloc([]const u8, 3);
    shell_args[0] = "/bin/sh";
    shell_args[1] = "-c";
    shell_args[2] = try arena.dupe(u8, trimmed);
    return shell_args;
}

fn normalizePosixPath(arena: std.mem.Allocator, base: []const u8, rel_or_abs: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (!std.mem.startsWith(u8, rel_or_abs, "/")) {
        var it = std.mem.tokenizeScalar(u8, base, '/');
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) {
                _ = parts.pop();
            } else {
                try parts.append(arena, seg);
            }
        }
    }
    var it = std.mem.tokenizeScalar(u8, rel_or_abs, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            _ = parts.pop();
        } else {
            try parts.append(arena, seg);
        }
    }
    if (parts.items.len == 0) return "/";
    var buf: std.ArrayList(u8) = .empty;
    for (parts.items) |seg| {
        try buf.append(arena, '/');
        try buf.appendSlice(arena, seg);
    }
    return try buf.toOwnedSlice(arena);
}

fn upsertEnv(arena: std.mem.Allocator, list: *std.ArrayList(EnvPair), key: []const u8, value: []const u8) !void {
    for (list.items) |*item| {
        if (std.mem.eql(u8, item.key, key)) {
            item.value = value;
            return;
        }
    }
    try list.append(arena, .{ .key = key, .value = value });
}

pub fn parseRekernelfile(arena: std.mem.Allocator, content: []const u8) !RekernelSpec {
    var spec: RekernelSpec = .{};

    // Split raw lines and join backslash continuations.
    var raw_lines: std.ArrayList([]const u8) = .empty;
    var line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |raw| {
        const stripped = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        try raw_lines.append(arena, stripped);
    }

    var logical: std.ArrayList([]const u8) = .empty;
    var idx: usize = 0;
    while (idx < raw_lines.items.len) : (idx += 1) {
        var line = trimAscii(raw_lines.items[idx]);
        if (line.len == 0 or line[0] == '#') continue;
        if (line[line.len - 1] == '\\' and idx + 1 < raw_lines.items.len) {
            var joined: std.ArrayList(u8) = .empty;
            while (true) {
                if (line.len > 0 and line[line.len - 1] == '\\' and idx + 1 < raw_lines.items.len) {
                    const prefix = std.mem.trimEnd(u8, line[0 .. line.len - 1], " \t");
                    try joined.appendSlice(arena, prefix);
                    try joined.append(arena, ' ');
                    idx += 1;
                    line = trimAscii(raw_lines.items[idx]);
                } else {
                    try joined.appendSlice(arena, line);
                    break;
                }
            }
            try logical.append(arena, try joined.toOwnedSlice(arena));
        } else {
            try logical.append(arena, try arena.dupe(u8, line));
        }
    }

    var cur_workdir: []const u8 = "/";
    for (logical.items) |line| {
        const sp = std.mem.indexOfAny(u8, line, " \t") orelse return error.InvalidInstruction;
        const op_raw = line[0..sp];
        const rest = trimAscii(line[sp..]);
        if (rest.len == 0) return error.InvalidInstruction;

        var op_buf: [32]u8 = undefined;
        if (op_raw.len > op_buf.len) return error.UnsupportedInstruction;
        for (op_raw, 0..) |c, j| op_buf[j] = std.ascii.toUpper(c);
        const op = op_buf[0..op_raw.len];

        if (std.mem.eql(u8, op, "FROM")) {
            spec.from = rest;
        } else if (std.mem.eql(u8, op, "KERNEL")) {
            spec.kernel = rest;
        } else if (std.mem.eql(u8, op, "MEMORY")) {
            var num_s = rest;
            if (num_s.len >= 3 and std.ascii.eqlIgnoreCase(num_s[num_s.len - 3 ..], "MiB")) {
                num_s = trimAscii(num_s[0 .. num_s.len - 3]);
            }
            const n = std.fmt.parseInt(u32, num_s, 10) catch return error.InvalidMemory;
            if (n < 16) return error.InvalidMemory;
            spec.memory_mib = n;
        } else if (std.mem.eql(u8, op, "WORKDIR")) {
            const toks = try splitTokens(arena, rest);
            if (toks.len != 1 or toks[0].len == 0) return error.InvalidWorkdir;
            cur_workdir = try normalizePosixPath(arena, cur_workdir, toks[0]);
            spec.workdir = cur_workdir;
            try spec.steps.append(arena, .{ .workdir = cur_workdir });
        } else if (std.mem.eql(u8, op, "ENV")) {
            var step_pairs: std.ArrayList(EnvPair) = .empty;
            const eq = std.mem.indexOfScalar(u8, rest, '=');
            const first_sp = std.mem.indexOfAny(u8, rest, " \t");
            if (eq != null and eq.? > 0 and (first_sp == null or eq.? < first_sp.?)) {
                const toks = try splitTokens(arena, rest);
                for (toks) |tok| {
                    const tidx = std.mem.indexOfScalar(u8, tok, '=') orelse return error.InvalidEnv;
                    if (tidx == 0) return error.InvalidEnv;
                    const k = tok[0..tidx];
                    const v = tok[tidx + 1 ..];
                    try upsertEnv(arena, &spec.env, k, v);
                    try step_pairs.append(arena, .{ .key = k, .value = v });
                }
            } else {
                const sp_idx = first_sp orelse return error.InvalidEnv;
                if (sp_idx == 0) return error.InvalidEnv;
                const k = rest[0..sp_idx];
                const v = trimAscii(rest[sp_idx..]);
                try upsertEnv(arena, &spec.env, k, v);
                try step_pairs.append(arena, .{ .key = k, .value = v });
            }
            try spec.steps.append(arena, .{ .env = try step_pairs.toOwnedSlice(arena) });
        } else if (std.mem.eql(u8, op, "COPY")) {
            const toks = try splitTokens(arena, rest);
            if (toks.len < 2) return error.InvalidCopy;
            const step: CopyStep = .{
                .sources = toks[0 .. toks.len - 1],
                .dest = toks[toks.len - 1],
            };
            try spec.copies.append(arena, step);
            try spec.steps.append(arena, .{ .copy = step });
        } else if (std.mem.eql(u8, op, "RUN")) {
            try spec.runs.append(arena, rest);
            try spec.steps.append(arena, .{ .run = rest });
        } else if (std.mem.eql(u8, op, "PORT") or std.mem.eql(u8, op, "EXPOSE")) {
            const toks = try splitTokens(arena, rest);
            if (toks.len == 0) return error.InvalidPort;
            for (toks) |tok| {
                const ps = try parsePortSpec(tok);
                var updated = false;
                for (spec.ports.items) |*existing| {
                    if (existing.guest_port == ps.guest_port) {
                        existing.host_port = ps.host_port;
                        updated = true;
                        break;
                    }
                }
                if (!updated) try spec.ports.append(arena, ps);
            }
        } else if (std.mem.eql(u8, op, "PROFILE")) {
            spec.profile = rest;
        } else if (std.mem.eql(u8, op, "ENTRYPOINT")) {
            spec.entrypoint = try parseJsonOrShellArgs(arena, rest);
        } else if (std.mem.eql(u8, op, "CMD")) {
            spec.cmd = try parseJsonOrShellArgs(arena, rest);
        } else {
            return error.UnsupportedInstruction;
        }
    }

    return spec;
}

pub fn loadRekernelfile(arena: std.mem.Allocator, io: std.Io, file_path: []const u8) !RekernelSpec {
    const content = try std.Io.Dir.cwd().readFileAlloc(io, file_path, arena, .unlimited);
    return parseRekernelfile(arena, content);
}

test "parseRekernelfile parses ordered ENV, WORKDIR, COPY, RUN, ENTRYPOINT, CMD" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const spec = try parseRekernelfile(arena,
        \\# comment
        \\FROM unkernel/fs-hardened
        \\MEMORY 256MiB
        \\ENV FOO=bar BAZ="hello world"
        \\ENV SINGLE value with spaces
        \\WORKDIR /opt/app
        \\COPY scripts/ /usr/local/bin/
        \\RUN apk add --no-cache \
        \\    sqlite
        \\PORT 5432
        \\PORT 18080:8080/tcp
        \\EXPOSE 6379
        \\WORKDIR sub
        \\PROFILE sqlite3 :memory: "select 1"
        \\ENTRYPOINT ["/usr/bin/sqlite3"]
        \\CMD [":memory:"]
    );

    try std.testing.expectEqualStrings("unkernel/fs-hardened", spec.from);
    try std.testing.expectEqual(@as(u32, 256), spec.memory_mib);
    try std.testing.expectEqual(@as(usize, 3), spec.env.items.len);
    try std.testing.expectEqualStrings("bar", spec.env.items[0].value);
    try std.testing.expectEqualStrings("hello world", spec.env.items[1].value);
    try std.testing.expectEqualStrings("value with spaces", spec.env.items[2].value);
    try std.testing.expectEqual(@as(usize, 3), spec.ports.items.len);
    try std.testing.expectEqual(@as(u16, 5432), spec.ports.items[0].host_port);
    try std.testing.expectEqual(@as(u16, 5432), spec.ports.items[0].guest_port);
    try std.testing.expectEqual(@as(u16, 18080), spec.ports.items[1].host_port);
    try std.testing.expectEqual(@as(u16, 8080), spec.ports.items[1].guest_port);
    try std.testing.expectEqual(@as(u16, 6379), spec.ports.items[2].host_port);
    try std.testing.expectEqualStrings("/opt/app/sub", spec.workdir.?);
    try std.testing.expectEqual(@as(usize, 1), spec.runs.items.len);
    try std.testing.expectEqualStrings("apk add --no-cache sqlite", spec.runs.items[0]);
    try std.testing.expectEqual(@as(usize, 6), spec.steps.items.len);
    try std.testing.expectEqualStrings("/usr/bin/sqlite3", spec.entrypoint[0]);
    try std.testing.expectEqualStrings(":memory:", spec.cmd[0]);
}
