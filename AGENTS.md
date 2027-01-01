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
     objects ready for images.
   - `lib.<system>.mkUnikernel`: declarative Nix builder (`name`, `kitDir`,
     `apps`, `assets`, `env`, `ports`, `entrypoint`, `cmd`, `memoryMiB`, `opt`)
     that writes a JSON manifest and invokes `rekernel seal` to make apps +
     Linux 7.4 SMP kernel + `wasm2c` AOT a standalone native Mach-O/ELF binary
     (or static `.a` library).
   - `lib.<system>.mkKernelKit`: declarative Nix guest kernel builder accepting
     `linuxSrc`, optional `baseKitDir`, `extraPatches` (files or directories
     with `series`), `extraConfig`, and `extraConfigFragments` so downstream
     projects can apply custom guest kernel patches cleanly without forking
     `rekernel`.
2. **Real-disk & Host-File FS-DAX container lifecycle (`run` / `exec` / `ps` / `stop` / `start` / `rm`):**
   - All that there is of a container is in `~/.rekernel/containers/<name>/`. Its
     root directory is an overlay (`guest/disks.c`): the image's files, and above
     them a persistent sparse disk, `root.img`: a zero-copy host-file FS-DAX
     image (XFS, `/dev/kwdax<n>`, mapped `MAP_SHARED` at `>= 4 GiB`), or a block
     device (ext4, `kwblk` `/dev/wd<x>`) with `--root-mode blk`. Extra volumes
     are `--dax PATH[:ro]` and `--disk PATH[:ro]`.
   - A container is one run of the image's command. Its supervisor connects the
     control socket (`control.sock`) with `AF_VSOCK` (`--vsock-fd`) so that
     `rekernel exec` runs programs beside the command.
3. **Two modes, always said (`mode`, `--mode`), native and in a browser:** `fused`: one
   program, which is a part of the kernel and cannot `fork()`. `separate`: programs that each
   have an address space of their own, of the host's MMU or of software in a browser, and
   `fork()`. Both share all code that they can.
4. **Single Security Model: Wasm SFI + OS Sandbox:**
   - Linux 7.4 + pure-Wasm64 userspace via `wasm2c` AOT (Wasm linear-memory SFI + typed
     CFI + zero JIT) in one host process, whose threads are the guest's CPUs, unconditionally
     wrapped in macOS Seatbelt or Linux `seccomp-bpf` on every boot (zero unsandboxed mode or
     opt-out flag). The guest's kernel is not trusted: see [SECURITY.md](SECURITY.md).

## Layout

