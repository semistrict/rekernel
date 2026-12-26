# rekernel

**An "unkernel unikernel" builder and container runtime**, built on top of
[unkernel](https://github.com/pithings/unkernel) ([unkernel.dev](https://unkernel.dev/),
via our [`semistrict/unkernel`](https://github.com/semistrict/unkernel) fork)
and our patched [`wabt` (`wasm2c`)](https://github.com/semistrict/wabt).

While upstream [unkernel](https://github.com/pithings/unkernel) compiles Linux
7.x to WebAssembly and emulates unmodified `aarch64` userspace binaries inside
it, `rekernel` fuses **unkernel's Linux 7.4 `arch/wasm` kernel** together with
**pure-Wasm64 userspace applications** into a single AOT-compiled,
multi-process SMP, sandboxed native binary (an **unkernel unikernel**) — using
**Nix** as the declarative build interface and a native **Zig 0.17.1** CLI
(`rekernel`) as the sealer and persistent real-disk container runtime.

### Key Properties

- **Full macOS & Linux support:** Native first-class support for both **macOS
  (`arm64`)** and **Linux (`amd64` and `arm64`)** — same Linux 7.4 guest, same
  persistent real-disk & FS-DAX storage, same multi-process SMP, and same
  unconditional sandboxing (macOS Seatbelt / Linux `seccomp-bpf`) across both
  platforms.
- **VM-grade (or stronger) sandboxing:** Every instruction runs under strict
  Wasm64 linear-memory SFI + typed CFI + zero JIT, unconditionally wrapped in
  macOS Seatbelt or Linux `seccomp-bpf` with zero host filesystem or raw
  `socket()`/`connect()` authority (see [SECURITY.md](SECURITY.md)).
- **Native speed:** Pure-Wasm64 Linux + userspace AOT-compiled via `wasm2c`,
  ThinLTO, PGO, and `SEGUE`, backed by zero-copy host-file FS-DAX (`--dax` +
  XFS `-o dax=always`) so concurrent processes share host pages with zero guest
  page-cache duplication (see [benchmarks/](benchmarks/README.md)).
- **No KVM, hypervisor, or VM daemon required:** Runs as a plain unprivileged
  executable on macOS and Linux — including nested cloud VMs and containers
  where `/dev/kvm` or virtualization extensions are unavailable — with full
  multi-process SMP (`--cpus`, process-split COW `fork()`), zero ARM emulation,
  and zero Node.js dependency.

### Limitations

- **No RWX / no installing new binaries after seal:** Because the entire guest
  (Linux 7.4 + userspace) is AOT-compiled with zero JIT and strict no-RWX code
  execution, you cannot install or execute new compiled binaries inside a
  running container after sealing. Include every required binary declaratively
  at build time (`apps = [ ... ]` in Nix or `--app` in `rekernel seal`), or run
  scripts through an included interpreter (`lua`, `python3`, SQL, etc.).
- **Unikernel-level isolation boundary:** Programs that are
  [fused into the kernel](#fused-programs-and-programs-with-address-spaces-of-their-own)
  share its Wasm64 linear memory (with COW userland globals per forked process),
  and others are kept apart by the checks of compiled code; the
  hard isolation boundary is around the unikernel itself (Wasm64 SFI + CFI +
  host Seatbelt/`seccomp-bpf`). Run mutually untrusted tenants in separate
  `rekernel` instances.

- **Software-MMU process isolation (`--target web`):** Programs built with
  `REKERNEL_LINK_MODE=pic-mmu` (the `mkDistroPkgs` default) run in isolated
  4 GiB software-MMU virtual address spaces with CoW `fork()`; plain `pic`
  programs share linear memory without isolation (see
  [below](#programs-from-files-in-a-browser-or-nodejs)).

## Declarative Unikernels with Nix

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rekernel.url = "github:semistrict/rekernel";
  };

  outputs = { self, nixpkgs, rekernel }:
    let
      system = "aarch64-darwin"; # or "x86_64-linux" / "aarch64-linux"
      kitDir = /path/to/unikernel-smp;
      pkgsWasm64 = rekernel.lib.${system}.mkUnikernelPkgs { inherit kitDir; };
      pg = pkgsWasm64.postgresql_17;
    in {
      packages.${system}.default = rekernel.lib.${system}.mkUnikernel {
        name = "postgres-unikernel";
        inherit kitDir;
        apps = [
          { name = "postgres"; pkg = pg; bin = "postgres"; }
          { name = "initdb";   pkg = pg; bin = "initdb"; }
        ];
        assets = {
          "/usr/share/postgresql" = "${pg}/share/postgresql";
        };
        env = { PGDATA = "/var/lib/postgresql/data"; };
        ports = [ "5432:5432" ];
        entrypoint = [ "/usr/bin/postgres" ];
        cmd = [ "-D" "/var/lib/postgresql/data" ];
        memoryMiB = 256;
      };
    };
}
```

Build with `nix build` (or `rekernel build`) and run directly — the host OS
sandbox (macOS Seatbelt / Linux `seccomp-bpf`) is unconditionally enforced on
every boot, with full multi-process SMP (`--cpus`):

```sh
./result/bin/postgres-unikernel --cpus 16
```

## Direct CLI Sealing (`rekernel seal`)

```sh
zig build -Doptimize=ReleaseSafe
zig build test

./zig-out/bin/rekernel seal \
  --kit /path/to/unikernel-smp \
  --app hello=examples/hello/hello.c \
  -e GREET_WHO=wasm64 \
  --entrypoint /usr/bin/hello \
  -o build/hello-unikernel

./build/hello-unikernel --cpus 4
```

## Programs from Files in a Browser or Node.js

A kernel sealed with `--target web` also runs `wasm64` programs from its disks:
`exec` has the host instantiate them on the kernel's own memory, function table
and `kw_sys_*` exports, so a system call is a WebAssembly call, and starting a
program that has run before takes a fraction of a millisecond.

By default, `mkDistroPkgs` links programs with `REKERNEL_LINK_MODE=pic-mmu`,
applying our pure-Zig software-MMU pass (`src/wasm_mmu.zig`) and automatic
link-time `fork()` detection + unwind/rewind pass (`src/wasm_fork.zig`, zero
Binaryen dependency). Each `pic-mmu` process runs in its own isolated 4 GiB
virtual address space backed by Linux Sv48 page tables with real CoW `fork()`,
`MAP_SHARED`, `mprotect()`, and SMP futexes across CPUs — running unmodified
multi-process servers such as PostgreSQL 17 and Redis 8 (`BGSAVE` CoW `fork()`),
GNU Bash, Python 3, Vim, and Git directly from files. Programs that don't call
`fork()` automatically skip unwind instrumentation, and `REKERNEL_LINK_MODE=pic`
is available for plain NOMMU position-independent programs. In the flake:

- `lib.<system>.mkDistroPkgs { }`: Nixpkgs built as `pic-mmu` programs run from files.
- `lib.<system>.mkLibcxx`: LLVM 22 `libc++.a` + `libc++abi.a` with native Wasm EH (`-fwasm-exceptions`), pthreads, and `<filesystem>`.
- `lib.<system>.mkLlvmWasm64`: WebAssembly-only multicall LLVM 22 (`clang`, `clang++`, `wasm-ld`, `llvm-ar`, …) plus `$dev` static libraries for Zig.
- `lib.<system>.mkGuestToolchain`: standalone `rekernel-toolchain` guest driver (`cc`/`c++`/`ld`/`ar`/`pkg-config` running `wasm_pic`/`wasm_fork`/`wasm_mmu` natively in-guest).
- `lib.<system>.mkZigWasm64`: self-hosted Zig 0.17.1 (`zig` + patched `lib/zig` for `wasm64-linux-musl`).
- `lib.<system>.mkRustWasm64`: Rust programs, with a patched `std` and crates.
- `packages.<system>.{gnuUserland,postgresql_17,redis,codex,guestTools,libcxx,llvmWasm64,guestToolchain,zigWasm64}`: built with these; `distroDisk` is the runtime ext4 image, and `selfHostDisk` is the complete self-hosting ext4 image (LLVM 22, Zig 0.17.1, `rekernel-toolchain`, CMake, Ninja, Perl, Bison, Flex, M4, GNU Make, `e2fsprogs`, dev libraries, and sysroots) capable of compiling PostgreSQL 17, Redis 8, `wabt`/`wasm2c`, musl, and `rekernel` itself inside a 4-CPU `pic-mmu` guest.

`unkernel/guest/src/rk_browser_init.c` is an init for such a guest.

## Fused Programs, and Programs with Address Spaces of Their Own

An image has its programs in one of two ways. `rekernel seal` makes both of the same objects and the same command, for a
native image and for one in a browser (`--target web`):

| | Fused | Own address spaces |
| --- | --- | --- |
| The program | is a part of the kernel, and the compiler optimises both as one | is a module of its own, started from its file |
| A system call | is a function call | is a function call |
| Its memory | is a part of the kernel's | is an address space from the host's MMU, or from software in a browser |
| `fork()` | in native images only, with a host process and a CPU for each process | everywhere, with as many processes as there is memory for |

By default a program is fused if it is the only one and starts no others. `seal` finds that out from what the linker
keeps of it: a program that can get to `fork()`, `posix_spawn()`, `system()` or the like has an address space of its own, as
all have as soon as there is a second one. Options of `seal` that only a fused program can have, such as `--lib`,
`--snapshot` and `--deterministic-fuel`, decide too. `--fuse always` or `--fuse never` (`mkUnikernel`'s `fuse`) is for who
knows better:

```sh
rekernel seal --kit "$KIT" --app hello=hello.c -o hello.image               # fused
rekernel seal --kit "$KIT" --app server=server.o --app tool=tool.o -o server.image    # each on its own
rekernel seal --kit "$KIT" --app server=server.o --fuse always -o server.image
```

Among the files of the image (`--asset`, `mkUnikernel`'s `assets`), those that can be executed and are what
`mkUnikernelPkgs` or `rekernel _toolchain cc` makes of a program are programs too. An image that has some is one whose
programs have address spaces of their own.

Native images can have such programs on Linux and on Macs with Apple silicon. The guest's pages are as large as those of
the machine that seals the image: 4 KiB, or 16 KiB on a Mac. The kit has a kernel for each
(`mkKernelKit { pageSizes = [ 4 16 ]; }`, the default where hosts can have either).

All of the guest's CPUs are threads of one host process then, and what the image starts with is an init of its own
(`guest/init.c`). In comparison with fused programs that `fork()`, where each process is a host process:

- there can be more processes than CPUs, and `fork()` and `execve()` take a fraction of the time;
- a trap ends the process by a signal, as an access outside of its memory does, and not the image;
- `fork()` fails in a signal handler (`ENOSYS`), as in a browser's guest;
- memory costs more when it is touched for the first time;
- programs use Linux's own sockets, `epoll` among them, and see an Ethernet device `eth0` (`10.0.2.15/24`, gateway
  `10.0.2.2`, name server `10.0.2.3`). TCP connections to outside, and to published ports (`-p`), are sockets of the
  host, at its speed; UDP and ICMP go through `eth0`. The options are those of
  [Outbound Networking](#outbound-networking---no-net----allow-host);
- one process is kept from another's memory by the bounds checks of compiled code and by the guest kernel, not by the
  host's process boundary. Around the image are the same sandbox and the same checks (see [SECURITY.md](SECURITY.md)).

`selfHostProgramsImage` is the image below with such programs.

## A Native Image That Builds Software (`selfHostImage`)

`packages.<system>.selfHostImage` is bash, the GNU userland, CMake, Ninja, LLVM 22 and
`rekernel-toolchain` fused into one native unikernel, with the sysroot and libc++ they compile
against. Every compiler that Ninja starts is a `fork()` and an `execve()` on a guest CPU of its own,
so give it more CPUs than jobs. It builds relocatable wasm64 programs, for the next image:

```sh
nix build .#selfHostImage
tar -C my-project -cf source.tar .
./result/bin/rekernel-selfhost --cpus 32 --disk source.tar:ro -- -c '
  mkdir /tmp/src && cd /tmp/src && cmake -E tar xf /dev/wda &&
  cmake -S . -B /tmp/out -G Ninja && ninja -C /tmp/out -j16'
```

`lib.<system>.mkSelfHostImage` builds one of other `programs`, `assets` and
[PGO](#profile-guided-optimization-pgo) workload, and `scripts/bench-selfhost.sh` compares it with
native toolchains.

## Containers (`run` / `exec` / `stop` / `start`)

`rekernel run` boots an image with a disk of its own, on which everything stays that its programs write anywhere in
the root directory. The files of the image are below that, as the layers of a container are: they are the image's own
again in the next container.

```sh
# In the background, with 4 CPUs and a port of this machine
rekernel run -d --name web --cpus 4 -p 8080:80 ./result/bin/web-image

rekernel ps
rekernel exec web ls -l /var/log        # beside the image's command
rekernel exec -i web sh -c 'cat >/etc/motd' <motd
rekernel stop web                       # SIGTERM to the command, which has 10 s to end
rekernel start web                      # with the options, and the files, that it had
rekernel rm -f web
```

A container ends when its command does, and its exit code is that of `rekernel run`. `run -d` returns once programs
can run in it. What follows the image is a command in place of its own. The command has the console of the image,
which is a terminal: input from a file or a pipe is typed there, with Ctrl-D for its end (`exec -i` has pipes, for
what is not text). With `-d` nobody types. All that there is of a container is in `~/.rekernel/containers/NAME` (or
`$REKERNEL_HOME/containers/NAME`), among it `console.log`, which has the output of one in the background.

`rekernel exec` needs an image whose
[programs have address spaces of their own](#fused-programs-and-programs-with-address-spaces-of-their-own).
There are only pipes for its programs, no terminal. Without `-i` they get no input.

### Disks

The disk for the root directory is XFS that the guest maps (FS-DAX) rather than copies: programs share the pages of
the host's file, and none of them is in the guest's memory too. `--root-mode blk` is a block device with ext4 instead,
`--root-size` sets its size (256 MiB; it is a sparse file). Further disks are for data that outlives a container, or
that containers share. `rekernel mkdisk` makes one, without `mkfs`, and the environment says where it is mounted:

```sh
rekernel mkdisk vol.img --size 1024 --label pgdata
rekernel run --name init -e REKERNEL_DAX_MOUNT=/var/lib/postgresql --dax vol.img ./result/bin/postgres-unikernel \
  /usr/bin/initdb -D /var/lib/postgresql/data
rekernel run -d --name pg -e REKERNEL_DAX_MOUNT=/var/lib/postgresql --dax vol.img ./result/bin/postgres-unikernel
```

(`REKERNEL_DISK_MOUNT` is the same for `--disk`.) A disk that one image can write to is no other image's at the same
time: that is an error, unless both have it as `PATH:ro`.

XFS maps files only if its blocks are as large as the guest's pages. Those of `mkdisk` have 4 KiB, so on Macs with
Apple silicon, whose pages have 16 KiB, the guest's page cache holds copies: slower, but nothing else changes.

## Outbound Networking (`--no-net` / `--allow-host`)

Outbound TCP, UDP, and DNS (`/etc/resolv.conf` auto-seeded if absent) are
**allowed by default** through a pre-sandbox `SCM_RIGHTS` egress broker —
keeping the sandboxed Wasm process itself free of raw `socket()`/`bind()`/
`connect()` syscalls under macOS Seatbelt and Linux `seccomp-bpf` while
delivering 1-hop native socket speed on subsequent `send`/`recv`/`kqueue`/`epoll`
calls (including across `fork()`ed SMP worker processes):

```sh
# Default: outbound TCP/UDP/DNS allowed
./result/bin/my-unikernel --cpus 4

# Restrict outbound traffic to an explicit allowlist (IP, CIDR, or hostname, optional :PORT)
./result/bin/my-unikernel --cpus 4 --allow-host api.example.com:443 --allow-host 10.0.0.0/8

# A server on the host itself, on its loopback interface: only for who names it (programs with address spaces of their own)
./result/bin/my-unikernel --cpus 4 --allow-host 10.0.2.2:5432

# Deny all outbound networking completely
./result/bin/my-unikernel --cpus 4 --no-net
rekernel run -d --name isolated --no-net ./result/bin/my-unikernel
```

During Wizer-style `--snapshot` capture, outbound networking and interactive
stdin are unconditionally disabled so partial evaluation never crosses into
non-deterministic external I/O (deterministic `clock_gettime` reads continue
normally and resume smoothly via `RKSNAP01`).

## Host-File FS-DAX (`--dax` + XFS/ext4 `-o dax=always`)

Attach host disk images directly into Wasm64 linear memory at `>= 4 GiB` via
`MAP_SHARED` (`kwdax0`, `kwdax1`, ...) so guest XFS or ext4 mounts (`mount -o
dax=always /dev/kwdax0 /mnt`) bypass the guest page cache completely and share
physical host file pages across concurrent `rekernel` processes with zero
per-process RAM duplication:

```sh
./result/bin/my-unikernel --cpus 4 --mem 256 --dax data.xfs        # read-write
./result/bin/my-unikernel --cpus 4 --mem 256 --dax shared.xfs:ro   # shared read-only
```

## Wizer-Style Post-Boot Snapshots (`--snapshot` / `--snapshot-dax-mib`)

Seal a compressed sparse-LZ4 `RKSNAP01` post-boot memory snapshot right inside
the native binary so every invocation skips Linux `start_kernel()`, initcalls,
rootfs/initrd setup, and (optionally) upfront `kwdax` `struct page` allocation
— resuming directly into the pure-Wasm64 universal entry point
(`kw_unikernel_entry`) with fresh runtime `argv`, `--env`, `--port`, and `--dax`
images:

```sh
# CLI: bake a post-boot SMP snapshot (with optional pre-warmed 512 MiB DAX slot)
rekernel seal --kit "$KIT" --app myapp=myapp.o --snapshot --snapshot-dax-mib 512 -o build/myapp

# Nix: enable declaratively in mkUnikernel
rekernel.lib.${system}.mkUnikernel {
  name = "myapp";
  inherit kitDir;
  apps = [ { name = "myapp"; pkg = pkgsWasm64.myapp; } ];
  snapshot = true;
  snapshotDaxMiB = 512;
}
```

## Deterministic Execution & Cross-ISA Replay (`--deterministic-fuel`)

Seal any unikernel with `--deterministic-fuel` (or `deterministicFuel = true` in
`mkUnikernel`) to emit an exact Wasm64 instruction-fuel counter at every
function entry and loop header in `wasm2c`. At runtime, `--deterministic`
replaces host clocks, entropy, timers, `memory.atomic.wait`/`notify`, and
multi-process `fork()` scheduling with a virtual clock, SplitMix64 PRNG, instant
sleep fast-forwarding, and a single-CPU execution baton:

```sh
# Seal with exact wasm2c fuel instrumentation
rekernel seal --kit "$KIT" --app myapp=myapp.o --deterministic-fuel -o build/myapp

# Bit-exact replay with whole-machine SHA-256 verification (128 MiB guest RAM + clock + PRNG + exit)
./build/myapp --deterministic --seed 42 --epoch 1704067200 --verify-hash

# Explore alternative deterministic multi-process / SMP interleavings
./build/myapp --deterministic --seed 42 --schedule 1 --keyframe-every 5 --verify-hash
```

Because execution fuel, virtual time, PRNG, and 4 KiB memory hashing are
100% independent of host CPU silicon, host page size, and OS timers, sealing the
same `.wasm` binary on **macOS Apple Silicon (`arm64`)** and **Linux (`amd64`)**
produces the **exact same 256-bit `REKERNEL_DET_HASH`**, virtual timestamp,
random bytes, and `fork()` interleaving trace.

### Parallel Deterministic Multi-Node Clusters (`rekernel cluster`)

Run `N` sandboxed unikernel nodes in **true parallel** across host OS processes
and CPU cores with Chandy–Misra–Bryant (CMB) bounded-lookahead barriers over
virtual `hnet` TCP sockets (`10.0.0.1` .. `10.0.0.N`):

```sh
# Run an 8-node parallel deterministic cluster with 1 ms virtual link latency
rekernel cluster --nodes 8 --seed 42 --epoch 1704067200 --lookahead-ns 1000000 --verify-hash ./build/myapp
```

Each node receives `REKERNEL_NODE_ID`, `REKERNEL_CLUSTER_NODES`, and
`REKERNEL_NODE_IP` automatically, uses standard POSIX TCP sockets
(`bind`/`listen`/`accept`/`connect`/`send`/`recv`/`poll`), runs concurrently up
to the safe horizon `GVT + lookahead_ns`, and produces identical per-node
`REKERNEL_DET_HASH` and combined `REKERNEL_CLUSTER_HASH` digests across runs,
core counts, and host ISAs (**macOS `arm64` ↔ Linux `amd64`**).

## Custom Guest Kernel Patches (`mkKernelKit` / `patch-kernel`)

Downstream projects can apply custom guest Linux 7.4 patches and Kconfig
overrides declaratively in Nix without modifying `rekernel`:

```nix
customKit = rekernel.lib.${system}.mkKernelKit {
  name = "custom-kernel-kit";
  linuxSrc = ./path/to/linux-7.4-wasm;
  baseKitDir = /path/to/unikernel-smp; # reuses sysroot/ and uctors.o
  extraPatches = [
    ./kernel-patches/0001-custom-driver.patch
    ./kernel-patches/0002-custom-dax.patch
  ];
  extraConfig = {
    CONFIG_MY_DRIVER = "y";
  };
  extraConfigFragments = [ ./kernel-patches/extra.config ];
};

packages.${system}.default = rekernel.lib.${system}.mkUnikernel {
  name = "my-app";
  kitDir = customKit;
  apps = [ ... ];
};
```

Or directly from the CLI against a local Linux source tree:

```sh
rekernel patch-kernel /path/to/linux-7.4-wasm \
  --extra-patch ./kernel-patches/ \
  --extra-config CONFIG_MY_DRIVER=y \
  --extra-config ./kernel-patches/extra.config
```

## Profile-Guided Optimization (PGO)

`rekernel` supports two-stage LLVM PGO (including indirect-call value profiling
for `CALL_INDIRECT` dispatch and multi-process SMP profile merging under the
always-on Seatbelt/`seccomp-bpf` sandbox).

### Declarative PGO in Nix (`mkUnikernel`)

Pass `pgoWorkload` (and optional `pgoNativeBuildInputs`) to run a
representative training workload automatically during `nix build`:

```nix
packages.${system}.default = rekernel.lib.${system}.mkUnikernel {
  name = "postgres-unikernel";
  inherit kitDir;
  apps = [ { name = "postgres"; pkg = pg; bin = "postgres"; } ];
  ports = [ "15432:5432" ];
  lto = true;
  pgoNativeBuildInputs = [ pkgs.postgresql_17 ];
  pgoWorkload = ''
    # $REKERNEL_PGO_BIN is the instrumented unikernel; $REKERNEL_PGO_DIR is pre-set.
    "$REKERNEL_PGO_BIN" --cpus 8 --mem 256 -p 15432:5432 -- \
      -D /pgdata -c listen_addresses=0.0.0.0 -c port=5432 &
    PID=$!
    for _ in $(seq 1 50); do
      pg_isready -h 127.0.0.1 -p 15432 -q && break
      sleep 0.2
    done
    pgbench -h 127.0.0.1 -p 15432 -U postgres -i -s 1 postgres
    pgbench -h 127.0.0.1 -p 15432 -U postgres -c 4 -j 4 -S -M prepared -T 3 postgres
    pgbench -h 127.0.0.1 -p 15432 -U postgres -c 4 -j 4 -T 3 postgres
    kill -TERM "$PID" && wait "$PID" || true
  '';
};
```

Or pass a pre-merged profile offline with `pgoProfile = ./my-app.profdata;`.

### 1-Step PGO via CLI (`rekernel seal --pgo-cmd`)

```sh
rekernel seal --kit "$KIT" --app postgres=postgres_smp.o --lto --opt O3 \
  --pgo-cmd './scripts/train-pg.sh' \
  -o build/app
```

`--pgo-cmd` automatically seals an instrumented binary, exports `$REKERNEL_PGO_BIN`
and `$REKERNEL_PGO_DIR`, executes your training command, merges all valid
`.profraw` profiles via `llvm-profdata`, and seals the final PGO + ThinLTO
binary (with `ld.lld` call-graph hot-function layout and `-fsplit-machine-functions`
hot/cold block splitting on Linux `x86_64`).

### Manual Multi-Step PGO via CLI (`rekernel seal`)

```sh
# 1. Seal an instrumented training binary
rekernel seal --kit "$KIT" --app postgres=postgres_smp.o --lto --opt O3 \
  --pgo-gen /tmp/pgo-raw -o build/app-pgo-gen

# 2. Run your representative workload (REKERNEL_PGO_DIR pre-opens rk.profraw
#    before entering Seatbelt/seccomp-bpf so forked SMP workers merge cleanly)
REKERNEL_PGO_DIR=/tmp/pgo-raw ./build/app-pgo-gen --cpus 8 -- ...

# 3. Merge raw profile data with LLVM
llvm-profdata merge -o /tmp/app.profdata /tmp/pgo-raw/*.profraw

# 4. Seal the final PGO-optimized binary
rekernel seal --kit "$KIT" --app postgres=postgres_smp.o --lto --opt O3 \
  --pgo-use /tmp/app.profdata -o build/app
```

## Benchmarks

Structured benchmark results (PostgreSQL 17.12 `pgbench` on XFS-DAX, SQLite
3.54.0, and 16-process FS-DAX page-cache deduplication across macOS `arm64` and
Linux `amd64`) are tracked in [benchmarks/](benchmarks/README.md).

## Fuzzing & Verification

`rekernel` fuzzes the entire pipeline from untrusted manifests/CPIO/Wasm64
modules through `wasm-opt`, `wasm-ld`, `wasm2c`, C compilation/ThinLTO/PGO, and
**executing the final sealed native binary** under Seatbelt / `seccomp-bpf`.
See [test/FUZZING.md](test/FUZZING.md):

```sh
zig build test                                            # unit tests + fuzz corpus replay
zig build fuzz --fuzz=50K                                 # coverage-guided Zig parser/codec/wire fuzzers
nix build .#checks.x86_64-linux.cow-fork                  # fork, exec, threads, signals, sockets of a native image
nix build .#checks.x86_64-linux.fuse                      # which programs are fused into the kernel, natively and in Node.js
nix build .#checks.x86_64-linux.programs                  # programs with address spaces of their own, sockets, containers
nix build .#checks.x86_64-linux.selfhost                  # selfHostImage builds a CMake project on 16 jobs
python3 scripts/fuzz-toolchain.py --phase wasm-exec       # direct full-Wasm64 -> seal (O0/O3/LTO/PGO) -> execute
python3 scripts/fuzz-toolchain.py --phase all --kit "$KIT" # full E2E including C synthesis & Linux 7.4 adversarial harness
```

## Security Model

See [SECURITY.md](SECURITY.md): **Wasm64 AOT SFI (`wasm2c`) + Typed CFI + Zero
JIT + Process-Split SMP COW `fork()` + Host OS Sandbox (macOS Seatbelt / Linux
`seccomp-bpf`)**.

## License

`rekernel` is licensed under the **GNU General Public License v2.0 or later**
(`GPL-2.0-or-later`); see [LICENSE](LICENSE).

The Rust `std` and `libc` patches in
[`examples/codex-wasm64/patches/rust-std`](examples/codex-wasm64/patches/rust-std)
and [`examples/codex-wasm64/patches/libc`](examples/codex-wasm64/patches/libc)
are under `MIT OR Apache-2.0`, as Rust itself is.

Submodules retain their own upstream licenses:

- [`unkernel/`](unkernel/) — `GPL-2.0-or-later` (with Linux kernel patches
  under `GPL-2.0-only` and its JS SDK/web components under `MIT`).
- [`wabt/`](wabt/) — `Apache-2.0`.
