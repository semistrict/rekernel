// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Numbers that the guest's kernel and its host functions have for each other.

/// Linux's, which are not those of every host. Host functions return them negated.
pub const errno = struct {
    pub const IO: i32 = 5;
    pub const NOEXEC: i32 = 8;
    pub const AGAIN: i32 = 11;
    pub const NOMEM: i32 = 12;
    pub const NODEV: i32 = 19;
    pub const INVAL: i32 = 22;
    pub const ROFS: i32 = 30;
    pub const NOSYS: i32 = 38;
    pub const OPNOTSUPP: i32 = 95;
};

/// What a host function returns that has no other type for it.
pub fn failure(err: i32) u32 {
    return @bitCast(-err);
}

/// Interrupts of the host, by their bits in the kernel's `wasm_host_irqs` (asm/irq.h).
pub const Irq = enum(u5) {
    net = 2,
    input = 5,
    vsock = 6,
    tcp = 16,
    power = 17,
    _,
};

/// How many of them there are.
pub const irq_count = 24;

/// More than NR_CPUS of the guest's kernel.
pub const max_cpus = 64;
