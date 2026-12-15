# Parallel Deterministic Multi-Node Cluster Scaling (`rekernel cluster`)

Multi-core parallel speedup and cross-ISA (`Linux amd64` ↔ `macOS arm64`)
bit-exact replay benchmarks for `rekernel cluster` using Chandy–Misra–Bryant
(CMB) bounded-lookahead barriers over virtual `hnet` TCP sockets
(`10.0.0.1`..`10.0.0.N`) with `wasm2c --deterministic-fuel`.

## Workload

- **Guest:** Full Linux 7.3 SMP unikernel (`cluster_bench.wasm`), sealed identically
  with `--deterministic-fuel --opt O3` on both hosts (unconditional Seatbelt /
  `seccomp-bpf` sandbox enabled on every node).
- **Pattern:** Every node runs 10 rounds of CPU-bound deterministic mixing in
  parallel (`10M` or `50M` iterations/round = `100M` or `500M` iterations/node),
  with an all-to-one virtual TCP RPC barrier to Node 0 (`10.0.0.1:7000`) after
  each round.
- **Speedup definition:** `Speedup(N) = (N * Wall(1)) / Wall(N)` (effective
  parallelism including full Linux 7.3 kernel boot of all `N` nodes and CMB
  horizon syncs).

## Steady-State Parallel Scaling — Linux `amd64` (48-vCPU `vultr-cdg-9cd1`, `500M` iters/node, `10 ms` lookahead)

| Nodes | Wall Time (ms) | Sequential `N × T(1)` (ms) | Effective Speedup | Parallel Efficiency | Aggregate Throughput |
|---:|---:|---:|---:|---:|---:|
| 1 | 607.7 | 607.7 | **1.00×** | 100.0% | 0.82 B iters/s |
| 2 | 654.8 | 1,215.4 | **1.86×** | 92.8% | 1.53 B iters/s |
| 4 | 665.2 | 2,430.9 | **3.65×** | 91.4% | 3.01 B iters/s |
| 8 | 705.0 | 4,861.7 | **6.90×** | 86.2% | 5.67 B iters/s |
| 16 | 803.5 | 9,723.4 | **12.10×** | 75.6% | **9.96 B iters/s** |

*(Beyond 16 nodes on this 24-physical-core/48-thread host, `N = 32` hits hyperthread/coordinator contention at `2,950.7 ms` / `6.59×`.)*

## Parallel Scaling — macOS Apple Silicon `arm64` (`100M` iters/node, `1 ms` lookahead)

| Nodes | Wall Time (ms) | Sequential `N × T(1)` (ms) | Effective Speedup | Parallel Efficiency | Aggregate Throughput |
|---:|---:|---:|---:|---:|---:|
| 1 | 166.3 | 166.3 | **1.00×** | 100.0% | 0.60 B iters/s |
| 2 | 204.8 | 332.7 | **1.62×** | 81.2% | 0.98 B iters/s |
| 4 | 172.3 | 665.4 | **3.86×** | **96.5%** | 2.32 B iters/s |
| 8 | 195.7 | 1,330.7 | **6.80×** | **85.0%** | 4.09 B iters/s |
| 12 | 212.2 | 1,996.1 | **9.41×** | **78.4%** | **5.66 B iters/s** |

## Short-Run Scaling — Linux `amd64` (`100M` iters/node, `1 ms` vs `10 ms` lookahead)

| Nodes | `1 ms` Wall (ms) | `1 ms` Speedup | `10 ms` Wall (ms) | `10 ms` Speedup |
|---:|---:|---:|---:|---:|
| 1 | 146.5 | 1.00× | 134.9 | 1.00× |
| 2 | 145.6 | 2.01× | 189.2 | 1.43× |
| 4 | 173.4 | 3.38× | 195.4 | 2.76× |
| 8 | 204.1 | 5.74× | 214.3 | 5.04× |
| 16 | 328.5 | 7.14× | 329.1 | 6.56× |
| 32 | 512.2 | 9.16× | 466.3 | **9.26×** (6.86 B iters/s) |

## Cross-ISA Bit-Exact Determinism (`Linux amd64` ↔ `macOS arm64`)

Running `rekernel cluster --nodes 8 --seed 42 --epoch 1704067200 --lookahead-ns 10000000 --verify-hash`
over the identical `cluster_bench.wasm` module (`1,024 MiB` total guest RAM hashed across 8 Linux 7.3 kernels):

| Host | Wall Time (`--verify-hash`) | Unique Hashes | `REKERNEL_CLUSTER_HASH` |
|---|---:|---:|---|
| Linux `amd64` (`4 KiB` pages, `seccomp-bpf`) | 261.5 ms | 1 / 2 | `e23e36ac205c4a486b9bbe1f36d10d703fcc2e3a873c96587e1a6540ccf1a0ca` |
| macOS `arm64` (`16 KiB` pages, Seatbelt) | 237.5 ms | 1 / 2 | `e23e36ac205c4a486b9bbe1f36d10d703fcc2e3a873c96587e1a6540ccf1a0ca` |
