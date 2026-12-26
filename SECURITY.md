# Security Model

`rekernel` runs Linux 7.3 unikernels and persistent containers on macOS and Linux
without a VM or Docker daemon by combining **WebAssembly AOT Software Fault
Isolation (`wasm2c`)**, **process-split SMP with hardware copy-on-write
(`fork`)**, and **host OS sandboxing** (macOS Seatbelt / Linux `seccomp-bpf`).

There is **one** execution model — every binary and container runs inside the
Wasm sandbox. There is no unsandboxed native execution mode.

---

## 1. Threat Model & Trust Boundaries

| Boundary | Guarantee |
| --- | --- |
| **Container → Host** *(primary boundary)* | Untrusted guest userland **and** a compromised guest Linux 7.3 kernel (e.g., an ext4/XFS/syscall 0-day) cannot read or write host memory, execute host code, open host files, or open host network sockets outside explicitly attached capabilities (`kwblk` disk FDs and `kwvsock` socket FDs). |
| **Container A ↔ Container B** | Separate host process trees, separate `mmap` arenas (zero shared memory), separate persistent disk images (`~/.rekernel/containers/<name>/root.img`), and separate OS sandboxes. |
| **Guest Process A ↔ Guest Process B (same container)** | Private userland memory is hardware-isolated by host `MAP_PRIVATE` COW page tables, or, for programs with address spaces of their own, isolated by the bounds checks of compiled code and the mappings of the host's MMU. Shared Linux 7.3 kernel state lives in `MAP_SHARED` linear memory (identical to a standard Linux kernel/VM: a guest kernel compromise affects processes within that same container, but still cannot escape to the host or other containers). |

---

## 2. Defense-in-Depth Architecture

```text
+-------------------------------------------------------------------------+
| Host OS Sandbox (always-on): macOS Seatbelt / Linux seccomp-bpf           |
| (irreversibly inherited by every forked host process; no exec/FS/net)   |
|                                                                         |
|  +-----------------------------+   +-----------------------------+      |
|  | Host Process 0 (CPU 0)      |   | Host Process N (fork child) |      |
|  |  Host-Private Control Plane |   |  Host-Private Control Plane |      |
|  |  (PIDs, FDs, C stack)  <----+---+-- NOT in Wasm linear memory |      |
|  |                             |   |                             |      |
|  |  +-----------------------+  |   |  +-----------------------+  |      |
|  |  | wasm2c AOT Code (RX)  |  |   |  | wasm2c AOT Code (RX)  |  |      |
|  |  |  - SFI bounds checks  |  |   |  |  - SFI bounds checks  |  |      |
|  |  |  - Typed CFI tables   |  |   |  |  - Typed CFI tables   |  |      |
|  |  |  - Zero JIT / no W+X  |  |   |  |  - Zero JIT / no W+X  |  |      |
|  |  +-----------+-----------+  |   |  +-----------+-----------+  |      |
|  |              |              |   |              |              |      |
|  |  +-----------v-----------+  |   |  +-----------v-----------+  |      |
|  |  | Wasm Linear Memory    |  |   |  | Wasm Linear Memory    |  |      |
|  |  | [MAP_SHARED: Kernel]  <==+===+==> [MAP_SHARED: Kernel]  |  |      |
|  |  | [MAP_PRIVATE: User]   |  |   |  | [MAP_PRIVATE: User]   |  |      |
|  |  |  (Hardware COW)       |  |   |  |  (Hardware COW)       |  |      |
|  |  +-----------------------+  |   |  +-----------------------+  |      |
|  +-----------------------------+   +-----------------------------+      |
|                 |                                                       |
|        Capability-only FDs: --disk / --blk-fd (kwblk), --vsock-fd       |
+-------------------------------------------------------------------------+
```

### Layer 1 — WebAssembly AOT SFI & Typed CFI (`wasm2c`)

Linux 7.3 (and any bitcode-fused userland) is compiled to WebAssembly 64-bit
(`wasm64`) and ahead-of-time transpiled to C via `wasm2c`:

- **Linear-memory confinement (SFI):** Every memory load, store, and atomic RMW
  is bounds-checked against `[mem.data, mem.data + mem.size)` (backed by guard
  pages). Guest/kernel code cannot dereference arbitrary host pointers, inspect
  host ASLR, or touch host C heap/stack memory.
