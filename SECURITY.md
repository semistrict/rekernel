# Security Model

`rekernel` runs Linux 7.4 unikernels and persistent containers on macOS and Linux
without a VM or Docker daemon by combining **WebAssembly AOT Software Fault
Isolation (`wasm2c`)** and **host OS sandboxing** (macOS Seatbelt / Linux
`seccomp-bpf`). An image is one process, whose threads are the guest's CPUs.

There is **one** execution model — every binary and container runs inside the
Wasm sandbox. There is no unsandboxed native execution mode.

---

## 1. Threat Model & Trust Boundaries

| Boundary | Guarantee |
| --- | --- |
| **Container → Host** *(primary boundary)* | Untrusted guest userland **and** a compromised guest Linux 7.4 kernel (e.g., an ext4/XFS/syscall 0-day) cannot read or write host memory, execute host code, open host files, or open host network sockets outside explicitly attached capabilities (`kwblk` disk FDs and `kwvsock` socket FDs). |
| **Container A ↔ Container B** | Separate host processes without shared memory, separate persistent disk images (`~/.rekernel/containers/<name>/root.img`), and separate OS sandboxes. |
| **Guest Process A ↔ Guest Process B (same container)** | In a `separate` image each process has an address space of its own: the bounds checks of compiled code and the mappings of the host's MMU keep it in there. (A `fused` image has one process, which is a part of the guest's kernel.) The guest kernel is one for all of them, as in a VM: who takes it over has all processes of the container, and still neither the host nor another container. |

---

## 2. Defense-in-Depth Architecture

```text
+-------------------------------------------------------------------------+
| Host OS Sandbox (always-on): macOS Seatbelt / Linux seccomp-bpf         |
|                                                                         |
|  +-------------------------------------------------------------------+  |
|  | One host process                                                  |  |
|  |                                                                   |  |
|  |  Host-private state: descriptors, C stacks, handles of programs   |  |
|  |  and windows. NOT in Wasm linear memory                           |  |
|  |                                                                   |  |
|  |  Threads: CPU 0 | CPU 1 | ... | CPU N                             |  |
|  |      |                                                            |  |
|  |      v  wasm2c AOT code (RX): SFI bounds checks, typed CFI        |  |
|  |         tables, no JIT, no W+X                                    |  |
|  |      |                                 |                          |  |
|  |      v                                 v                          |  |
|  |  +---------------------------+   +-----------------------------+  |  |
|  |  | Wasm linear memory:       |   | Windows (`separate`): one   |  |  |
|  |  | the guest's RAM, with its |==>| for each guest process, of  |  |  |
|  |  | kernel, and DAX disks     |   | pages that its kernel gave  |  |  |
|  |  +---------------------------+   +-----------------------------+  |  |
|  +-------------------------------------------------------------------+  |
|                 |                                                       |
|        Capability-only FDs: --disk / --blk-fd, --dax, --vsock-fd        |
+-------------------------------------------------------------------------+
```

### Layer 1 — WebAssembly AOT SFI & Typed CFI (`wasm2c`)

Linux 7.4 (and any bitcode-fused userland) is compiled to WebAssembly 64-bit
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
- **Only what was compiled when the image was sealed runs:** a program that is
  written later, Wasm or any other, fails to start (`ENOEXEC`).

### Layer 2 — CPUs Are Threads, and Address Spaces Windows

- **CPUs:** each CPU of the guest is a thread that runs only `wasm2c` code and
  the host's functions that this calls. The guest's kernel starts each of them
  once, and no more than the image was given (`--cpus`, 64 at most). Nothing else
  that the guest does makes a thread of the host, and nothing a process.
- **What a CPU calls** (`runtime/`): each host function gets numbers, never
  addresses of the host. Offsets into the guest's memory are checked with their
  lengths, handles and the numbers of CPUs and tasks at each call, and against
  other CPUs that call at the same time. What the host reads of the guest's
  memory it reads once, since another CPU may change it meanwhile.
- **Each address space is a range of the host's (its *window*,
  `runtime/windows.zig`):** a program's memory accesses are compiled as the
  kernel's are, with the window's base instead. They are compared with the
  window's size (16 GiB), behind which inaccessible pages catch the rest. A page
  is in the window only once the guest kernel gave it one of the guest's RAM or
  DAX disks, with the protection it asked for, and is never executable.
- **Programs run as Wasm of their own:** a program's module imports the guest
  kernel's system calls and nothing of the host's, and calls through its own
  typed function table.
- **The guest kernel is not trusted:** what it can call for this (mapping pages,
  switching tasks, starting programs) takes page numbers and handles that the
  host checks.
- **What keeps processes of one container apart** are these checks alone, not a
  process boundary of the host. A transient-execution attack (Spectre) of one
  program on another in the same container, or on the memory of its host process,
  meets no address space switch. Around the container there is one.

### Layer 3 — Unconditional Host OS Sandbox

Before entering guest execution (and after opening only the explicitly configured
`--disk` / `--blk-fd` / `--dax` / `--dax-fd` / `--vsock-fd` descriptors, mapping
any `--dax` files into `[4 GiB, 16 GiB)` with `[ram_bytes, 4 GiB)` left
`PROT_NONE`, and pre-binding declared `-p` listeners), the host process
unconditionally and irreversibly drops OS privileges (there is no opt-out flag;
failure to apply the sandbox aborts startup):

