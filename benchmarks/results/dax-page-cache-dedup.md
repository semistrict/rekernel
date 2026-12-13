# 16-Process FS-DAX Zero Page-Cache Duplication

Verifies that 16 concurrent `rekernel` processes mapping the same 128 MiB file on
a shared XFS `-o dax=always` host image (`--dax shared.xfs:ro` -> `/dev/kwdax0`)
share host physical pages directly with **zero guest page-cache duplication**.

## Methodology

- Guest mounts `/dev/kwdax0` with `mount -t xfs -o ro,dax=always`.
- Confirms `STATX_ATTR_DAX` (`0x00200000`) is set on the 128 MiB test file.
- Each of 16 independent `rekernel` host processes `mmap`s the full 128 MiB file
  and reads every 4 KiB page (touching all 32,768 pages per process = 2,048 MiB
  aggregate across 16 processes).
- Measures host RSS vs PSS (`/proc/<pid>/smaps_rollup` on Linux; `vmmap -summary`
  / `footprint` on macOS) and guest `/proc/meminfo` (`Buffers`, `Cached`).

## Results

| Platform | Processes | File Size | Aggregate Mapped | Host RSS (Sum) | Host PSS / Footprint (Sum) | Memory Saved vs Duplicated | Guest `Cached` |
|---|---:|---:|---:|---:|---:|---:|---:|
| Linux `amd64` (`vultr-cdg-9cd1`, AMD EPYC) | 16 | 128 MiB | 2,048 MiB | 2,965 MiB | **922.6 MiB** | **2,042 MiB** | **0 kB** |
| macOS `arm64` (Apple Silicon) | 16 | 128 MiB | 2,048 MiB | 128.1 MiB `mapped file` / proc | **51.8 MiB** physical footprint / proc (`0 KB` dirty) | **~1,920 MiB** | **0 kB** |

### Key Takeaways

- **Zero guest page-cache duplication:** Guest `/proc/meminfo` reports
  `Buffers: 0 kB` and `Cached: 0 kB` after reading the entire 128 MiB file in
  every process.
- **Zero host page duplication:** All 16 processes map the same underlying host
  `MAP_SHARED` file pages at `>= 4 GiB` in Wasm64 linear memory, cutting host
  physical memory usage by **> 2 GiB** at 16 processes.
- **Unconditional security preserved:** Measured under always-on Linux
  `seccomp-bpf` and macOS Seatbelt with Wasm64 SFI guard pages and zero JIT.