- **Separate native call stack:** Return addresses and spilled host registers
  live on the host C stack, completely outside Wasm linear memory. Classic
  stack-buffer-overflow ROP/JOP attacks inside Linux cannot overwrite host
  return addresses.
- **Typed Control-Flow Integrity (CFI):** All indirect calls (`call_indirect`)
  validate both the function-table bounds and exact Wasm function signature at
  runtime.
- **Zero JIT / Zero `W+X`:** All executable code is immutable AOT Mach-O/ELF
  `.text`. No `MAP_JIT`, no `mprotect(..., PROT_EXEC)`, and no V8/Node runtime
  in sealed binaries.

### Layer 2 — Process-Split SMP & Hardware COW (`fork`) Extension

Standard WebAssembly threads (`SharedArrayBuffer` + worker threads) share one
flat address space across all threads, which prevents true POSIX `fork()`
hardware copy-on-write (COW) for userland processes.

`rekernel` extends the `wasm2c` host runtime with **one host OS process per
guest process** while keeping every Wasm SFI and CFI guarantee intact:

1. **Split Linear Memory (`MAP_SHARED` + `MAP_PRIVATE`):**
   - The **kernel region** of Wasm linear memory is mapped
     `MAP_SHARED | MAP_ANONYMOUS` so all vCPU threads and forked host processes
     share the live Linux 7.3 kernel (scheduler, VFS, tmpfs, pipes, sockets,
     block cache) using standard Wasm atomic instructions (`memory.atomic.*` →
     C11 atomics) and cross-process futexes (`os_sync_wait_on_address` shared on
     macOS, shared `FUTEX_WAIT`/`FUTEX_WAKE` on Linux).
   - The **userland region** of Wasm linear memory is mapped
     `MAP_PRIVATE | MAP_ANONYMOUS`. When the guest invokes `fork()`, the host
     calls real OS `fork()`, giving the child instant hardware COW semantics
     over userland pages with zero eager copying and hardware page-table
     isolation from sibling processes.
2. **Why this extension does NOT weaken Wasm SFI:**
   - **All code still executes as `wasm2c` AOT:** Forked children run the exact
     same bounds-checked, CFI-enforced `wasm2c` functions over the same
     `[mem.data, mem.data + mem.size)` bounds.
   - **Host-private control plane:** Host PIDs (`cpu_host_pid[]`), open file
     descriptors (`kwblk`, `kwvsock`), fiber contexts, and sandbox state live in
     host memory **outside** Wasm linear memory. Compromised guest/kernel code
     cannot read or corrupt host PIDs (preventing arbitrary `kill()`) or forge
     file descriptors.
   - **Validated narrow host-import boundary:**
     - `wasm_cpu_start` / `wasm_host_fork` accept only a bounded integer CPU
       slot (`0 < cpu < max_cpus <= MAX_CPUS`) and guest state offsets — never
       host pointers or function addresses. The spawned thread/process always
       enters a fixed, compile-time-known `wasm2c` entrypoint.
     - `wasm_atomic_wait` / `wasm_atomic_notify` validate alignment and
       `addr + width <= kernel_shared_size` before translating to a host futex
       address inside the `MAP_SHARED` linear-memory window.
     - `MAX_CPUS` (hard cap, default ≤ 64) bounds host process/thread creation
       against fork bombs inside the guest.
   - **Containment on exit/crash:** The host supervisor tracks child PIDs in
     host-private memory and reaps/terminates its own children on shutdown or
     fatal trap (using `PR_SET_PDEATHSIG` on Linux and a pipe-EOF watchdog on
     macOS so no orphaned child processes survive).

### Layer 2, Other Form — Programs in Address Spaces of the Host's MMU

A native image whose programs are not fused into its kernel (the default for all
but one that starts no others) has no host process per guest process: the
guest's CPUs are threads of **one** host process, and nothing of it is
`MAP_PRIVATE`.

- **Each guest address space is a range of the host's (its *window*,
  `runtime/windows.zig`):** the program's memory accesses are compiled as the
  kernel's are, with the window's base instead. They are compared with the
  window's size (16 GiB), behind which inaccessible pages catch the rest. A page
  is in the window only once the guest kernel gave it one of the guest's RAM or
  DAX disks, with the protection it asked for, and is never executable.
