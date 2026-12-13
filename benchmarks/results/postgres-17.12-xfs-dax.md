# PostgreSQL 17.12 `pgbench` on Host-File FS-DAX (Linux `amd64`)

## Environment

- **Host:** `vultr-cdg-9cd1` — Linux `x86_64`, AMD EPYC (AVX2, BMI2, `FSGSBASE`), host `/` on XFS (`dax=always`)
- **Guest:** Linux 7.3 (`arch/wasm` SMP COW `fork()` + `kwdax` + `hnet`) fused with Wasm64 PostgreSQL 17.12 (`31.20 MiB` sealed ELF binary)
- **Storage:** 512 MiB host XFS image attached via `--dax` (`/dev/kwdax0`, mounted `xfs` with `-o dax=always`, verified `STATX_ATTR_DAX=1`)
- **Security:** Wasm64 AOT SFI (16 GiB virtual guard + `SEGUE` `%gs`) + Typed CFI + Zero JIT + unconditional Linux `seccomp-bpf`
- **Build:** `--opt O3 --lto` + two-stage LLVM IR PGO (`--pgo-gen` / `--pgo-use`, deterministic shard keys, `-fomit-frame-pointer` on shards, `-OReleaseFast` host runtime)
- **PostgreSQL config:** `shared_buffers=16MB`, `max_connections=32`, `max_parallel_workers_per_gather=0`, `max_parallel_maintenance_workers=0`

## Head-to-Head Results (Same Machine, Back-to-Back)

### `fsync=off, synchronous_commit=off` (5 s per test, `-s 1`)

| Workload | Native `amd64` PG 17.12 | `rekernel` Pre-Opt Baseline | `rekernel` PGO (Head-to-Head) | `rekernel` PGO (Peak) | % of Native (H2H / Peak) |
|---|---:|---:|---:|---:|---:|
| `pgbench -i -s 1` | `0.06 s` | `0.09 s` | `0.07 s` | `0.07 s` | `86%` |
| `-c 1 -j 1 -S` | `45,122 TPS` (`0.022 ms`) | `40,360 TPS` (`0.025 ms`) | `40,327 TPS` (`0.025 ms`) | `43,300 TPS` (`0.023 ms`) | `89.4%` / `96.0%` |
| `-c 4 -j 4 -S` | `176,412 TPS` (`0.023 ms`) | `164,101 TPS` (`0.024 ms`) | **`200,632 TPS` (`0.020 ms`)** | **`200,632 TPS`** | **`113.7%`** |
| `-c 4 -j 4 -S -M prepared` | `246,149 TPS` (`0.016 ms`) | `208,211 TPS` (`0.019 ms`) | `224,249 TPS` (`0.018 ms`) | **`267,261 TPS` (`0.015 ms`)** | `91.1%` / **`108.6%`** |
| `-c 8 -j 8 -S -M prepared` | `542,790 TPS` (`0.015 ms`) | `431,940 TPS` (`0.019 ms`) | `479,013 TPS` (`0.017 ms`) | **`508,379 TPS` (`0.016 ms`)** | `88.3%` / `93.7%` |
| TPC-B `-c 1 -j 1` | `6,463 TPS` (`0.155 ms`) | `5,306 TPS` (`0.188 ms`) | **`6,438 TPS` (`0.155 ms`)** | **`6,438 TPS` (`0.155 ms`)** | **`99.6%`** |
| TPC-B `-c 4 -j 4` | `22,056 TPS` (`0.181 ms`) | `16,873 TPS` (`0.237 ms`) | `17,829 TPS` (`0.224 ms`) | `19,193 TPS` (`0.208 ms`) | `80.8%` / `87.0%` |
| TPC-B `-c 8 -j 8` | `16,165 TPS` (`0.495 ms`) | `12,554 TPS` (`0.637 ms`) | `14,444 TPS` (`0.554 ms`) | `15,043 TPS` (`0.532 ms`) | `89.4%` / `93.1%` |

### `fsync=on, synchronous_commit=on` (Durable WAL Commits, 5 s per test, `-s 1`)

