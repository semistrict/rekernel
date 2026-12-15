# rekernel Benchmarks

Structured benchmark results for `rekernel` **unkernel unikernels** (pure-Wasm64
Linux 7.3 + userspace AOT-compiled via `wasm2c`, process-split COW `fork()` SMP,
zero JIT, unconditional macOS Seatbelt / Linux `seccomp-bpf` sandbox).

## Suites

| Suite | Platforms | Storage | Summary | Results |
|---|---|---|---|---|
| **Redis 8.12.1 (Latency, 50-client, Pipelined, `BGSAVE` COW `fork()`)** | Linux `amd64` & macOS `arm64` | Multi-FD persistent `epoll`/`kqueue` (`1..1024` FDs) | **Up to `2.11M req/s` on Linux `amd64` (`109.7%` native peak GET, `7 µs` p50, `0.64 ms` max)** and **`2.02M req/s` on Apple Silicon (`115.3%` native GET, `125%–229%` on `-c 1`/`-c 50`)**, `BGSAVE` COW `fork()` verified | [redis-8.12.md](results/redis-8.12.md) / [JSON](results/redis-8.12.json) |
| **SQLite 3.54.0 (Memory, WAL, 4-proc SMP, XFS-DAX)** | Linux `amd64` & macOS `arm64` | Pure-Zig XFS v5 FS-DAX (`--dax`, `-o dax=always`) + `tmpfs` | **101%–562% of native**: up to **5.62× faster** on Linux `amd64` with Static Compact `CALL_INDIRECT` (`1.95M q/s` `:memory:` PK, `1.735M q/s` 4-proc SMP = `331%`, `15.38 MiB` binary) and **4.54× faster** on Apple Silicon (`2.75M q/s` `:memory:` PK, `1.98M q/s` 4-proc SMP) | [sqlite-3.54-xfs-dax.md](results/sqlite-3.54-xfs-dax.md) / [JSON](results/sqlite-3.54-xfs-dax.json) |
| **PostgreSQL 17.12 `pgbench`** | Linux `amd64` (AMD EPYC) | Host-file FS-DAX (`--dax`, XFS `-o dax=always`) | **Up to 128.6% of native** (`46.7k` TPS `-c 1 -S`, `200k` TPS `-c 4 -S`, `405k–508k` TPS `-c 8 -S -M prepared`, `7,280` TPS TPC-B `-c 1` = `100.7%`, `IPC 1.65`, `30.08 MiB`, `0 B` guest PGDATA cache) | [postgres-17.12-xfs-dax.md](results/postgres-17.12-xfs-dax.md) / [JSON](results/postgres-17.12-xfs-dax.json) |
| **16-Process FS-DAX Page-Cache Dedup** | Linux `amd64` & macOS `arm64` | Host-file FS-DAX (`--dax`, XFS `-o dax=always`) | **2,042 MiB saved** across 16 processes on Linux (`Sum(Pss) = 922.6 MiB` vs `Sum(Rss) = 2,965 MiB`), **`0 kB` guest `Cached`** on both Linux & macOS | [dax-page-cache-dedup.md](results/dax-page-cache-dedup.md) |
| **Startup Latency & `RKSNAP01` Snapshots** | Linux `amd64` & macOS `arm64` | XFS / pure-Zig `ext4` (`-o dax=always`) | **13.9–20.5 ms** end-to-end startup (3.5× faster via `mincore()` sparse COW), **1.85 MiB** compressed `RKSNAP01` blob (-13% binary size with `wasm-opt` DCE), full SMP `fork()` + `--dax` restore | [snapshot-startup.md](results/snapshot-startup.md) |
| **Parallel Deterministic Cluster (`rekernel cluster`)** | Linux `amd64` & macOS `arm64` | Virtual `hnet` TCP + CMB lookahead barriers | **12.10× speedup at 16 nodes (`75.6%` eff., 9.96B iters/s)** on Linux `amd64` and **9.41× at 12 nodes (`78.4%` eff.) / 3.86× at 4 nodes (`96.5%` eff.)** on Apple Silicon, with **bit-exact cross-ISA `REKERNEL_CLUSTER_HASH` (`amd64` == `arm64`)** | [deterministic-cluster.md](results/deterministic-cluster.md) |
| **Deterministic ARM64 (`kwemu` JIT Cache + Static `a64_aot`) vs Pure-Wasm64 PG 17 & Java C2** | macOS `arm64` | `ext4` / `initrd` + `a64_aot` / `kw_host_jit` (`zero PROT_EXEC`) | **Static ARM64 `a64_aot` PG17 `1.17–1.18 s` (`6.2×–7.4×` faster than `kwemu` JIT `7.32–8.74 s`, `11.1×` vs `--no-jit`, `2.0×` of Pure-Wasm64 `0.58 s`, `96%` virtual TPS, `0` misses on any seed)**; **Java C2 `5.83×` (`~10×` steady-state)**; bit-exact `REKERNEL_CLUSTER_HASH` & `REKERNEL_DET_HASH` | [arm64-jit-cache-deterministic.md](results/arm64-jit-cache-deterministic.md) |
| **Node.js 22 (V8) & OpenJDK 21 (C2) on the baked `kwemu` JIT cache + seal pipeline** | macOS `arm64` | `ext4` + `kw_host_jit` (`O3+LTO+PGO`) | **Node r500 `18.2 s → 4.8 s` (3.8×), Java r500 `29.3 s → 14.3 s` (2.0×)**, identical `steps`/`vtime_ns`; unseen seeds 96% (Node) / 75–78% (Java) hits; warm re-seal **`20.8 s → 4.8 s`** via shard object cache; `kw_run` dispatch = 45% of peak | [node-java-jit-cache.md](results/node-java-jit-cache.md) |

## Reproducing

All PostgreSQL benchmarks use:
- PostgreSQL **17.12** (`shared_buffers=16MB`, `max_connections=32`,
  `max_parallel_workers_per_gather=0`, `max_parallel_maintenance_workers=0`)
- `pgbench` scale `-s 1`, 5-second runs (`-T 5`), TCP loopback (`127.0.0.1`)
- `rekernel` sealed in one command with `--opt O3 --lto --pgo-cmd <workload>`
  (see the [PGO Guide](../README.md#profile-guided-optimization-pgo))
  and booted with `--cpus 16 --mem 512 --dax <image.xfs>`.