- **Programs run as Wasm of their own:** a program's module imports the guest
  kernel's system calls and nothing of the host's, and calls through its own
  typed function table.
- **The guest kernel is as untrusted as in the other form:** what it can call for
  this (mapping pages, switching tasks, starting programs) takes page numbers and
  handles that the host checks each time, also against other CPUs that call at the
  same time.
- **What is weaker:** one process of a container is kept from another one's
  memory by these checks alone, not by the host's process boundary. A
  transient-execution attack (Spectre) of one program on another in the same
  container, or on the memory of its host process, meets no address space switch.
  The boundary around the container is the same.

### Layer 3 — Unconditional Host OS Sandbox

Before entering guest execution (and after opening only the explicitly configured
`--disk` / `--blk-fd` / `--dax` / `--dax-fd` / `--vsock-fd` descriptors, mapping
any `--dax` files into `[4 GiB, 16 GiB)` with `[ram_bytes, 4 GiB)` left
`PROT_NONE`, and pre-binding declared `-p` listeners), the host process
unconditionally and irreversibly drops OS privileges (there is no opt-out flag;
failure to apply the sandbox aborts startup):

- **macOS (Seatbelt):**
  - Default-deny policy (`(version 1)(deny default)`).
  - Allows only what the AOT runtime needs: `process-fork` (for process-split
    SMP COW; child processes irreversibly inherit the identical Seatbelt
    profile), `signal (target same-sandbox)`, `sysctl-read` (CPU/page info),
    and already-opened FDs.
  - Strictly denies `process-exec*`, `file-read*`, `file-write*`, `network*`,
    `mach-lookup`, and `iokit*`.
- **Linux (`seccomp-bpf` + `PR_SET_NO_NEW_PRIVS`):**
  - Strict BPF allowlist (`runtime/sandbox.zig`) permitting memory management
    (`mmap`/`munmap`/`madvise`, with `PROT_EXEC` rejected), synchronization
    (`futex`), `read`/`write`/`pread64`/`pwrite64`/`fdatasync`/`fsync` on
    pre-opened FDs, `poll`/`clock_gettime`/`getrandom`, restricted `clone`
    (without namespace/ptrace flags; only threads where the guest's CPUs are
    threads, whose `tgkill` reaches no other process either), and
    `exit`/`exit_group`.
  - Strictly denies `execve`/`execveat`, `open`/`openat`, `socket`/`connect`,
    `ptrace`, `ioctl`, and `mprotect(..., PROT_EXEC)`.
  - The filter holds for all threads of the process, those started before it too
    (`SECCOMP_FILTER_FLAG_TSYNC`), and every forked child irreversibly inherits
    it.

### Layer 4 — Capability-Only I/O (`kwblk` & `kwvsock`)

- **Storage (`kwblk`):** Guest block devices (`/dev/wda`, `/dev/wdb`, ...) map
  1:1 to pre-opened host file descriptors (`pread`/`pwrite`/`fsync`). Read-only
  disks (`:ro`) are opened `O_RDONLY` on the host, so even a compromised guest
  kernel cannot write to a read-only image (`-EROFS` in guest and `EBADF` in the
  host OS).
- **Control / Exec (`kwvsock`):** `rekernel exec` and `stop` talk to the
  container's supervisor over a Unix domain socket in the container's directory
  (`~/.rekernel/containers/<name>/control.sock`): who may write to that directory
  may run programs in the container. The supervisor connects `exec` to the guest
  over a pre-connected socket (`--vsock-fd`). It is outside of the sandbox, so
  it takes the guest's packets as those of an adversary: each is checked, what the
  guest can make it keep has bounds (`src/vsock.zig`), and it passes the data of a
  connection on without looking at it. The guest's exec server accepts connections
  from the host only.
