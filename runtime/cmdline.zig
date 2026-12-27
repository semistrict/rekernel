// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The guest's command line: words for the kernel, `--`, and the arguments of the first program.
// What does not fit is an error, as a program with other arguments than it was given does
// something else than was asked.

const std = @import("std");

pub const Cmdline = struct {
    /// COMMAND_LINE_SIZE of the guest kernel (arch/wasm), the NUL at its end included.
    pub const SIZE = 16384;
    /// Of which capMemory() and startAllCpus() may need so many.
    const HOST_WORDS = 48;

    pub const Error = error{TooLong};
    pub const TOO_LONG = std.fmt.comptimePrint(
        "arguments and environment of more than {d} bytes",
        .{SIZE - HOST_WORDS - 1},
    );

    buf: [SIZE]u8 = @splat(0),
    len: usize = 0,

    pub fn slice(self: *const Cmdline) []const u8 {
        return self.buf[0..self.len];
    }

    fn push(self: *Cmdline, ch: u8) Error!void {
        if (self.len + 1 >= SIZE - HOST_WORDS) return error.TooLong;
        self.buf[self.len] = ch;
        self.len += 1;
    }

    /// Words, as they are.
    pub fn append(self: *Cmdline, text: []const u8) Error!void {
        if (self.len > 0) try self.push(' ');
        for (text) |ch| try self.push(ch);
    }

    /// One word, whatever is in it.
    pub fn appendArg(self: *Cmdline, arg: []const u8) Error!void {
        if (arg.len > 0 and std.mem.indexOfAny(u8, arg, " \t\"\\") == null) return self.append(arg);
        if (self.len > 0) try self.push(' ');
        try self.push('"');
        for (arg) |ch| {
            if (ch == '"' or ch == '\\') try self.push('\\');
            try self.push(ch);
        }
        try self.push('"');
    }

    /// One word for the kernel, whatever is in it: in front of the program's arguments.
    pub fn addOption(self: *Cmdline, option: []const u8) Error!void {
        const place = self.argumentsStart() orelse return self.appendArg(option);
        const arguments = self.len - place + 1;
        try self.appendArg(option);
        try self.push(' ');
        std.mem.rotate(u8, self.buf[place..self.len], arguments);
        self.len -= 1;
        self.buf[self.len] = 0;
    }

    pub fn words(self: *const Cmdline) Words {
        return .{ .line = self.slice() };
    }

    /// Whether there is a word for the kernel that starts with `prefix` (of at most 16 bytes).
    pub fn hasOption(self: *const Cmdline, prefix: []const u8) bool {
        var start: [16]u8 = undefined;
        var it = self.words();
        while (it.next(&start)) |word| {
            if (std.mem.eql(u8, word, "--")) return false;
            if (std.mem.startsWith(u8, word, prefix)) return true;
        }
        return false;
    }

    /// Whether what is appended is an argument of the program.
    pub fn hasArguments(self: *const Cmdline) bool {
        return self.argumentsStart() != null;
    }

    /// Where `--` is.
    fn argumentsStart(self: *const Cmdline) ?usize {
        var start: [3]u8 = undefined;
        var it = self.words();
        while (true) {
            const before = it.pos;
            const word = it.next(&start) orelse return null;
            if (std.mem.eql(u8, word, "--")) return std.mem.indexOfScalarPos(u8, self.slice(), before, '-').?;
        }
    }

    /// Give Linux the first `mib` MiB of linear memory, unless a `mem=` says otherwise.
    pub fn capMemory(self: *Cmdline, mib: usize) void {
        if (self.hasOption("mem=")) return;
        var word: [32]u8 = undefined;
        self.prepend(std.fmt.bufPrint(&word, "mem={d}M ", .{mib}) catch unreachable);
    }

    /// Have the other CPUs there before the first program, unless a `kw.smp=` says otherwise. They come up when the
    /// first has nothing to do, for hosts where that takes long.
    pub fn startAllCpus(self: *Cmdline) void {
        if (!self.hasOption("kw.smp=")) self.prepend("kw.smp=boot ");
    }

    fn prepend(self: *Cmdline, word: []const u8) void {
        @memmove(self.buf[word.len..][0..self.len], self.buf[0..self.len]);
        @memcpy(self.buf[0..word.len], word);
        self.len += word.len;
    }
};

