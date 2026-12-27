// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The host of native images, which src/native.zig compiles with each of them: main(), or the
// functions of a library, and the host functions that the guest's kernel calls (asm/wasm.h).

const cfg = @import("uk_cfg");

comptime {
    // Their host functions, which nothing here calls.
    _ = @import("absent_devices.zig");
    _ = @import("block.zig");
    _ = @import("dax.zig");
    _ = @import("display.zig");
    _ = @import("ethernet.zig");
    _ = @import("machine.zig");
    _ = @import("program_host.zig");
    _ = @import("signals.zig");
    _ = @import("snapshot.zig");
    _ = @import("tcp_calls.zig");
    _ = @import("vsock.zig");
    _ = @import("wasi.zig");

    if (cfg.is_lib) {
        _ = @import("library.zig");
    } else {
        @export(&@import("executable.zig").main, .{ .name = "main" });
    }
}
