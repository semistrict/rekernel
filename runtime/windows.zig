// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The address spaces of the guest's programs. Each is a window: a range of the host's addresses whose
// pages are pages of the guest's RAM, or of a DAX disk, so that the host's MMU translates a program's
// addresses and protects the programs from each other. The guest's kernel has the page tables, and a
// window is a cache of them: a page that is missing raises a signal, for which the kernel maps it
// (wasm_mmu_map_range), so anything may be taken out of a window at any time.
//
// The kernel's pages have to be as large as the host's, or larger.

const std = @import("std");
const builtin = @import("builtin");
const large_pages = @import("large_pages.zig");
const c = std.c;

/// The kernel counts in these, whatever its pages and the host's are.
pub const page_size = 4096;
/// A program's addresses.
pub const len = 4 << 30;
/// What its code can touch: wasm2c compares addresses with WASM_RT_MEM64_VIRTUAL_SIZE and leaves the
/// rest to the pages behind that.
const reach = (16 << 30) + (64 << 20);

pub const max = 4096;

pub const Error = error{ OutOfMemory, BadRange, NoSuchWindow };

/// Memory of the guest that a window can show: the RAM, and each DAX disk.
pub const Region = struct {
    fd: c.fd_t,
    /// Where the guest has it.
    start: u64,
    len: u64,
    writable: bool = true,
    /// Those that programs can have there.
    large: ?large_pages.LargePages = null,
};

pub const Window = struct {
    /// Both are kept for the next program once they are there.
    base: std.atomic.Value(usize) = .init(0),
    /// What `Windows.describe` made of it.
    memory: *anyopaque = undefined,
    used: std.atomic.Value(bool) = .init(false),
    /// How often something was put there.
    changes: std.atomic.Value(u64) = .init(0),
    /// What `changes` was before all was last taken away: if it still is that, nothing is there.
    cleared: std.atomic.Value(u64) = .init(0),

    /// What the program calls `address`. Null if its code cannot touch that.
    pub fn offsetOf(self: *const Window, address: usize) ?u64 {
        const offset = address -% self.base.load(.monotonic);
        return if (offset < reach) offset else null;
    }
};

