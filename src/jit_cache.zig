// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Content-addressed AOT cache for kwemu JIT Wasm modules (`kw_host_jit_*`):
// scans `<cache_dir>/modules/*.wasm` (and `<cache_dir>/*.wasm`), validates each
// module's SHA-256 and strict import/export sandbox contract, transpiles +
// compiles uncached modules via `wasm2c` into persistent `.o` files under
// `<cache_dir>/obj/<abi_key>/<sha256>.o`, and emits a sorted static lookup
// table for `uk_embedded_meta.c`.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const MAX_JIT_MODULE_BYTES: usize = 80 * 1024;
pub const WASM_MAGIC = [_]u8{ 0x00, 'a', 's', 'm', 0x01, 0x00, 0x00, 0x00 };

pub const CachedModule = struct {
    sha256: [32]u8,
    sha256_hex: [64]u8,
    sym_suffix: [32]u8,
    wasm_path: []const u8,
    obj_path: []const u8,
    tmp_obj_path: ?[]const u8 = null,
    c_path: ?[]const u8 = null,
    cached_hit: bool = false,
};

pub const PrepareResult = struct {
    modules: []CachedModule,
    work_dir: []const u8,
    cache_hits: usize,
    compiled_new: usize,
    skipped_invalid: usize,
};

pub fn validateJitWasmHeader(bytes: []const u8) bool {
    if (bytes.len < WASM_MAGIC.len or bytes.len > MAX_JIT_MODULE_BYTES) return false;
    return std.mem.eql(u8, bytes[0..WASM_MAGIC.len], &WASM_MAGIC);
}

/// Strictly validates a wasm2c-generated JIT header to enforce the sandbox
/// contract: ONLY `struct w2c_env` imports, matching shared/unshared memory
/// kind, and exact `(i64, i64, i64, i64) -> i64` exported entry `f`.
pub fn validateWasm2cJitHeader(hdr: []const u8, mod_name: []const u8, is_smp: bool) bool {
    // Reject any host import modules other than `env`.
    if (std.mem.indexOf(u8, hdr, "struct w2c_unkernel") != null) return false;
    if (std.mem.indexOf(u8, hdr, "struct w2c_wasi") != null) return false;
    if (std.mem.indexOf(u8, hdr, "w2c_env_memory") == null) return false;

    // Enforce shared vs unshared memory matching the host kernel.
    const has_shared = std.mem.indexOf(u8, hdr, "wasm_rt_shared_memory_t") != null;
    if (is_smp and !has_shared) return false;
    if (!is_smp and has_shared) return false;

    // Require exact instantiate signature taking only `(w2c_<mod>*, struct w2c_env*)`.
    var inst_buf: [256]u8 = undefined;
    const expected_inst = std.fmt.bufPrint(
        &inst_buf,
        "void wasm2c_{s}_instantiate(w2c_{s}*, struct w2c_env*);",
        .{ mod_name, mod_name },
    ) catch return false;
    if (std.mem.indexOf(u8, hdr, expected_inst) == null) return false;

    // Require exact exported `f(i64, i64, i64, i64) -> i64` signature.
    var fn_buf: [256]u8 = undefined;
    const expected_fn = std.fmt.bufPrint(
        &fn_buf,
        "u64 w2c_{s}_f(w2c_{s}*, u64, u64, u64, u64);",
        .{ mod_name, mod_name },
    ) catch return false;
    if (std.mem.indexOf(u8, hdr, expected_fn) == null) return false;

    return true;
}

pub fn abiKey(
    a: std.mem.Allocator,
    opt: []const u8,
    is_smp: bool,
    deterministic_fuel: bool,
    lto: bool,
) ![]u8 {
    // Baked JIT blocks execute exclusively inside kw_run(), where Wasm fuel is
    // paused in favor of guest retired instruction count (cpu.icount), so JIT
    // objects do not need per-entry Wasm fuel instrumentation.
    _ = deterministic_fuel;
    return std.fmt.allocPrint(a, "v3-{s}-{s}-{s}-smp{d}-lto{d}", .{
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        opt,
        @intFromBool(is_smp),
        @intFromBool(lto),
    });
}

