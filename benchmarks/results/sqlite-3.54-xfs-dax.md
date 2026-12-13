# SQLite 3.54.0 on Linux `amd64` & macOS `arm64` (PGO + XFS FS-DAX)

Head-to-head benchmarks of **SQLite 3.54.0** compiled from upstream source into a
pure-Wasm64 Linux 7.3 unikernel via `rekernel seal --lto --opt O3 --pgo-cmd ...`
and executed under unconditional **Linux `seccomp-bpf`** or **macOS Seatbelt**
against native host SQLite 3.54.0 on the exact same machine.

- **Linux `amd64`:** `vultr-cdg-9cd1` (AMD EPYC, Clang 22.1.8 + `ld.lld` +
  `-fsplit-machine-functions` + ThinLTO + PGO, `17.20 MiB` sealed ELF binary)
- **macOS `arm64`:** Apple Silicon (Clang + ThinLTO + `-mcpu=native` + `xcrun
  llvm-profdata` PGO, `14.90 MiB` sealed Mach-O binary, 320 MiB sparse XFS v5
  image created via pure-Zig `rekernel mkdisk --fs xfs` with zero `xfsprogs`)
- **Guest:** `--cpus 4 --mem 256 --dax <image.xfs>` (`xfs -o dax=always`)

## Linux `amd64` (Back-to-Back Head-to-Head)

### `:memory:`

| Workload | Native `amd64` SQLite 3.54.0 | `rekernel` PGO (`seccomp-bpf`) | % of Native |
|---|---:|---:|---:|
| Bulk INSERT 100k + index | `157.58 ms` (`635k rows/s`) | **`118.88 ms` (`841k rows/s`)** | **`132.6%`** |
| Point PK SELECT 100k | `73.79 ms` (`1.36M q/s`) | **`57.41 ms` (`1.74M q/s`)** | **`128.5%`** |
| Index Range + Agg 10k | `577.02 ms` (`17.3k q/s`) | **`242.58 ms` (`41.2k q/s`)** | **`237.9%`** |
| Analytical JOIN + GROUP 5×100k | `131.98 ms` (`26.4 ms/pass`) | **`36.18 ms` (`7.2 ms/pass`)** | **`364.8%`** |
| OLTP R/W Txns (10,000 tx) | `57.20 ms` (`174.8k tx/s`) | `64.15 ms` (`155.9k tx/s`) | `89.2%` |

### `tmpfs-wal` (`/tmp/sqlite_bench.db`) + `xfs-dax-sync` (`/mnt/dax_bench.db`)

| Workload | Native `amd64` (`tmpfs-wal`) | `rekernel` PGO (`tmpfs-wal`) | % of Native | `rekernel` PGO (`xfs-dax-sync`) |
|---|---:|---:|---:|---:|
| Bulk INSERT 100k + index | `203.48 ms` (`491k rows/s`) | **`134.14 ms` (`745k rows/s`)** | **`151.7%`** | `146.10 ms` (`684k rows/s`) |
| Point PK SELECT 100k | `173.06 ms` (`578k q/s`) | **`148.86 ms` (`672k q/s`)** | **`116.3%`** | **`104.31 ms` (`959k q/s`)** |
| Index Range + Agg 10k | `630.18 ms` (`15.9k q/s`) | **`285.49 ms` (`35.0k q/s`)** | **`220.7%`** | **`249.43 ms` (`40.1k q/s`)** |
| Analytical JOIN + GROUP 5×100k | `135.67 ms` (`27.1 ms/pass`) | **`38.12 ms` (`7.6 ms/pass`)** | **`355.9%`** | **`38.55 ms` (`7.7 ms/pass`)** |
| OLTP R/W Txns (10k / 2k sync) | `123.03 ms` (`81.3k tx/s`) | **`119.28 ms` (`83.8k tx/s`)** | **`103.1%`** | `94.63 ms` (`21.1k tx/s`, 2k durable) |
| **SMP 4-proc Parallel PK 400k** | `493.10 ms` (`811k q/s`) | **`317.48 ms` (`1.26M q/s`, `bad=0`)** | **`155.3%`** | — |

### Linux `amd64` PGO v3 (with Static Compact `CALL_INDIRECT` Table, `15.38 MiB` binary)

Adding `wabt`'s Static Compact `CALL_INDIRECT` Table (L1d-resident `uint16_t[]`
type table + direct `.rodata` function table, 0 `wrap_*` trampolines) shrank the
sealed binary from `17.20 MiB` to **`15.38 MiB`** (`-10.6%`) and lifted every
Linux `amd64` SQLite workload to **`101%–562%` of native**:

