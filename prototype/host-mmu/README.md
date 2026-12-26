# Prototype: guest programs in host-MMU windows

The measurements that led to the design of `runtime/windows.zig`, `programs.zig`, `program_host.zig` and
`cpu_threads.zig`, which is what rekernel uses. The code here is that of the measurements.

**Question.** Can a native image give each guest program its own address space through the host's MMU, inside one
host process, at close to today's speed? Today every guest process is a host process.

**Design under test.** Guest RAM is one shared memory file. Each guest address space has a reserved range of host
addresses (its *window*), and wasm2c code adds the window's base to every access. Guest CPUs are threads of one host
process. The first touch of a page raises a signal, the guest kernel handles the fault, and the host maps that RAM
into the window with `mmap(MAP_SHARED | MAP_FIXED)`. fork() is Linux's own copy-on-write with a second window.

## Phase A result

Nothing here rules the design out, on one condition: the guest maps memory in **blocks that start at 64 KiB and grow
to 2 MiB**, and its kernel has pages larger than 4 KiB. Mapping single 4 KiB pages fails twice: it is several times
slower, and it exceeds Linux's limit of 65,530 mappings for each process.

The kernel part of these programs is a stub: a page allocator and a flat page table. The real kernel's fault path
comes on top.

### 1. Cost of a fault

One thread, microseconds per MiB, medians, with the guest's zeroing or copying included. RAM is scattered; contiguous
RAM costs about the same.

| | host's own | 1 page | 64 KiB | 256 KiB | 2 MiB |
|---|---|---|---|---|---|
| Mac arm64 (16 KiB pages), zero | 45 | 299 | 108 | 63 | 49 |
| Mac arm64, copy-on-write | 96 | 318 | 131 | 76 | 66 |
| Linux x86-64 (4 KiB pages), zero | 416 | 1572 | 172 | 102 | 81 |
| Linux x86-64, copy-on-write | 594 | 1602 | 230 | 148 | 134 |

The Linux host numbers vary by 64-71% between runs, so read them as "several hundred".

### 2. Many threads at once

All threads share one host address space, and changing it takes one lock. `jobs.c` models `ninja -jN`: each job
computes, touches new memory as it goes, and exits. The table gives the time against the same jobs as separate host
processes, which is today's design. A real compile (112 of wabt's files, clang, 16 jobs: `demand.py`) touches 70 MiB
of new memory per CPU second, so 125 is already above it and 500 is far above it.

| Host | Jobs | MiB per CPU second | 64 KiB | 256 KiB | growing |
|---|---|---|---|---|---|
| Mac | 10 | 125 | +7.2% | +1.4% | −0.8% |
| Mac | 10 | 500 | +9.4% | +1.2% | −0.8% |
| ubu1, isolated CPUs | 8 | 125 | +2.5% | −5.5% | −11.0% * |
| ubu1, isolated CPUs | 8 | 500 | +20.6% | −3.3% | −7.9% * |
| vultr VM, 15% of CPU time stolen | 16 | 125 | +26.2% | +3.8% | −1.4% |
| vultr VM, 16% stolen | 48 | 125 | +115% | +33% | +5.9% |
| vultr VM, 15% stolen | 16 | 500 | +279% | +367% | **+88%** (spread 51%) |
| vultr VM, 16% stolen | 48 | 500 | +377% | +98% | −1.3% |

\* Before a fix to the growing blocks, which could map over pages a job already had.

The +88% is the main risk. When other VMs take the CPU away from the thread that holds the lock, everyone waits. It
did not show at a compile's rate. There is no 16-thread number from an isolated Linux machine: ubu1's isolation has
8 CPUs.

The lock is held 147 us per MiB with 64 KiB blocks and 38 us with growing ones, exits included (`lockhold.bt`).

### 3. Number of mappings

Linux allows 65,530 for each process, and the design may not depend on raising it. 16 programs of 100-500 MB,
4800 MiB together (`maps.c`, checked against `/proc/self/maps`):

| Guest page / largest block | just booted | used for a while | badly fragmented |
|---|---|---|---|
| 4K / 4K | 1.10M | 1.17M | 1.20M |
| 4K / 64K | 68,764 | 68,606 | 583,440 |
| 4K / 2M | 2,265 | 2,250 | 571,511 |
| 64K / 64K | 68,764 | 73,368 | 75,026 |
| **64K / 2M** | **2,265** | **2,280** | **36,222** (42,049 after a fork) |