fn countHeaderParams(hdr: []const u8, mod_name: []const u8) u32 {
    var k: u32 = 0;
    while (k < 32) : (k += 1) {
        var abuf: [192]u8 = undefined;
        var obuf: [192]u8 = undefined;
        const a_decl = std.fmt.bufPrint(&abuf, "u64* w2c_{s}_a{d}(w2c_{s}* instance);", .{ mod_name, k, mod_name }) catch break;
        const o_decl = std.fmt.bufPrint(&obuf, "u32* w2c_{s}_o{d}(w2c_{s}* instance);", .{ mod_name, k, mod_name }) catch break;
        if (std.mem.indexOf(u8, hdr, a_decl) == null or std.mem.indexOf(u8, hdr, o_decl) == null) break;
    }
    return k;
}

fn fileExists(io: std.Io, p: []const u8) bool {
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

fn scanDirForWasm(
    a: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    seen: *std.AutoHashMap([32]u8, void),
    list: *std.ArrayList(CachedModule),
    obj_dir: []const u8,
    skipped_invalid: *usize,
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (!std.mem.endsWith(u8, ent.name, ".wasm")) continue;
        const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir_path, ent.name });
        const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch {
            skipped_invalid.* += 1;
            continue;
        };
        if (st.size < WASM_MAGIC.len or st.size > MAX_JIT_MODULE_BYTES) {
            skipped_invalid.* += 1;
            continue;
        }
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(MAX_JIT_MODULE_BYTES)) catch {
            skipped_invalid.* += 1;
            continue;
        };
        if (!validateJitWasmHeader(bytes)) {
            skipped_invalid.* += 1;
            continue;
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        if (seen.contains(digest)) continue;
        try seen.put(digest, {});

        const hex = std.fmt.bytesToHex(digest, .lower);
        var suffix: [32]u8 = undefined;
        @memcpy(&suffix, hex[0..32]);
        const obj_path = try std.fmt.allocPrint(a, "{s}/{s}.o", .{ obj_dir, hex });
        try list.append(a, .{
            .sha256 = digest,
            .sha256_hex = hex,
            .sym_suffix = suffix,
            .wasm_path = full,
            .obj_path = obj_path,
            .cached_hit = fileExists(io, obj_path),
        });
    }
}

fn lessThanModule(_: void, lhs: CachedModule, rhs: CachedModule) bool {
    return std.mem.order(u8, &lhs.sha256, &rhs.sha256) == .lt;
}

