# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Hermetic Nix builder for the self-hosted guest `rekernel-toolchain` multicall
# driver (compiled from the exact same `src/toolchain.zig` + `wasm_obj`/`wasm_pic`/
# `wasm_fork`/`wasm_mmu` passes as host `rekernel`, with zero shell wrappers and
# zero `fork()` overhead).
{
  pkgs,
  # `rekernel-toolchain`, the compiler driver.
  driver,
  src,
}:
let
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  clangBin = "${llvmPkgs.clang-unwrapped}/bin/clang";
  llvmBin = "${llvmPkgs.llvm}/bin";
  wasmLdBin = "${llvmPkgs.lld}/bin/wasm-ld";
in
{
  # Its `pic` must be that of the link mode.
  sysroot,
  linkMode,
  name ? "rekernel-wasm64-guest-toolchain",
}:
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "0.2.0-wasm64";
  inherit src;

  nativeBuildInputs = [
    pkgs.zig
    llvmPkgs.clang-unwrapped
    llvmPkgs.llvm
    llvmPkgs.lld
    driver
  ];

  dontConfigure = true;
  dontPatchELF = true;
  dontStrip = true;

  buildPhase = ''
    runHook preBuild
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
    export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
    mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" "$out/bin"

    zig build-obj \
      -target wasm64-freestanding \
      -mcpu mvp+atomics+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals+simd128+extended_const+exception_handling \
      ${pkgs.lib.optionalString (linkMode == "pic" || linkMode == "pic-fork") "-fPIC"} -OReleaseFast \
      -femit-bin="$TMPDIR/toolchain_zig.o" \
      src/toolchain_guest_main.zig

    export REKERNEL_KIT="${sysroot}"
    export REKERNEL_WASM_CLANG="${clangBin}"
    export REKERNEL_WASM_LD="${wasmLdBin}"
    export REKERNEL_LLVM_BIN="${llvmBin}"
    export REKERNEL_LINK_MODE="${linkMode}"

    "${driver}/bin/rekernel-toolchain" cc -O2 -c src/tc_guest_posix.c -o "$TMPDIR/tc_guest_posix.o"
    "${driver}/bin/rekernel-toolchain" cc \
      "$TMPDIR/toolchain_zig.o" "$TMPDIR/tc_guest_posix.o" \
      -o "$out/bin/rekernel-toolchain"
    chmod 0755 "$out/bin/rekernel-toolchain"

    for t in cc gcc clang c++ g++ clang++ ld ar ranlib nm strip objdump readelf pkg-config; do
      ln -sf rekernel-toolchain "$out/bin/$t"
      ln -sf rekernel-toolchain "$out/bin/wasm64-unknown-linux-musl-$t"
    done
    runHook postBuild
  '';

  installPhase = "true";
}
