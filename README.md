# rekernel

Turn a Linux `Rekernelfile` / `Dockerfile` into a **single, fast, sandboxed native executable (or embeddable `.a` library)** for **macOS and Linux**, and run persistent real-disk containers with `rekernel run` / `rekernel exec` — zero Docker or VM daemon, written as a native **Zig 0.17.1** CLI.

## Build the CLI

```sh
zig build -Doptimize=ReleaseSafe
zig build test
```

The binary is installed at `zig-out/bin/rekernel`.

## Build & Seal an Image

```sh
# Seal with cached RUN layers (real Linux 7.3 builder, zero Docker)
./zig-out/bin/rekernel build examples/hello-collection -o build/hello-box \
  --kernel /path/to/vmlinux --initrd /path/to/base-test.cpio

# Seal with Wizer-style post-boot snapshot baking + kernel DCE (supports --disk and --vsock-fd)
./zig-out/bin/rekernel build examples/hello-collection -o build/hello-snap \
  --kernel /path/to/vmlinux --initrd /path/to/base-test.cpio --snapshot --strip

# Run one-shot under macOS Seatbelt / Linux seccomp-bpf sandbox
./build/hello-snap --sandbox
./build/hello-snap --sandbox --disk data.ext4:ro -- sh -c 'mount -o ro -t ext4 /dev/wda /mnt && ls /mnt'
```

## Real-Disk Persistent Containers (`run` / `exec` / `stop` / `start`)

```sh
# Optional extra persistent volume (pure-Zig sparse ext2/ext4, no mkfs.ext4 required)
./zig-out/bin/rekernel mkdisk vol.img --size 64 --label myvol

# Start detached container backed by persistent real ext4 root disk (~/.rekernel/containers/app/root.img)
./zig-out/bin/rekernel run -d --name app --root-size 256 --disk vol.img --sandbox ./build/hello-box

# Exec into the live running container over AF_VSOCK (kwbox tty serve)
./zig-out/bin/rekernel ps
./zig-out/bin/rekernel exec app /bin/sh -c 'mount | grep /dev/wda && echo hello > /root/state.txt'
./zig-out/bin/rekernel exec app /bin/cat /root/state.txt

# Stop cleanly (flushes ext4 disk) and restart with all disk state intact
./zig-out/bin/rekernel stop app
./zig-out/bin/rekernel start app
./zig-out/bin/rekernel exec app /bin/cat /root/state.txt
./zig-out/bin/rekernel stop app && ./zig-out/bin/rekernel rm app
```

## Modes

- **`--mode sandbox` (default):** Compiles Linux 7.3 via `wasm2c` AOT (Wasm SFI + CFI, zero JIT) + macOS Seatbelt / Linux `seccomp-bpf` (`--sandbox`), with optional `--snapshot` post-boot RAM baking + `wasm-opt` DCE.
- **`--mode fast`:** Native Mach-O/ELF full-SMP (`src/native_smp.zig`, `rekernel kit`) + OS sandbox for peak multi-core throughput.
- **`--lib`:** Emits `lib<name>.a` + `unkernel_w2c.h` for direct embedding into Rust, C, Zig, or Swift apps.
