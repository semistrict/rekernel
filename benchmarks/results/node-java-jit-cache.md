# Node.js 22 (V8) & OpenJDK 21 (HotSpot C2) on the Baked `kwemu` JIT Cache

Unmodified Alpine `aarch64` `node` / `java` run inside `kwemu` under full Wasm
SFI + macOS Seatbelt, `--deterministic --verify-hash`, `--cpus 1 --mem 512`.
The JIT-emitted ARM64 code of V8 (Sparkplug/Maglev/TurboFan) and HotSpot
(C1/C2) is recorded with `--jit-record` on a `rounds=500`, `seed=42` run, then
baked into the sealed binary (`rekernel seal --jit-cache ... --opt O3 --lto
--pgo-cmd ...`). Host: Apple Silicon, 15 cores, otherwise idle.

Workload: `bench.mjs` / `BenchSuite.java` — `hash`, `sieve`, `fp`, `json`,
`gc_map` kernels for `kw.rounds=N` rounds.

## Final round: O3 + ThinLTO + PGO baked cache

| Run | Wall | JIT hits / misses | Guest `steps` / `vtime_ns` |
|---|---:|---|---|
| Node r500 `--no-jit` | 18.22 s | — | 35693 / 68,767,668,650 |
| Node r500 baked (seed 42, ×2) | **4.84 / 5.45 s** (3.3–3.8×) | 1475 / 1 | identical |
| Node r500 baked, unseen seed 999 | 4.93 s | 1457 / 51 (96.6%) | — |
| Node r500 baked, unseen seed 1337 | 5.67 s | 1445 / 65 (95.7%) | — |
| Node r200 baked | 4.84 s | 1244 / 87 | — |
| Node r1000 `--no-jit` | 37.10 s | — | 74127 / 142,895,524,010 |
| Node r1000 baked | **10.70 s** (3.5×) | 1514 / 432 | identical |
| Java r500 `--no-jit` | 29.27 s | — | 48357 / 94,013,752,110 |
| Java r500 baked (seed 42, ×2) | **14.40 / 14.33 s** (2.0×) | 8540 / 0 | identical |
| Java r500 baked, unseen seed 999 | 16.38 s | 6860 / 1904 (78.3%) | — |
| Java r500 baked, unseen seed 1337 | 16.07 s | 6777 / 2234 (75.2%) | — |
| Java r200 baked | 12.99 s | 5372 / 1737 | — |
| Java r1000 `--no-jit` | 41.88 s | — | 69192 / 135,091,054,180 |
| Java r1000 baked | **21.00 s** (2.0×) | 8413 / 3385 | identical |

- Guest output (`ACC=`, per-kernel virtual ms) and `steps` / `vtime_ns` are
  identical between `--no-jit` and baked runs; `REKERNEL_DET_HASH` is identical
  across replays of the same binary (it differs between `--no-jit` and baked
  binaries, since the hashed guest RAM includes kwemu's JIT slot state).
- HotSpot reinstalls code constantly (`freed=7522` for 8540 installs at r500);
  each reinstall is a hash + `calloc` + instantiate, negligible next to dispatch.
- r1000 misses come from V8/HotSpot code emitted after round 500 (later tiers,
  deopt/re-opt); seed misses from profile-specialized C2 code. Recording a few
  seeds into the same cache directory pools them.

### Where the final round spends its time

`sample` of Node r500 on the O3+LTO+PGO binary (2,533 samples, main thread):

| Function | Share |
|---|---:|
| `kw_run` (kwemu decoded-op tier: dispatch + interpreted blocks) | 45% |
| `f27131` (kwemu block lookup helper) | 16% |
| Baked V8/Node JIT blocks (`w2c_jit*_f`) | ~39% |

Only 1 cache miss occurs, so the 45% is code that never reached kwemu's
compile threshold (`kwemu-jit-threshold`, 2^17 retired instructions per block)
plus block-to-block dispatch. Compiling everything does not fix this:
`--jit-eager`-style recording (host `cap_eager`) records **88,215** modules
instead of 1,412 (62×), which is impractical to bake. The next lever is a
lower, host-negotiated threshold (e.g. 2^12–2^14) for baked-cache runs, which
needs a kwemu (unkernel) capability.

An `-O1` (no LTO, no PGO) seal of the same cache runs Node r500 in 5.25–5.67 s
with the same `REKERNEL_DET_HASH`, i.e. within ~10% of the O3+LTO+PGO binary:
for these workloads the earlier, fast-to-seal rounds are already close to peak.

## Seal pipeline (our own code)

`rekernel seal --timings` prints a per-phase breakdown. Node r500 cache
(1,412 blocks), `--opt O1 --deterministic-fuel`:

| Seal | wasm2c | JIT prep | Compile (slowest job) | Link | Total |
|---|---:|---:|---:|---:|---:|
| Cold (no JIT `.o`, no shard cache) | 1.3 s | 2.3 s | 33.8 s (shard 14–22 s) | 0.2 s | **38.0 s** |
| Warm JIT `.o` cache, no shard cache | 1.4 s | 0.1 s | 18.7 s (shard 18.5 s) | 0.2 s | **20.8 s** |
| Warm JIT `.o` + shard object cache | 1.3 s | 0.1 s | 2.8 s (`host.o`) | 0.2 s | **4.8 s** |

The kernel-shard object cache (`src/obj_cache.zig`, default
`$REKERNEL_HOME/cache/obj`, `--obj-cache DIR`, `--no-obj-cache`) keys each
compile by compiler identity, include-tree contents, normalized flags, source,
and local headers (profile content for `-fprofile-use`), so re-sealing an
unchanged kernel with a new JIT cache, initrd, or cmdline only recompiles the
Zig host and the changed inputs. Under PGO it also serves the instrumented
stage's kernel shards and JIT blocks.

Full `--opt O3 --lto --pgo-cmd` seal of the same cache, run twice:

| Stage | Run 1 (cold) | Run 2 (object cache warm) |
|---|---:|---:|
| Instrumented build: compile / ThinLTO link | 24.4 s / 16.5 s | **3.5 s** (1431/1431 hits) / 27.6 s |
| PGO training run + `llvm-profdata merge` | 10.9 s | 9.9 s |
| Final PGO build: compile / ThinLTO link | 45.3 s / 20.2 s | 50.7 s (0 hits) / 15.9 s |
| **Total** | **128.0 s** | **118.0 s** |

The final stage misses because the merged profile differs byte-wise between
training runs even though the guest run is deterministic (host-side counters
vary), and the key covers the whole profile. Making the training profile
reproducible would turn run 2's final compile into hits too, leaving the
~16–28 s ThinLTO links as the remaining cost.

Shard count barely matters (16 → 64 shards: 15.9 s → 14.3 s cold) because the
compile is CPU-bound (~160 CPU-s on 15 cores). Calling the real `clang`
instead of macOS's `/usr/bin/clang` xcrun shim saves only ~3.5% per JIT block.
