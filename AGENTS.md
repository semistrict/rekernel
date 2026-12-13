# AGENTS.md

`rekernel` is a native **Zig 0.17.1** CLI that builds and runs single-binary
(or static-library) Linux 7.3 unikernels and real-disk persistent containers
from `Rekernelfile` / `Dockerfile` recipes on **macOS** and **Linux**, built on
top of the [`unkernel/`](unkernel/) git submodule with zero Docker/VM daemon
and zero Node.js dependency.

## Core Design

1. **Two-phase build pipeline:**
   - **Layer execution & cache:** Ordered `FROM`, `ENV`, `WORKDIR`, `COPY`, and
     `RUN` steps executed in a cached native Linux 7.3 builder binary
     (`.rekernel/cache/builders/`) with content-addressed CPIO delta caching
     under `.rekernel/cache/layers/`.
   - **Seal pass:** Freezes the rootfs + Linux 7.3 into a single native
     Mach-O/ELF binary (or `.a` + `unkernel_w2c.h` library).
2. **Real-disk container lifecycle (`run` / `exec` / `ps` / `stop` / `start` / `rm`):**
   - Backed by persistent sparse `ext2`/`ext4` block device images (`kwblk`
     `/dev/wda`, formatted in pure Zig via `src/ext2.zig`) under
     `~/.rekernel/containers/<name>/root.img` + extra `--disk` volumes.
   - Control socket (`~/.rekernel/run/<name>.sock`) bridged over `AF_VSOCK`
     (`--vsock-fd` → `kwbox tty serve` on port `1022`) so multiple `rekernel
     exec` calls enter the live running container against its real disk.
3. **Two execution profiles:**
   - **`sandbox` (default):** `wasm2c` AOT (Wasm linear-memory SFI + typed CFI +
     zero JIT) wrapped in macOS Seatbelt or Linux `seccomp-bpf` (`--sandbox`),
     with optional `--snapshot` post-boot RAM baking (LZ4 `RKSNAP01`, whole-module
     `wasm-opt` DCE, pre-registered `kwblk` disk slots + `AF_VSOCK`).
   - **`fast`:** Native Mach-O/ELF full-SMP (`src/native_smp.zig`,
     `runtime/native-smp-*`) + OS sandbox for multi-core throughput.

## Layout

- `build.zig` / `build.zig.zon` — Zig 0.17.1 build & test definitions (`zig build`, `zig build test`)
- `src/main.zig` — CLI entrypoint (`build`/`seal`, `run`, `exec`, `ps`, `stop`, `start`, `rm`, `mkdisk`, `inspect`, `kit`)
- `src/dockerfile.zig` — `Rekernelfile` / `Dockerfile` parser
- `src/cpio.zig` — reproducible SVR4 `newc` CPIO reader (gzip, concatenated, hardlinks), `RootfsOverlay`, `LayerDelta`
- `src/ext2.zig` — pure-Zig sparse Linux `ext2`/`ext4`-mountable disk formatter
- `src/cache.zig` — content-addressed `.rekernel/cache/` layer store
- `src/wasm.zig` — Wasm custom sections, LZ4 block codec, `RKSNAP01` snapshot encoder, post-boot DCE rewrite
- `src/native.zig` — pure-Zig parallel `wasm2c` + C shard compiler driver
- `src/runner.zig` — native cached `rekernel-builder` executor (`RUN` layers + post-boot snapshot capture)
- `src/vsock.zig` — native `AF_VSOCK` (`kwvsock`) multiplexer + `kwtty` (port `1022`) client
- `src/container.zig` — Docker-like real-disk container lifecycle & Unix control socket supervisor
- `src/seal.zig` — orchestrates layers, real-disk container init (`switch_root`), `--snapshot` + DCE, and `--mode fast`
- `src/native_smp.zig` — `--mode fast` native-SMP Mach-O/ELF sealer & kit builder
- `runtime/` — C host runtimes (`rekernel-builder-host.c`, `rekernel-snapshot-host.c`, `native-smp-host.c`, `native-smp-init.c`, `native-smp-kernel/`)
- `unkernel/` — git submodule (`semistrict/unkernel`)

## Conventions

- Zig 0.17.1 (`zig build`, `zig build test`), zero external runtime dependencies.
- Keep `rekernel` generic; never hardcode downstream project names.
- No `Signed-off-by` or `Co-Authored-By` trailers in commits.
