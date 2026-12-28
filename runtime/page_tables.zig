// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Address spaces of programs whose own code translates each address, as in the browser (src/wasm_mmu.zig). It looks the
// page up in a table, and calls the guest's kernel if that has no page there, or none to write to, for which the kernel
// puts it there (wasm_mmu_map_range). Then it touches the guest's memory, with the checks of the kernel's own code.
//
// The host's MMU is faster (windows.zig). But when it stops a program depends on the host, and on what else runs there,
// so images whose runs are to be the same each time have these.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const address_spaces = @import("address_spaces.zig");
const AddressSpaces = address_spaces.AddressSpaces;
const Error = address_spaces.Error;
const Memories = address_spaces.Memories;
const Range = address_spaces.Range;

const page_count = Range.all.count;

/// Two halves, for reading and for writing. For each page of the program a page of the guest's memory, or 0.
const Table = [2]Half;
const Half = [page_count]u32;
const Access = enum(u1) { read, write };

/// What a program can touch from a table on: wasm2c does not compare addresses of 32 bits, and leaves the rest to the
/// pages behind the table. An access has an offset of 32 bits, too, and up to 16 bytes.
const reach = (8 << 30) + (64 << 10);

/// Which of these a half has ever had something in, so that a small program's table is emptied quickly.
const part_len = page_count / 64;
const Parts = std.atomic.Value(u64);

/// Maximum live replay page-table address spaces per machine (64 * 8 MiB = 512 MiB worst-case).
pub const max_live_spaces: usize = 64;

pub const PageTables = struct {
    spaces: AddressSpaces = .{},
    /// The guest's, which all programs have.
    memory: *anyopaque,
    make_memory: address_spaces.MakeMemory,
    used: [address_spaces.max][2]Parts = @splat(@splat(.init(0))),
    live_spaces: std.atomic.Value(usize) = .init(0),
    max_spaces: usize = max_live_spaces,

    pub fn init(memory: *anyopaque, make_memory: address_spaces.MakeMemory) PageTables {
        return .{ .memory = memory, .make_memory = make_memory };
    }

    pub fn deinit(self: *PageTables) void {
        for (self.spaces.known()) |*space| {
            if (space.base.raw != 0) _ = c.munmap(@ptrFromInt(space.base.raw), reach);
        }
    }

    /// One with nothing in it.
    pub fn create(self: *PageTables) Error!u32 {
        var count = self.live_spaces.load(.monotonic);
        while (true) {
            if (count >= self.max_spaces) return error.OutOfMemory;
            count = self.live_spaces.cmpxchgWeak(count, count + 1, .acq_rel, .monotonic) orelse break;
        }
        errdefer _ = self.live_spaces.fetchSub(1, .acq_rel);
        return self.spaces.take(self, make);
    }

    fn make(self: *PageTables) Error!struct { usize, Memories } {
        const base = map(null, reach, .{}) orelse return error.OutOfMemory;
        errdefer _ = c.munmap(@ptrFromInt(base), reach);
        _ = map(base, @sizeOf(Table), .{ .READ = true, .WRITE = true }) orelse return error.OutOfMemory;
        const table = self.make_memory(base, @sizeOf(Table) >> 16, false) orelse return error.OutOfMemory;
        return .{ base, .{ .memory = self.memory, .page_table = table } };
    }

    /// The kernel has no program there any more. Release physical host pages back to the OS.
    pub fn destroy(self: *PageTables, id: u32) Error!void {
        const space = try self.spaces.get(id);
        const base = space.base.raw;
        const released = if (builtin.os.tag == .linux)
            std.os.linux.errno(std.os.linux.madvise(@ptrFromInt(base), @sizeOf(Table), std.os.linux.MADV.DONTNEED)) == .SUCCESS
        else
            map(base, @sizeOf(Table), .{ .READ = true, .WRITE = true }) != null;
        if (released) {
            self.used[id][0].store(0, .release);
            self.used[id][1].store(0, .release);
        } else {
            const table: One = .{ .halves = @ptrFromInt(base), .used = &self.used[id] };
            for ([_]Access{ .read, .write }) |access| table.clear(access, .all);
        }
        if (self.spaces.give(id)) _ = self.live_spaces.fetchSub(1, .acq_rel);
    }

    /// Show `count` pages of the guest's memory from page `frame` on at page `at`. Any will do: the code of the program
    /// touches them as the kernel's own code would.
    pub fn mapPages(self: *PageTables, id: u32, at: u32, count: u32, frame: u32, write: bool) Error!void {
        const table = try self.get(id);
        const range: Range = try .of(at, count);
        if (frame > std.math.maxInt(u32) - (count - 1)) return error.BadRange;
        table.fill(.read, range, frame);
        if (write) table.fill(.write, range, frame) else table.clear(.write, range);
    }

    /// Take `count` pages from page `at` on away, or all of them if that is 0.
    pub fn clearPages(self: *PageTables, id: u32, at: u32, count: u32) Error!void {
        const table = try self.get(id);
        const range: Range = try .orAll(at, count);
        for ([_]Access{ .read, .write }) |access| table.clear(access, range);
    }

    /// The same pages can only be read from now on.
    pub fn protectPages(self: *PageTables, id: u32, at: u32, count: u32) Error!void {
        const table = try self.get(id);
        table.clear(.write, try .orAll(at, count));
    }

    fn get(self: *PageTables, id: u32) Error!One {
        const space = try self.spaces.get(id);
        return .{ .halves = @ptrFromInt(space.base.raw), .used = &self.used[id] };
    }
};

