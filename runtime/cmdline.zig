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
    /// Of which capMemory() may need so many.
    const MEM_WORD = 32;

    pub const Error = error{TooLong};
    pub const TOO_LONG = std.fmt.comptimePrint(
        "arguments and environment of more than {d} bytes",
        .{SIZE - MEM_WORD - 1},
    );

    buf: [SIZE]u8 = @splat(0),
    len: usize = 0,

    pub fn slice(self: *const Cmdline) []const u8 {
        return self.buf[0..self.len];
    }

    fn push(self: *Cmdline, ch: u8) Error!void {
        if (self.len + 1 >= SIZE - MEM_WORD) return error.TooLong;
        self.buf[self.len] = ch;
        self.len += 1;
    }

    /// Words, as they are.
    pub fn append(self: *Cmdline, words: []const u8) Error!void {
        if (self.len > 0) try self.push(' ');
        for (words) |ch| try self.push(ch);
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

    pub fn contains(self: *const Cmdline, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.slice(), needle) != null;
    }

    /// Give Linux the first `mib` MiB of linear memory, unless a `mem=` says otherwise.
    pub fn capMemory(self: *Cmdline, mib: usize) void {
        if (self.contains("mem=")) return;
        var word_buf: [MEM_WORD]u8 = undefined;
        const word = std.fmt.bufPrint(&word_buf, "mem={d}M ", .{mib}) catch unreachable;
        @memmove(self.buf[word.len..][0..self.len], self.buf[0..self.len]);
        @memcpy(self.buf[0..word.len], word);
        self.len += word.len;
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

test "a command line refuses what does not fit, and always has room for mem=" {
    var line: Cmdline = .{};
    const half: [Cmdline.SIZE / 2]u8 = @splat('x');
    try line.append(&half);
    try std.testing.expectError(error.TooLong, line.append(&half));
    try std.testing.expectEqual(Cmdline.SIZE - Cmdline.MEM_WORD - 1, line.len);
    line.capMemory(std.math.maxInt(usize));
    try std.testing.expect(std.mem.startsWith(u8, line.slice(), "mem=18446744073709551615M xxx"));
    try std.testing.expect(line.len < Cmdline.SIZE);
    try std.testing.expectEqual(0, line.buf[line.len]);
    const len = line.len;
    line.capMemory(1);
    try std.testing.expectEqual(len, line.len);
}
