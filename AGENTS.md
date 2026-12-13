# AGENTS.md

`rekernel` builds single-binary (or static-library) Linux 7.3 unikernels from
`Rekernelfile` / `Dockerfile` recipes for **macOS** and **Linux**, built on top
of the [`unkernel/`](unkernel/) git submodule.

## Core Design

1. **Two-phase pipeline:**
   - **Layer execution:** Flexible, cached Linux layers (`FROM`, `RUN`, `COPY`,
     `ENV`) executed on macOS or Linux without Docker Desktop or a hypervisor.
   - **Seal / Fuse pass:** Freezes the final rootfs + executables + Linux 7.3
     into a single native Mach-O/ELF binary (or `.a` + `unkernel_w2c.h` library).
2. **BusyBox-style multicall UX:**
   - Default invocation runs `ENTRYPOINT` / `CMD`.
   - Subcommand invocation (`./my-box <cmd> [args...]`) dispatches to any
     executable baked into the image.
   - Symlink invocation (`ln -s ./my-box <cmd> && ./<cmd>`) dispatches by
     `argv[0]` when `basename(argv[0])` differs from the sealed binary name.
3. **Two execution profiles:**
   - **`sandbox` (default):** `wasm2c` AOT (Wasm linear-memory SFI + typed CFI +
     zero JIT) wrapped in macOS Seatbelt or Linux `seccomp-bpf`. Safe for
     untrusted inputs (e.g. untrusted ext4/XFS images) and macOS App Sandbox.
   - **`fast`:** Native Mach-O/ELF full-SMP + OS sandbox for trusted workloads
     or Linux `seccomp-bpf` + namespace jails.
4. **Closed-world optimization roadmap (in `seal`):**
   - **Bitcode fusion:** Wrap `CC`/`rustc` in builder layers with
     `-fembed-bitcode`, localize per-program symbols into a multicall dispatch
     table, and link directly into Linux 7.3 (`vmlinux.bc`) with ThinLTO + PGO.
   - **Pre-boot partial evaluation (Wizer-style):** Snapshot post-boot memory via
     `kwparkd` / `wasm_snapshot_point`, bake into data segments, enter at
     `kw_resume()`, and DCE unreachable `__init` / probe code.
   - **Syscall pruning & VFS devirtualization:** Prune unreachable
     `sys_call_table[]` slots, run PGO indirect-call promotion on VFS `f_op` /
     `i_op` / `sock->ops`, and crunch Wasm with `wasm-opt -O3 --converge`.

## Layout

- `src/dockerfile.ts` — `Rekernelfile` / `Dockerfile` parser (`FROM`, `COPY`,
  `RUN`, `ENV`, `PROFILE`, `ENTRYPOINT`, `CMD`, `KERNEL`, `MEMORY`)
- `src/cpio.ts` — reproducible SVR4 `newc` initrd reader/merger/writer (overlays
  baked layers + `/init` multicall dispatcher cleanly onto any base initrd)
- `src/seal.ts` — seals a `Rekernelfile` into a standalone multicall binary or
  `.a` library using `unkernel/unikernel/tools/native.ts` (+ optional PGO)
- `src/cli.ts` — `rekernel build`, `rekernel inspect` CLI
- `unkernel/` — git submodule (`semistrict/unkernel`, `t3/build-wasm-unikernels`)

## Conventions

- TypeScript targeting Node 24/26+ native TS execution (`node src/cli.ts`), zero
  external npm dependencies.
- Keep `rekernel` generic; never hardcode downstream project names.
- No `Signed-off-by` or `Co-Authored-By` trailers in commits.