- `flake.nix` — Nix flake (`packages.{rekernel,toolchain,compilerDriver,wasm2c,sysroot,libcxx,llvmWasm64,guestToolchain,zigWasm64,gnuUserland,postgresql_17,redis,codex,guestTools,distroDisk,selfHostDisk,selfHostImage}`, `checks`, `overlays.wasm64`, `lib.{mkUnikernelPkgs,mkDistroPkgs,mkUnikernel,mkSelfHostImage,mkKernelKit,mkSysroot,mkLibcxx,mkLlvmWasm64,mkGuestToolchain,mkZigWasm64,mkRustWasm64,mkBrowserToolsDisk,mkWasiGoPackage,mkGuestTools}`, `devShells.default`)
- `nix/pkgs.nix` — SMP `wasm64-unknown-linux-musl` Nixpkgs `crossSystem` powered by `rekernel _toolchain`
- `nix/mkSysroot.nix` — musl + `compiler_rt` + `crt0` sysroot
- `nix/mkLibcxx.nix` — LLVM 22 `libc++.a` + `libc++abi.a` with native Wasm EH + pthreads + `<filesystem>`
- `nix/mkLlvmWasm64.nix` — WebAssembly-only multicall LLVM 22 (`clang`/`clang++`/`wasm-ld`/`llvm-ar`/...) + `$dev` libs for Zig
- `nix/mkGuestToolchain.nix` — standalone guest `rekernel-toolchain` multicall driver (`cc`/`c++`/`ld`/`ar`/`pkg-config`)
- `nix/mkZigWasm64.nix` & `scripts/patch-zig-wasm64.py` — self-hosted Zig 0.17.1 (`zig` + patched `lib/zig` for `wasm64-linux-musl`)
- `nix/mkRustWasm64.nix` — Rust programs run from files (patched `std` and crates: `examples/codex-wasm64/patches`)
- `nix/rustToolchain.nix` — the pinned Rust release (official binaries + `rust-src`) that `mkRustWasm64` uses
- `nix/mkGuestTools.nix` & `nix/kwbox.c` — `kwjs`/`node`, `kwwasi`, `kwexecd`, `kwbox` for browser and Node.js guests
- `nix/overlay.nix` — self-contained Nixpkgs cross-overlay (multi-process `MAP_SHARED` `postgresql_17`, `redis`, `lua5_4`, `sqlite`, `jq`, `curl`, `openssl`, `python3Minimal`, `git`, GNU userland)
- `nix/mkUnikernel.nix` — declarative Nix unikernel builder invoking `rekernel seal --spec`
- `nix/programFiles.nix` — programs of a guest package set in an image, with the links and data of their packages
- `nix/mkSelfHostImage.nix` — native image of LLVM 22, CMake, Ninja and GNU userland that builds wasm64 programs
- `nix/checks.nix` — tests of images (`nix build .#checks.<system>.{modes,features,programs,servers,selfhost,browser,hostile}`)
- `nix/mkKernelKit.nix` — declarative Nix guest kernel builder with `extraPatches` / `extraConfig` / `extraConfigFragments`
- `nix/mkBrowserToolsDisk.nix` — declarative Nix builder for sparse ext4/`.kwsparse.gz` browser tools disks (thin `wasm64` OS core + `kwwasi` `wasm32-wasip1` tools + `kwjs` JS tools)
- `nix/mkWorkerGuest.nix` & `guest/worker_init.c` — guest of a Cloudflare Worker: programs as static modules (64 MiB for all of them), a kernel with compressed swap, and its PID 1
- `nix/mkWasiGoPackage.nix` — zero-patch `GOOS=wasip1 GOARCH=wasm` Go WASI CLI builder (e.g. `tsgo`)
- `examples/hello/` & `examples/postgres/` — declarative Nix unikernel flake examples
- `cloudflare/` — runs that guest in a Durable Object: disks and swap in its SQLite, and host commands (`curl`, `git-remote-https`, `hotbed`). `cloudflare/test/workerd-git-bench.mjs` times git on a large repository in it
- `build.zig` / `build.zig.zon` — Zig 0.17.1 build & test definitions (`zig build`, `zig build test`)
- `src/main.zig` — CLI entrypoint (`build`, `seal`, `run`, `exec`, `ps`, `stop`, `start`, `rm`, `mkdisk`, `_toolchain`)
- `src/spec.zig` — declarative JSON manifest (`--spec`) & CLI flag parser (`EnvPair`, `PortSpec`, `AppSpec`, `AssetMapping`)
- `src/toolchain.zig` — pure-Zig zero-Node `wasm64-unknown-linux-musl` SMP cross-compiler/linker driver
- `src/toolchain_host_main.zig` & `src/toolchain_guest_main.zig` — the same driver as a program of its own (`rekernel-toolchain`), for the Nix builders and for the guest
- `src/cpio.zig` — reproducible SVR4 `newc` CPIO reader/writer & `RootfsOverlay`
- `src/xfs.zig` — pure-Zig sparse XFS v5 materializer (embedded `src/xfs_template.bin` + UUID/label/CRC32C stamper; grown online in guest via `XFS_IOC_FSGROWFSDATA`)
- `src/ext2.zig` — pure-Zig sparse Linux `ext2`/`ext4`-mountable disk formatter
- `src/wasm.zig` — custom sections of a kernel for the browser: its files, its command line
- `src/wasm_obj.zig` — pure-Zig relocatable Wasm64 `.o` localizer, symbol inspector, `main` arity/renamer, ctor deferrer
- `src/wasm_codec.zig` & `src/wasm_ops.zig` — reader and writer of Wasm modules, and of their instructions, for the passes below
- `src/program.zig` — runs those passes over a linked program, for the host that it is for
- `src/wasm_task.zig` — pass over every linked program: its TLS, its catches, and polls in its loops where nothing else stops it
- `src/wasm_fork.zig` — pass that gives a program `fork()`: its call stack can be unwound and wound up again
- `src/wasm_fork_function.zig` — the two versions of a function that `fork()` may be behind: the usual one, and one to resume in
- `src/wasm_liveness.zig` — which locals a call leaves needed
- `src/wasm_mmu.zig` — pure-Zig 4 GiB software-MMU pass with CoW `fork()` and branch-hinting, for programs of a browser's guest and of images that are replayed
- `src/program_link.zig` — links such programs, for the toolchain and for `rekernel seal`
- `src/wasm_static.zig` — programs linked for the one address that they have in an address space of their own
- `src/wasm_window.zig` — pass over programs of other native images, whose address spaces are the host MMU's
- `src/image_apps.zig` — makes an image's programs a part of its kernel, or files of its own, as its mode says (`fused`, `separate`)
- `src/image_programs.zig` — finishes the latter; the guest's file for one only names it
- `src/program_glue.zig` — C code between the compiled programs and the compiled kernel
- `guest/init.c` — PID 1 of an image whose command is a program from a file; `rekernel exec` runs programs by its exec server
- `guest/entry.c` & `guest/program.c` — where the kernel calls its image, as PID 1, and the program of a `fused` one
- `guest/net.c` — the guest's network device, brought up before its first program runs
- `guest/disks.c` — mounts an image's disks before its first program runs
- `src/kit.zig` — what `mkKernelKit` makes: kernels, headers, the C library
- `src/image_source.zig` — C code that is a part of an image: `guest/image.h` for what it was sealed with
- `src/guest_compiler.zig` — compiles the apps of an image, and what is linked to its kernel
- `src/unikernel.zig` — pure-Wasm64 `CONFIG_KW_UNIKERNEL` linker driver (`--kit`, `--app`, `wasm-ld --shared-memory`)
- `src/native.zig` — pure-Zig parallel `wasm2c` + C shard compiler driver, and what of `runtime/` goes into an image
- `src/workers.zig` — threads that share work
- `src/cluster.zig` & `src/cluster_switch.zig` — `rekernel cluster`: machines that run the same way each time, and the switch between them
- `src/container.zig` & `src/container_cli.zig` — container lifecycle, and its command line
- `src/container_state.zig` — a container's directory: state, lock, names
- `src/supervisor.zig` — the process that runs a container, and connects `rekernel exec` to it
- `src/control.zig` — the Unix socket between the two
- `src/vsock.zig` & `src/guest_exec.zig` — the host's end of `AF_VSOCK` (`kwvsock`), and the protocol of the guest's exec server
- `src/disk_image.zig` — new disk images (`mkdisk`, roots of containers)
- `src/seal.zig` — orchestrates asset packing, pure-Wasm64 unikernel linking, and `wasm2c` AOT sealing
- `src/snapshot.zig` — images that start with the memory of a machine that started before (`--snapshot`)
- `scripts/apply-kernel-patches.py` — applies guest kernel patches from `unkernel/kernel/patches/linux/` + downstream `--extra-patch` / `--extra-config`
- `scripts/check-submodules-main.py` — enforces that `.gitmodules`, `flake.nix`, and `flake.lock` track `main` for every submodule and `semistrict/*` fork input, and that every pinned commit is on `origin/main`
- `scripts/bench-selfhost.sh` — times a CMake + Ninja build in self-hosting images against each other and native toolchains
- `test/modes.sh` — tests both modes, natively and in Node.js (`test/browser-boot.mjs`)
- `test/verify-programs.mjs` — whether a browser lets programs run: unkernel's verifier on each
- `test/features.sh` & `test/fixtures/features/` — tests snapshots, deterministic runs, clusters, the display and libraries
- `test/sockets.sh` — tests connections between programs of a native image and the host
- `test/containers.sh` — tests the life of containers
- `test/fuzz/` — fuzzers of the tool and of images, with a kernel that attacks the host (`hostile_kernel.c`)
- `test/servers/` — tests of PostgreSQL, Redis, git and make, for native images (`nix/checks.nix`) and Node.js (`test/servers.test.ts`)
- `scripts/build-program-test.sh` — builds the kernel of `unkernel/test/programs.test.ts` (programs run from files)
- `SECURITY.md` — what is trusted and what is not, and what keeps a guest in its place
- `runtime/rekernel_host.zig` — the host of native images: all of the files below, each with what it is for at its top
- `runtime/{executable,options,cmdline,library}.zig` — an image as a program, or as a library (`unkernel_w2c.h`)
- `runtime/{machine,cpu_threads,fibers,waits,futex,clock,ticker,signals,wasm2c}.zig` — the machine, its CPUs as threads, a
  native stack for each of the guest's tasks, waiting, interrupts, and what is compiled C
