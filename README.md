# rekernel

**An "unkernel unikernel" builder and container runtime**, built on top of
[unkernel](https://github.com/pithings/unkernel) ([unkernel.dev](https://unkernel.dev/),
via our [`semistrict/unkernel`](https://github.com/semistrict/unkernel) fork)
and our patched [`wabt` (`wasm2c`)](https://github.com/semistrict/wabt).

While upstream [unkernel](https://github.com/pithings/unkernel) compiles Linux
7.x to WebAssembly and emulates unmodified `aarch64` userspace binaries inside
it, `rekernel` fuses **unkernel's Linux 7.4 `arch/wasm` kernel** together with
**pure-Wasm64 userspace applications** into a single AOT-compiled, SMP,
sandboxed native binary (an **unkernel unikernel**) — using
**Nix** as the declarative build interface and a native **Zig 0.17.1** CLI
(`rekernel`) as the sealer and persistent real-disk container runtime.

### Key Properties

- **Full macOS & Linux support:** Native first-class support for both **macOS
  (`arm64`)** and **Linux (`amd64` and `arm64`)** — same Linux 7.4 guest, same
  persistent real-disk & FS-DAX storage, same SMP, and same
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
  SMP (`--cpus`, each CPU a thread of the host), zero ARM emulation,
  and zero Node.js dependency.

### Limitations

- **No RWX / no installing new binaries after seal:** Because the entire guest
  (Linux 7.4 + userspace) is AOT-compiled with zero JIT and strict no-RWX code
  execution, you cannot install or execute new compiled binaries inside a
  running container after sealing. Include every required binary declaratively
  at build time (`apps = [ ... ]` in Nix or `--app` in `rekernel seal`), or run
  scripts through an included interpreter (`lua`, `python3`, SQL, etc.).
- **Unikernel-level isolation boundary:** The hard isolation boundary is around
  the unikernel itself (Wasm64 SFI + CFI + host Seatbelt/`seccomp-bpf`). Within
  it, the program of a [`fused` image](#the-two-modes-fused-and-separate) is a
  part of the guest's kernel, and those of a `separate` one are kept apart by the
  checks of compiled code. Run mutually untrusted tenants in separate `rekernel`
  instances.
- **Software-MMU process isolation (`--target web`):** Programs that a guest in
  a browser runs from files each have a 4 GiB address space of software, with
  CoW `fork()` (see [below](#programs-from-files-in-a-browser-or-nodejs)).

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
        mode = "separate"; # PostgreSQL starts processes: see "The Two Modes"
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
every boot, on as many CPUs as you say (`--cpus`):

```sh
./result/bin/postgres-unikernel --cpus 16
```

## Direct CLI Sealing (`rekernel seal`)

```sh
zig build -Doptimize=ReleaseSafe
zig build test

./zig-out/bin/rekernel seal \
  --kit /path/to/unikernel-smp \
  --mode fused \
  --app hello=examples/hello/hello.c \
  -e GREET_WHO=wasm64 \
  --entrypoint /usr/bin/hello \
  -o build/hello-unikernel

./build/hello-unikernel --cpus 4
```

## Programs from Files in a Browser or Node.js

A kernel sealed with `--target web` also runs `wasm64` programs from its disks:
`exec` has the host instantiate them, with the kernel's `kw_sys_*` exports as
imports, so a system call is a WebAssembly call, and starting a program that has
run before takes a fraction of a millisecond.

`mkDistroPkgs` links programs for that, as the toolchain does with
`REKERNEL_LINK_MODE=program`: with our pure-Zig software-MMU pass
(`src/wasm_mmu.zig`), and with what `fork()` needs (`src/wasm_fork.zig`) if the
program can call it. Each process has a 4 GiB virtual address space of its own,
backed by Linux page tables with real CoW `fork()`, `MAP_SHARED`, `mprotect()`,
and SMP futexes across CPUs, and so unmodified multi-process servers such as
PostgreSQL 17 and Redis 8 (`BGSAVE`), GNU Bash, Python 3, Vim, and Git run
directly from files. The host refuses a program whose memory accesses are not
all checked. In the flake:

- `lib.<system>.mkDistroPkgs { }`: Nixpkgs built as programs run from files.
- `lib.<system>.mkLibcxx`: LLVM 22 `libc++.a` + `libc++abi.a` with native Wasm EH (`-fwasm-exceptions`), pthreads, and `<filesystem>`.
- `lib.<system>.mkLlvmWasm64`: WebAssembly-only multicall LLVM 22 (`clang`, `clang++`, `wasm-ld`, `llvm-ar`, …) plus `$dev` static libraries for Zig.
- `lib.<system>.mkGuestToolchain`: standalone `rekernel-toolchain` guest driver (`cc`/`c++`/`ld`/`ar`/`pkg-config` running `wasm_task`/`wasm_fork`/`wasm_mmu` natively in-guest).
- `lib.<system>.mkZigWasm64`: self-hosted Zig 0.17.1 (`zig` + patched `lib/zig` for `wasm64-linux-musl`).
- `lib.<system>.mkRustWasm64`: Rust programs, with a patched `std` and crates.
- `packages.<system>.{gnuUserland,postgresql_17,redis,codex,guestTools,libcxx,llvmWasm64,guestToolchain,zigWasm64}`: built with these; `distroDisk` is the runtime ext4 image, and `selfHostDisk` is the complete self-hosting ext4 image (LLVM 22, Zig 0.17.1, `rekernel-toolchain`, CMake, Ninja, Perl, Bison, Flex, M4, GNU Make, `e2fsprogs`, dev libraries, and sysroots) capable of compiling PostgreSQL 17, Redis 8, `wabt`/`wasm2c`, musl, and `rekernel` itself inside a 4-CPU guest.

`unkernel/guest/src/rk_browser_init.c` is an init for such a guest.

## The Two Modes: Fused and Separate

An image has its programs in one of two ways, and you say which: `rekernel seal --mode fused` or `--mode separate`, or
`mode` in `mkUnikernel` and in a spec. There is no default. Both are for native images and for those in a browser
(`--target web`), and take the same objects:

| | `fused` | `separate` |
| --- | --- | --- |
| The program | is a part of the kernel, and the compiler optimises both as one | is a module of its own, started from its file |
| A system call | is a function call | is a function call |
| Its memory | is a part of the kernel's | is an address space from the host's MMU, or from software in a browser |
| `fork()` | fails (`ENOSYS`): there is one process, with as many threads as it likes | makes as many processes as there is memory for |

Choose `fused` for one program that starts no others, and `separate` for everything else: whatever gets to `fork()`,
`posix_spawn()`, `system()` or the like, and all that is made of several programs.

The kernel stops a program of a `separate` image when another thread is to have the CPU. A thread of a `fused` one keeps
it until it calls the kernel for more than its ID or the time: one that only computes for long calls `sched_yield()` now
and then.

```sh
rekernel seal --kit "$KIT" --mode fused --app hello=hello.c -o hello.image
rekernel seal --kit "$KIT" --mode separate --app server=server.o --app tool=tool.o -o server.image
```

A library (`--lib`) is for `fused`. In a `separate` image, files
(`--asset`, `mkUnikernel`'s `assets`) that can be executed and are what `mkUnikernelPkgs` or `rekernel _toolchain cc` makes
of a program are programs too. What the image starts with is an init of rekernel's own (`guest/init.c`), or yours:
`--init init.c` (`mkUnikernel`'s `init`) is PID 1 then, and gets the command as its arguments.

Native `separate` images are for Linux and for Macs with Apple silicon. The guest's pages are as large as those of
the machine that seals the image: 4 KiB, or 16 KiB on a Mac. The kit has a kernel for each
(`mkKernelKit { pageSizes = [ 4 16 ]; }`, the default where hosts can have either).

In a `separate` image:

- a trap ends the process by a signal, as an access outside of its memory does. In a `fused` one it ends the image;
- `fork()` fails in a signal handler (`ENOSYS`);
- memory costs more when it is touched for the first time;
- one process is kept from another's memory by the bounds checks of compiled code and by the guest kernel, not by a
  process boundary of the host (see [SECURITY.md](SECURITY.md)).

## A Native Image That Builds Software (`selfHostImage`)

`packages.<system>.selfHostImage` is bash, the GNU userland, CMake, Ninja, LLVM 22 and
`rekernel-toolchain` in one native image, with the sysroot and libc++ they compile
against. It builds relocatable wasm64 programs, for the next image:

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
[programs have address spaces of their own](#the-two-modes-fused-and-separate).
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

The guest has an Ethernet device, `eth0` (`10.0.2.15/24`, gateway `10.0.2.2`, name
server `10.0.2.3`), and Linux's own sockets. Outbound TCP, UDP, and DNS
(`/etc/resolv.conf` auto-seeded if absent) are **allowed by default**. TCP
connections, those to published ports (`-p`) too, are sockets of the host and as
fast: a small process outside of the sandbox connects them and passes them in, so
that the sandboxed process itself has no `socket()`, `bind()` or `connect()`. UDP
and ICMP go through `eth0`:

```sh
# Default: outbound TCP/UDP/DNS allowed
./result/bin/my-unikernel --cpus 4

# Restrict outbound traffic to an explicit allowlist (IP, CIDR, or hostname, optional :PORT)
./result/bin/my-unikernel --cpus 4 --allow-host api.example.com:443 --allow-host 10.0.0.0/8

# A server on the host itself, on its loopback interface: only for who names it
./result/bin/my-unikernel --cpus 4 --allow-host 10.0.2.2:5432

# Deny all outbound networking completely
./result/bin/my-unikernel --cpus 4 --no-net
rekernel run -d --name isolated --no-net ./result/bin/my-unikernel
```

While a `--snapshot` is made there is no network and no input, so that it does not depend on either. An image that
starts from one has both.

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
— resuming where the kernel is about to run the image's command, with fresh
runtime `argv`, `--env`, `--port`, and `--dax` images. The guest has as many CPUs
as each start says (`--cpus`). It is the same for both modes:

```sh
# CLI: bake a post-boot SMP snapshot (with optional pre-warmed 512 MiB DAX slot)
rekernel seal --kit "$KIT" --mode fused --app myapp=myapp.o --snapshot --snapshot-dax-mib 512 -o build/myapp

# Nix: enable declaratively in mkUnikernel
rekernel.lib.${system}.mkUnikernel {
  name = "myapp";
  inherit kitDir;
  mode = "fused";
  apps = [ { name = "myapp"; pkg = pkgsWasm64.myapp; } ];
  snapshot = true;
  snapshotDaxMiB = 512;
}
```

## Deterministic Execution & Cross-ISA Replay (`--deterministic-fuel`)

Seal any unikernel with `--deterministic-fuel` (or `deterministicFuel = true` in
`mkUnikernel`) to emit an exact Wasm64 instruction-fuel counter at every
function entry and loop header in `wasm2c`. At runtime, `--deterministic`
replaces host clocks, entropy, timers, `memory.atomic.wait`/`notify`, and the
order in which CPUs run with a virtual clock, SplitMix64 PRNG, instant sleep
fast-forwarding, and a baton that one CPU has at a time:

```sh
# Seal with exact wasm2c fuel instrumentation
rekernel seal --kit "$KIT" --mode fused --app myapp=myapp.o --deterministic-fuel -o build/myapp

# Bit-exact replay with whole-machine SHA-256 verification (128 MiB guest RAM + clock + PRNG + exit)
./build/myapp --deterministic --seed 42 --epoch 1704067200 --verify-hash

# Explore other orders in which CPUs run, each as deterministic
./build/myapp --deterministic --seed 42 --schedule 1 --keyframe-every 5 --verify-hash
```

Because execution fuel, virtual time, PRNG, and 4 KiB memory hashing are
100% independent of host CPU silicon, host page size, and OS timers, sealing the
same `.wasm` binary on **macOS Apple Silicon (`arm64`)** and **Linux (`amd64`)**
produces the **exact same 256-bit `REKERNEL_DET_HASH`**, virtual timestamp,
random bytes, and order of threads. Such an image has no network and no display.

It is the same for both modes. The programs of a `separate` image, and the children that they `fork()`, run on all
CPUs, in an order that `--schedule` chooses too. But when the host's MMU stops a program is not the same each time. So
such an image has the page tables in software that a browser has, and its programs are slower than those of other
native images. Started without `--deterministic`, it runs its CPUs in parallel, with all threads of a process on one.

### Parallel Deterministic Multi-Node Clusters (`rekernel cluster`)

Run `N` sandboxed unikernel nodes in **true parallel** across host OS processes
and CPU cores with Chandy–Misra–Bryant (CMB) bounded-lookahead barriers over a
virtual Ethernet switch (`10.0.0.1` .. `10.0.0.N`):

```sh
# Run an 8-node parallel deterministic cluster with 1 ms virtual link latency
rekernel cluster --nodes 8 --seed 42 --epoch 1704067200 --lookahead-ns 1000000 --verify-hash ./build/myapp
```

Each node receives `REKERNEL_NODE_ID`, `REKERNEL_CLUSTER_NODES`, and
`REKERNEL_NODE_IP` automatically, has an Ethernet device (`eth0`) with Linux's
own TCP and UDP, runs concurrently up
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
  mode = "fused";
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
for `CALL_INDIRECT` dispatch) under the always-on Seatbelt/`seccomp-bpf` sandbox.

### Declarative PGO in Nix (`mkUnikernel`)

Pass `pgoWorkload` (and optional `pgoNativeBuildInputs`) to run a
representative training workload automatically during `nix build`:

```nix
packages.${system}.default = rekernel.lib.${system}.mkUnikernel {
  name = "postgres-unikernel";
  inherit kitDir;
  mode = "separate";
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
rekernel seal --kit "$KIT" --mode separate --app postgres=postgres_smp.o --lto --opt O3 \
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
rekernel seal --kit "$KIT" --mode separate --app postgres=postgres_smp.o --lto --opt O3 \
  --pgo-gen /tmp/pgo-raw -o build/app-pgo-gen

# 2. Run your representative workload. Each run leaves a file in $REKERNEL_PGO_DIR, which it opens before it enters
#    the sandbox
REKERNEL_PGO_DIR=/tmp/pgo-raw ./build/app-pgo-gen --cpus 8 -- ...

# 3. Merge raw profile data with LLVM
llvm-profdata merge -o /tmp/app.profdata /tmp/pgo-raw/*.profraw

# 4. Seal the final PGO-optimized binary
rekernel seal --kit "$KIT" --mode separate --app postgres=postgres_smp.o --lto --opt O3 \
  --pgo-use /tmp/app.profdata -o build/app
```

## Benchmarks

Structured benchmark results (PostgreSQL 17.12 `pgbench` on XFS-DAX, SQLite
3.54.0, and 16-process FS-DAX page-cache deduplication across macOS `arm64` and
Linux `amd64`) are tracked in [benchmarks/](benchmarks/README.md).

## Fuzzing & Verification

There are fuzzers for all of it, from the manifests and modules that the tool
reads to a host whose guest's kernel somebody else took over: see
[test/fuzz/README.md](test/fuzz/README.md).

```sh
zig build test                                            # unit tests + fuzz corpus replay
zig build fuzz --fuzz=50K                                 # coverage-guided Zig parser/codec/wire fuzzers
nix build .#checks.x86_64-linux.modes                     # both modes, natively and in Node.js
nix build .#checks.x86_64-linux.features                  # snapshots, deterministic runs, clusters, the display, libraries
nix build .#checks.x86_64-linux.programs                  # programs with address spaces of their own, sockets, containers
nix build .#checks.x86_64-linux.servers                   # PostgreSQL, Redis, git and make
nix build .#checks.x86_64-linux.selfhost                  # selfHostImage builds a CMake project on 16 jobs
nix build .#checks.x86_64-linux.browser                   # servers, a toolchain and codex in guests of a browser, in Node.js
nix build .#checks.x86_64-linux.hostile                   # the host against a hostile kernel
python3 test/fuzz --phase all --kit "$KIT"                # that, and all the other fuzzers of images
```

## Security Model

See [SECURITY.md](SECURITY.md): **Wasm64 AOT SFI (`wasm2c`) + Typed CFI + Zero
JIT + Host OS Sandbox (macOS Seatbelt / Linux `seccomp-bpf`)**.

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