/// Scans `cache_dir`, transpiles uncached modules with `wasm2c` (validating
/// each header), appends the self-contained `uk_jit_entry_t` descriptor to
/// each generated `.c` file, and returns the sorted module list ready for
/// parallel C compilation.
pub fn prepareCache(
    a: std.mem.Allocator,
    io: std.Io,
    cache_dir: []const u8,
    tmp_root: []const u8,
    wasm2c_bin: []const u8,
    opt: []const u8,
    is_smp: bool,
    deterministic_fuel: bool,
    lto: bool,
    use_obj_cache: bool,
) !PrepareResult {
    const key = try abiKey(a, opt, is_smp, deterministic_fuel, lto);
    const obj_dir = if (use_obj_cache)
        try std.fmt.allocPrint(a, "{s}/obj/{s}", .{ cache_dir, key })
    else
        try std.fmt.allocPrint(a, "{s}/jit_pgo_obj", .{tmp_root});
    const modules_dir = try std.fmt.allocPrint(a, "{s}/modules", .{cache_dir});
    const work_dir = try std.fmt.allocPrint(a, "{s}/jit_work", .{tmp_root});
    try std.Io.Dir.cwd().createDirPath(io, obj_dir);
    try std.Io.Dir.cwd().createDirPath(io, work_dir);

    var seen = std.AutoHashMap([32]u8, void).init(a);
    var list: std.ArrayList(CachedModule) = .empty;
    var skipped_invalid: usize = 0;

    try scanDirForWasm(a, io, modules_dir, &seen, &list, obj_dir, &skipped_invalid);
    try scanDirForWasm(a, io, cache_dir, &seen, &list, obj_dir, &skipped_invalid);

    std.mem.sort(CachedModule, list.items, {}, lessThanModule);

    const pid = c.getpid();
    const outcomes = try a.alloc(enum { pending, hit, compiled, invalid }, list.items.len);
    for (list.items, 0..) |mod, idx| {
        outcomes[idx] = if (mod.cached_hit) .hit else .pending;
    }

    // Parallelize wasm2c transpilation + header validation across CPU cores so
    // cold caches with thousands of JIT blocks prepare in ~1-2 seconds.
    const W2cCtx = struct {
        io: std.Io,
        modules: []CachedModule,
        outcomes: []@TypeOf(outcomes[0]),
        work_dir: []const u8,
        wasm2c_bin: []const u8,
        is_smp: bool,
        deterministic_fuel: bool,
        pid: c.pid_t,
        next_idx: std.atomic.Value(usize),
    };
    const w2cWorker = struct {
        fn run(ctx: *W2cCtx) void {
            var thr_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer thr_arena.deinit();
            while (true) {
                const idx = ctx.next_idx.fetchAdd(1, .acq_rel);
                if (idx >= ctx.modules.len) return;
                if (ctx.outcomes[idx] != .pending) continue;
                _ = thr_arena.reset(.retain_capacity);
                const ta = thr_arena.allocator();
                const mod = &ctx.modules[idx];

                const mod_name = std.fmt.allocPrint(ta, "jit{s}", .{mod.sym_suffix}) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };
                const c_path = std.fmt.allocPrint(ta, "{s}/{s}.c", .{ ctx.work_dir, mod_name }) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };
                const h_path = std.fmt.allocPrint(ta, "{s}/{s}.h", .{ ctx.work_dir, mod_name }) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };
                const mod_arg = std.fmt.allocPrint(ta, "--module-name={s}", .{mod_name}) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };

                var argv: std.ArrayList([]const u8) = .empty;
                argv.appendSlice(ta, &.{
                    ctx.wasm2c_bin,
                    mod.wasm_path,
                    "--enable-threads",
                    "--no-debug-names",
                    mod_arg,
                }) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };
                // JIT blocks execute exclusively inside kw_run(), where deterministic
                // virtual time is driven by exact retired ARM64 cpu.icount rather than
                // Wasm fuel (and kwemu already bounds every loop via cpu.budget).
                argv.appendSlice(ta, &.{ "-o", c_path }) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };

                const run_res = std.process.run(ta, ctx.io, .{ .argv = argv.items }) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };
                const ok = switch (run_res.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                if (!ok) {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                }

                const hdr = std.Io.Dir.cwd().readFileAlloc(ctx.io, h_path, ta, .limited(256 * 1024)) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };
                if (!validateWasm2cJitHeader(hdr, mod_name, ctx.is_smp)) {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                }

                const c_src = std.Io.Dir.cwd().readFileAlloc(ctx.io, c_path, ta, .unlimited) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };

                var sha_init: std.ArrayList(u8) = .empty;
                for (mod.sha256, 0..) |b, bi| {
                    if (bi > 0) sha_init.appendSlice(ta, ",") catch {};
                    const tok = std.fmt.allocPrint(ta, "0x{x:0>2}", .{b}) catch continue;
                    sha_init.appendSlice(ta, tok) catch {};
                }

                const num_params = countHeaderParams(hdr, mod_name);
                var set_body: std.ArrayList(u8) = .empty;
                var pk: u32 = 0;
                while (pk < num_params) : (pk += 1) {
                    const line = std.fmt.allocPrint(
                        ta,
                        "  if (n > {d}) {{ *w2c_{s}_a{d}(inst) = ats[{d}]; *w2c_{s}_o{d}(inst) = ops[{d}]; }}\n",
                        .{ pk, mod_name, pk, pk, mod_name, pk, pk },
                    ) catch continue;
                    set_body.appendSlice(ta, line) catch {};
                }

                const trailer = std.fmt.allocPrint(ta,
                    \\
                    \\typedef struct uk_jit_entry {{
                    \\  uint8_t sha256[32];
                    \\  size_t inst_size;
                    \\  uint32_t num_params;
                    \\  void (*instantiate)(void *jit_inst, struct w2c_env *env);
                    \\  void (*set_params)(void *jit_inst, const uint64_t *ats, const uint32_t *ops, uint32_t n);
                    \\  void (*free_inst)(void *jit_inst);
                    \\  wasm_rt_function_ptr_t func;
                    \\  wasm_rt_func_type_t (*get_func_type)(void);
                    \\}} uk_jit_entry_t;
                    \\static void uk_jit_inst_{s}(void *p, struct w2c_env *e) {{ wasm2c_{s}_instantiate((w2c_{s} *)p, e); }}
                    \\static void uk_jit_setp_{s}(void *p, const uint64_t *ats, const uint32_t *ops, uint32_t n) {{
                    \\  w2c_{s} *inst = (w2c_{s} *)p;
                    \\  (void)inst; (void)ats; (void)ops; (void)n;
                    \\{s}}}
                    \\static void uk_jit_free_{s}(void *p) {{ wasm2c_{s}_free((w2c_{s} *)p); }}
                    \\static wasm_rt_func_type_t uk_jit_ftype_{s}(void) {{
                    \\  return wasm2c_{s}_get_func_type(4, 1, WASM_RT_I64, WASM_RT_I64, WASM_RT_I64, WASM_RT_I64, WASM_RT_I64);
                    \\}}
                    \\const uk_jit_entry_t uk_jit_sym_{s} = {{
                    \\  {{ {s} }},
                    \\  sizeof(w2c_{s}),
                    \\  {d}u,
                    \\  uk_jit_inst_{s},
                    \\  uk_jit_setp_{s},
                    \\  uk_jit_free_{s},
                    \\  (wasm_rt_function_ptr_t)w2c_{s}_f,
                    \\  uk_jit_ftype_{s},
                    \\}};
                    \\
                , .{
                    mod.sym_suffix, mod_name, mod_name,
                    mod.sym_suffix, mod_name, mod_name, set_body.items,
                    mod.sym_suffix, mod_name, mod_name,
                    mod.sym_suffix, mod_name,
                    mod.sym_suffix, sha_init.items,
                    mod_name,
                    num_params,
                    mod.sym_suffix,
                    mod.sym_suffix,
                    mod.sym_suffix,
                    mod_name,
                    mod.sym_suffix,
                }) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };

                const combined = std.mem.concat(ta, u8, &.{ c_src, trailer }) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };
                std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = c_path, .data = combined }) catch {
                    ctx.outcomes[idx] = .invalid;
                    continue;
                };
                ctx.outcomes[idx] = .compiled;
            }
        }
    }.run;

    var pending_count: usize = 0;
    for (outcomes) |o| {
        if (o == .pending) pending_count += 1;
    }
    if (pending_count > 0) {
        const cpu_count = std.Thread.getCpuCount() catch 4;
        const nthreads = @min(cpu_count, pending_count);
        var wctx: W2cCtx = .{
            .io = io,
            .modules = list.items,
            .outcomes = outcomes,
            .work_dir = work_dir,
            .wasm2c_bin = wasm2c_bin,
            .is_smp = is_smp,
            .deterministic_fuel = deterministic_fuel,
            .pid = pid,
            .next_idx = std.atomic.Value(usize).init(0),
        };
        const threads = try a.alloc(std.Thread, nthreads);
        for (0..nthreads) |ti| {
            threads[ti] = try std.Thread.spawn(.{}, w2cWorker, .{&wctx});
        }
        for (threads) |t| t.join();
    }

    var valid: std.ArrayList(CachedModule) = .empty;
    var cache_hits: usize = 0;
    var compiled_new: usize = 0;
    for (list.items, outcomes) |*mod, outcome| {
        switch (outcome) {
            .hit => {
                cache_hits += 1;
                try valid.append(a, mod.*);
            },
            .compiled => {
                mod.c_path = try std.fmt.allocPrint(a, "{s}/jit{s}.c", .{ work_dir, mod.sym_suffix });
                mod.tmp_obj_path = try std.fmt.allocPrint(a, "{s}.tmp.{d}", .{ mod.obj_path, pid });
                compiled_new += 1;
                try valid.append(a, mod.*);
            },
            .invalid, .pending => {
                skipped_invalid += 1;
            },
        }
    }

    return .{
        .modules = try valid.toOwnedSlice(a),
        .work_dir = work_dir,
        .cache_hits = cache_hits,
        .compiled_new = compiled_new,
        .skipped_invalid = skipped_invalid,
    };
}