- `runtime/{program_host,programs,address_spaces,windows,page_tables}.zig` & `runtime/{uk_programs.{c,h},uk_catch.h}` — programs with
  address spaces of their own: what the kernel asks for them, their instances, and the address spaces, of the host's MMU or of software
- `runtime/{storage,block,dax,ethernet,vsock,display,wasi,absent_devices}.zig` — the guest's devices
- `runtime/{kwnet_broker,udp_flows}.zig` — the other end of the guest's Ethernet device, outside of the sandbox
- `runtime/{host_tcp,tcp_calls,fd_passing}.zig` — TCP connections of the guest that are sockets of the host
- `runtime/{schedule,replay,snapshot,cluster_node}.zig` — runs that are the same each time, and snapshots
- `runtime/sandbox.zig` — the host's sandbox (Seatbelt, seccomp-bpf)
- `runtime/power_button.zig` — SIGTERM and SIGINT, by which the image's command ends in good order
- `runtime/shared.zig` — what the `rekernel` tool uses of these too
- `wabt/` — git submodule (`semistrict/wabt`, `wasm2c` compiler & C Wasm runtime)
- `unkernel/` — git submodule (`semistrict/unkernel`)

## Conventions

- Zig 0.17.1 (`zig build`, `zig build test`), zero external runtime dependencies.
- Keep `rekernel` generic; never hardcode downstream project names.
- Push verified changes directly to `main`.
- No `Signed-off-by` or `Co-Authored-By` trailers in commits.

### Submodules & Fork Flake Inputs (`main`-only)

- Every git submodule in `.gitmodules` (`unkernel`, `wabt`, etc.) MUST explicitly set `branch = main` — never a feature or `t3/*` branch.
- Every `semistrict/*` input in `flake.nix` and `flake.lock` MUST track its fork's `main` branch (e.g. `github:semistrict/unkernel`, no feature/`t3/*` ref and no pinned `rev` in `original`).
- Every pinned submodule commit in `rekernel` MUST already be landed on `origin/main` of its fork (never point `rekernel` at an unmerged branch commit), and `flake.lock`'s `locked.rev` MUST match the submodule's pinned gitlink SHA.
- Run `python3 scripts/check-submodules-main.py` after any submodule or `flake.lock` update; CI enforces these rules on every push and pull request.
