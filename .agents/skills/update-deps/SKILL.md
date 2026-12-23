---
name: update-deps
description: >-
  Update all rekernel dependencies, Nix flake inputs, pinned external sources
  (musl, openai/codex, Zig, GitHub Actions), and git submodules—including
  syncing the semistrict/wabt and semistrict/unkernel forks from their upstreams
  (WebAssembly/wabt and pithings/unkernel) and rebasing kernel patches onto new
  Linux versions. Use whenever asked to update dependencies, bump submodules,
  sync forks with upstream, or refresh flake.lock.
---

# Updating rekernel dependencies and submodules

Keep every dependency, flake input, pinned external source, and fork submodule
in sync with its upstream, verified on Linux via Hotbed before pushing.

## Inventory to check

Check every item below against its upstream before declaring anything up to date:

| Component | Where pinned | Upstream |
|---|---|---|
| `wabt` submodule + flake input | `.gitmodules`, `flake.lock` (`semistrict/wabt` `main`) | `WebAssembly/wabt` `main` |
| `unkernel` submodule + flake input | `.gitmodules`, `flake.lock` (`semistrict/unkernel` `t3/build-wasm-unikernels`) | `pithings/unkernel` `main` |
| `nixpkgs` flake input | `flake.lock` | `NixOS/nixpkgs` `nixos-unstable` |
| `musl` sysroot tarball | `nix/mkSysroot.nix` | `https://musl.libc.org/releases/` (also `pkgs/by-name/mu/musl/package.nix` in `nixpkgs`) |
| `openai/codex` + patch queue | `flake.nix`, `examples/codex-wasm64/patches/codex/` | `openai/codex` latest stable `rust-v*` release tag |
| Zig toolchain | `build.zig.zon`, `.github/workflows/ci.yml`, `.hotbed/steps/10-toolchain.sh` | `https://ziglang.org/download/index.json` |
| GitHub Actions | `.github/workflows/ci.yml` | Latest major tag (e.g. `actions/checkout`) |

## Step 1: Sync `semistrict/wabt` from `WebAssembly/wabt`

1. In a clean hotbed clone (`/work/wabt-upstream`), fetch `WebAssembly/wabt` `main`
   and merge it into `semistrict/wabt` `main` (prefer a merge commit over force-pushing
   so historical submodule SHAs remain reachable).
2. Build `wasm2c` on hotbed (`cmake -S . -B build -G Ninja -DBUILD_TESTS=OFF -DBUILD_LIBWASM=OFF -DUSE_INTERNAL_SHA256=ON -DUSE_SYSTEM_GTEST=OFF && cmake --build build --target wasm2c`)
   and check `./build/wasm2c --version` (update `version` of `wasm2c` in `flake.nix` if it bumped).
3. Push `main` to `semistrict/wabt`.

**Done when:** `semistrict/wabt` `main` contains `WebAssembly/wabt` `main` and `wasm2c` builds cleanly.

## Step 2: Sync `semistrict/unkernel` from `pithings/unkernel`

1. In a clean hotbed clone (`/work/unkernel-upstream`) of `semistrict/unkernel`
   branch `t3/build-wasm-unikernels`, fetch `pithings/unkernel` `main` and merge
   `upstream/main` with `--no-commit --no-ff`.
2. Resolve source merge conflicts carefully:
   - `js/core/kernel.ts`: preserve `this.ramBytes` (DAX linear memory sits above RAM)
     and `getKernelEnd()` while keeping upstream `kw.cache=` / `spare` sizing.
   - `package.json`: keep both upstream and fork test scripts in `"test"`.
   - `src/emu/jitcore.zig`: preserve `cap_no_grow` and adopt upstream's dynamic cache pool (`cpu.blocks()`, `pool(cpu)`).
3. **Rebase all fork kernel patches onto upstream's `LINUX_BASE`:**
   - Read `LINUX_BASE` from `kernel/build.sh` (shallow-fetch that exact Linux commit into `/work/linux-base`).
   - Apply all upstream patches from `git show upstream/main:kernel/patches/linux/series` via `git am` and tag `upstream-patches`.
   - Apply every fork patch after `wasm-add-kw_defconfig.patch` in order (preserving author/date/subject/body), fixing any new-kernel API changes rather than forcing stale context.
   - Export the complete series with `kernel/tools/export-patches.sh TREE linux-base..HEAD kernel/patches/linux` and verify `export-patches.sh --check` passes.
   - Verify all `wasm-unikernel-*` patches pass `scripts/apply-kernel-patches.py`'s `validate_patch_hunks()` and that the entire `series` applies cleanly with `git am` onto bare `linux-base`.
