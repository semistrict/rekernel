# AGENTS.md

`rekernel` is a **Nix-driven** pure-Wasm64 Linux 7.4 unikernel builder and
real-disk persistent container runtime for **macOS** and **Linux**, powered by a
native **Zig 0.17.1** CLI (`rekernel`), our patched [`wabt/`](wabt/) `wasm2c`
compiler, and [`unkernel/`](unkernel/) — zero Docker/VM daemon, zero ARM
emulation, and zero Node.js dependency.

## Core Design

1. **Nix-first build interface (`flake.nix` + `nix/`):**
   - `lib.<system>.mkUnikernelPkgs`: full Nixpkgs `crossSystem` package set for
     SMP `wasm64-unknown-linux-musl` using `rekernel`'s built-in pure-Zig
     cross-toolchain driver (`rekernel _toolchain <cc|c++|ld|ar|...>`). Builds
     real upstream source packages (`postgresql_17`, `lua5_4`, `sqlite`, `jq`,
     `curl`, `openssl`, `python3Minimal`, etc.) as validated relocatable Wasm64
     objects ready to fuse into multi-app unikernels.
   - `lib.<system>.mkUnikernel`: declarative Nix builder (`name`, `kitDir`,
     `apps`, `assets`, `env`, `ports`, `entrypoint`, `cmd`, `memoryMiB`, `opt`)
     that writes a JSON manifest and invokes `rekernel seal` to fuse apps +
     Linux 7.4 SMP COW-fork kernel + `wasm2c` AOT into a standalone native
     Mach-O/ELF binary (or static `.a` library).
   - `lib.<system>.mkKernelKit`: declarative Nix guest kernel builder accepting
     `linuxSrc`, optional `baseKitDir`, `extraPatches` (files or directories
     with `series`), `extraConfig`, and `extraConfigFragments` so downstream
     projects can apply custom guest kernel patches cleanly without forking
     `rekernel`.
2. **Real-disk & Host-File FS-DAX container lifecycle (`run` / `exec` / `ps` / `stop` / `start` / `rm`):**
   - Backed by persistent sparse `ext2`/`ext4` block device images (`kwblk`
     `/dev/wda`, formatted in pure Zig via `src/ext2.zig`) under
     `~/.rekernel/containers/<name>/root.img`, extra `--disk` volumes, and
     zero-copy host-file FS-DAX images (`--dax PATH[:ro]` -> `/dev/kwdax0`,
     mapped `MAP_SHARED` at `>= 4 GiB` for XFS `-o dax=always` with zero guest
     page-cache duplication across processes).
   - Control socket (`~/.rekernel/run/<name>.sock`) bridged over `AF_VSOCK`
     (`--vsock-fd`) so multiple `rekernel exec` calls enter the live running
     container against its real disk.
3. **Single Security Model: Wasm SFI + Process-Split SMP COW `fork()` + OS Sandbox:**
   - Compiles Linux 7.4 + pure-Wasm64 userspace via `wasm2c` AOT (Wasm
     linear-memory SFI + typed CFI + zero JIT) with one host OS process per
     vCPU/guest process over `MAP_SHARED` linear memory + `MAP_PRIVATE` COW
     userland globals, unconditionally wrapped in macOS Seatbelt or Linux
     `seccomp-bpf` on every boot (zero unsandboxed mode or opt-out flag).

## Layout

