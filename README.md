# rekernel

Turn a Linux software collection (`Rekernelfile` / `Dockerfile`) into a **single, fast, sandboxed native executable (or embeddable `.a` library)** for **macOS and Linux** — with BusyBox-style multicall subcommands and zero Docker/VM daemon.

## How it works

1. **Build layers (flexible, cached):** `FROM`, `RUN`, `COPY`, `ENV` execute in a normal Linux 7.3 (`unkernel`) environment on macOS or Linux.
2. **Profile (`PROFILE`):** Optional representative workload to capture PGO profiles and hot paths.
3. **Seal (`rekernel build`):** Fuses the image + Linux 7.3 into a single standalone binary (or static C library with `--lib`), applying closed-world optimizations (cross-kernel LTO, PGO, syscall/DCE pruning, and OS + Wasm sandboxing).

## Example `Rekernelfile`

```dockerfile
FROM unkernel/unikernel
MEMORY 64
ENV COLLECTION=fused-collection
PROGRAM /usr/bin/calc src/calc.c src/calc_ops.c
PROGRAM /usr/bin/textool src/textool.c
PROGRAM /usr/bin/probe src/probe.c
PROFILE calc add 20 22 && textool fs && probe
ENTRYPOINT ["calc", "info"]
```

Build and run (fused `CONFIG_KW_UNIKERNEL` multicall mode):

```sh
# Direct source/object/bitcode fusion into Linux 7.3 with syscall pruning + Binaryen DCE + ThinLTO + PGO
node src/cli.ts build examples/fused-collection -o build/fused-box --kit /path/to/vendor/build/unikernel --lto --pgo

# Or wrap existing make/cargo builds with `rekernel-cc` (-fembed-bitcode) and auto-discover binaries:
CC="$PWD/bin/rekernel-cc" REKERNEL_KIT=/path/to/vendor/build/unikernel \
  make -C examples/fused-collection install DESTDIR=build/layer
node src/cli.ts fuse --bitcode-dir build/layer --kit /path/to/vendor/build/unikernel -o build/fused-box

# Run default ENTRYPOINT, subcommands, in-guest execve chains, or BusyBox-style symlinks:
./build/fused-box
./build/fused-box textool upper hello
./build/fused-box calc chain probe
ln -sf ./fused-box textool && ./textool fs
```

Legacy initrd overlay mode is also supported:

```sh
node src/cli.ts build examples/hello-collection -o build/hello-box --kernel /path/to/vmlinux --initrd /path/to/base-test.cpio
./build/hello-box sh -c 'uname -a; cat /etc/rekernel-release'
```

## Modes

- **`--mode sandbox` (default):** Compiles Linux 7.3 via `wasm2c` AOT (Wasm SFI + CFI, zero JIT, FSKit / macOS App Sandbox friendly) + macOS Seatbelt / Linux `seccomp-bpf` (`--sandbox`).
- **`--mode fast` (planned):** Direct native Mach-O/ELF full-SMP (`native-smp`) + OS sandbox for peak multi-core throughput.
- **`--lib`:** Emits `lib<name>.a` + `unkernel_w2c.h` for direct embedding into Rust, C, or Swift apps.