- **Outbound Networking (Pre-Sandbox `SCM_RIGHTS` Egress & `kwnet` Ethernet Brokers):**
  - Unless `--no-net` is passed (or during Wizer `--snapshot` capture, where
    egress is unconditionally disabled), the host spawns two minimal pre-sandbox
    broker processes connected over private `AF_UNIX` `socketpair`s before
    entering Seatbelt / `seccomp-bpf`:
    - **Direct-socket Egress Broker (`wasm_hnet_*`):** receives outbound
      TCP/UDP/DNS requests over its pre-opened `socketpair`, enforces policy
      (default: allow outbound; `--no-net`: deny all; `--allow-host HOST[:PORT]`
      repeatable IP/CIDR/hostname allowlist, fail-closed), and passes connected
      FDs back via `SCM_RIGHTS` (`sendmsg`/`recvmsg` on pre-opened FDs only).
    - **Virtual Ethernet NAT Broker (`kwnet`, `10.0.2.0/24`):** exchanges raw
      length-prefixed Ethernet frames with guest Linux `eth0` (`kw_net`),
      providing ARP/DHCP/ICMP/DNS/TCP/UDP NAT while enforcing the exact same
      `--allow-host` policy (preserving port restrictions on resolved domains)
      and unconditionally blocking `10.0.2.0/24`, `127.0.0.0/8`, and `0.0.0.0/8`.
      The gateway, `10.0.2.2`, is the host's loopback interface, but only for the
      ports that a rule names: `--allow-host 10.0.2.2:PORT`.
  - A guest whose programs have address spaces of their own uses only the second
    broker. Its TCP connections are sockets of the host (`runtime/host_tcp.zig`):
    the broker looks at the same rules, connects, and passes the socket to the
    sandboxed process, which only sends and receives with it. Handles that the
    guest's kernel names are checked at each call.
  - The sandboxed Wasm host process itself still holds **zero** `socket()`,
    `bind()`, or `connect()` syscall authority. Nor can it have a connected
    socket connect anew: `seccomp-bpf` refuses `sendto` and `sendmsg` with
    `MSG_FASTOPEN`.
- **Display & Input (`--display` / `--display-headless` — `kwfb` & `kwinput`):**
  - Disabled by default (guests receive `-ENODEV` for `kwfb`/`kwinput` unless
    explicitly enabled).
  - On macOS `--display [WxH]`, the native Cocoa/CoreGraphics display window
    runs in the **pre-sandbox parent process**, while the guest VM runs in a
    forked child under the exact same strict Seatbelt profile (zero AppKit,
    WindowServer, Mach, or IOKit permissions inside the VM!).
  - The two processes share only a bounded 4 MiB `MAP_SHARED` seqlock
    framebuffer region (with integer-overflow-checked header bounds on the
    parent side) and a pre-opened `AF_UNIX` input socket carrying fixed 12-byte
    `kwinput` evdev events. The parent closes all guest disk/DAX file
    descriptors immediately after `fork()`.
- **Snapshots (`--snapshot`):** Post-boot snapshots (`RKSNAP01`) are captured at
  build time with outbound networking and interactive stdin strictly disabled
  (blocking any non-deterministic external I/O boundary while allowing
  deterministic clock reads), and restored into bounds-checked Wasm linear
  memory before OS sandbox activation and before any secondary CPU / forked
  process starts.

### Layer 5 — Opt-In Dynamic Wasm & Static ARM64 Execution Broker (`--enable-wasm-exec` / `--enable-arm64-exec`, Disabled by Default)

By default, `rekernel` executes **only** ahead-of-time sealed code baked into
`kw_prog_table[]`. Attempting to `execve()` a newly compiled `.wasm` binary or
a static `aarch64` ELF binary on disk fails with `EACCES`, and no compilation
broker or shared memory file descriptor is created.

Two independent opt-in flags (both disabled by default) expose the pre-sandbox
Exec Broker without relaxing the container's OS sandbox or introducing runtime
JIT/`PROT_EXEC`:

- `--enable-wasm-exec`: allows guest-compiled `.wasm` binaries (e.g., from
  in-guest **Zig**, **Go** `GOOS=wasip1 GOARCH=wasm`, **C/Clang**, or **Rust**
  `wasm32-wasip1`).
- `--enable-arm64-exec`: allows unmodified static `aarch64-linux-musl` ELF64
  binaries (e.g., **C**, **Zig**, **Rust**, or cross-compiled toolchains) on
  both `arm64` and `x86_64` hosts by lifting them ahead-of-time into flat-memory
  Wasm64 inside the sealed builder sandbox and running them through the exact
  same `wabt::ValidateModule` + `wasm2c` + OS-sandboxed `cc` + dynamic child
  sandbox pipeline. Enabling `--enable-wasm-exec` alone still rejects `aarch64`
  ELFs with `EACCES`, and vice versa.