/// What the program finds at `address` in the table at `base`.
pub fn lookUp(base: [*]const u8, address: u64, write: bool) u32 {
    const table: *const Table = @ptrCast(@alignCast(base));
    const page = address / address_spaces.page_size;
    if (page >= page_count) return 0;
    return @atomicLoad(u32, &table[@intFromBool(write)][@intCast(page)], .acquire);
}

fn map(at: ?usize, size: usize, access: c.PROT) ?usize {
    const address: ?*align(std.heap.page_size_min) anyopaque = if (at) |it| @ptrFromInt(it) else null;
    const flags: c.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true, .FIXED = at != null };
    const mapped = c.mmap(address, size, access, flags, -1, 0);
    return if (mapped == c.MAP_FAILED) null else @intFromPtr(mapped);
}

const One = struct {
    halves: *Table,
    used: *[2]Parts,

    /// Programs on other CPUs may look at any time.
    fn fill(self: One, access: Access, range: Range, frame: u32) void {
        for (self.halves[@backingInt(access)][range.first..][0..range.count], 0..) |*entry, i| {
            @atomicStore(u32, entry, frame + @as(u32, @intCast(i)), .release);
        }
        // Whoever empties the part from now on finds the entries there.
        _ = self.used[@backingInt(access)].fetchOr(partsOf(range), .release);
    }

    fn clear(self: One, access: Access, range: Range) void {
        const half = &self.halves[@backingInt(access)];
        const used = &self.used[@backingInt(access)];
        const is_all = range.count == page_count;
        // Not after the entries, or it would hide one that was put there meanwhile.
        var parts = partsOf(range) & if (is_all) used.swap(0, .acquire) else used.load(.acquire);
        while (parts != 0) : (parts &= parts - 1) {
            const part = @as(u32, @ctz(parts)) * part_len;
            const first = @max(part, range.first);
            const end = @min(part + part_len, range.first + range.count);
            for (half[first..end]) |*entry| @atomicStore(u32, entry, 0, .release);
        }
    }
};

fn partsOf(range: Range) u64 {
    const first: u6 = @intCast(range.first / part_len);
    const last: u6 = @intCast((range.first + range.count - 1) / part_len);
    return (@as(u64, std.math.maxInt(u64)) >> (63 - (last - first))) << first;
}

// ---- Tests ----

const testing = std.testing;

const TestMachine = struct {
    memory: u64 = 0,
    tables: PageTables,

    fn create() !*TestMachine {
        const self = try testing.allocator.create(TestMachine);
        self.* = .{ .tables = .init(&self.memory, &describe) };
        return self;
    }
    fn destroy(self: *TestMachine) void {
        self.tables.deinit();
        testing.allocator.destroy(self);
    }

    fn describe(base: usize, pages: u32, is64: bool) callconv(.c) ?*anyopaque {
        std.debug.assert(pages == 128 and !is64);
        return @ptrFromInt(base);
    }

    /// What a program finds that reads from page `page`, and that writes to it.
    fn expect(self: *TestMachine, id: u32, page: u32, read: u32, write: u32) !void {
        const base = self.tables.spaces.list[id].memories.page_table.?;
        const table: *const [2 * page_count]u32 = @ptrCast(@alignCast(base));
        try testing.expectEqual(read, table[page]);
        try testing.expectEqual(write, table[page_count + page]);
        const address = @as(u64, page) * address_spaces.page_size + 123;
        try testing.expectEqual(read, lookUp(@ptrCast(base), address, false));
        try testing.expectEqual(write, lookUp(@ptrCast(base), address, true));
        for ([_]u64{ address + address_spaces.len, std.math.maxInt(u64) }) |outside| {
            try testing.expectEqual(0, lookUp(@ptrCast(base), outside, false));
        }
    }
};

