// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Devices that the kernel can be built with, and browsers have, but this host does not. Their
// drivers ask for them once, and leave it at that.

const abi = @import("abi.zig");
const Cpu = @import("machine.zig").Cpu;

fn absent() u32 {
    return abi.failure(abi.errno.NODEV);
}
fn absentLong() i64 {
    return -abi.errno.NODEV;
}

// Memory that programs share with whoever runs the machine.
export fn w2c_unkernel_wasm_driver_shm_init(_: *Cpu, _: u32) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_shm_request(_: *Cpu, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_shm_attach(_: *Cpu, _: u32, _: u32, _: u32, _: u64, _: u64, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_shm_detach(_: *Cpu, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_shm_reply(_: *Cpu, _: u32, _: u32) callconv(.c) void {}

// WebAssembly modules that the host runs.
export fn w2c_unkernel_wasm_driver_wasm_init(_: *Cpu) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_wasm_kill(_: *Cpu, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_wasm_load(_: *Cpu, _: u64, _: u32, _: u64, _: u32, _: u32) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_wasm_poll(_: *Cpu, _: u32, _: u64, _: u32, _: u64, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_wasm_probe(_: *Cpu, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_wasm_ready(_: *Cpu) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_wasm_reply(_: *Cpu, _: u32, _: u64, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_wasm_start(_: *Cpu, _: u32, _: u32, _: u64, _: u32, _: u64) callconv(.c) u32 { return absent(); }

export fn w2c_unkernel_wasm_driver_sound_init(_: *Cpu) callconv(.c) i64 { return absentLong(); }
export fn w2c_unkernel_wasm_driver_sound_event(_: *Cpu, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_sound_capture_event(_: *Cpu, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_sound_read(_: *Cpu, _: u64, _: u64) callconv(.c) u64 { return 0; }
export fn w2c_unkernel_wasm_driver_sound_write(_: *Cpu, _: u64, _: u64) callconv(.c) u64 { return 0; }

export fn w2c_unkernel_wasm_driver_camera_init(_: *Cpu) callconv(.c) i64 { return absentLong(); }
export fn w2c_unkernel_wasm_driver_camera_stream(_: *Cpu, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_camera_frame(_: *Cpu, _: u64, _: u64, _: u64, _: u64) callconv(.c) u64 { return 0; }

export fn w2c_unkernel_wasm_driver_serial_init(_: *Cpu) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_serial_open(_: *Cpu, _: u32) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_serial_close(_: *Cpu, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_serial_config(_: *Cpu, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_serial_write(_: *Cpu, _: u32, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_serial_read(_: *Cpu, _: u32, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_serial_set_signals(_: *Cpu, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_serial_status(_: *Cpu, _: u32) callconv(.c) u32 { return 0; }

export fn w2c_unkernel_wasm_driver_usb_init(_: *Cpu) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_usb_changed(_: *Cpu) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_usb_port(_: *Cpu, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_usb_port_op(_: *Cpu, _: u32, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_usb_submit(_: *Cpu, _: u64) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_usb_reap(_: *Cpu, _: u64, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_usb_cancel(_: *Cpu, _: u32) callconv(.c) void {}

export fn w2c_unkernel_wasm_driver_bt_init(_: *Cpu) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_bt_status(_: *Cpu) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_bt_info(_: *Cpu, _: u32) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_bt_open(_: *Cpu, _: u32) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_bt_close(_: *Cpu, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_bt_send(_: *Cpu, _: u32, _: u64, _: u32) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_bt_rx_len(_: *Cpu, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_bt_recv(_: *Cpu, _: u32, _: u64, _: u32) callconv(.c) u32 { return 0; }

export fn w2c_unkernel_wasm_driver_virtio_init(_: *Cpu, _: u32) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_virtio_features(_: *Cpu, _: u32) callconv(.c) u64 { return 0; }
export fn w2c_unkernel_wasm_driver_virtio_set_features(_: *Cpu, _: u32, _: u64) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_virtio_config(_: *Cpu, _: u32, _: u32, _: u64, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_virtio_status(_: *Cpu, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_virtio_queue_max(_: *Cpu, _: u32, _: u32) callconv(.c) u32 { return 0; }
export fn w2c_unkernel_wasm_driver_virtio_queue_set(_: *Cpu, _: u32, _: u32, _: u32, _: u64, _: u64, _: u64) callconv(.c) u32 { return absent(); }
export fn w2c_unkernel_wasm_driver_virtio_notify(_: *Cpu, _: u32, _: u32) callconv(.c) void {}
export fn w2c_unkernel_wasm_driver_virtio_interrupt(_: *Cpu, _: u32) callconv(.c) u32 { return 0; }