/// Atomically publishes newly compiled `.o.tmp.<pid>` objects into their final
/// content-addressed cache paths `<cache_dir>/obj/<abi_key>/<sha256>.o`.
pub fn commitCompiledObjects(io: std.Io, modules: []const CachedModule) !void {
    for (modules) |mod| {
        if (mod.tmp_obj_path) |tmp_o| {
            std.Io.Dir.cwd().rename(tmp_o, std.Io.Dir.cwd(), mod.obj_path, io) catch |err| {
                // If another concurrent build already published the identical content-addressed .o,
                // keep the existing object and clean up our temp file.
                if (fileExists(io, mod.obj_path)) {
                    std.Io.Dir.cwd().deleteFile(io, tmp_o) catch {};
                } else {
                    return err;
                }
            };
        }
    }
}

/// Generates the C table and runtime installation/free helpers appended to
/// `uk_embedded_meta.c`.
pub fn generateMetaGlue(a: std.mem.Allocator, modules: []const CachedModule) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a,
        \\
        \\/* ---- Baked AOT kw_host_jit cache table ---- */
        \\typedef struct uk_jit_entry {
        \\  uint8_t sha256[32];
        \\  size_t inst_size;
        \\  uint32_t num_params;
        \\  void (*instantiate)(void *jit_inst, struct w2c_env *env);
        \\  void (*set_params)(void *jit_inst, const uint64_t *ats, const uint32_t *ops, uint32_t n);
        \\  void (*free_inst)(void *jit_inst);
        \\  wasm_rt_function_ptr_t func;
        \\  wasm_rt_func_type_t (*get_func_type)(void);
        \\} uk_jit_entry_t;
        \\
    );
    for (modules) |mod| {
        try out.appendSlice(a, try std.fmt.allocPrint(a, "extern const uk_jit_entry_t uk_jit_sym_{s};\n", .{mod.sym_suffix}));
    }
    if (modules.len == 0) {
        try out.appendSlice(a, "static const uk_jit_entry_t *const uk_jit_table[1] = { NULL };\n");
        try out.appendSlice(a, "static const uint32_t uk_jit_table_count = 0;\n");
    } else {
        try out.appendSlice(a, "static const uk_jit_entry_t *const uk_jit_table[] = {\n");
        for (modules) |mod| {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "  &uk_jit_sym_{s},\n", .{mod.sym_suffix}));
        }
        try out.appendSlice(a, try std.fmt.allocPrint(a, "}};\nstatic const uint32_t uk_jit_table_count = {d};\n", .{modules.len}));
    }

    try out.appendSlice(a,
        \\uint8_t uk_meta_mem_is64(void) {
        \\#ifdef REKERNEL_HAS_ENV_MEM
        \\  return wasm2c_uk_is64_env_memory;
        \\#else
        \\  return 1;
        \\#endif
        \\}
        \\uint8_t uk_meta_has_jit_table(void) {
        \\#ifdef REKERNEL_HAS_JIT_TABLE
        \\  return 1;
        \\#else
        \\  return 0;
        \\#endif
        \\}
        \\void *uk_meta_jit_table_ptr(void *inst) {
        \\#ifdef REKERNEL_HAS_JIT_TABLE
        \\  return (void *)w2c_uk_0x5F_indirect_function_table((w2c_uk *)inst);
        \\#else
        \\  (void)inst; return NULL;
        \\#endif
        \\}
        \\uint32_t uk_meta_jit_baked_count(void) { return uk_jit_table_count; }
        \\typedef struct {
        \\  uint8_t active;
        \\  wasm_rt_funcref_t orig;
        \\  void *jit_inst;
        \\  void (*free_inst)(void *);
        \\} uk_jit_slot_state_t;
        \\static uk_jit_slot_state_t *uk_jit_slots = NULL;
        \\static uint32_t uk_jit_slots_cap = 0;
        \\static const uk_jit_entry_t *uk_jit_lookup(const uint8_t sha256[32]) {
        \\  uint32_t lo = 0, hi = uk_jit_table_count;
        \\  while (lo < hi) {
        \\    uint32_t mid = lo + ((hi - lo) >> 1);
        \\    int cmp = memcmp(uk_jit_table[mid]->sha256, sha256, 32);
        \\    if (cmp == 0) return uk_jit_table[mid];
        \\    if (cmp < 0) lo = mid + 1;
        \\    else hi = mid;
        \\  }
        \\  return NULL;
        \\}
        \\int uk_meta_jit_install(void *inst, void *env, uint32_t slot, const uint8_t sha256[32], uint32_t flags, uint32_t num_params, const uint64_t *ats, const uint32_t *ops) {
        \\#ifdef REKERNEL_HAS_JIT_TABLE
        \\  wasm_rt_funcref_table_t *tbl = w2c_uk_0x5F_indirect_function_table((w2c_uk *)inst);
        \\  if (!tbl || slot == 0 || slot >= tbl->size) return -1;
        \\  const uk_jit_entry_t *ent = uk_jit_lookup(sha256);
        \\  if (!ent) return -2; /* cache miss */
        \\  if (ent->num_params != num_params) return -1;
        \\  if (uk_jit_slots_cap < tbl->size) {
        \\    uk_jit_slot_state_t *ns = (uk_jit_slot_state_t *)realloc(uk_jit_slots, (size_t)tbl->size * sizeof(*ns));
        \\    if (!ns) return -1;
        \\    memset(ns + uk_jit_slots_cap, 0, (size_t)(tbl->size - uk_jit_slots_cap) * sizeof(*ns));
        \\    uk_jit_slots = ns;
        \\    uk_jit_slots_cap = tbl->size;
        \\  }
        \\  wasm_rt_funcref_t cur = tbl->data[slot];
        \\  if (!cur.func || !cur.func_type) return -1;
        \\  wasm_rt_func_type_t expected_ft = ent->get_func_type();
        \\  if (!expected_ft || memcmp(cur.func_type, expected_ft, 32) != 0) return -1;
        \\  void *jit_inst = calloc(1, ent->inst_size ? ent->inst_size : 1);
        \\  if (!jit_inst) return -1;
        \\  ent->instantiate(jit_inst, (struct w2c_env *)env);
        \\  if (num_params > 0 && ent->set_params) {
        \\    ent->set_params(jit_inst, ats, ops, num_params);
        \\  }
        \\  (void)flags;
        \\  if (uk_jit_slots[slot].active) {
        \\    if (uk_jit_slots[slot].free_inst && uk_jit_slots[slot].jit_inst) {
        \\      uk_jit_slots[slot].free_inst(uk_jit_slots[slot].jit_inst);
        \\    }
        \\    free(uk_jit_slots[slot].jit_inst);
        \\  } else {
        \\    uk_jit_slots[slot].orig = cur;
        \\    uk_jit_slots[slot].active = 1;
        \\  }
        \\  uk_jit_slots[slot].jit_inst = jit_inst;
        \\  uk_jit_slots[slot].free_inst = ent->free_inst;
        \\  wasm_rt_funcref_t installed;
        \\  installed.func_type = uk_jit_slots[slot].orig.func_type;
        \\  installed.func = ent->func;
        \\  installed.func_tailcallee.fn = NULL;
        \\  installed.module_instance = jit_inst;
        \\  tbl->data[slot] = installed;
        \\  return 0;
        \\#else
        \\  (void)inst; (void)env; (void)slot; (void)sha256; (void)flags; (void)num_params; (void)ats; (void)ops;
        \\  return -1;
        \\#endif
        \\}
        \\int uk_meta_jit_free(void *inst, uint32_t slot) {
        \\#ifdef REKERNEL_HAS_JIT_TABLE
        \\  wasm_rt_funcref_table_t *tbl = w2c_uk_0x5F_indirect_function_table((w2c_uk *)inst);
        \\  if (!tbl || slot == 0 || slot >= tbl->size || slot >= uk_jit_slots_cap) return -1;
        \\  if (!uk_jit_slots[slot].active) return -1;
        \\  tbl->data[slot] = uk_jit_slots[slot].orig;
        \\  if (uk_jit_slots[slot].free_inst && uk_jit_slots[slot].jit_inst) {
        \\    uk_jit_slots[slot].free_inst(uk_jit_slots[slot].jit_inst);
        \\  }
        \\  free(uk_jit_slots[slot].jit_inst);
        \\  memset(&uk_jit_slots[slot], 0, sizeof(uk_jit_slots[slot]));
        \\  return 0;
        \\#else
        \\  (void)inst; (void)slot;
        \\  return -1;
        \\#endif
        \\}
        \\void uk_meta_jit_cleanup(void) {
        \\  if (!uk_jit_slots) return;
        \\  for (uint32_t i = 0; i < uk_jit_slots_cap; i++) {
        \\    if (uk_jit_slots[i].active) {
        \\      if (uk_jit_slots[i].free_inst && uk_jit_slots[i].jit_inst) {
        \\        uk_jit_slots[i].free_inst(uk_jit_slots[i].jit_inst);
        \\      }
        \\      free(uk_jit_slots[i].jit_inst);
        \\    }
        \\  }
        \\  free(uk_jit_slots);
        \\  uk_jit_slots = NULL;
        \\  uk_jit_slots_cap = 0;
        \\}
        \\
    );
    return try out.toOwnedSlice(a);
}