test "each program has its own pages" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const tables = &machine.tables;
    const a = try tables.create();
    const b = try tables.create();
    try testing.expect(a != 0 and b != 0 and a != b);
    try testing.expectEqual(@as(*anyopaque, &machine.memory), (try tables.spaces.get(a)).memories.memory);
    try tables.mapPages(a, 7, 2, 300, true);
    try tables.mapPages(b, 8, 1, 300, false);
    try machine.expect(a, 6, 0, 0);
    try machine.expect(a, 7, 300, 300);
    try machine.expect(a, 8, 301, 301);
    try machine.expect(a, 9, 0, 0);
    try machine.expect(b, 7, 0, 0);
    try machine.expect(b, 8, 300, 0);

    // Another one in place of the first, which is not to be written to.
    try tables.mapPages(a, 8, 1, 5, false);
    try machine.expect(a, 8, 5, 0);
    try tables.clearPages(a, 7, 1);
    try machine.expect(a, 7, 0, 0);
    try machine.expect(a, 8, 5, 0);

    // The next program there finds nothing of the last one.
    try tables.destroy(a);
    try testing.expectEqual(a, try tables.create());
    try machine.expect(a, 8, 0, 0);
    try machine.expect(b, 8, 300, 0);
}

test "a program loses only that it can write to its pages" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const tables = &machine.tables;
    const id = try tables.create();
    try tables.mapPages(id, 1, 3, 10, true);
    try tables.protectPages(id, 2, 1);
    try machine.expect(id, 1, 10, 10);
    try machine.expect(id, 2, 11, 0);
    try machine.expect(id, 3, 12, 12);
    try tables.protectPages(id, 0, 0);
    try machine.expect(id, 1, 10, 0);
    try machine.expect(id, 3, 12, 0);
    try tables.mapPages(id, 3, 1, 12, true);
    try machine.expect(id, 3, 12, 12);
}

test "all of a table is emptied, wherever something was put" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const tables = &machine.tables;
    const id = try tables.create();
    const pages = [_]u32{ 0, part_len - 1, part_len, 5 * part_len + 3, page_count - 1 };
    for (pages) |page| try tables.mapPages(id, page, 1, 9, true);
    // Over the end of a part, and of all of it at once.
    try tables.mapPages(id, 9 * part_len - 2, 2 * part_len, 1000, true);
    try tables.clearPages(id, 9 * part_len - 1, 2);
    try machine.expect(id, 9 * part_len - 2, 1000, 1000);
    try machine.expect(id, 9 * part_len - 1, 0, 0);
    try machine.expect(id, 9 * part_len, 0, 0);
    try machine.expect(id, 9 * part_len + 1, 1003, 1003);
    try tables.clearPages(id, 0, 0);
    for (pages) |page| try machine.expect(id, page, 0, 0);
    const table: *const Table = @ptrFromInt(tables.spaces.list[id].base.raw);
    for (table) |*half| try testing.expect(std.mem.allEqual(u32, half, 0));
    // And again.
    try tables.mapPages(id, 5, 1, 7, false);
    try tables.clearPages(id, 0, 0);
    try machine.expect(id, 5, 0, 0);
    try tables.mapPages(id, 0, page_count, 1, true);
    try tables.clearPages(id, 0, page_count);
    for (table) |*half| try testing.expect(std.mem.allEqual(u32, half, 0));
}

test "what is wrong with a range or a number is an error" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const tables = &machine.tables;
    const id = try tables.create();
    const most = std.math.maxInt(u32);
    try tables.mapPages(id, 0, 1, most, true);
    try testing.expectError(error.BadRange, tables.mapPages(id, 0, 2, most, true));
    try testing.expectError(error.BadRange, tables.mapPages(id, 0, 0, 1, true));
    try testing.expectError(error.BadRange, tables.mapPages(id, page_count, 1, 1, true));
    try testing.expectError(error.BadRange, tables.mapPages(id, 1, page_count, 1, true));
    try testing.expectError(error.BadRange, tables.clearPages(id, most, most));
    try testing.expectError(error.BadRange, tables.protectPages(id, page_count - 1, 2));
    for ([_]u32{ 0, id + 1, address_spaces.max, most }) |none| {
        try testing.expectError(error.NoSuchSpace, tables.mapPages(none, 0, 1, 1, true));
        try testing.expectError(error.NoSuchSpace, tables.clearPages(none, 0, 0));
        try testing.expectError(error.NoSuchSpace, tables.destroy(none));
    }
    try tables.destroy(id);
    try testing.expectError(error.NoSuchSpace, tables.destroy(id));
}

test "page tables enforce a live-space cap and release pages on destroy" {
    const machine = try TestMachine.create();
    defer machine.destroy();
    const tables = &machine.tables;
    tables.max_spaces = 2;
    const a = try tables.create();
    const b = try tables.create();
    try testing.expectError(error.OutOfMemory, tables.create());
    try tables.mapPages(a, 10, 2, 42, true);
    try tables.destroy(a);
    // Reusing slot `a` succeeds and has clean zeroed entries.
    const a2 = try tables.create();
    try testing.expectEqual(a, a2);
    try machine.expect(a2, 10, 0, 0);
    try tables.destroy(a2);
    try tables.destroy(b);
}
