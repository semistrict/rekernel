// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Machines that run the same way each time: nothing of the host decides what happens in them. Of
// their CPUs, one runs at a time, and the code counts what it does (`wasm2c --deterministic-fuel`),
// so that its turn ends at the same place always. Programs with address spaces of their own count for
// themselves (src/wasm_task.zig), and the turn ends when they call the kernel. schedule.zig says which
// CPU is next, and what time it is. What is random for the guest comes from a number, and there are no
// devices with anything of the host behind them, but for the other machines of a cluster, which keep to
// the same time.

const std = @import("std");
const c = std.c;
const cfg = @import("uk_cfg");
const abi = @import("abi.zig");
const cluster_wire = @import("cluster_wire.zig");
const cluster_node = @import("cluster_node.zig");
const futex = @import("futex.zig");
const machine_zig = @import("machine.zig");
const Options = @import("options.zig").Replay;
const report = @import("report.zig");
const schedule_zig = @import("schedule.zig");
const wasm2c = @import("wasm2c.zig");
const Cpu = machine_zig.Cpu;
const Machine = machine_zig.Machine;
const Schedule = schedule_zig.Schedule;

/// Of a machine that nothing goes on in any more, because all of it waits.
const exit_stuck = 253;

pub const hooks: wasm2c.Waits = .{ .wait32 = &wait32, .wait64 = &wait64, .notify = &notify };

/// Only the CPU whose turn it is uses it, and once the machine has ended whoever ran it.
pub const Replay = struct {
    options: Options,
    schedule: Schedule,
    cluster: ?*cluster_node.ClusterNode,
    /// 1 when it is that CPU's turn.
    turns: [abi.max_cpus]u32 = @splat(0),

    pub fn init(options: Options, cluster: ?*cluster_node.ClusterNode) Replay {
        var its = options;
        if (cluster) |it| {
            const hello = &it.hello;
            its.schedule = .{ .seed = hello.seed, .order = hello.schedule, .quantum = hello.fuel_quantum, .unit_ns = hello.fuel_ns };
            its.epoch_seconds = hello.epoch_seconds;
            its.verify_hash = its.verify_hash or hello.verify_hash != 0;
        }
        return .{ .options = its, .schedule = .init(its.schedule), .cluster = cluster };
    }

    // ---- CPUs ----

    /// CPU `id` is about to exist.
    pub fn add(self: *Replay, id: u32) void {
        self.schedule.add(id);
        // The first one starts the others.
        if (id == 0) self.turns[0] = 1;
    }
    pub fn remove(self: *Replay, id: u32) void {
        self.schedule.remove(id);
    }

    /// This thread is a CPU from here on.
    pub fn begin(self: *Replay, cpu: *Cpu) void {
        wasm2c.setFuelHandler(&endTurn);
        self.waitForTurn(cpu.id);
        self.arm(cpu.id);
    }

    /// Time passes for what the CPU has done.
    pub fn charge(self: *Replay, cpu: *Cpu) void {
        self.schedule.charge(cpu.id, wasm2c.fuel().*);
        self.arm(cpu.id);
    }

    fn arm(self: *Replay, id: u32) void {
        wasm2c.fuel().* = @intCast(self.schedule.cpus[id].units);
    }

    /// Others may run now. Until it is this CPU's turn again.
    fn pass(self: *Replay, cpu: *Cpu) void {
        const next = while (true) {
            self.receive(cpu);
            if (self.schedule.pick(cpu.id)) |id| break id;
            self.passTime(cpu);
        };
        if (next != cpu.id) {
            @atomicStore(u32, &self.turns[next], 1, .release);
            _ = futex.wake(&self.turns[next], 1, .process);
            self.waitForTurn(cpu.id);
        }
        self.arm(cpu.id);
    }

    fn waitForTurn(self: *Replay, id: u32) void {
        const turn = &self.turns[id];
        while (@atomicLoad(u32, turn, .acquire) == 0) _ = futex.wait(turn, 0, null, .process);
        @atomicStore(u32, turn, 0, .monotonic);
    }

    /// All CPUs wait: it is at once when the first of them goes on, or something arrives.
    fn passTime(self: *Replay, cpu: *Cpu) void {
        var until = self.schedule.nextTime();
        if (self.cluster) |cluster| {
            until = @min(until, cluster.nextArrival());
            if (until >= cluster.horizon) {
                cluster.sync(self.schedule.now, until) catch |err| leaveCluster(cpu, err);
                until = @min(until, cluster.nextArrival());
                if (until >= cluster.horizon) return;
            }
        }
        if (until == schedule_zig.never) {
            report.say("all CPUs wait, and nothing is left that would wake one", .{});
            cpu.leave(.{ .exited = exit_stuck });
        }
        self.schedule.passTo(until);
    }

    // ---- What the guest sees ----

    /// Nanoseconds since the start.
    pub fn time(self: *Replay) u64 {
        self.charge(machine_zig.currentCpu());
        return self.schedule.tell();
    }

    pub fn random(self: *Replay, buffer: []u8) void {
        self.schedule.random.fill(buffer);
    }

    pub fn yield(self: *Replay) void {
        const cpu = machine_zig.currentCpu();
        self.charge(cpu);
        self.pass(cpu);
    }

    /// As waits.wait(), for a word of any size.
    pub fn wait(self: *Replay, word: anytype, expected: @TypeOf(word.*), timeout_ns: ?u64) futex.Woken {
        const cpu = machine_zig.currentCpu();
        self.charge(cpu);
        if (@atomicLoad(@TypeOf(expected), word, .seq_cst) != expected) return .changed;
        if (timeout_ns == 0) return .timeout;
        self.schedule.wait(cpu.id, @intFromPtr(word), timeout_ns);
        self.pass(cpu);
        return self.schedule.cpus[cpu.id].woken;
    }

    pub fn wake(self: *Replay, word: *const u32, count: u32) u32 {
        return self.schedule.wake(@intFromPtr(word), count);
    }

    // ---- The other machines of a cluster ----

    pub fn send(self: *Replay, cpu: *Cpu, frame: []const u8) void {
        self.charge(cpu);
        self.cluster.?.send(self.schedule.now, frame) catch |err| leaveCluster(cpu, err);
    }

    /// The guest gets what has arrived. It does so between turns only: when that is known does not depend on the host.
    fn receive(self: *Replay, cpu: *Cpu) void {
        const cluster = self.cluster orelse return;
        const now = self.schedule.now;
        while (now >= cluster.horizon) cluster.sync(now, now) catch |err| leaveCluster(cpu, err);
        while (cluster.take(now)) |frame| cpu.machine.ethernet.?.deliver(cpu.machine, frame);
    }

    fn leaveCluster(cpu: *Cpu, err: cluster_node.Error) noreturn {
        // That all machines wait is for the other side to say.
        if (err == error.Gone) report.say("the cluster is gone", .{});
        cpu.leave(.{ .exited = exit_stuck });
    }

    // ---- What has become of the machine ----

    /// Of all that decides how it goes on, once nothing runs.
    pub fn hash(self: *const Replay, machine: *const Machine, exit_code: i32) [64]u8 {
        const schedule = &self.schedule;
        var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
        for ([_]u64{ schedule.now, schedule.turns, schedule.random.state, schedule.order.state }) |number| {
            hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, number)));
        }
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(i32, exit_code)));
        const page_size = 4096;
        const ram = machine.ram();
        var offset: usize = 0;
        while (offset < ram.len) : (offset += page_size) {
            const page: *align(8) const [page_size / 8]u64 = @ptrCast(@alignCast(ram[offset..][0..page_size]));
            if (std.mem.allEqual(u64, page, 0)) continue;
            hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, offset)));
            hasher.update(std.mem.asBytes(page));
        }
        return std.fmt.bytesToHex(hasher.finalResult(), .lower);
    }

    /// Say `name` and the hash. Scripts read it.
    pub fn printHash(self: *const Replay, comptime name: []const u8, machine: *const Machine, exit_code: i32) void {
        const schedule = &self.schedule;
        report.line(name ++ "={s} steps={d} vtime_ns={d} exit={d}", .{
            &self.hash(machine, exit_code), schedule.turns, schedule.now, exit_code,
        });
    }
};

