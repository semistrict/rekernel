# Deterministic ARM64 `kwemu` JIT Cache & ARM64 vs Pure-Wasm64 PostgreSQL 17.12

Evaluates `rekernel`'s content-addressed **`kw_host_jit` AOT compiled cache**
(`--jit-record` / `--jit-cache` / `--jit-cmd`, Wasm canonicalizer
`runtime/jit_canon.zig`, `cap_no_grow` single-block mode in `unkernel`, and
`icount`-invariant deterministic virtual time in `wabt/wasm2c`) under full
Wasm SFI + unconditional macOS Seatbelt / Linux `seccomp-bpf` (zero runtime
`PROT_EXEC` or `dlopen`).

## Architecture Highlights

1. **Zero-`PROT_EXEC` AOT JIT Cache (`src/jit_cache.zig` + `runtime/jit_canon.zig`):**
   - Guest ARM64 binaries (including dynamic JITs such as OpenJDK 17 HotSpot C2)
     compile hot basic blocks to Wasm inside `unkernel`'s `kwemu`.
   - On cache miss, a pre-sandbox recorder helper process writes canonicalized
     `.wasm` modules (with ephemeral `at` / `b.op` slot constants parameterized
     into exported globals `a0/o0..`) to `<cache_dir>/modules/<sha256>.wasm`.
   - `rekernel seal --jit-cache <dir> --opt O3 --lto --pgo-cmd ...` validates
     every module through `wasm2c`, compiles all baked JIT blocks with LLVM
     PGO + LTO alongside the kernel, and links a sorted binary-search table with
     256-bit Typed CFI checks.
2. **Exact `icount`-Invariant Determinism (`wabt/src/c-writer.cc` + `runtime/rekernel_host.zig`):**
   - Under `--deterministic-fuel`, `wasm2c` pauses Wasm fuel during `kw_run()`
     and `kwemu` maintenance functions (`kw_flush_tlb_*`, `kw_set_pgd`,
     `kw_cpu_init`, `kw_host_reset`), charging `det.vtime_ns` and quantum fuel
     by exact retired guest ARM64 instructions (`cpu.icount`).
   - Result: Tier 0 interpreter (`--no-jit`) and Tier 1 baked JIT (`O3+LTO+PGO`)
     execute with **identical `steps`, nanosecond-exact identical `vtime_ns`,
     byte-for-byte identical guest output, and `misses = 0` (100.00% cache hit
     rate)** on the very first replay.
   - Disabling guest PIE ASLR (`norandmaps`) keeps PIE virtual load addresses
     invariant across simulation seeds so unseen seeds (`--seed 999`, `--seed 1337`)
     achieve **98.5–98.6% cache hit rates** with zero re-sealing.

---

## 1. PostgreSQL 17.12 Deterministic `pgbench`: ARM64 (`kwemu` + Baked JIT) vs Pure-Wasm64

- **Host:** macOS `arm64` (Apple Silicon), full Wasm SFI + Seatbelt sandbox.
- **Workload:** PostgreSQL 17.12 (`scale=1`, `100,000` rows init, `2,000` SELECT-only
  txns, `500` TPC-B read-write txns, deterministic checksum query), `--deterministic --seed 42`.
- **ARM64 Guest:** Alpine 3.21 `aarch64` ext4 (`pg-arm64.ext4`, unmodified upstream
  `postgres` 17.12 + `pgbench` ARM64 ELF binaries, `norandmaps`, `--cpus 1`).
- **Pure-Wasm64 Guest:** Nix-built `wasm64-unknown-linux-musl` PostgreSQL 17.12
  (`O3 + LTO + PGO`, `--deterministic-fuel`) + deterministic Wasm64 `pgbench`
  client over 2-node `rekernel cluster` (`--lookahead-ns 100000`, `16,527` virtual TCP events).

### Final-Round Results (3-Way Deterministic PostgreSQL 17.12 Comparison)

| Variant | Binary Size | Wall Time | Ratio vs Pure-Wasm64 | Speedup vs `kwemu` JIT | Cache Hit Rate | `SELECT_2000` (vtps) | `TPCB_RW_500` (vtps) | Guest Checksum | Determinism Verified |
|---|---:|---:|---:|---:|---:|---:|---:|---|---|
| **ARM64 PG17 `kwemu --no-jit` (`O3+LTO`)** | `35.80 MiB` | `13.11 s` | `22.5×` | `0.56×` | — (interp) | — | — | `100000\|167053` | Exact match to Baked JIT |
| **ARM64 PG17 `kwemu` Baked JIT (`O3+LTO+PGO`, `seed=42`)** | `38.09 MiB` (`2,596` blks) | `7.32–8.74 s` | `12.6×–15.0×` | `1.00×` | **`100.00%`** (`3,051/0`) | — | — | `100000\|167053` | Bit-exact `REKERNEL_DET_HASH` (`ae30eb82...`) |
| **ARM64 PG17 `kwemu` Baked JIT (unseen `seed=999` / `1337`)** | `38.09 MiB` | `7.32–7.41 s` | `12.6×` | `1.00×` | **`98.5–98.6%`** | — | — | `100000\|26726` | Zero re-seal on unseen seeds |
| **ARM64 PG17 Static `a64_aot` (`-O1`, baseline)** | `249.52 MiB` | `1.35 s` (`1,349 ms`) | `2.32×` | **`5.4×–6.5×`** | **`100%` Static AOT** | `469.3` | `67.5` | `100000\|75391` | Bit-exact `REKERNEL_CLUSTER_HASH` (`7240d724...`) |
| **ARM64 PG17 Static `a64_aot` (`O3+LTO+PGO`, `seed=42`)** | `198.84 MiB` (incl. `72 MiB` initrd) | **`1.18 s`** (`1,184 ms` warm / `1,249 ms` cold) | **`2.03×`** | **`6.2×–7.4×`** (`11.1×` vs interp) | **`100%` Static AOT** (`0` misses) | **`469.6`** (`96.0%`) | **`67.6`** (`96.6%`) | **`100000\|75391`** | Bit-exact `REKERNEL_CLUSTER_HASH` (`f1120b2b...`) across all runs |
| **ARM64 PG17 Static `a64_aot` (`O3+LTO+PGO`, unseen `seed=999`)** | `198.84 MiB` | **`1.17 s`** (`1,174 ms`) | **`2.02×`** | **`6.2×–7.4×`** | **`100%` Static AOT** (`0` misses) | **`469.6`** | **`67.6`** | **`100000\|75391`** | Bit-exact `REKERNEL_CLUSTER_HASH` (`14e2fd0f...`), zero re-seal |
| **Pure-Wasm64 PG17 (`O3+LTO+PGO`, 2-node cluster)** | `116.00 MiB` (incl. `72 MiB` initrd) | **`0.58 s`** (`582 ms` warm / `617–708 ms` cold) | **`1.00×`** | **`12.6×–15.0×`** (`22.5×` vs interp) | **`100%` Static AOT** | `489.2` | `70.0` | `100000\|75391` | Bit-exact `REKERNEL_CLUSTER_HASH` (`3074e7cc...`) |