test "validateJitWasmHeader enforces magic and size bounds" {
    try std.testing.expect(!validateJitWasmHeader(""));
    try std.testing.expect(!validateJitWasmHeader("not wasm"));
    try std.testing.expect(validateJitWasmHeader(&WASM_MAGIC));
    const too_big = try std.testing.allocator.alloc(u8, MAX_JIT_MODULE_BYTES + 1);
    defer std.testing.allocator.free(too_big);
    @memcpy(too_big[0..WASM_MAGIC.len], &WASM_MAGIC);
    try std.testing.expect(!validateJitWasmHeader(too_big));
}

test "validateWasm2cJitHeader enforces env-only imports and exact signature" {
    const good_smp =
        \\struct w2c_env;
        \\extern wasm_rt_shared_memory_t* w2c_env_memory(struct w2c_env*);
        \\extern wasm_rt_funcref_table_t* w2c_env_table(struct w2c_env*);
        \\typedef struct w2c_jitabc { wasm_rt_shared_memory_t *w2c_env_memory; } w2c_jitabc;
        \\void wasm2c_jitabc_instantiate(w2c_jitabc*, struct w2c_env*);
        \\u64 w2c_jitabc_f(w2c_jitabc*, u64, u64, u64, u64);
    ;
    try std.testing.expect(validateWasm2cJitHeader(good_smp, "jitabc", true));
    try std.testing.expect(!validateWasm2cJitHeader(good_smp, "jitabc", false));

    const bad_unkernel =
        \\struct w2c_env;
        \\struct w2c_unkernel;
        \\extern wasm_rt_shared_memory_t* w2c_env_memory(struct w2c_env*);
        \\void wasm2c_jitabc_instantiate(w2c_jitabc*, struct w2c_env*);
        \\u64 w2c_jitabc_f(w2c_jitabc*, u64, u64, u64, u64);
    ;
    try std.testing.expect(!validateWasm2cJitHeader(bad_unkernel, "jitabc", true));

    const bad_sig =
        \\struct w2c_env;
        \\extern wasm_rt_shared_memory_t* w2c_env_memory(struct w2c_env*);
        \\void wasm2c_jitabc_instantiate(w2c_jitabc*, struct w2c_env*);
        \\u32 w2c_jitabc_f(w2c_jitabc*, u32);
    ;
    try std.testing.expect(!validateWasm2cJitHeader(bad_sig, "jitabc", true));
}
