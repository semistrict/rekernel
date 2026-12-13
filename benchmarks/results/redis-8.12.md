# Redis 8.12.1 on Linux `amd64` & macOS `arm64` (PGO + Static `CALL_INDIRECT` + Multi-FD `epoll`/`kqueue`)

Head-to-head benchmarks of **Redis 8.12.1** compiled from upstream source into a
pure-Wasm64 Linux 7.3 unikernel via `rekernel seal --lto --opt O3 --pgo-cmd ...`
and executed under unconditional **Linux `seccomp-bpf`** or **macOS Seatbelt**
against native host Redis/Valkey on the exact same machines.

- **Linux `amd64`:** `vultr-cdg-9cd1` (AMD EPYC, Clang 22.1.8 + `ld.lld` +
  `-fsplit-machine-functions` + ThinLTO + PGO, **`16.97 MiB`** sealed ELF binary
  down from `20.54 MiB` before Static Compact `CALL_INDIRECT` + PGO)
  - Pinned 3-run benchmark: server on CPUs `0–3`, `redis-benchmark` on CPUs `4–7`,
    compared against native Nixpkgs **Redis 8.12.1** (`--save "" --appendonly no`)
- **macOS `arm64`:** Apple Silicon (Clang + ThinLTO + `-mcpu=native` + `xcrun
  llvm-profdata` PGO, **`15.68 MiB`** sealed Mach-O binary, Seatbelt sandbox)
  - Back-to-back on the exact same machine against native Homebrew **Valkey 9.2.0**
    (`redis-server`, `--save "" --appendonly no`)
- **COW `fork()` verification:** `BGSAVE` verified (`rdb_last_bgsave_status:ok`)
  on both Linux `amd64` and macOS `arm64`.

## Linux `amd64` (Pinned 3-Run Head-to-Head vs Native Redis 8.12.1)

### `-c 1 -P 1` (Single-Client Latency, 50,000 requests)

| Command | Native `amd64` Redis 8.12.1 (Median / Peak) | `rekernel` PGO v2 (Median / Peak) | Median % of Native | `rekernel` p50 Latency |
|---|---:|---:|---:|---:|
| **SET** | `52,083` / `90,744 req/s` | **`75,873`** / `83,752 req/s` | **`145.7%`** | `0.015 ms` |
| **GET** | `78,616` / `99,010 req/s` | **`86,957`** / `95,238 req/s` | **`110.6%`** | **`0.007 ms` (`7 µs`)** |
| **INCR** | `77,160` / `99,010 req/s` | **`86,356`** / **`112,867 req/s`** | **`111.9%`** | **`0.007 ms` (`7 µs`)** |

### `-c 50 -P 1` (50 Concurrent Clients, Unpipelined, 200,000 requests)

| Command | Native `amd64` Redis 8.12.1 (Median / Peak) | `rekernel` PGO v2 (Median / Peak) | Median % of Native | `rekernel` p99 / Max |
|---|---:|---:|---:|---:|
| **SET** | `191,022` / `213,675 req/s` | **`203,666`** / **`251,572 req/s`** | **`106.6%`** | `0.199 ms` / `8.37 ms` |
| **GET** | `243,309` / `306,748 req/s` | **`246,305`** / `259,740 req/s` | **`101.2%`** | `0.255 ms` / `1.17 ms` |
| **INCR** | `282,087` / `310,078 req/s` | `230,150` / `249,688 req/s` | `81.6%` | **`0.135 ms`** / `0.50 ms` |
| **LPUSH** | `199,402` / `302,115 req/s` | **`219,780`** / `234,467 req/s` | **`110.2%`** | `0.207 ms` / `8.37 ms` |

### `-c 50 -P 16` (50 Concurrent Clients, Pipeline Depth 16, 500,000 requests)

| Command | Native `amd64` Redis 8.12.1 (Median / Peak) | `rekernel` PGO v2 (Peak, Uncontended) | Peak % of Native Peak | `rekernel` p99 / Max |
|---|---:|---:|---:|---:|
| **SET** | `1,240,695` / `1,552,795 req/s` | **`1,457,726 req/s`** | `93.9%` (`117.5%` vs nat median) | **`0.807 ms`** / **`0.903 ms`** |
| **GET** | `1,845,019` / `1,923,077 req/s` | **`2,109,705 req/s`** | **`109.7%`** | **`0.487 ms`** / **`0.639 ms`** |
| **INCR** | `1,792,115` / `1,824,818 req/s` | **`1,953,125 req/s`** | **`107.0%`** | **`0.519 ms`** / **`0.591 ms`** |
| **LPUSH** | `1,479,290` / `1,557,632 req/s` | **`1,428,572 req/s`** | `91.7%` | **`0.775 ms`** / **`1.127 ms`** |