pub const Windows = struct {
    regions: []const Region,
    /// What is where a window has no page.
    empty: Empty,
    /// Make what the program's code knows a window by, from its address: a memory of wasm2c's runtime.
    describe: *const fn (usize) callconv(.c) ?*anyopaque,
    lock: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    list: [max]Window = @splat(.{}),
    /// Behind the last that was ever used. The first is none, as the kernel takes 0 for no window.
    end: std.atomic.Value(u32) = .init(1),

    /// `regions` stay the caller's.
    pub fn init(regions: []const Region, describe: *const fn (usize) callconv(.c) ?*anyopaque) Error!Windows {
        return .{ .regions = regions, .empty = try .init(), .describe = describe };
    }

    pub fn deinit(self: *Windows) void {
        for (self.list[1..self.end.load(.acquire)]) |*window| {
            const base = window.base.load(.acquire);
            if (base != 0) _ = c.munmap(@ptrFromInt(base), reach);
        }
        self.empty.deinit();
    }

    /// A window with nothing in it.
    pub fn create(self: *Windows) Error!u32 {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        const id = for (self.list[1..], 1..) |*window, id| {
            if (!window.used.raw) break id;
        } else return error.OutOfMemory;
        const window = &self.list[id];
        if (window.base.load(.monotonic) == 0) {
            const base = self.empty.reserve() orelse return error.OutOfMemory;
            window.memory = self.describe(base) orelse {
                _ = c.munmap(@ptrFromInt(base), reach);
                return error.OutOfMemory;
            };
            window.base.store(base, .release);
        }
        window.used.store(true, .release);
        if (id >= self.end.raw) self.end.store(@intCast(id + 1), .release);
        return @intCast(id);
    }

    /// The kernel has no program there any more.
    pub fn destroy(self: *Windows, id: u32) Error!void {
        const window = try self.get(id);
        // The kernel has mostly done so when it freed the program's pages.
        if (window.cleared.load(.acquire) != window.changes.load(.acquire)) self.clear(window, 0, len);
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        window.used.store(false, .release);
    }

    pub fn get(self: *Windows, id: u32) Error!*Window {
        if (id == 0 or id >= self.end.load(.acquire) or !self.list[id].used.load(.acquire)) return error.NoSuchWindow;
        return &self.list[id];
    }

    /// Show `count` pages of the guest's memory from page `frame` on at page `at` of the window.
    pub fn mapPages(self: *Windows, id: u32, at: u32, count: u32, frame: u32, write: bool) Error!void {
        const window = try self.get(id);
        const range = try rangeOf(at, count);
        const address = @as(u64, frame) * page_size;
        const region = for (self.regions) |*region| {
            if (address >= region.start and address - region.start < region.len) break region;
        } else return error.BadRange;
        const offset = address - region.start;
        if (range.len > region.len - offset or (write and !region.writable)) return error.BadRange;
        if (offset % std.heap.pageSize() != 0) return error.BadRange;
        // Where the window can have them too.
        if (region.large) |large| if ((range.start ^ offset) % large_pages.size == 0) large.use(offset, range.len);
        defer _ = window.changes.fetchAdd(1, .release);
        if (mapFile(window, range, region.fd, offset, write)) return;
        // The host lets a process have only so many mappings. Those of this window can go.
        self.clear(window, 0, len);
        if (mapFile(window, range, region.fd, offset, write)) return;
        self.clearAll();
        if (!mapFile(window, range, region.fd, offset, write)) return error.OutOfMemory;
    }

    /// Take `count` pages from page `at` on out of the window, or all of them if that is 0.
    pub fn clearPages(self: *Windows, id: u32, at: u32, count: u32) Error!void {
        const window = try self.get(id);
        const range: Range = if (count == 0) .{ .start = 0, .len = len } else try rangeOf(at, count);
        self.clear(window, range.start, range.len);
    }

    /// The same pages can only be read from now on. More of them than those may go.
    pub fn protectPages(self: *Windows, id: u32, at: u32, count: u32) Error!void {
        const window = try self.get(id);
        const range: Range = if (count == 0) .{ .start = 0, .len = len } else try rangeOf(at, count);
        // On macOS that would let the program read zeros where the window has nothing.
        if (builtin.os.tag == .linux) {
            const address: *align(std.heap.page_size_min) anyopaque = @ptrFromInt(window.base.raw + range.start);
            if (c.mprotect(address, range.len, .{ .READ = true }) == 0) return;
        }
        self.clear(window, range.start, range.len);
    }

    /// The program must not see any more what was there, so this cannot fail.
    fn clear(self: *Windows, window: *Window, start: u64, length: u64) void {
        const base = window.base.raw;
        const changes = window.changes.load(.acquire);
        // To put other pages there takes the lock of all windows until the pages are gone from every CPU. So the pages
        // go first, which leaves the lock to others. A thread of the program can get one of them back until then.
        if (builtin.os.tag == .linux) _ = c.madvise(@ptrFromInt(base + start), length, c.MADV.DONTNEED);
        if (self.empty.map(base + start, length) == null) {
            // That can take one more mapping than before, but the whole window is a single one.
            if (self.empty.map(base, len) == null)
                std.debug.panic("rekernel-host: cannot take pages away from a program: {t}", .{c.errno(-1)});
        } else if (length != len) return;
        window.cleared.store(changes, .release);
    }

    fn clearAll(self: *Windows) void {
        for (self.list[1..self.end.load(.acquire)]) |*window| {
            if (window.base.load(.acquire) != 0) self.clear(window, 0, len);
        }
    }
};