#### What enabling `--enable-wasm-exec` / `--enable-arm64-exec` allows

1. **In-guest dynamic `.wasm` execution (`--enable-wasm-exec`):** Guest
   processes can write valid `wasm64` (`env.memory` + `env.kw_uk_*`) or
   `wasm32-wasip1` (`wasi_snapshot_preview1.*` + exported `memory`) binaries to
   guest storage and execute them via POSIX `execve()`.
2. **In-guest static `aarch64` ELF execution (`--enable-arm64-exec`):** Guest
   processes can execute static / static-PIE `EM_AARCH64` Linux ELF64 binaries
   via POSIX `execve()`. Non-`aarch64` ELFs (e.g. `x86_64`) and dynamically
   linked (`PT_INTERP`) ELFs are rejected with `ENOEXEC`.
3. **Host CPU & cache disk usage:** On a content-addressed cache miss
   (`SHA-256(binary_bytes)`), the pre-sandbox Exec Broker runs bounded lifting /
   compilation work on the host and writes the resulting native AOT executable
   under `~/.rekernel/wasm-exec-cache` (overridable via `--wasm-exec-cache`).
   Repeated runs of identical binaries hit the cache immediately with zero
   recompilation.
4. **Unconditionally disabled for snapshots:** Both `--enable-wasm-exec` and
   `--enable-arm64-exec` are always forced off during `--snapshot-out` to
   preserve deterministic snapshot boundaries.

#### How the Exec Broker preserves zero sandbox relaxation

```text
Guest process inside container (Seatbelt / seccomp-bpf, NO PROT_EXEC / NO execve / NO FS)
  execve("/tmp/app.wasm" or "/tmp/app.elf")
    │  wasm_exec_spawn(bytes, shm_off, shm_len, flags)  [bounds-checked against guest RAM]
    ▼  private AF_UNIX socketpair (pre-opened before sandbox)
Pre-sandbox Exec Broker (host sibling process, content-addressed SHA-256 cache)
  ├─ Policy check: `.wasm` requires --enable-wasm-exec; `\x7fELF` requires --enable-arm64-exec
  ├─ Cache HIT  ──► spawn cached AOT binary directly
  └─ Cache MISS ──►
       1. Sealed `rekernel-wasm-builder` sandbox (Wasm SFI + Seatbelt/seccomp + --no-net)
            - For `\x7fELF` (when --enable-arm64-exec): parses untrusted ELF64 inside the
              sandbox and lifts it to flat-memory Wasm64 (`runtime/a64_aot.zig`)
            - Validates the resulting Wasm via `wabt::ValidateModule`, enforces the narrow
              import allowlist (`env.memory`, `env.kw_uk_*`, `env.kw_a64_step`, or
              `wasi_snapshot_preview1.*`), and streams `dyn.h` + `dyn.c` to `/dev/wda`
              (the host NEVER parses untrusted `.wasm` or `.elf` bytes!)
       2. Host defense-in-depth validation of dyn.h (strictly rejects `unkernel.*` or any
            module outside the allowlist)
       3. OS-sandboxed host `cc` (macOS Seatbelt denying net + writes outside ephemeral job dir;
            Linux seccomp-bpf denying network + RLIMIT_CPU/RLIMIT_FSIZE) compiles dyn.c +
            trusted dyn_glue.c and links against pre-built `libdynhost.a`
       4. Ad-hoc `codesign --force --sign -` on macOS, atomic rename into cache
    │
    ▼  spawn cached AOT binary with ONLY FD 3 (`mem_fd`)
Dynamic AOT Child (`libdynhost.a` + compiled `.wasm` / lifted `aarch64` ELF)
  1. Maps ONLY the 2 MiB `RkDynShm` mailbox window from `mem_fd` (NEVER maps Linux kernel RAM)
  2. Immediately closes `mem_fd`
  3. Unconditionally installs stricter default-deny Seatbelt / seccomp-bpf
     (NO fork, NO execve, NO open/openat, NO socket, BPF-enforced NO PROT_EXEC)
  4. Executes Wasm64/Wasm32 code in a private linear memory (with flat-memory AOT loads/stores
     and bounds-checked `env.kw_a64_step` fallback for rare AdvSIMD/FP encodings); proxies
     narrow syscalls via `RkDynShm`
```

#### Security trade-offs to understand before enabling

