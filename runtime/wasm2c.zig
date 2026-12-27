// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The kernel that wasm2c translated, and wasm2c's runtime (uk_bridge.c).

/// Why the code cannot go on (wasm_rt_trap_t).
pub const Trap = enum(c_int) {
    none = 0,
    out_of_bounds = 1,
    integer_overflow = 2,
    division_by_zero = 3,
    invalid_conversion = 4,
    unreachable_code = 5,
    uncaught_exception = 8,
    exhaustion = 10,
    _,

    pub fn text(self: Trap) [*:0]const u8 {
        return wasm_rt_strerror(@backingInt(self));
    }
    extern "c" fn wasm_rt_strerror(code: c_int) [*:0]const u8;
};

/// Ends in `trap` of signals.zig.
extern "c" fn wasm_rt_trap(code: c_int) noreturn;
pub fn trap(why: Trap) noreturn {
    wasm_rt_trap(@backingInt(why));
}

pub extern "c" fn wasm_rt_init() void;
/// Go on with the exception that is on its way.
pub extern "c" fn wasm_rt_throw() noreturn;
/// Where one goes to from here, on this stack. Null: that is a trap.
pub const Catcher = opaque {
    pub const get = wasm_rt_get_unwind_target;
    pub const set = wasm_rt_set_unwind_target;
    extern "c" fn wasm_rt_get_unwind_target() ?*Catcher;
    extern "c" fn wasm_rt_set_unwind_target(catcher: ?*Catcher) void;
};

/// The code reaches so much from the start of its memory: WASM_RT_MEM64_VIRTUAL_SIZE, and the pages behind that.
pub const memory_reach: usize = (16 << 30) + (64 << 20);

/// wasm_rt_shared_memory_t
pub const Memory = opaque {
    /// `file`, if it is not -1, has that size, and is the memory.
    pub const create = uk_meta_alloc_mem;
    pub const destroy = uk_meta_free_mem;
    pub const data = uk_meta_mem_data;
    pub const size = uk_meta_mem_size;
    pub const mapDax = uk_meta_map_dax;

    extern "c" fn uk_meta_alloc_mem(pages: u64, max_pages: u64, file: c_int) ?*Memory;
    extern "c" fn uk_meta_free_mem(self: *Memory) void;
    extern "c" fn uk_meta_mem_data(self: *Memory) [*]u8;
    extern "c" fn uk_meta_mem_size(self: *Memory) u64;
    extern "c" fn uk_meta_map_dax(self: *Memory, phys_base: u64, map_len: u64, window_len: u64, fd: c_int, ro: c_int) c_int;
};
pub const createMemoryFile = uk_meta_create_shared_mem_fd;
pub const minMemoryPages = uk_meta_min_mem_pages;
pub const maxMemoryPages = uk_meta_max_mem_pages;
extern "c" fn uk_meta_create_shared_mem_fd(size: u64) c_int;
extern "c" fn uk_meta_min_mem_pages() u64;
extern "c" fn uk_meta_max_mem_pages() u64;

/// An instance of the kernel, for one CPU, which has a call stack and variables of its own.
pub const Kernel = opaque {
    /// Boot it, or go on with the snapshot of its memory, on the first CPU.
    pub const start = uk_meta_start;
    /// The same on another, where its task `idle` waits for more.
    pub const startOther = uk_meta_start_other;
    pub const returnFromFork = uk_meta_ret_from_fork;
    pub const interruptsAddress = uk_meta_irq_word_addr;
    pub const initFlagAddress = uk_meta_init_flag_addr;

    pub const size = uk_meta_sizeof_inst;
    /// In zeroed memory of that size. `imports` is what host functions get.
    pub const init = uk_meta_instantiate;
    pub const deinit = uk_meta_free_inst;

    extern "c" fn uk_meta_sizeof_inst() usize;
    extern "c" fn uk_meta_instantiate(self: *Kernel, imports: *anyopaque) void;
    extern "c" fn uk_meta_free_inst(self: *Kernel) void;
    extern "c" fn uk_meta_start(self: *Kernel) void;
    extern "c" fn uk_meta_start_other(self: *Kernel, idle: u64) void;
    extern "c" fn uk_meta_ret_from_fork(self: *Kernel, prev: u64, next: u64) void;
    extern "c" fn uk_meta_irq_word_addr(self: *Kernel) u64;
    extern "c" fn uk_meta_init_flag_addr(self: *Kernel) u64;
};

/// How much this thread may run until the handler is called. Only of code with --deterministic-fuel.
pub const setFuel = uk_meta_set_fuel;
pub const getFuel = uk_meta_get_fuel;
pub const setFuelHandler = uk_meta_set_fuel_handler;
extern "c" fn uk_meta_set_fuel(fuel: i64) void;
extern "c" fn uk_meta_get_fuel() i64;
extern "c" fn uk_meta_set_fuel_handler(handler: *const fn () callconv(.c) void) void;

/// What the instructions memory.atomic.wait32, .wait64 and .notify do. Their addresses are in the memory, and aligned.
/// A timeout that is negative is none.
pub const Waits = struct {
    wait32: *const fn (memory: *Memory, address: u64, expected: u32, timeout_ns: i64) callconv(.c) u32,
    wait64: *const fn (memory: *Memory, address: u64, expected: u64, timeout_ns: i64) callconv(.c) u32,
    notify: *const fn (memory: *Memory, address: u64, count: u32) callconv(.c) u32,

    /// For all threads.
    pub fn install(self: Waits) void {
        uk_meta_set_waits(self.wait32, self.wait64, self.notify);
    }

    extern "c" fn uk_meta_set_waits(
        wait32: @FieldType(Waits, "wait32"),
        wait64: @FieldType(Waits, "wait64"),
        notify: @FieldType(Waits, "notify"),
    ) void;
};

pub extern "c" fn uk_meta_hugepage_text() void;
pub extern "c" fn uk_meta_prepare_trap_backtrace() void;
pub extern "c" fn uk_meta_write_trap_backtrace() void;
pub extern "c" fn uk_meta_format_backtrace(buf: [*]u8, cap: usize, stack_lo: usize, stack_hi: usize) usize;

/// What the image has besides.
pub extern "c" fn uk_meta_embedded_initrd() [*]const u8;
pub extern "c" fn uk_meta_embedded_initrd_len() usize;
pub extern "c" fn uk_meta_embedded_snapshot() [*]const u8;
pub extern "c" fn uk_meta_embedded_snapshot_len() usize;
pub extern "c" fn uk_meta_embedded_cmdline() [*:0]const u8;
pub extern "c" fn uk_meta_embedded_ports() [*:0]const u8;
pub extern "c" fn uk_meta_embedded_mem_mib() usize;

pub extern "c" fn uk_meta_pgo_init() void;
pub extern "c" fn uk_meta_pgo_flush() void;
