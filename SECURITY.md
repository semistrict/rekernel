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
| **Guest Process A ↔ Guest Process B (same container)** | Private userland memory is hardware-isolated by host `MAP_PRIVATE` COW page tables. Shared Linux 7.3 kernel state lives in `MAP_SHARED` linear memory (identical to a standard Linux kernel/VM: a guest kernel compromise affects processes within that same container, but still cannot escape to the host or other containers). |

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
  - Strict BPF allowlist permitting memory management (`mmap`/`munmap`/
    `madvise`, with `PROT_EXEC` rejected), synchronization (`futex`),
    `read`/`write`/`pread64`/`pwrite64`/`fdatasync`/`fsync` on pre-opened FDs,
    `poll`/`clock_gettime`/`getrandom`, restricted `clone`/`fork` (blocking
    namespace/ptrace flags), and `exit`/`exit_group`.
  - Strictly denies `execve`/`execveat`, `open`/`openat`, `socket`/`connect`,
    `ptrace`, `ioctl`, and `mprotect(..., PROT_EXEC)`.
  - Every forked child irreversibly inherits the identical `seccomp-bpf` filter.

### Layer 4 — Capability-Only I/O (`kwblk` & `kwvsock`)

- **Storage (`kwblk`):** Guest block devices (`/dev/wda`, `/dev/wdb`, ...) map
  1:1 to pre-opened host file descriptors (`pread`/`pwrite`/`fsync`). Read-only
  disks (`:ro`) are opened `O_RDONLY` on the host, so even a compromised guest
  kernel cannot write to a read-only image (`-EROFS` in guest and `EBADF` in the
  host OS).
- **Control / Exec (`kwvsock`):** `rekernel exec` talks to the container over a
  pre-connected Unix domain socket (`~/.rekernel/run/<name>.sock`) bridged
  through `--vsock-fd`.
- **Outbound Networking (Pre-Sandbox `SCM_RIGHTS` Egress Broker):**
  - Unless `--no-net` is passed (or during Wizer `--snapshot` capture, where
    egress is unconditionally disabled), the host spawns a minimal pre-sandbox
    egress broker process connected over a private `AF_UNIX` `socketpair`
    before entering Seatbelt / `seccomp-bpf`.
  - The sandboxed Wasm host process itself still holds **zero** `socket()`,
    `bind()`, or `connect()` syscall authority: outbound TCP/UDP/DNS requests
    go over the pre-opened `socketpair` to the broker, which enforces policy
    (default: allow outbound; `--no-net`: deny all; `--allow-host HOST[:PORT]`
    repeatable IP/CIDR/hostname allowlist) and passes connected FDs back via
    `SCM_RIGHTS` (`sendmsg`/`recvmsg` on pre-opened FDs only).
  - Subsequent `send`/`recv`/`kqueue`/`epoll` operations execute directly on
    those capability FDs at 1-hop native speed.
- **Snapshots (`--snapshot`):** Post-boot snapshots (`RKSNAP01`) are captured at
  build time with outbound networking and interactive stdin strictly disabled
  (blocking any non-deterministic external I/O boundary while allowing
  deterministic clock reads), and restored into bounds-checked Wasm linear
  memory before OS sandbox activation and before any secondary CPU / forked
  process starts.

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