/// Pages that raise a signal. For Linux those of an empty file, so that it is SIGBUS: SIGSEGV is what else a program
/// must not do. On macOS it is SIGBUS for both, and a file would only take longer.
const Empty = struct {
    fd: if (is_file) c.fd_t else void,

    const is_file = builtin.os.tag == .linux;

    fn init() error{OutOfMemory}!Empty {
        if (!is_file) return .{ .fd = {} };
        const result = std.os.linux.memfd_create("rekernel-empty", std.os.linux.MFD.CLOEXEC);
        if (std.os.linux.errno(result) != .SUCCESS) return error.OutOfMemory;
        return .{ .fd = @intCast(result) };
    }
    fn deinit(self: Empty) void {
        if (is_file) _ = c.close(self.fd);
    }

    /// The addresses of a window, where large pages fit.
    fn reserve(self: Empty) ?usize {
        const got = self.map(null, reach + large_pages.size) orelse return null;
        const base = std.mem.alignForward(usize, got, large_pages.size);
        if (base != got) _ = c.munmap(@ptrFromInt(got), base - got);
        _ = c.munmap(@ptrFromInt(base + reach), got + large_pages.size - base);
        return base;
    }

    /// Where they are: at `address`, instead of what is there, if that is not null.
    fn map(self: Empty, address: ?usize, length: usize) ?usize {
        const at: ?*align(std.heap.page_size_min) anyopaque = if (address) |a| @ptrFromInt(a) else null;
        const fixed = address != null;
        const mapped = if (is_file)
            c.mmap(at, length, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .FIXED = fixed, .NORESERVE = true }, self.fd, 0)
        else
            c.mmap(at, length, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = fixed, .NORESERVE = true }, -1, 0);
        return if (mapped == c.MAP_FAILED) null else @intFromPtr(mapped);
    }
};

const Range = struct { start: u64, len: u64 };

/// Whole pages of the host's, for it would map more than that.
fn rangeOf(at: u32, count: u32) Error!Range {
    const range: Range = .{ .start = @as(u64, at) * page_size, .len = @as(u64, count) * page_size };
    if (count == 0 or range.start + range.len > len) return error.BadRange;
    if ((range.start | range.len) % std.heap.pageSize() != 0) return error.BadRange;
    return range;
}

fn mapFile(window: *const Window, range: Range, fd: c.fd_t, offset: u64, write: bool) bool {
    var flags: c.MAP = .{ .TYPE = .SHARED, .FIXED = true };
    // The kernel has just used these pages, so the host has them all: map them now, not at a fault of each.
    if (builtin.os.tag == .linux) flags.POPULATE = true;
    const address: *align(std.heap.page_size_min) anyopaque = @ptrFromInt(window.base.raw + range.start);
    return c.mmap(address, range.len, .{ .READ = true, .WRITE = write }, flags, fd, @intCast(offset)) != c.MAP_FAILED;
}

// ---- Tests ----

const testing = std.testing;

const TestMachine = struct {
    ram: []align(std.heap.page_size_min) u8,
    regions: [2]Region,
    windows: Windows,

    const ram_len = 1 << 20;
    const disk_start = 4 << 30;

    fn file(length: usize) !c.fd_t {
        var path = "/tmp/rekernel-windows-XXXXXX".*;
        const fd = mkstemp(&path);
        if (fd < 0) return error.NoFile;
        _ = c.unlink(&path);
        if (c.ftruncate(fd, @intCast(length)) != 0) return error.NoFile;
        return fd;
    }

    fn init(self: *TestMachine) !void {
        const ram = try file(ram_len);
        const disk = try file(ram_len);
        self.regions = .{
            .{ .fd = ram, .start = 0, .len = ram_len },
            .{ .fd = disk, .start = disk_start, .len = ram_len, .writable = false },
        };
        const mapped = c.mmap(null, ram_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, ram, 0);
        if (mapped == c.MAP_FAILED) return error.OutOfMemory;
        self.ram = @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(mapped)))[0..ram_len];
        self.windows = try .init(&self.regions, &describe);
    }

    fn describe(base: usize) callconv(.c) ?*anyopaque {
        return @ptrFromInt(base);
    }

    fn deinit(self: *TestMachine) void {
        self.windows.deinit();
        _ = c.munmap(self.ram.ptr, ram_len);
        for (self.regions) |region| _ = c.close(region.fd);
    }

    fn at(self: *TestMachine, id: u32, address: u64) *volatile u8 {
        return @ptrFromInt(self.windows.list[id].base.raw + address);
    }

    /// Whether the host has something at that page of the window. A read of a page that is not there raises a
    /// signal, but in a system call it is an error.
    fn has(self: *TestMachine, id: u32, address: u64) bool {
        return c.pwrite(self.regions[0].fd, @ptrCast(@volatileCast(self.at(id, address))), 1, ram_len - 1) == 1;
    }

    /// Whether the program can write there. The byte becomes that at the end of the RAM.
    fn writable(self: *TestMachine, id: u32, address: u64) bool {
        return c.pread(self.regions[0].fd, @ptrCast(@volatileCast(self.at(id, address))), 1, ram_len - 1) == 1;
    }
};