4. **Verify `unkernel` builds and tests on hotbed:**
   - Compile `kw_unikernel_smp_defconfig` (`vmlinux.o`) against the patched Linux tree using Nix LLVM 22 + kbuild tools (`bc`, `bison`, `flex`, `perl`, `gnumake`, `gcc`, `llvmPackages_22.{clang-unwrapped,lld,llvm}`) with `LLVM=kernel/tools/fake-llvm/ REAL_LLVM=<llvm22-bin>/ CROSS_COMPILE=wasm64-unknown-unknown- HOSTCC=gcc`.
   - Run `pnpm typecheck` (`tsc -p .`).
   - Run `zig build -Dkwemu-jit=true`, `zig build -Dkwemu-jit=true -Dkwemu-atomics=true`, and `zig build test` using `nixpkgs#zig_0_16` (avoid `curl` from ziglang.org if slow).
5. Re-check `git ls-remote https://github.com/semistrict/unkernel.git refs/heads/t3/build-wasm-unikernels` before pushing so no concurrent commit is overwritten, then commit and push to `semistrict/unkernel` `t3/build-wasm-unikernels`.

**Done when:** `semistrict/unkernel` `t3/build-wasm-unikernels` merges `pithings/unkernel` `main`, all kernel patches export/apply cleanly and compile `vmlinux.o`, `pnpm typecheck` and `zig build test` pass, and the branch is pushed.

## Step 3: Update `musl`, `openai/codex`, Zig, and CI in `rekernel`

1. **`musl` (`nix/mkSysroot.nix`):** bump URL, SRI `hash`, and `version`; verify `.#sysroot` and `.#programSysroot` build on hotbed.
2. **`openai/codex` (`flake.nix` + `examples/codex-wasm64/patches/codex/`):**
   - Pick the latest stable `rust-v*` release tag (`gh release list -R openai/codex`) and resolve its commit SHA.
   - Shallow-clone that commit on hotbed, compute the NAR SRI hash (`nix hash path --sri` without `.git`), and apply the functional patches from `examples/codex-wasm64/patches/codex/` via `git am` (drop the workspace-version patch when targeting a release tag that already sets `[workspace.package].version`).
   - Regenerate `codex-rs/Cargo.lock` with `(cd codex-rs && cargo metadata --format-version 1 >/dev/null)` and commit it.
   - Export the updated patch queue with `git format-patch --no-signature --zero-commit --no-stat --no-numbered` and rewrite `series`; `git add` any renamed/new patch files so Nix flakes include them.
   - Update `version`, `rev`, `hash`, and refresh `cargoHash` via `nix build .#codex`, then run a full `nix build .#codex` on hotbed to confirm the wasm64 binary compiles and links.
3. **Zig & CI:** check `ziglang.org/download/index.json` and update `build.zig.zon`, `.github/workflows/ci.yml`, and `.hotbed/steps/10-toolchain.sh` if a newer stable Zig exists; bump GitHub Action majors (e.g. `actions/checkout`) in `.github/workflows/ci.yml`.
4. **Linux version metadata:** when `unkernel` bumps `LINUX_BASE`, update `version` in `nix/mkKernelKit.nix`, the macOS fallback `LINUX_VERSION_CODE` / `LINUX_VERSION_PATCHLEVEL` in `nix/mkSysroot.nix`, and Linux version strings in `flake.nix`, `scripts/apply-kernel-patches.py`, `README.md`, and `AGENTS.md`.

**Done when:** every changed pin compiles cleanly via Nix on hotbed.

## Step 4: Pin submodules, refresh `flake.lock`, verify, review, and push

1. Rebase onto latest `origin/main`.
2. Update the `wabt` and `unkernel` gitlinks to the exact pushed commits, and run `nix flake update` on hotbed so `flake.lock` matches the submodules' exact SHAs and pulls latest `nixpkgs` `nixos-unstable`.
   - Always check `git diff` on `unkernel` commits for ABI changes (such as `MMU_ABI_VERSION` or `kw_uk_*` kernel exports in `src/unikernel.zig` and `src/wasm_mmu.zig`) before bumping the gitlink.
3. Build `.#rekernel`, `.#wasm2c`, `.#sysroot`, `.#programSysroot`, `.#guestTools`, and `.#codex` on hotbed, and run `zig build test` on hotbed if any Zig or runtime code changed.
4. Commit without `Signed-off-by` or `Co-Authored-By` trailers, complete a Hotbed review (`hotbed review request` + `delegate_task`), triage all findings, rebase onto `origin/main` if needed, and push directly to `origin/main`.

**Done when:** `flake.lock` and git submodules match the pushed upstream-synced fork heads, all Nix targets build, Hotbed review is closed with zero unresolved findings, and `origin/main` is updated.