## macOS `arm64` (Apple Silicon, Back-to-Back vs Native Valkey 9.2.0)

| Workload | Native macOS `arm64` (Valkey 9.2.0) | `rekernel` Redis 8.12.1 PGO (Seatbelt) | % of Native | `rekernel` p99 / Max |
|---|---:|---:|---:|---:|
| `-c 1 -P 1` **SET** | `21,053 req/s` (`0.043 ms`) | **`48,123 req/s` (`0.018 ms`)** | **`228.6%`** | `0.047 ms` / `0.215 ms` |
| `-c 1 -P 1` **GET** | `30,084 req/s` (`0.030 ms`) | **`49,652 req/s` (`0.018 ms`)** | **`165.0%`** | **`0.031 ms`** / **`0.103 ms`** |
| `-c 1 -P 1` **INCR** | `19,120 req/s` (`0.048 ms`) | **`41,391 req/s` (`0.021 ms`)** | **`216.5%`** | `0.063 ms` / `2.543 ms` |
| `-c 50 -P 1` **SET** | `122,549 req/s` (`p99 0.703 ms`) | **`153,965 req/s`** | **`125.6%`** | **`0.287 ms`** / **`0.727 ms`** |
| `-c 50 -P 1` **GET** | `123,993 req/s` (`p99 0.679 ms`) | **`155,400 req/s`** | **`125.3%`** | **`0.287 ms`** / **`0.871 ms`** |
| `-c 50 -P 1` **INCR** | `121,951 req/s` (`p99 0.679 ms`) | **`153,374 req/s`** | **`125.8%`** | **`0.407 ms`** / **`0.863 ms`** |
| `-c 50 -P 1` **LPUSH** | `141,143 req/s` | `121,212 req/s` | `85.9%` | `0.663 ms` / `1.567 ms` |
| `-c 50 -P 16` **SET** | `1,524,390 req/s` (`p50 0.455 ms`) | `1,302,083 req/s` (`p50 0.455 ms`) | `85.4%` | `1.007 ms` / `1.335 ms` |
| `-c 50 -P 16` **GET** | `1,748,252 req/s` (`p99 0.583 ms`) | **`2,016,129 req/s`** | **`115.3%`** | **`0.527 ms`** / **`0.863 ms`** |
| `-c 50 -P 16` **INCR** | `1,724,138 req/s` (`p99 0.671 ms`) | **`1,960,784 req/s`** | **`113.7%`** | **`0.559 ms`** / **`0.703 ms`** |
| `-c 50 -P 16` **LPUSH** | `1,524,390 req/s` | `1,404,494 req/s` (`p50 0.415 ms`) | `92.1%` | `0.975 ms` / `1.319 ms` |

## What Redis Exposed & What Fixed It

Redis's single-threaded sub-10 µs `epoll_wait` + 50-client TCP loop immediately
exposed three architectural bottlenecks that we eliminated:

1. **Multi-FD Persistent `epoll` (Linux) & `kqueue` (macOS)** in
   [`runtime/rekernel_host.zig`](../../runtime/rekernel_host.zig):
   Previously the persistent `epoll`/`kqueue` fast path only triggered for
   `count == 1`; `-c 50` fell back to `poll()`, spending `63.85%` of wall time
   (`441 µs/call`, `13.88%` CPU in `__pv_queued_spin_lock_slowpath`) thrashing
   socket waitqueue locks. Upgrading `hnet_poll` to a delta-diffed persistent
   multi-FD `epoll`/`kqueue` cache (`1..1024` FDs, 0 `epoll_ctl` syscalls in
   steady state) cut poll time by **110×** (`441 µs` → `5 µs/call`, `1.37%` of
   wall time).
2. **Removed the `16`-FD cap in guest `arch/wasm/kernel/unikernel.c` `epoll_pwait`
   fast path** (`semistrict/unkernel`):
   Previously the fast path capped `n_hnet < 16`, starving clients #17–#50 for
   `108–157 ms` until every 1024th tick. Moving the poll scratch arrays to
   per-process `.uk.user.bss` and raising `UK_HNET_MAX_FDS`/`UK_HNET_MAX_EP` to
   `1024` collapsed max latency **246×** (`157 ms` → `0.639 ms`) and boosted
   `-c 50 -P 16` GET by **`+67.5%`** (`1.26M` → `2.11M req/s`).
3. **Static Compact `CALL_INDIRECT` Table in `wabt` (`c-writer.cc`)**:
   All `6,786` `CALL_INDIRECT` sites in `redis_smp.wasm` lowered to a static
   `.rodata` `uint16_t` type table (16× smaller, L1d-resident) + direct function
   table with **0 `wrap_w2c_*` trampolines** and full Wasm bounds + canonical
   signature Typed CFI, shrinking the sealed ELF binary from `20.54 MiB` to
   `16.97 MiB` (`-17.4%`).
