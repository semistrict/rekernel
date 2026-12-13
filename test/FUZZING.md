# Fuzzing the `rekernel` Toolchain

`rekernel`'s core trust boundary is:

> **Untrusted input (manifests, CPIO archives, C/Nix sources, or arbitrary full
> Wasm64 modules) $\rightarrow$ packaging, compiling, optimizing (`wasm-opt`),
> linking (`wasm-ld`), transpiling (`wasm2c`), native C compilation + ThinLTO +
> 2-stage LLVM PGO $\rightarrow$ ultimate sealed native executable $\rightarrow$
> executing that executable under macOS Seatbelt / Linux `seccomp-bpf`.**

No matter what input is fed in — including crafted code trying to trigger a
compiler, optimizer, linker, `wasm2c`, or PGO bug to emit a broken binary —
the toolchain must either reject invalid input cleanly (zero crashes/UB/panics)
or produce an ultimate native binary that **always executes completely safely**.

## Multi-Level Fuzzing Architecture

| Level | Entry Point (Untrusted Input) | Pipeline Exercised | Output & Safety Oracle |
| --- | --- | --- | --- |
| **Layer 1: Coverage-Guided Zig Fuzzers** (`src/fuzz_tests.zig`, `zig build fuzz`) | `spec.json`, CLI `--env`/`--asset`/`-p`, SVR4 `newc` CPIO & gzipped initrds, relocatable Wasm64 `.o`, `.wasm` modules, `RKRAW001`/`RKSNAP01` snapshots, `AF_VSOCK` headers, `/etc/resolv.conf`, egress allowlist rules | LLVM SanCov edge-coverage-guided Zig `std.testing.fuzz` across all 6 parser, rewriter, codec, and host-wire modules | Zero panics/overflows/OOMs/leaks; LZ4 & `RKSNAP01` differential round-trip equality; CPIO path-traversal rejection; **fail-closed** egress policy |
| **Layer 2A: Transpiler & Sealer Boundary** (`--phase wasm2c`, `--phase seal`) | Mutated `.wasm` binaries (memory64 + shared memory + threads), mutated manifests / `.o` / `.cpio` / CLI flags | Patched `wabt/build/wasm2c --enable-threads --enable-memory64`, `rekernel seal` | Zero signals (`SIGSEGV`/`SIGABRT`/`SIGBUS`/`SIGILL`/`SIGFPE`), zero Zig panics, zero leaked child processes |
| **Layer 2B: Direct Full-Wasm64 $\rightarrow$ Seal $\rightarrow$ Execute** (`--phase wasm-exec`) | **(A)** 13 direct adversarial Wasm64 attack modules (OOB load/store, `call_indirect` CFI violations, `i64.div_s` overflow, stack exhaustion, direct `unkernel.*` & `wasi_snapshot_preview1.*` host-import OOB/u64-wrap attacks)<br>**(B)** Synthesized Wasm64 programs compiled across `-O0`, `-O3 --lto`, `wasm-opt -O3`, and full 2-stage LLVM PGO (`--pgo-gen` $\rightarrow$ sandboxed train $\rightarrow$ `llvm-profdata merge` $\rightarrow$ `--pgo-use`)<br>**(C)** Feedback-guided structure-aware randomized Wasm64 generator + raw bytecode twiddler | `wasm-opt` $\rightarrow$ `wasm2c` $\rightarrow$ native C compiler (`-O0`/`-O2`/`-O3`/ThinLTO/PGO) $\rightarrow$ `runtime/rekernel_host.zig` + `wasm-rt` $\rightarrow$ **execute final binary under Seatbelt / `seccomp-bpf`** | Zero host crashes/panics; every SFI/CFI attack traps cleanly; **byte-for-byte identical output across `-O0`, `-O3 --lto`, `wasm-opt`, and PGO**; zero canary breaches; zero leaked processes |
| **Layer 3: High-Level C / Manifest $\rightarrow$ Linux 7.3 Unikernel $\rightarrow$ Execute** (`--phase synth`, `--phase exec`) | Randomized C apps (`main` arities `0`/`2`/`3`, priority-sorted `__attribute__((constructor))` chains, assets, env, COW `fork()`); adversarial guest harness (`test/fuzz_guest_harness.c`) driven with fuzzed `argv`/`--env`/`stdin`, bit-flipped & garbage `--dax`/`--disk` images, malformed `AF_VSOCK` frames blasted into `--vsock-fd`, OOB boundary syscalls, fork storms, and host file/TCP escape probes | `rekernel _toolchain cc` $\rightarrow$ `wasm_obj.localizeWasmObject` $\rightarrow$ `wasm-ld --shared-memory` $\rightarrow$ `rekernel seal` (cold & `--snapshot` Wizer) $\rightarrow$ **execute final native binary under Seatbelt / `seccomp-bpf`** | Exact stdout & exit-code match; COW global isolation; host file canary unread; loopback isolation (`127.0.0.1` $\rightarrow$ `ECONNREFUSED`); egress broker `--no-net` / non-matching / **unresolvable `--allow-host` fail-closed** / `--snapshot-out` Wizer stop all record **0** canary hits; zero leaked processes |

