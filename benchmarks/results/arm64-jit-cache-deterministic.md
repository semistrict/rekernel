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

### Final-Round Results

| Variant | Binary Size | Wall Time (Idle) | Cache Hits / Misses | Hit Rate | `steps` | `vtime_ns` | Guest Checksum | Determinism Verified |
|---|---:|---:|---:|---:|---:|---:|---|---|
| **ARM64 PG17 `--no-jit` (`O3+LTO`)** | `35.80 MiB` | `13.11 s` | `0 / 0` (interp) | — | `26,946` | `39,698,619,800` | `100000\|167053` | Exact match to Baked JIT |
| **ARM64 PG17 Baked JIT (`O3+LTO+PGO`, `seed=42`)** | `38.09 MiB` (`2,596` blks) | **`8.74 s`** (`7.32 s` warm) | **`3,051 / 0`** | **`100.00%`** | **`26,946`** | **`39,698,619,800`** | **`100000\|167053`** | Bit-exact `REKERNEL_DET_HASH` across runs & load (`ae30eb82...`) |
| **ARM64 PG17 Baked JIT (`O3+LTO+PGO`, unseen `seed=999`)** | `38.09 MiB` (`2,596` blks) | **`7.32 s`** | **`3,003 / 47`** | **`98.46%`** | — | `39,687,940,000` | `100000\|26726` | Zero re-seal on unseen seed |
| **ARM64 PG17 Baked JIT (`O3+LTO+PGO`, unseen `seed=1337`)** | `38.09 MiB` (`2,596` blks) | **`7.41 s`** | **`2,990 / 42`** | **`98.61%`** | — | `39,717,884,000` | `100000\|26395` | Zero re-seal on unseen seed |
| **Pure-Wasm64 PG17 (`O3+LTO+PGO`, 2-node cluster)** | `116.00 MiB` (incl. `72 MiB` initrd) | **`0.62 s`** (`622 ms`) | N/A (100% static Wasm64) | **`100%` AOT** | `25` (client) | `1,975,949,620` | `100000\|75391` | Bit-exact `REKERNEL_CLUSTER_HASH` (`bc431d0f...`) |

### Key Takeaways

- **Pure-Wasm64 vs ARM64-in-`kwemu`:** Compiling PostgreSQL directly to pure-Wasm64
  (`0.62 s` end-to-end) is **`11.8×–14.1×` faster** than emulating unmodified ARM64
  PostgreSQL even with 100% AOT-cached JIT blocks (`7.32–8.74 s`), and **`21.1×`
  faster** than interpreted ARM64 (`13.11 s`) — because pure-Wasm64 skips ELF
  emulation, software MMU/TLB translation, and Alpine userspace boot entirely.
- **ARM64 JIT Cache Impact:** On unmodified ARM64 PostgreSQL (which includes full
  Linux boot + `initdb` + `pgbench` init + 2,500 txns), baking `2,596` canonicalized
  blocks with `O3 + LTO + PGO` cuts wall time by **`1.50×–1.79×`** (`13.11 s -> 7.32–8.74 s`)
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