/// The words of a command line, as the guest reads them (uk_next_tok() in arch/wasm).
pub const Words = struct {
    line: []const u8,
    pos: usize = 0,

    /// The next word without its quotes, cut to the size of `out`.
    pub fn next(self: *Words, out: []u8) ?[]const u8 {
        const line = self.line;
        var i = self.pos;
        defer self.pos = i;
        while (i < line.len and isSpace(line[i])) i += 1;
        if (i >= line.len) return null;
        const quoted = line[i] == '"';
        if (quoted) i += 1;
        var n: usize = 0;
        while (i < line.len and !(if (quoted) line[i] == '"' else isSpace(line[i]))) : (i += 1) {
            if (quoted and line[i] == '\\' and i + 1 < line.len) i += 1;
            if (n == out.len) continue;
            out[n] = line[i];
            n += 1;
        }
        if (quoted and i < line.len) i += 1;
        return out[0..n];
    }

    fn isSpace(ch: u8) bool {
        return ch == ' ' or ch == '\t';
    }
};

test "a command line quotes what the guest would split" {
    var line: Cmdline = .{};
    try line.append("console=hvc0 quiet");
    try line.appendArg("a b");
    try line.appendArg("");
    try line.appendArg("say \"\\\"");
    try std.testing.expectEqualStrings(
        \\console=hvc0 quiet "a b" "" "say \"\\\""
    , line.slice());
}

test "words come out as they went in" {
    var line: Cmdline = .{};
    const args = [_][]const u8{ "plain", "a b", "", "say \"\\\"", "--", "end\\" };
    for (args) |arg| try line.appendArg(arg);
    var it = line.words();
    var buf: [32]u8 = undefined;
    for (args) |arg| try std.testing.expectEqualStrings(arg, it.next(&buf).?);
    try std.testing.expectEqual(null, it.next(&buf));
    it = line.words();
    try std.testing.expectEqualStrings("pl", it.next(buf[0..2]).?);
    try std.testing.expectEqualStrings("a ", it.next(buf[0..2]).?);
}

test "a word is not what another one has in it" {
    var line: Cmdline = .{};
    try line.append("console=hvc0");
    try line.appendArg("kw.env.TEXT=a -- b mem=1 c");
    try std.testing.expect(!line.hasArguments());
    try std.testing.expect(!line.hasOption("mem="));
    try std.testing.expect(line.hasOption("console="));
    try line.append("--");
    try std.testing.expect(line.hasArguments());
    try line.append("mem=1");
    try std.testing.expect(!line.hasOption("mem="));
    line.capMemory(64);
    try std.testing.expect(line.hasOption("mem=64M"));
    line.startAllCpus();
    line.startAllCpus();
    try std.testing.expect(std.mem.startsWith(u8, line.slice(), "kw.smp=boot mem=64M console="));
}

test "an option comes before the arguments" {
    var line: Cmdline = .{};
    try line.addOption("a");
    try line.append("-- x \"y -- z\"");
    try line.addOption("b c");
    try line.addOption("d");
    try std.testing.expectEqualStrings(
        \\a "b c" d -- x "y -- z"
    , line.slice());
    try std.testing.expectEqual(0, line.buf[line.len]);
    line = .{};
    try line.append("-- x");
    try line.addOption("a");
    try std.testing.expectEqualStrings("a -- x", line.slice());
}

test "a command line refuses what does not fit, and always has room for what the host adds" {
    var line: Cmdline = .{};
    const half: [Cmdline.SIZE / 2]u8 = @splat('x');
    try line.append(&half);
    try std.testing.expectError(error.TooLong, line.append(&half));
    try std.testing.expectEqual(Cmdline.SIZE - Cmdline.HOST_WORDS - 1, line.len);
    line.capMemory(std.math.maxInt(usize));
    line.startAllCpus();
    try std.testing.expect(std.mem.startsWith(u8, line.slice(), "kw.smp=boot mem=18446744073709551615M xxx"));
    try std.testing.expect(line.len < Cmdline.SIZE);
    try std.testing.expectEqual(0, line.buf[line.len]);
    const len = line.len;
    line.capMemory(1);
    try std.testing.expectEqual(len, line.len);
}