- `flake.nix` — Nix flake (`packages.{rekernel,toolchain,compilerDriver,wasm2c,sysroot,programSysroot,libcxx,llvmWasm64,guestToolchain,zigWasm64,gnuUserland,postgresql_17,redis,codex,guestTools,distroDisk,selfHostDisk,selfHostImage,selfHostProgramsImage}`, `checks`, `overlays.wasm64`, `lib.{mkUnikernelPkgs,mkDistroPkgs,mkUnikernel,mkSelfHostImage,mkKernelKit,mkSysroot,mkLibcxx,mkLlvmWasm64,mkGuestToolchain,mkZigWasm64,mkRustWasm64,mkBrowserToolsDisk,mkWasiGoPackage,mkGuestTools}`, `devShells.default`)
- `nix/pkgs.nix` — SMP `wasm64-unknown-linux-musl` Nixpkgs `crossSystem` powered by `rekernel _toolchain`
- `nix/mkSysroot.nix` — musl + `compiler_rt` + `crt0` sysroot (`pic` for programs run from files)
- `nix/mkLibcxx.nix` — LLVM 22 `libc++.a` + `libc++abi.a` with native Wasm EH + pthreads + `<filesystem>`
- `nix/mkLlvmWasm64.nix` — WebAssembly-only multicall LLVM 22 (`clang`/`clang++`/`wasm-ld`/`llvm-ar`/...) + `$dev` libs for Zig
- `nix/mkGuestToolchain.nix` — standalone guest `rekernel-toolchain` multicall driver (`cc`/`c++`/`ld`/`ar`/`pkg-config`)
- `nix/mkZigWasm64.nix` & `scripts/patch-zig-wasm64.py` — self-hosted Zig 0.17.1 (`zig` + patched `lib/zig` for `wasm64-linux-musl`)
- `nix/mkRustWasm64.nix` — Rust programs run from files (patched `std` and crates: `examples/codex-wasm64/patches`)
- `nix/rustToolchain.nix` — the pinned Rust release (official binaries + `rust-src`) that `mkRustWasm64` uses
- `nix/mkGuestTools.nix` & `nix/kwbox.c` — `kwjs`/`node`, `kwwasi`, `kwexecd`, `kwbox` for browser and Node.js guests
- `nix/overlay.nix` — self-contained Nixpkgs cross-overlay (multi-process `MAP_SHARED` `postgresql_17`, `redis`, `lua5_4`, `sqlite`, `jq`, `curl`, `openssl`, `python3Minimal`, `git`, GNU userland)
- `nix/mkUnikernel.nix` — declarative Nix unikernel builder invoking `rekernel seal --spec`
- `nix/mkSelfHostImage.nix` — native image of fused LLVM 22, CMake, Ninja and GNU userland that builds wasm64 programs
- `nix/checks.nix` — tests of native images (`nix build .#checks.<system>.{cow-fork,selfhost,programs,selfhost-programs}`)
- `nix/mkKernelKit.nix` — declarative Nix guest kernel builder with `extraPatches` / `extraConfig` / `extraConfigFragments`
- `nix/mkBrowserToolsDisk.nix` — declarative Nix builder for sparse ext4/`.kwsparse.gz` browser tools disks (thin `wasm64` OS core + `kwwasi` `wasm32-wasip1` tools + `kwjs` JS tools)
- `nix/mkWasiGoPackage.nix` — zero-patch `GOOS=wasip1 GOARCH=wasm` Go WASI CLI builder (e.g. `tsgo`)
- `examples/hello/` & `examples/postgres/` — declarative Nix unikernel flake examples
- `build.zig` / `build.zig.zon` — Zig 0.17.1 build & test definitions (`zig build`, `zig build test`)
- `src/main.zig` — CLI entrypoint (`build`, `seal`, `run`, `exec`, `ps`, `stop`, `start`, `rm`, `mkdisk`, `_toolchain`)
- `src/spec.zig` — declarative JSON manifest (`--spec`) & CLI flag parser (`EnvPair`, `PortSpec`, `AppSpec`, `AssetMapping`)
- `src/toolchain.zig` — pure-Zig zero-Node `wasm64-unknown-linux-musl` SMP cross-compiler/linker driver
- `src/toolchain_host_main.zig` & `src/toolchain_guest_main.zig` — the same driver as a program of its own (`rekernel-toolchain`), for the Nix builders and for the guest
- `src/cpio.zig` — reproducible SVR4 `newc` CPIO reader/writer & `RootfsOverlay`
- `src/xfs.zig` — pure-Zig sparse XFS v5 materializer (embedded `src/xfs_template.bin` + UUID/label/CRC32C stamper; grown online in guest via `XFS_IOC_FSGROWFSDATA`)
- `src/ext2.zig` — pure-Zig sparse Linux `ext2`/`ext4`-mountable disk formatter
- `src/wasm.zig` — Wasm custom sections, LZ4 block codec, `RKSNAP01` snapshot encoder
- `src/wasm_obj.zig` — pure-Zig relocatable Wasm64 `.o` localizer, symbol inspector, `main` arity/renamer, ctor deferrer, `.uk.user.*` COW segment tagger
- `src/wasm_codec.zig` — reader and writer of Wasm modules for the passes below
- `src/program.zig` — runs those passes over a linked program, for the host that it is for
- `src/wasm_pic.zig` — post-link pass over programs run from files (preemption polls in loops)
- `src/wasm_fork.zig` — pure-Zig streaming unwind/rewind pass with native `try_table` EH for `fork()` in `pic-fork` / `pic-mmu`
- `src/wasm_mmu.zig` — pure-Zig 4 GiB software-MMU pass with CoW `fork()` and branch-hinting for `pic-mmu`
- `src/wasm_window.zig` — pass over programs of native images, whose address spaces are the host MMU's
- `src/image_programs.zig` — finds and finishes the programs of an image; the guest's file for one only names it
- `src/program_glue.zig` — C code between the compiled programs and the compiled kernel
- `guest/init.c` — PID 1 of an image whose command is a program from a file
- `src/multicall.zig` — native Wasm64 C multicall dispatcher + forked SMP `AF_VSOCK` `PORT` forwarder (`rk_netd`)
- `src/unikernel.zig` — pure-Wasm64 `CONFIG_KW_UNIKERNEL` linker driver (`--kit`, `--app`, `wasm-ld --shared-memory`)
- `src/native.zig` — pure-Zig parallel `wasm2c` + C shard compiler driver
- `src/vsock.zig` — native `AF_VSOCK` (`kwvsock`) multiplexer + `kwtty` client
- `src/container.zig` — Docker-like real-disk container lifecycle & Unix control socket supervisor
- `src/seal.zig` — orchestrates asset packing, pure-Wasm64 unikernel linking, and `wasm2c` AOT sealing
- `scripts/apply-kernel-patches.py` — applies guest kernel patches from `unkernel/kernel/patches/linux/` + downstream `--extra-patch` / `--extra-config`
- `scripts/bench-selfhost.sh` — times a CMake + Ninja build in self-hosting images against each other and native toolchains
- `test/sockets.sh` — tests connections between programs of a native image and the host
- `scripts/build-program-test.sh` — builds the kernel of `unkernel/test/programs.test.ts` (programs run from files)
- `SECURITY.md` — Wasm SFI + process-split SMP COW + Seatbelt/seccomp security model
- `runtime/` — host runtimes (`rekernel_host.zig`, `rekernel-snapshot-host.c`)
- `runtime/sandbox.zig` — the host's sandbox (Seatbelt, seccomp-bpf)
- `runtime/fibers.zig` — a native stack for each of the guest's tasks
- `runtime/kwnet_broker.zig` — the other end of the guest's Ethernet device, outside of the sandbox
- `runtime/{host_tcp,tcp_calls,fd_passing}.zig` — TCP connections of the guest that are sockets of the host
- `runtime/{program_host,programs,windows,cpu_threads,ticker}.zig` & `runtime/uk_programs.{c,h}` — programs with address
  spaces of their own: what the kernel asks for them, their instances, the address spaces, CPUs as threads, interrupts
- `wabt/` — git submodule (`semistrict/wabt`, `wasm2c` compiler & C Wasm runtime)
- `unkernel/` — git submodule (`semistrict/unkernel`)

## Conventions

- Zig 0.17.1 (`zig build`, `zig build test`), zero external runtime dependencies.
- Keep `rekernel` generic; never hardcode downstream project names.
- Push verified changes directly to `main`.
- No `Signed-off-by` or `Co-Authored-By` trailers in commits.
