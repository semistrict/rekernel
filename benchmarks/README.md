# rekernel Benchmarks

Structured benchmark results for `rekernel` **unkernel unikernels** (pure-Wasm64
Linux 7.3 + userspace AOT-compiled via `wasm2c`, process-split COW `fork()` SMP,
zero JIT, unconditional macOS Seatbelt / Linux `seccomp-bpf` sandbox).

## Suites

| Suite | Platforms | Storage | Summary | Results |
|---|---|---|---|---|
| **SQLite 3.54.0 (Memory, WAL, 4-proc SMP, XFS-DAX)** | Linux `amd64` & macOS `arm64` | Pure-Zig XFS v5 FS-DAX (`--dax`, `-o dax=always`) + `tmpfs` | **103%–454% of native**: up to **3.65× faster** on Linux `amd64` (`1.26M q/s` 4-proc SMP vs `811k`) and **4.54× faster** on Apple Silicon (`2.75M q/s` `:memory:` PK, `1.98M q/s` 4-proc SMP vs `727k`) | [sqlite-3.54-xfs-dax.md](results/sqlite-3.54-xfs-dax.md) / [JSON](results/sqlite-3.54-xfs-dax.json) |
| **PostgreSQL 17.12 `pgbench`** | Linux `amd64` (AMD EPYC) | Host-file FS-DAX (`--dax`, XFS `-o dax=always`) | **Up to 128.6% of native** (`46.7k` TPS `-c 1 -S`, `200k` TPS `-c 4 -S`, `508k` TPS `-c 8 -S -M prepared`, `IPC 1.65` with `ld.lld` + `-fsplit-machine-functions`, `0 B` guest PGDATA cache) | [postgres-17.12-xfs-dax.md](results/postgres-17.12-xfs-dax.md) / [JSON](results/postgres-17.12-xfs-dax.json) |
| **16-Process FS-DAX Page-Cache Dedup** | Linux `amd64` & macOS `arm64` | Host-file FS-DAX (`--dax`, XFS `-o dax=always`) | **2,042 MiB saved** across 16 processes on Linux (`Sum(Pss) = 922.6 MiB` vs `Sum(Rss) = 2,965 MiB`), **`0 kB` guest `Cached`** on both Linux & macOS | [dax-page-cache-dedup.md](results/dax-page-cache-dedup.md) |
| **Startup Latency & `RKSNAP01` Snapshots** | Linux `amd64` & macOS `arm64` | XFS / pure-Zig `ext4` (`-o dax=always`) | **13.9–20.5 ms** end-to-end startup (3.5× faster via `mincore()` sparse COW), **1.85 MiB** compressed `RKSNAP01` blob (-13% binary size with `wasm-opt` DCE), full SMP `fork()` + `--dax` restore | [snapshot-startup.md](results/snapshot-startup.md) |

## Reproducing

All PostgreSQL benchmarks use:
- PostgreSQL **17.12** (`shared_buffers=16MB`, `max_connections=32`,
  `max_parallel_workers_per_gather=0`, `max_parallel_maintenance_workers=0`)
- `pgbench` scale `-s 1`, 5-second runs (`-T 5`), TCP loopback (`127.0.0.1`)
- `rekernel` sealed in one command with `--opt O3 --lto --pgo-cmd <workload>`
  (see the [PGO Guide](../README.md#profile-guided-optimization-pgo))
  and booted with `--cpus 16 --mem 512 --dax <image.xfs>`.