| Workload | Native `amd64` SQLite 3.54.0 | `rekernel` PGO v3 (`seccomp-bpf`) | % of Native |
|---|---:|---:|---:|
| `:memory:` Bulk INSERT 100k + index | `158.62 ms` (`630k rows/s`) | **`100.71 ms` (`993k rows/s`)** | **`157.5%`** |
| `:memory:` Point PK SELECT 100k | `72.88 ms` (`1.37M q/s`) | **`51.26 ms` (`1.95M q/s`)** | **`142.2%`** |
| `:memory:` Index Range + Agg 10k | `540.93 ms` (`18.5k q/s`) | **`227.93 ms` (`43.9k q/s`)** | **`237.3%`** |
| `:memory:` Analytical JOIN + GROUP 5×100k | `116.54 ms` (`23.3 ms/pass`) | **`36.91 ms` (`7.4 ms/pass`)** | **`315.7%`** |
| `:memory:` OLTP R/W Txns (10,000 tx) | `37.13 ms` (`269.4k tx/s`) | **`36.64 ms` (`272.9k tx/s`)** | **`101.3%`** |
| `tmpfs-wal` Bulk INSERT 100k + index | `166.79 ms` (`600k rows/s`) | **`83.81 ms` (`1.19M rows/s`)** | **`199.0%`** |
| `tmpfs-wal` Point PK SELECT 100k | `143.76 ms` (`696k q/s`) | **`75.51 ms` (`1.32M q/s`)** | **`190.4%`** |
| `tmpfs-wal` Index Range + Agg 10k | `518.03 ms` (`19.3k q/s`) | **`171.28 ms` (`58.4k q/s`)** | **`302.5%`** |
| `tmpfs-wal` Analytical JOIN + GROUP 5×100k | `130.01 ms` (`26.0 ms/pass`) | **`23.15 ms` (`4.6 ms/pass`)** | **`561.6%`** |
| `tmpfs-wal` OLTP R/W Txns (10,000 tx) | `111.34 ms` (`89.8k tx/s`) | **`69.05 ms` (`144.8k tx/s`)** | **`161.3%`** |
| **`tmpfs-wal` SMP 4-proc Parallel PK 400k** | `762.80 ms` (`524k q/s`) | **`230.55 ms` (`1.735M q/s`, `bad=0`)** | **`330.9%`** |

## macOS `arm64` (Apple Silicon, Back-to-Back Head-to-Head)

### `:memory:`

| Workload | Native macOS `arm64` SQLite 3.54.0 | `rekernel` PGO (Seatbelt) | % of Native |
|---|---:|---:|---:|
| Bulk INSERT 100k + index | `80.16 ms` (`1.25M rows/s`) | **`64.52 ms` (`1.55M rows/s`)** | **`124.2%`** |
| Point PK SELECT 100k | `57.19 ms` (`1.75M q/s`) | **`36.40 ms` (`2.75M q/s`)** | **`157.1%`** |
| Index Range + Agg 10k | `141.32 ms` (`70.8k q/s`) | **`138.41 ms` (`72.2k q/s`)** | **`102.1%`** |
| Analytical JOIN + GROUP 5×100k | `21.82 ms` (`4.4 ms/pass`) | **`20.81 ms` (`4.2 ms/pass`)** | **`104.9%`** |
| OLTP R/W Txns (10,000 tx) | `26.87 ms` (`372.2k tx/s`) | `28.26 ms` (`353.9k tx/s`) | `95.1%` |

### `tmpfs-wal` (`/tmp/sqlite_bench.db`) + `xfs-dax-sync` (`/mnt/dax_bench.db`)

| Workload | Native macOS `arm64` (`/tmp`) | `rekernel` PGO (`tmpfs-wal`) | % of Native | `rekernel` PGO (`xfs-dax-sync`) |
|---|---:|---:|---:|---:|
| Bulk INSERT 100k + index | `70.83 ms` (`1.41M rows/s`) | **`63.46 ms` (`1.58M rows/s`)** | **`111.6%`** | `71.15 ms` (`1.41M rows/s`) |
| Point PK SELECT 100k | `255.81 ms` (`391k q/s`) | **`56.37 ms` (`1.77M q/s`)** | **`453.8%`** | **`62.19 ms` (`1.61M q/s`)** |
| Index Range + Agg 10k | `141.74 ms` (`70.6k q/s`) | **`131.18 ms` (`76.2k q/s`)** | **`108.1%`** | **`132.32 ms` (`75.6k q/s`)** |
| Analytical JOIN + GROUP 5×100k | `19.33 ms` (`3.9 ms/pass`) | `19.64 ms` (`3.9 ms/pass`) | `98.4%` | `20.45 ms` (`4.1 ms/pass`) |
| OLTP R/W Txns (10k / 2k sync) | `210.68 ms` (`47.5k tx/s`) | **`47.47 ms` (`210.7k tx/s`)** | **`443.8%`** | `21.53 ms` (`92.9k tx/s`, 2k durable) |
| **SMP 4-proc Parallel PK 400k** | `550.28 ms` (`727k q/s`) | **`201.93 ms` (`1.98M q/s`, `bad=0`)** | **`272.5%`** | — |

## Why `rekernel` Beats Native SQLite

1. **Zero-VM-exit in-guest Linux syscalls:** Every `pread`, `pwrite`, `fcntl`
   lock, and `stat` runs as an in-address-space function call inside the fused
   Linux 7.3 unikernel (~20 ns) instead of a host OS kernel syscall + KPTI/BSD
   VFS lock transition.
2. **Whole-program ThinLTO + LLVM PGO + `-mcpu=native` / `-march=native`:**
   Static `libsqlite3.a`, `musl`, and Linux 7.3 VFS/tmpfs/XFS-DAX are optimized
   and PGO-inlined together into `.text.hot` (with cold `TRAP(OOB)` blocks split
   into `.text.unlikely` via `-fsplit-machine-functions` on Linux `x86_64`).
3. **Zero host page-cache syscalls on XFS FS-DAX:** Direct `MAP_SHARED` host-file
   DAX (`-o dax=always`) reads and writes straight through Wasm linear memory.
