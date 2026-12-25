// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// `rekernel-toolchain MODE ARGS...`: `rekernel _toolchain` as a program of its own. What the Nix
// builders compile for the guest (LLVM among it) depends on this one, so that it is built again
// when the compiler driver changes and not with every change to the rest of rekernel.

const std = @import("std");
const toolchain = @import("toolchain.zig");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "usage: rekernel-toolchain " ++ toolchain.MODES ++ " [args...]\n");
        return 2;
    }
    return toolchain.runToolchainCommand(arena, init.io, init.environ_map, args[1], args[2..]);
}