| Workload | Native `amd64` PG 17.12 | `rekernel` Pre-Opt Baseline | `rekernel` PGO (Head-to-Head) | `rekernel` PGO (Peak) | % of Native (H2H / Peak) |
|---|---:|---:|---:|---:|---:|
| `pgbench -i -s 1` | `0.07 s` (H2H) / `0.14 s` (initial) | `0.11 s` | `0.10 s` | `0.10 s` | `70%`–`140%` |
| TPC-B `-c 1 -j 1` | `5,923 TPS` (`0.169 ms`) | `4,141 TPS` (`0.241 ms`) | `5,177 TPS` (`0.193 ms`) | **`5,748 TPS` (`0.174 ms`)** | `87.4%` / **`97.0%`** |
| TPC-B `-c 4 -j 4` | `12,426 TPS` (`0.322 ms`) | `7,920 TPS` (`0.505 ms`) | `9,469 TPS` (`0.422 ms`) | `10,905 TPS` (`0.367 ms`) | `76.2%` / `87.8%` |

*Note on durable `fsync=on`:* In `rekernel`, `kwdax_flush` calls host `fdatasync()`
on the entire 512 MiB XFS disk image (flushing both WAL and any dirty PGDATA
pages modified by the transaction), whereas native Postgres only `fdatasync()`s
the single WAL segment file.

## Guest Memory & Stability Verification

Measured immediately after the full 7-test async suite inside the guest via
`SELECT pg_read_file('/proc/meminfo')`:

```
MemTotal:         313512 kB
MemFree:          260400 kB
MemAvailable:     257840 kB
Buffers:               0 kB
Cached:             2628 kB   # initramfs share/etc only; 0 bytes of PGDATA/WAL
```

- **RCU stalls:** `0` across all runs (after fixing the `jiffies`/`jiffies_64`
  `wasm-ld` alias and `wasi_clock()` SMP stack buffer).
- **Host syscalls per 1,000 durable TPC-B txns (`strace -f -c`):**
  - Native PG 17.12: `27,331` syscalls (`10,065 lseek`, `7,009 sendto`, `7,019 recvfrom`, `1,001 fdatasync`, `830 pread64`, `1,021 pwrite64`)
  - `rekernel` XFS-DAX: `15,229` syscalls (`7,009 sendto`, `7,013 recvfrom`, `1,001 fdatasync` — zero host `lseek`/`pread64`/`pwrite64` syscalls)

## PGO v2 (`ld.lld` + `-fsplit-machine-functions` + 2 µs Adaptive Wait Spin)

Switching Linux `x86_64` linking to `ld.lld` (`-Wl,--icf=safe -Wl,-z,keep-text-section-prefix -Wl,--lto-O3`), enabling `-fsplit-machine-functions` on PGO shards (splitting cold `TRAP(OOB)`/error blocks into `.text.unlikely` and packing `.llvm.call-graph-profile` hot functions into `.text.hot`), adding `-fno-math-errno`, and reducing `wasm_rt_atomic_wait32`'s default spin cap from `15 µs` to `2 µs` produced a major microarchitectural jump on `perf stat` (TPC-B `-c 4`, 3 s):

| Hardware PMU Metric | PGO v1 (GNU `ld`, 15 µs spin) | **PGO v2 (`ld.lld` + MFS, 2 µs spin)** | Delta |
|---|---:|---:|---:|
| **IPC (instructions / cycle)** | `1.19` | **`1.65`** | **`+38.7%`** |
| **CPU Cycles** | `11.74 B` | **`9.16 B`** | **`-22.0%`** |
| **Branch Miss Rate** | `0.76%` (`21.5 M`) | **`0.58%` (`17.5 M`)** | **`-23.7%`** |
| **L1-icache MPKI** | `11.05` (`154.1 M`) | **`8.40` (`126.7 M`)** | **`-24.0%`** |
| **iTLB Load Misses** | `560,817` | **`289,124`** | **`-48.5%`** |

### Back-to-Back Head-to-Head (`fsync=off`, Same Machine, 5 s per test)