/// The code of this thread has done what it had units for.
fn endTurn() callconv(.c) void {
    if (!machine_zig.isCpu()) {
        wasm2c.fuel().* = std.math.maxInt(i64);
        return;
    }
    const cpu = machine_zig.currentCpu();
    const self = cpu.machine.replay.?;
    self.schedule.charge(cpu.id, wasm2c.fuel().*);
    self.schedule.renew(cpu.id);
    self.arm(cpu.id);
    const every = self.options.keyframe_every;
    if (every > 0 and self.schedule.turns % every == 0) {
        self.printHash("REKERNEL_DET_KEYFRAME", cpu.machine, 0);
    }
    self.pass(cpu);
}

// ---- The instructions memory.atomic.wait32, .wait64 and .notify ----

fn wait32(memory: *wasm2c.Memory, address: u64, expected: u32, timeout_ns: i64) callconv(.c) u32 {
    return waitFor(wordAt(u32, memory, address), expected, timeout_ns);
}
fn wait64(memory: *wasm2c.Memory, address: u64, expected: u64, timeout_ns: i64) callconv(.c) u32 {
    return waitFor(wordAt(u64, memory, address), expected, timeout_ns);
}
fn waitFor(word: anytype, expected: @TypeOf(word.*), timeout_ns: i64) u32 {
    const self = replayOf() orelse return @backingInt(futex.Woken.timeout);
    return @backingInt(self.wait(word, expected, std.math.cast(u64, timeout_ns)));
}

fn notify(memory: *wasm2c.Memory, address: u64, count: u32) callconv(.c) u32 {
    const self = replayOf() orelse return 0;
    return self.wake(wordAt(u32, memory, address), count);
}

/// Null: this is no CPU, but makes one.
fn replayOf() ?*Replay {
    return if (machine_zig.isCpu()) machine_zig.currentCpu().machine.replay.? else null;
}

/// wasm2c's runtime looked at `address` before.
fn wordAt(comptime T: type, memory: *wasm2c.Memory, address: u64) *const T {
    return @ptrCast(@alignCast(memory.data() + address));
}