Only the last row always fits. The guest kernel has 4 KiB pages today (`HAVE_PAGE_SIZE_4KB`), and a Mac cannot map
less than 16 KiB.

### 4. A fault that sleeps

Works (`sleep.c`). Tasks slept inside a fault and continued on another host thread, with all registers (AVX-512, AVX,
NEON), signal mask, alternate stack and `%gs` checked: 0 wrong in 320,000 faults with AVX-512, 400,000 with AVX and
400,000 on the Mac. What it takes:

- **macOS** refuses to return from a signal on another thread than the one that got it. The new thread therefore
  raises a signal of its own and returns from that one with the old registers.
- **Linux** restores the alternate stack from the signal frame, so the frame has to be given the new thread's.
- **Thread-local addresses** are cached across a fault on macOS (360,325 of 400,000 faults read another thread's).
  Program and kernel code may not use C thread-locals across a fault, or a faulting task must stay on its CPU.
- Such a fault runs on the program's own stack, but a stack overflow needs another one. `overflow.c` separates them by
  signal: SIGBUS for the window, SIGSEGV for the stack. A runaway program was killed alone, 50 times out of 50.

Both tests also pass inside today's sandbox (Seatbelt; the seccomp list on x86-64), which needs no new permission.

### 5. Switching

Two programs bouncing a byte, one way, Linux x86-64 (ubu2):

| | us |
|---|---|
| today's native image, between processes | 3.2-3.4 |
| today's native image, between threads of one process | 1.8-2.3 |
| Linux itself on that VM, between processes | 6.2-7.9 |

The new design would switch programs the way today's image switches threads: by swapping the native stack, which costs
0.02-0.03 us itself (0.006 us on the Mac). So the second row is what to expect, not a measurement of the new design.

### Real wasm2c code in a window

`prog/` compiles one program both ways: as today (one global base) and in a window (base read from the instance).
Once memory is mapped, speed is the same within noise on both hosts. On new memory the window is faster on Linux and
slightly slower on the Mac (7.1-7.3 ms for `tree` with fixed 64 KiB blocks). A checksum confirms the results.

| ms | hash | sort | tree, new memory | tree, mapped |
|---|---|---|---|---|
| Linux, today | 343 | 187 | 19.5 | 10.3 |
| Linux, window, growing blocks | 332 | 188 | 15.0 | 10.3 |
| Mac, today | 100-107 | 102-106 | 5.0-5.2 | 3.6-3.7 |
| Mac, window, growing blocks | 100-107 | 102-106 | 5.4 | 3.6-3.7 |

### fork() and exit

128 MiB window on isolated CPUs, alone / with 7 busy threads in other windows. The host's own fork, exit and wait take
2.4 ms.

| Block | write-protect | exit | slowdown of the others |
|---|---|---|---|
| 4 KiB | 12.9 / 23.4 ms | 29 / 226 ms | 19.8% |
| 64 KiB | 1.3 / 1.9 ms | 4.3 / 18.7 ms | 12.2% |
| 2 MiB | 0.57 / 0.86 ms | 2.0 / 3.1 ms | 1.1% |

## Phase B: a real guest kernel

`guest/` runs a real guest kernel as threads of one host process, with programs that are built apart from the kernel.
`guest/host.c` is the host (Linux only, about 900 lines). `guest/kernel.patch` is what the kernel needed.

### What works

- `proof.c`: page faults, `fork()` with copy-on-write, `execve()`, `posix_spawn()`, two threads of one program
  computing in parallel, and 400 sleeping processes on 32 CPUs. In today's image, more live processes than CPUs fail.
- All 15 tests of `unkernel/test/programs/mmu.c`, on 1, 4 and 32 CPUs.
- `interrupts.c`: signal handlers in the middle of computations, of exceptions and around `fork()`; spinning threads
  that share a CPU; `kill()` of an endless loop.
- bash, cmake, ninja and clang: they build wabt's `wasm2c`, with the same result as in today's image.

### What it took

- **No CPU for each process.** The kernel no longer ties a process to a CPU of its own (`prog->cpu`).
- **Blocks.** Linux's own large folios (`thp_anon=16K-1M:always`) let a fault map 16 KiB to 1 MiB. The programs'
  `malloc()` grows the heap a page at a time, so no block ever fitted into its mapping: one build took 658,000 faults,
  and was a third slower than today. The kernel now grows that mapping 1 MiB at a time (`arch_brk_align()`), which
  leaves 90,000.
- **2 MiB host pages** behind the guest's RAM: a private tmpfs in a user namespace, where the host allows that.
- **Interrupts by signal.** Programs from files poll for interrupts in every loop. For a window the pass leaves the
  polls out. A signal stops the program's own code instead, every 4 ms of CPU time or when another CPU wants it.
  `GUEST_TICK_US=50` does so far more often, for tests.
- **Loads that nothing uses** still have to fault. The pass makes only those atomic, which the C compiler keeps.

### How fast

One real compile: cmake, then `ninja -j16`, of wabt's `wasm2c` with clang, on 32 guest CPUs in a 40-CPU VM. Both images
are built with -O3, without LTO and PGO, and give the same result. "Today" is main's image with the newer kernel of the
thread that works on that design (unkernel `4ac76645`). 10 rounds in turns:

| | median | fastest | slowest |
|---|---|---|---|
| today | 19.9 s | 17.5 s | 24.0 s |
| windows | 20.9 s | 18.2 s | 28.1 s |

The median of the ratios within a round is 1.023 (0.93 to 1.32). The VM's host is shared, which explains the spread:
an hour later the same image took 66-73 s, while other VMs took two to three times the CPU time the build itself used.

With `ninja -j32`, today's image fails at once (`fork: no free SMP CPU slots`), and windows build it. There is no
usable time for that: all runs were in that busy hour.

`proof.c` in both designs, 32 guest CPUs, medians of 5 in turns:

| | today | windows |
|---|---|---|
| system call | 0.039 us | 0.016 us |
| first write to memory, per MiB | 64 us | 203 us |
| `munmap()`, per MiB | 0.1 us | 14.7 us |
| `fork()`, exit, wait | 17.3 ms | 5.8 ms |
| `fork()`, `execve()` | 16.1 ms | 8.8 ms |
| `posix_spawn()` | 16.4 ms | 2.7 ms |
| the same work in 16 processes | 940 ms | 832 ms |
| the same work in 16 threads of one program | 2,856 ms | 568 ms |
| 100 sleeping processes | fails | works |

Today, all threads of a program share one CPU. In windows each gets its own. In 6 runs on the same VM, 16 threads took
438-837 ms in windows and 481-1,044 ms as a plain Linux program, on 16 CPUs in both; one thread took 160-173 and
154-281 ms. So what keeps 16 threads from perfect scaling is that machine, not the windows.

A build needs at most 10,369 mappings in the host process; Linux allows 65,530 by default. 40 of 40 builds passed with
that default.

### What is not done

- **The sandbox.** This host has not run inside seccomp or Seatbelt. It needs `mmap()`, `timer_create()` and `tgkill()`
  there, and `unshare()` and `mount()` before. Phase A ran only the fault and the overflow check in both sandboxes.
- **macOS.** `guest/host.c` is for Linux. Phase A checked the single mechanisms on a Mac, not a guest.
- **Devices** other than disk and console are stubs.
- **LTO and PGO**, which main's shipped image has, are in neither image measured here.
- **One failure without an explanation.** One build of an earlier version ended after 2.7 s, under `perf record`, with
  "FAILED (exit status 0)". Its log is lost. It did not come back in over 200 later
  runs, at least 54 of them builds with the final version.

## What the design gives up

Programs of one container would share a host address space. What separates them is then the software bounds check and
the window, no longer the host's page tables. That exposes them to each other through Spectre-type attacks.

## Notes on the numbers

- ubu1 had a CPU setting changed on 2026-12-25 that slows some locked instructions. All its numbers here are from
  after that; do not compare them with older ones.
- A first 16-thread run on ubu1 overlapped another build and is not used here.
- Today's image reserves its address range without `MAP_NORESERVE`, so it does not start on a Linux host whose RAM and
  swap are smaller than that range (seen in an 8 GB VM). With the kernel kit of 2026-12-20, it also hung once after
  its program had ended, with one idle CPU spinning in `poll`.

## Running it

`run.py single|many|jobs|forks|scale` builds and measures; `maps.c`, `sleep.c`, `overflow.c` and `switch.c` say in
their first lines how to run them (`SANDBOX=1` puts `sleep` and `overflow` in the sandbox). `prog/build.sh` then
`prog/run.sh` for real code, and `baseline-image.sh` for today's image.

Phase B: `guest/build.sh` says how to build a guest from C files, `guest/selfhost.sh` how to build the self-hosting one,
and `guest/boot.py` runs that with the command line of today's images, so that `scripts/bench-selfhost.sh` takes both.