- **macOS (Seatbelt):**
  - Default-deny policy (`(version 1)(deny default)`).
  - Allows only `sysctl-read` (CPU and page info), what a process may know of
    itself, and already-opened FDs.
  - Strictly denies `process-fork`, `process-exec*`, `file-read*`,
    `file-write*`, `network*`, `mach-lookup`, and `iokit*`.
- **Linux (`seccomp-bpf` + `PR_SET_NO_NEW_PRIVS`):**
  - Strict BPF allowlist (`runtime/sandbox.zig`) permitting memory management
    (`mmap`/`munmap`/`madvise`, with `PROT_EXEC` rejected), synchronization
    (`futex`), `read`/`write`/`pread64`/`pwrite64`/`fdatasync`/`fsync` on
    pre-opened FDs, `poll`/`clock_gettime`/`getrandom`, `clone` for threads only,
    `tgkill` within the process only, and `exit`/`exit_group`.
  - Strictly denies `execve`/`execveat`, `open`/`openat`, `socket`/`connect`,
    `ptrace`, `ioctl`, and `mprotect(..., PROT_EXEC)`.
  - The filter holds for all threads of the process, those started before it too
    (`SECCOMP_FILTER_FLAG_TSYNC`).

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
- **Outbound Networking (`runtime/kwnet_broker.zig`):**
  - Unless `--no-net` is passed, the host starts one small process before it
    enters the sandbox, the broker, and is connected to it by a private
    `AF_UNIX` `socketpair` for each of the two things that this does:
    - **Ethernet frames (`kwnet`, `10.0.2.0/24`)** of the guest's `eth0`, for
      which it answers ARP, DHCP, ICMP and DNS, and passes on UDP. What the guest can
      make it keep has bounds.
    - **TCP connections:** the guest's are sockets of the host
      (`runtime/host_tcp.zig`). The broker connects them and passes them to the
      sandboxed process (`SCM_RIGHTS`), which only sends and receives. Handles
      that the guest's kernel names are checked at each call.
  - Both follow the same policy: outbound is allowed by default, `--allow-host
    HOST[:PORT]` (repeatable: IP, CIDR, or host name) allows only what it names
    and fails closed, and `10.0.2.0/24`, `127.0.0.0/8` and `0.0.0.0/8` are always
    blocked. The gateway, `10.0.2.2`, is the host's loopback interface, but only
    for the ports that a rule names: `--allow-host 10.0.2.2:PORT`.
  - The sandboxed process itself still holds **zero** `socket()`, `bind()`, or
    `connect()` syscall authority. Nor can it have a connected socket connect
    anew: `seccomp-bpf` refuses `sendto` and `sendmsg` with `MSG_FASTOPEN`.
- **Display & Input (`--display` / `--display-headless` — `kwfb` & `kwinput`):**
  - Disabled by default (guests receive `-ENODEV` for `kwfb`/`kwinput` unless
    explicitly enabled).
  - On macOS `--display [WxH]`, the native Cocoa/CoreGraphics display window
    runs in the **pre-sandbox parent process**, while the image runs in a
    child under the exact same strict Seatbelt profile (zero AppKit,
    WindowServer, Mach, or IOKit permissions inside the VM!).
  - The two processes share only a bounded 4 MiB `MAP_SHARED` seqlock
    framebuffer region (with integer-overflow-checked header bounds on the
    parent side) and a pre-opened `AF_UNIX` input socket carrying fixed 12-byte
    `kwinput` evdev events. The parent closes all guest disk/DAX file
    descriptors immediately after `fork()`.
- **Snapshots (`--snapshot`):** Post-boot snapshots (`RKSNAP01`) are captured at
  build time without a network and without input, and restored into Wasm linear
  memory before any CPU of the guest runs.

---

## 3. Explicit Limitations & Non-Goals

- **Intra-container privilege escalation:** Because processes inside a single
  container share one Linux 7.4 kernel, a guest kernel exploit compromises that container — just as in a VM or Linux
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
- **An image as a library (`--lib`):** the program that it is in decides whether
  there is a sandbox (`kw_w2c_apply_sandbox()`).
- **Build-time inputs:** `rekernel seal` trusts who calls it: it compiles what it
  is given with this machine's compilers, and reads the files that it names.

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
   (`Machine.slice` and its likes do), and read what it uses once. No lock of the
   host may be held while touching the guest's memory, which can fault.
4. **Drop privileges before running guest code:** Open all `--disk` / `--vsock-fd`
   descriptors and install Seatbelt / `seccomp-bpf` before invoking guest
   entrypoints.
5. **No JIT or `W+X`:** Never introduce `PROT_EXEC | PROT_WRITE` mappings or
   runtime code generation.
6. **Fail-closed egress & end-to-end fuzzing:** An active `--allow-host` policy
   must always fail closed if zero rules resolve, and changes to parsers,
   compilers, or host imports must pass both coverage-guided Zig fuzzing
   (`zig build fuzz --fuzz=50K`) and the fuzzers of images that run
   ([test/fuzz](test/fuzz/README.md)). A change of what the kernel can ask of the
   host needs a storm, an attack or a unit test that fails without its checks.