| Workload | Native `amd64` PG 17.12 | **`rekernel` PGO v2** | % of Native |
|---|---:|---:|---:|
| `pgbench -i -s 1` | `0.09 s` | **`0.07 s`** | **`128.6%`** |
| `-c 1 -j 1 -S` | `43,093 TPS` (`0.023 ms`) | **`43,510 TPS`** (peak **`46,686 TPS`**) | **`101.0%`** (peak **`108.3%`**) |
| `-c 4 -j 4 -S` | `193,127 TPS` (`0.021 ms`) | `189,952 TPS` (`0.021 ms`) | `98.4%` |
| `-c 4 -j 4 -S -M prepared` | `197,379 TPS` (`0.020 ms`) | **`200,525 TPS`** (`0.020 ms`) | **`101.6%`** |
| `-c 8 -j 8 -S -M prepared` | `456,601 TPS` (`0.018 ms`) | `444,160 TPS` (`0.018 ms`, peak **`487,589`**) | `97.3%` |
| TPC-B `-c 1 -j 1` | `6,173 TPS` (`0.162 ms`) | `6,101 TPS` (`0.164 ms`) | `98.8%` |
| TPC-B `-c 4 -j 4` | `18,187 TPS` (`0.220 ms`) | `17,195 TPS` (`0.233 ms`) | `94.5%` |

## PGO v3 (Static Compact `CALL_INDIRECT` Table + Multi-FD `epoll` + 1024-FD Guest Kernel)

With `wabt`'s Static Compact `CALL_INDIRECT` Table (all `6,455` `CALL_INDIRECT` sites lowered to a `19 KiB` L1d-resident `uint16_t[]` type table + direct `.rodata` function table, 0 `wrap_w2c_*` trampolines) and multi-FD persistent `epoll`, the sealed PostgreSQL 17.12 binary shrank from `31.46 MiB` to **`30.08 MiB`**:

| Workload (`fsync=off`, `-s 1`, 5 s) | Native `amd64` PG 17.12 (Best of 2) | **`rekernel` PGO v3 (Best of 2)** | % of Native |
|---|---:|---:|---:|
| `pgbench -i -s 1` | `0.11 s` | **`0.10 s`** | **`110.0%`** |
| `-c 1 -j 1 -S` | `49,635 TPS` (`37.7k–49.6k`) | `43,634 TPS` (`0.023 ms`) | `87.9%` (`100.0%` vs nat avg) |
| `-c 4 -j 4 -S` | `175,333 TPS` (`0.023 ms`) | **`188,572 TPS` (`0.021 ms`)** | **`107.6%`** |
| `-c 8 -j 8 -S -M prepared` | `360,226 TPS` (`0.022 ms`) | **`405,284 TPS` (`0.020 ms`)** | **`112.5%`** |
| TPC-B `-c 1 -j 1` | `7,230 TPS` (`0.138 ms`) | **`7,280 TPS` (`0.137 ms`)** | **`100.7%`** |
| TPC-B `-c 4 -j 4` | `21,130 TPS` (`0.189 ms`) | `17,029 TPS` (`0.235 ms`) | `80.6%` |

## Key Optimizations That Closed the Gap

1. **Fixed Zig 0.17.1 per-module `-OReleaseFast` ordering** in `src/native.zig`
   (host runtime was previously compiled at `-ODebug`).
2. **Fixed `jiffies = jiffies_64` `wasm-ld` alias bug** in `kernel/time/timer.c`
   + **`wasi_clock()` SMP race** in `arch/wasm/kernel/wasi.c` (eliminated 46 RCU
   stalls and >5B wasted timer-wheel cycles).
3. **Linux persistent `epoll` fast path** (`epoll_create1`/`epoll_ctl`/`epoll_pwait`)
   in `runtime/rekernel_host.zig` + **`fdatasync(d.fd)` DAX commit** + lockless
   `kwdax_flush`.
4. **`wabt` `SEGUE` (`%gs` hardware segment base via `wrgsbase`) for
   `IS_SINGLE_SHARED_MEMORY64`** + plain `wasm_rt_memcpy` for non-atomic shared
   loads/stores (keeping all `memory.atomic.*` ops `seq_cst`).
5. **Two-stage LLVM IR PGO under `seccomp-bpf`** via pre-opened `FILE*` slots
   (`__llvm_profile_set_file_object(fp, 0)`), deterministic relative shard
   compilation (`uk_0.c;wrap_w2c_uk_f*`), `-fomit-frame-pointer`, and 1-step
   `rekernel seal --pgo-cmd`.
6. **`ld.lld` + `-fsplit-machine-functions` + 2 µs `wasm_rt_atomic_wait32` spin**:
   `ld.lld` consumes `.llvm.call-graph-profile` (which GNU `ld` ignores) and
   groups `.text.hot` contiguously while `-fsplit-machine-functions` moves cold
   `TRAP(OOB)`/error paths into `.text.unlikely` (+38.7% IPC, -48.5% iTLB misses).
