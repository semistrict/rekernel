# rekernel

Turn a Linux software collection (`Rekernelfile` / `Dockerfile`) into a **single, fast, sandboxed native executable (or embeddable `.a` library)** for **macOS and Linux** — with BusyBox-style multicall subcommands and zero Docker/VM daemon.

## How it works

1. **Build layers (flexible, cached):** `FROM`, `RUN`, `COPY`, `ENV` execute in a normal Linux 7.3 (`unkernel`) environment on macOS or Linux.
2. **Profile (`PROFILE`):** Optional representative workload to capture PGO profiles and hot paths.
3. **Seal (`rekernel build`):** Fuses the image + Linux 7.3 into a single standalone binary (or static C library with `--lib`), applying closed-world optimizations (cross-kernel LTO, PGO, syscall/DCE pruning, and OS + Wasm sandboxing).

## Example `Rekernelfile`

```dockerfile
FROM unkernel/fs-hardened
COPY scripts/ /usr/local/bin/
ENV APP_MODE=sealed
ENTRYPOINT ["/bin/sh"]
```

Build and run:

```sh
node src/cli.ts build examples/hello-collection -o build/hello-box --kernel /path/to/vmlinux --initrd /path/to/base-test.cpio

# Run default ENTRYPOINT or invoke any command in the image as a subcommand:
./build/hello-box sh -c 'uname -a; cat /etc/rekernel-release'
./build/hello-box --sandbox --disk data.img sh -c 'mount -t ext4 /dev/wda /mnt && ls /mnt'

# Or symlink any command name (BusyBox-style argv[0] dispatch):
ln -sf ./hello-box uname && ./uname -a
```

## Modes

- **`--mode sandbox` (default):** Compiles Linux 7.3 via `wasm2c` AOT (Wasm SFI + CFI, zero JIT, FSKit / macOS App Sandbox friendly) + macOS Seatbelt / Linux `seccomp-bpf` (`--sandbox`).
- **`--mode fast` (planned):** Direct native Mach-O/ELF full-SMP (`native-smp`) + OS sandbox for peak multi-core throughput.
- **`--lib`:** Emits `lib<name>.a` + `unkernel_w2c.h` for direct embedding into Rust, C, or Swift apps.