extern "c" fn mkstemp(template: [*:0]u8) c.fd_t;

/// As many of the kernel's pages as one of the host's, which mappings are made of.
fn unit() u32 {
    return @intCast(std.heap.pageSize() / page_size);
}

test "programs see the RAM, each at addresses of its own" {
    var machine: TestMachine = undefined;
    try machine.init();
    defer machine.deinit();
    const windows = &machine.windows;
    const n = unit();
    const host_page: u64 = std.heap.pageSize();

    const a = try windows.create();
    const b = try windows.create();
    try testing.expect(a != 0 and b != 0 and a != b);
    machine.ram[3 * host_page + 5] = 42;
    try windows.mapPages(a, 7 * n, 2 * n, 3 * n, true);
    try windows.mapPages(b, 9 * n, n, 3 * n, false);
    try testing.expectEqual(42, machine.at(a, 7 * host_page + 5).*);
    try testing.expectEqual(42, machine.at(b, 9 * host_page + 5).*);
    machine.at(a, 7 * host_page + 5).* = 43;
    try testing.expectEqual(43, machine.at(b, 9 * host_page + 5).*);
    machine.at(a, 8 * host_page).* = 44;
    try testing.expectEqual(44, machine.ram[4 * host_page]);
    try testing.expect(!machine.has(a, 9 * host_page));

    try windows.clearPages(a, 7 * n, n);
    try testing.expect(!machine.has(a, 7 * host_page));
    try testing.expect(machine.has(a, 8 * host_page));
    try testing.expect(machine.has(b, 9 * host_page));
    try windows.clearPages(b, 0, 0);
    try testing.expect(!machine.has(b, 9 * host_page));

    // The next program there finds nothing of the last one.
    try windows.destroy(a);
    try testing.expectEqual(a, try windows.create());
    try testing.expect(!machine.has(a, 8 * host_page));
}

test "a program loses only that it can write to its pages" {
    var machine: TestMachine = undefined;
    try machine.init();
    defer machine.deinit();
    const windows = &machine.windows;
    const n = unit();
    const host_page: u64 = std.heap.pageSize();
    const id = try windows.create();
    try windows.mapPages(id, n, 2 * n, n, true);
    try testing.expect(machine.writable(id, host_page) and machine.writable(id, 2 * host_page));

    try windows.protectPages(id, n, n);
    try testing.expect(!machine.writable(id, host_page));
    try testing.expect(machine.writable(id, 2 * host_page));
    try windows.protectPages(id, 0, 0);
    try testing.expect(!machine.writable(id, 2 * host_page));
    // The others are there still, where the host can do that. Nothing is where nothing was.
    if (builtin.os.tag == .linux) try testing.expect(machine.has(id, host_page) and machine.has(id, 2 * host_page));
    try testing.expect(!machine.has(id, 0) and !machine.writable(id, 0));

    try windows.mapPages(id, n, n, n, true);
    try testing.expect(machine.writable(id, host_page));
    try testing.expectError(error.BadRange, windows.protectPages(id, len / page_size, n));
    try testing.expectError(error.NoSuchWindow, windows.protectPages(id + 1, 0, 0));
}

