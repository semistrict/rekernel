// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The address spaces of the guest's programs. The guest's kernel makes them and says what is in them (wasm_mmu_* of its
// asm/wasm.h), by numbers that the host gives it. There are two ways to have one, of which an image has the same for all:
// the host's MMU (windows.zig), or a table in which the program's own code looks (page_tables.zig).

const std = @import("std");
const c = std.c;

/// The kernel counts in these, whatever its pages and the host's are.
pub const page_size = 4096;
/// A program's addresses.
pub const len = 4 << 30;

pub const max = 4096;

pub const Error = error{ OutOfMemory, BadRange, NoSuchSpace };

/// What the code of a program imports, as wasm2c's runtime has memories: a part of `struct w2c_kernel` in uk_programs.h.
pub const Memories = extern struct {
    memory: *anyopaque,
    /// Null in a window: the host's MMU has what would be there.
    page_table: ?*anyopaque = null,
};

/// Make one of those of `pages` of 64 KiB at `base`: `uk_memory_at` of uk_programs.c.
pub const MakeMemory = *const fn (base: usize, pages: u32, is64: bool) callconv(.c) ?*anyopaque;

pub const AddressSpace = struct {
    /// Where the host has the window, or the page table. Both are kept for the next program once they are there.
    base: std.atomic.Value(usize) = .init(0),
    memories: Memories = undefined,
    used: std.atomic.Value(bool) = .init(false),
};

/// All of them, by their numbers. What is wrong with a number of the kernel's is an error.
pub const AddressSpaces = struct {
    lock: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    list: [max]AddressSpace = @splat(.{}),
    /// Behind the last that was ever used. The first is none, as the kernel takes 0 for no address space.
    end: std.atomic.Value(u32) = .init(1),

    /// One that nobody uses, which `make` is to give a base and memories if it has none yet.
    pub fn take(self: *AddressSpaces, context: anytype, comptime make: fn (@TypeOf(context)) Error!struct { usize, Memories }) Error!u32 {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        const id = for (self.list[1..], 1..) |*space, id| {
            if (!space.used.raw) break id;
        } else return error.OutOfMemory;
        const space = &self.list[id];
        if (space.base.raw == 0) {
            const base, space.memories = try make(context);
            space.base.store(base, .release);
        }
        space.used.store(true, .release);
        if (id >= self.end.raw) self.end.store(@intCast(id + 1), .release);
        return @intCast(id);
    }

    /// The kernel has no program there any more, and nothing is in it.
    /// Returns true if the space was active and is now released.
    pub fn give(self: *AddressSpaces, id: u32) bool {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        if (id == 0 or id >= self.end.raw or !self.list[id].used.raw) return false;
        self.list[id].used.store(false, .release);
        return true;
    }

    pub fn get(self: *AddressSpaces, id: u32) Error!*AddressSpace {
        if (id == 0 or id >= self.end.load(.acquire) or !self.list[id].used.load(.acquire)) return error.NoSuchSpace;
        return &self.list[id];
    }

    /// Those that were ever used, by their numbers, and the first, which is none.
    pub fn known(self: *AddressSpaces) []AddressSpace {
        return self.list[0..self.end.load(.acquire)];
    }
};

/// Some of an address space, in pages.
pub const Range = struct {
    first: u32,
    count: u32,

    pub const all: Range = .{ .first = 0, .count = len / page_size };

    pub fn of(first: u32, count: u32) Error!Range {
        if (count == 0 or @as(u64, first) + count > all.count) return error.BadRange;
        return .{ .first = first, .count = count };
    }

    /// The kernel means all of it with a `count` of 0.
    pub fn orAll(first: u32, count: u32) Error!Range {
        return if (count == 0) all else of(first, count);
    }

    pub fn start(self: Range) u64 {
        return @as(u64, self.first) * page_size;
    }
    pub fn size(self: Range) u64 {
        return @as(u64, self.count) * page_size;
    }
};