## Real Bugs Found & Fixed by Initial Fuzzing

1. **Integer overflows & OOB slices in Wasm/snapshot/relocatable-object parsers**
   (`src/wasm.zig`, `src/wasm_obj.zig`): Unchecked `32 + mem_len`, `body_start + sz`,
   `pos.* + len`, unbounded section counts, and `@intCast` panics on truncated/huge
   LEB128 inputs. Hardened with overflow-safe bounds checks and section-bounded slices.
2. **CPIO gzip/hardlink OOM & path-traversal hardening** (`src/cpio.zig`): Added
   bounded decompression/hardlink limits (`readCpioWithLimit`), error-path cleanup,
   and canonical rootfs `..` / NUL stripping in `normalizeCpioPath`.
3. **Fail-open egress policy on unresolvable `--allow-host`** (`runtime/host_wire.zig`
   & `runtime/rekernel_host.zig`): Previously, if `--allow-host` contained an
   unresolvable hostname, `active_rules.len == 0` fell into the default-allow branch.
   Fixed to fail closed whenever an allowlist is active, and clamped `prefix_len`
   in `egressPrefixMatch`.
4. **Host-import `u64` wraparound before bounds check** (`runtime/rekernel_host.zig`):
   Hardened `w2c_unkernel_wasm_driver_block_info`, `w2c_unkernel_wasm_driver_block_submit`,
   and `w2c_unkernel_wasm_snapshot_point` to validate full struct extents via `memPtr`
   before offsetting guest pointers.
5. **Duplicate `kw_prog_*_main` symbol on `int main(void)`** (`src/wasm_obj.zig`):
   Caught by `--phase synth`! Clang emits both `__main_void` and `main` for
   `int main(void)`, causing both to be renamed to the same symbol. Fixed by
   deduplicating rename targets and binding `main_arity` to the exact renamed symbol.
6. **Missing PGO flush on cleanly-exiting workloads** (`runtime/rekernel_host.zig`):
   Caught by `--phase wasm-exec` Suite B! `uk_meta_pgo_flush()` was only called on
   `SIGTERM` / secondary-CPU exit, causing cleanly-exiting PGO training runs to drop
   CPU 0's `.profraw` under Seatbelt / `seccomp-bpf`. Added `uk_meta_pgo_flush()`
   immediately after `kw_w2c_run(vm)` in `hostMain()`.
7. **Unvalidated `--vsock-fd` frame header length/type/op** (`runtime/host_wire.zig`
   & `runtime/rekernel_host.zig`): Caught by `--phase exec` malformed `AF_VSOCK`
   frame injection on macOS! A frame claiming `hdr.len = 4096` with `total = 44`
   passed straight into the guest `kwvsock` driver and triggered a guest kernel
   `BUG_ON()`. Added `validateVsockFrame()` in `runtime/host_wire.zig` (and
   coverage-guided fuzzing in `src/fuzz_tests.zig`) to reject mismatched lengths
   and invalid vsock types/opcodes at the host boundary.
8. **Guest SMP CPU-hotplug vs. `kwvsock` IRQ wakeup race**
   (`unkernel/kernel/patches/linux/wasm-unikernel-smp-cow-fork-hnet-dax.patch`):
   Caught by `--phase exec` under `--cpus 4` with concurrent COW `fork()` teardown
   and high-rate `--vsock-fd` IRQ wakeups! Non-per-CPU kernel threads could run on
   an ephemeral COW-fork CPU `N > 0`, get `migration_disabled = 1` +
   `cpus_ptr = cpumask_of(N)` under `CONFIG_ARCH_TASKS_STAY_ON_CPU`, and then hit
   `BUG: failure at kernel/sched/core.c:3756/select_fallback_rq()` when woken after
   `kw_uk_cpu_down(N)`. Fixed in `kernel/sched/core.c` by keeping multi-CPU kernel
   threads on CPU 0 in `is_cpu_allowed()` and clearing stale migration pinning on
   offline CPUs in `select_fallback_rq()`.

## Running the Fuzzers

```bash
# Layer 1: deterministic unit tests + fuzz corpus replay (fast)
zig build test

# Layer 1: coverage-guided Zig fuzzing across all 6 targets
zig build fuzz --fuzz=50K

# Layer 1: continuous fuzzing on a single target
zig build fuzz -Dfuzz-filter="wasm64" --fuzz

# Layer 1 under ThreadSanitizer
zig build test-tsan

# Layer 2 (no Linux kernel kit required — runs anywhere on macOS & Linux):
zig build -Doptimize=ReleaseSafe
python3 scripts/fuzz-toolchain.py --phase wasm2c --iters 15
python3 scripts/fuzz-toolchain.py --phase seal --iters 10
python3 scripts/fuzz-toolchain.py --phase wasm-exec --iters 15

# Full end-to-end Layers 2 + 3 (with a unikernel-smp kit):
python3 scripts/fuzz-toolchain.py --phase all --iters 8 --kit /path/to/unikernel-smp
```

Pass `--seed 0x...` to reproduce any fuzz run deterministically.