test "an address belongs to one window" {
    var machine: TestMachine = undefined;
    try machine.init();
    defer machine.deinit();
    const windows = &machine.windows;
    const a = try windows.get(try windows.create());
    const b = try windows.get(try windows.create());
    for ([_]*Window{ a, b }, [_]*Window{ b, a }) |mine, other| for ([_]u64{ 0, 4097, len - 1, len, reach - 1 }) |offset| {
        const address = mine.base.raw + offset;
        try testing.expectEqual(offset, mine.offsetOf(address));
        try testing.expectEqual(null, other.offsetOf(address));
    };
    try testing.expectEqual(null, a.offsetOf(0));
    try testing.expectEqual(null, a.offsetOf(a.base.raw - 1));
    try testing.expectEqual(@as(*anyopaque, @ptrFromInt(a.base.raw)), a.memory);
}

test "a window that was empty once is not taken for an empty one" {
    var machine: TestMachine = undefined;
    try machine.init();
    defer machine.deinit();
    const windows = &machine.windows;
    const host_page: u64 = std.heap.pageSize();
    const id = try windows.create();
    try windows.mapPages(id, 0, 2 * unit(), 0, true);
    try windows.clearPages(id, 0, 0);
    try windows.mapPages(id, unit(), unit(), 0, true);
    try windows.destroy(id);
    try testing.expectEqual(id, try windows.create());
    try testing.expect(!machine.has(id, host_page));
}

test "a program can only get memory of the guest" {
    var machine: TestMachine = undefined;
    try machine.init();
    defer machine.deinit();
    const windows = &machine.windows;
    const n = unit();
    const pages = TestMachine.ram_len / page_size;
    const disk = TestMachine.disk_start / page_size;
    const id = try windows.create();
    try windows.mapPages(id, 0, pages, 0, true);
    try windows.mapPages(id, 0, pages, disk, false);
    // Beyond the RAM, and what is not the program's to write.
    try testing.expectError(error.BadRange, windows.mapPages(id, 0, pages + n, 0, true));
    try testing.expectError(error.BadRange, windows.mapPages(id, 0, n, pages, true));
    try testing.expectError(error.BadRange, windows.mapPages(id, 0, n, disk + pages, false));
    try testing.expectError(error.BadRange, windows.mapPages(id, 0, n, std.math.maxInt(u32), false));
    try testing.expectError(error.BadRange, windows.mapPages(id, 0, n, disk, true));
    // Beyond the window.
    try windows.mapPages(id, len / page_size - n, n, 0, true);
    try testing.expectError(error.BadRange, windows.mapPages(id, len / page_size - n, 2 * n, 0, true));
    try testing.expectError(error.BadRange, windows.mapPages(id, 0, 0, 0, true));
    try testing.expectError(error.BadRange, windows.clearPages(id, std.math.maxInt(u32), std.math.maxInt(u32)));
    // Not all of a page of the host's.
    if (n > 1) {
        try testing.expectError(error.BadRange, windows.mapPages(id, 1, n, 0, true));
        try testing.expectError(error.BadRange, windows.mapPages(id, 0, n + 1, 0, true));
        try testing.expectError(error.BadRange, windows.mapPages(id, 0, n, 1, true));
    }
    // Other windows than there are.
    for ([_]u32{ 0, id + 1, max, std.math.maxInt(u32) }) |none| {
        try testing.expectError(error.NoSuchWindow, windows.mapPages(none, 0, n, 0, true));
        try testing.expectError(error.NoSuchWindow, windows.clearPages(none, 0, n));
        try testing.expectError(error.NoSuchWindow, windows.destroy(none));
    }
    try windows.destroy(id);
    try testing.expectError(error.NoSuchWindow, windows.destroy(id));
}