### Key Takeaways

- **Whole-Function Static ARM64 -> Wasm64 AOT (`rekernel seal --arm64-app`) vs `kwemu`:**
  Lifting static-PIE `aarch64-linux-musl` PostgreSQL 17.12 directly to Wasm64 via `a64_aot` (direct `BL` calls, 2,048-entry O(1) indirect-call dispatch cache, inline `MOVI #0`/128-bit bitwise ops, 4,096-insn regions, 14 GiB `MAP_PRIVATE` COW arena, direct in-process `kw_uk_syscall` + table-0 Unix signal trampoline, zero `kwemu` / zero software MMU) cuts deterministic ARM64 PostgreSQL wall time from **`7.32–8.74 s` down to `1.17–1.18 s`** (**`6.2×–7.4×` faster than `kwemu` Baked JIT, `11.1×` faster than `kwemu --no-jit`**) — closing the gap to hand-compiled Pure-Wasm64 (`0.58 s` warm) to just **`2.0×`** wall time (`96%+` of Pure-Wasm64 virtual TPS), with **zero cache misses even on unseen simulation seeds (`seed=999`)** and identical SQL checksum (`100000|75391`).
- **Pure-Wasm64 vs ARM64-in-`kwemu`:** Compiling PostgreSQL directly to pure-Wasm64
  (`0.58–0.62 s` end-to-end) is **`12.6×–15.0×` faster** than emulating unmodified ARM64
  PostgreSQL in `kwemu` (`7.32–8.74 s`), and **`22.5×` faster** than interpreted ARM64
  (`13.11 s`) — because pure-Wasm64 skips ELF emulation, software MMU/TLB translation,
  and Alpine userspace boot entirely.
- **ARM64 JIT Cache Impact:** On unmodified dynamic ARM64 ELFs (or guest JITs like Java C2)
  running inside full Alpine Linux + `kwemu`, baking `2,596` canonicalized blocks with
  `O3 + LTO + PGO` cuts wall time by **`1.50×–1.79×`** (`13.11 s -> 7.32–8.74 s`)
  with **`0` cache misses** on repeated runs and **`98.5%+` hits** on unseen seeds.
- **100% Cache-State-Invariant Determinism:** `--no-jit` and `Baked JIT + O3 + LTO + PGO`
  agree on the exact `steps` (`26,946`), exact `vtime_ns` (`39,698,619,800 ns`),
  exact kernel poweroff timestamp (`[ 39.694044]`), exact virtual TPS
  (`SELECT 960.004762`, `TPC-B RW 150.817779`), and byte-for-byte identical stdout.

---

## 2. Java (ARM64 OpenJDK 17 HotSpot C2 JIT) in Deterministic Mode

Demonstrates caching **runtime-generated ARM64 machine code from a guest JIT**
(OpenJDK 17 Tier-4 C2 compiling `Bench::mixLoop`, `Bench::sieve`, `Bench::fpDot`)
with zero host `PROT_EXEC` and bit-exact deterministic replay.

- **Guest:** Alpine 3.21 `aarch64` ext4 (`java-arm64.ext4`, OpenJDK 17 + `Bench.class`),
  `1,065` canonicalized blocks baked via 1-step `--jit-cmd` (`57.34 MiB`).

| Workload (`Bench.java`, `--deterministic --seed 42`) | `--no-jit` Wall | Baked JIT Wall | Speedup (Wall) | Steady-State Compute Speedup | Determinism |
|---|---:|---:|---:|---:|---|
| `rounds=80` | `2.39 s` | **`1.64 s`** | `1.46×` | `4.3×` | Bit-exact `REKERNEL_DET_HASH` (`2cd06eb0...`) |
| `rounds=400` | `5.48 s` | **`1.91 s`** | `2.87×` | **`11.4×`** (compute delta) | Unseen `--seed 999`: `1.93 s`, `254` hits |
| `rounds=2000` (steady-state C2 hot loop) | `20.51 s` | **`3.52 s`** | **`5.83×`** | **`~10×`** (`13.5×` fewer fuel steps) | Bit-exact replay verified |