- **Container OS sandbox (Layer 3) is unchanged:** Running container processes
  never gain `PROT_EXEC`, `MAP_JIT`, `dlopen`, `execve`, host filesystem access,
  or host network access.
- **Dynamic child OS sandbox (Layer 3) is stricter than the container:** Every
  spawned dynamic child runs under default-deny Seatbelt / `seccomp-bpf` with no
  `fork`, no `exec`, no `open`, no `socket`, explicit `PROT_EXEC` denial, and no
  access to the container's Linux kernel linear memory.
- **Layer 1 SFI preserved for lifted ARM64 ELFs:** Even if `a64_aot.zig` had a
  code-generation bug, its output is still validated by `wabt::ValidateModule`
  and compiled through `wasm2c` before execution, and every memory access in the
  cold `env.kw_a64_step` fallback is explicitly bounds-checked against
  `dyn_glue_mem_size()`.
- **Layer 1 SFI caveat for untrusted compiler bugs:** Because `dyn.c` emitted by
  the sandboxed builder is compiled by the host C compiler into native machine
  code, a 0-day miscompilation or code-execution vulnerability in `wasm2c` or the
  host C compiler triggered by crafted `.wasm` / `.elf` input could theoretically
  violate Layer 1 (Wasm SFI) inside that dynamic child process. Even in that
  worst case, the dynamic child remains trapped by Layer 3
  (Seatbelt/`seccomp-bpf`), holds no host filesystem/network capabilities, and
  can only access its own 2 MiB `RkDynShm` mailbox window. Leave both
  `--enable-wasm-exec` and `--enable-arm64-exec` off (the default) when running
  sealed workloads that do not need dynamic execution.

---

## 3. Explicit Limitations & Non-Goals

- **Intra-container privilege escalation:** Because processes inside a single
  container share one Linux 7.3 kernel instance (`MAP_SHARED` kernel region), a
  guest kernel exploit compromises that container — just as in a VM or Linux
  namespace container. Run mutually untrusted tenants in separate `rekernel`
  containers.
- **Transient-execution / timing side channels:** Shared-memory SMP processes
  within one container can observe cache/timing side channels against one
  another. Cross-container isolation uses separate host processes with no shared
  memory.
- **Programs of `REKERNEL_LINK_MODE=pic` (`--target web` only):** In a browser
  or Node.js, the kernel runs such position-independent `wasm64` programs from
  its disks on its own linear memory, as a NOMMU system does. Nothing separates such programs
  from each other, or the kernel from them: any of them can read and change the
  whole guest, whatever its user ID. The boundary is around the guest: the
  WebAssembly sandbox and the host interfaces the page gives the kernel.
  Those of `pic-mmu`, the default, each have an address space in software.
- **Build-time inputs:** `rekernel build` reads local files referenced by `COPY`
  from the build context and executes `RUN` layers inside a sandboxed Linux 7.3
  builder binary.

---

## 4. Security Invariants for Contributors

Every change to `runtime/` or `src/` must preserve these invariants:

1. **No raw host pointers in Wasm:** Never pass host addresses, `FILE*`, or
   host struct pointers into Wasm linear memory or accept them from Wasm
   imports.
2. **All host metadata stays outside Wasm linear memory:** PIDs, FDs, disk
   paths, sandbox flags, and CPU slot tables must live in host C/Zig memory,
   never inside `mem.data`.
3. **Bounds-check every Wasm offset:** Every host import taking a guest address
   and length must check overflow-safe `offset <= mem.size && len <= mem.size - offset`
   (and restrict shared futex waits to the `MAP_SHARED` region).
4. **Drop privileges before running guest code:** Open all `--disk` / `--vsock-fd`
   descriptors and install Seatbelt / `seccomp-bpf` before invoking guest
   entrypoints.
5. **No JIT or `W+X`:** Never introduce `PROT_EXEC | PROT_WRITE` mappings or
   runtime code generation.
6. **Fail-closed egress & end-to-end fuzzing:** An active `--allow-host` policy
   must always fail closed if zero rules resolve, and changes to parsers,
   compilers, or host imports must pass both coverage-guided Zig fuzzing
   (`zig build fuzz --fuzz=50K`) and end-to-end sealed-binary execution fuzzing
   (`scripts/fuzz-toolchain.py`, see [test/FUZZING.md](test/FUZZING.md)).
