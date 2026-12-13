# Startup Latency & Wizer-Style `RKSNAP01` Post-Boot Snapshots

End-to-end startup latency (process `execve` through Linux 7.3 SMP boot/resume,
runtime `argv`/`--env` handoff into `kw_unikernel_entry`, optional FS-DAX mount,
and clean exit) across **macOS `arm64`** (Seatbelt) and **Linux `amd64`**
(`seccomp-bpf`), 10 runs per configuration (`--cpus 4 --mem 128`, `--opt O2`).

## Results

### Linux `amd64` (AMD EPYC, XFS `-o dax=always` on 320 MiB `/dev/kwdax0`)

| Configuration | Binary Size | `RKSNAP01` Blob | Median | Min | Max |
|---|---:|---:|---:|---:|---:|
| Cold boot (before `mincore()` sparse COW) | 15.41 MiB | — | 69.75 ms | 67.07 ms | 80.67 ms |
| Cold boot (with `mincore()` sparse COW) | 15.41 MiB | — | **20.48 ms** | 14.35 ms | 26.82 ms |
| `RKSNAP01` post-boot snapshot (no DAX) | 17.28 MiB | 1.86 MiB | **20.81 ms** | **12.58 ms** | 35.64 ms |
| Cold boot + XFS `-o dax=always` mount | 15.41 MiB | — | 23.96 ms | 20.92 ms | 45.90 ms |
| `RKSNAP01` + dynamic runtime `--dax` (XFS `dax=always`) | 17.28 MiB | 1.86 MiB | **20.33 ms** | 16.98 ms | 23.93 ms |
| `RKSNAP01` + `--snapshot-dax-mib 320` (pre-warmed `struct page`s) | 17.30 MiB | 1.87 MiB | **19.84 ms** | **16.65 ms** | 51.85 ms |

### macOS `arm64` (Apple Silicon, pure-Zig `rekernel mkdisk` 64 MiB `ext4 -o dax=always`)

| Configuration | Binary Size | `RKSNAP01` Blob | Median | Min | Max |
|---|---:|---:|---:|---:|---:|
| Cold boot (no DAX) | 20.99 MiB | — | **13.87 ms** | 13.09 ms | 14.70 ms |
| `RKSNAP01` post-boot snapshot (`wasm-opt` DCE) | **18.25 MiB** (-13%) | 1.85 MiB | **14.26 ms** | 13.78 ms | 14.73 ms |
| Cold boot + `ext4 -o dax=always` mount | 20.99 MiB | — | **14.74 ms** | 14.10 ms | 15.57 ms |
| `RKSNAP01` + dynamic runtime `--dax` (`ext4 dax=always`) | **18.25 MiB** | 1.85 MiB | 15.74 ms | 15.42 ms | 17.01 ms |
| `RKSNAP01` + `--snapshot-dax-mib 64` (pre-warmed `struct page`s) | **18.26 MiB** | 1.87 MiB | 15.86 ms | 15.09 ms | 17.03 ms |

## Functional Verification (Both Platforms)

Every configuration above was verified end-to-end under always-on Seatbelt / `seccomp-bpf`:
- Fresh runtime `argv` and `--env` delivered directly into the pure-Wasm64 universal entry point (`kw_unikernel_entry`).
- Multi-process SMP `fork()` + `pipe()` + `waitpid()` after snapshot restore (`FORK_OK child=38 status=0`).
- Zero-copy host-file FS-DAX mount (`mount -o dax=always /dev/kwdax0 /mnt`) for both dynamically attached runtime `--dax` images and pre-warmed `--snapshot-dax-mib` slots.
- `mincore()` sparse COW setup (`wasm_rt_configure_cow_region_shared`) eliminated a 57 ms full-64 MiB zero-heap `memcpy`, cutting end-to-end startup latency by **3.5×**.
