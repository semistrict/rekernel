# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Hermetic Nix builder for the pure-Wasm64 SMP musl sysroot + compiler-rt +
# Linux 7.3 UAPI headers (the recipe is unkernel/unikernel/musl/build-sysroot.sh).
# Produces a self-contained Nix store kit directory (`$out/sysroot`, `$out/uapi-headers`)
# usable directly by `mkDistroPkgs` (with `pic`) and `mkUnikernelPkgs` (without it),
# with zero impure host paths.
{
  pkgs,
  # unkernel's `unikernel/`.
  unikernel,
}:
let
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  clangBin = "${llvmPkgs.clang-unwrapped}/bin/clang";
  arBin = "${llvmPkgs.llvm}/bin/llvm-ar";
  ranlibBin = "${llvmPkgs.llvm}/bin/llvm-ranlib";

  muslSrc = pkgs.fetchurl {
    url = "https://musl.libc.org/releases/musl-1.2.5.tar.gz";
    sha256 = "a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4";
  };
in
{
  # Position-independent, for programs that the kernel runs from files, instead of
  # for programs that `rekernel seal` fuses into the kernel.
  pic ? false,
  name ? "rekernel-wasm64-sysroot" + pkgs.lib.optionalString pic "-pic",
  uapiHeaders ? null,
}:
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "1.2.5-wasm64";
  src = muslSrc;

  nativeBuildInputs = [
    pkgs.gnumake
    pkgs.python3
    pkgs.zig
    llvmPkgs.clang-unwrapped
    llvmPkgs.llvm
    llvmPkgs.lld
  ];

  dontConfigure = true;
  dontPatchELF = true;
  dontStrip = true;

  buildPhase = ''
    runHook preBuild

    chmod -R u+w .
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
    export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
    MUSL_SRC="$PWD" OBJ="$TMPDIR/build" SYSROOT="$out/sysroot" PIC=${if pic then "1" else "0"} \
      CLANG="${clangBin}" AR="${arBin}" RANLIB="${ranlibBin}" ZIG="${pkgs.zig}/bin/zig" \
      JOBS="$NIX_BUILD_CORES" \
      bash "${unikernel}/musl/build-sysroot.sh"

    # Expose arch-neutral Linux 7.3 UAPI headers (never host x86_64 asm/ headers).
    # wasm64 uses the generic 64-bit little-endian Linux ABI (asm/* -> asm-generic/*
    # with __BITS_PER_LONG=64 and little_endian byteorder).
    mkdir -p "$out/uapi-headers/include"
    ${if uapiHeaders != null then ''
      cp -rL "${uapiHeaders}/include/." "$out/uapi-headers/include/"
    '' else if pkgs.stdenv.hostPlatform.isLinux then ''
      cp -rL "${pkgs.linuxHeaders}/include/linux" "$out/uapi-headers/include/linux"
      cp -rL "${pkgs.linuxHeaders}/include/asm-generic" "$out/uapi-headers/include/asm-generic"
      mkdir -p "$out/uapi-headers/include/asm"
      for f in "$out/uapi-headers/include/asm-generic/"*.h; do
        ln -s "../asm-generic/$(basename "$f")" "$out/uapi-headers/include/asm/$(basename "$f")"
      done
      rm -f "$out/uapi-headers/include/asm/bitsperlong.h" "$out/uapi-headers/include/asm/byteorder.h"
      cat > "$out/uapi-headers/include/asm/bitsperlong.h" <<'BPLEOF'
#ifndef __ASM_WASM64_BITSPERLONG_H
#define __ASM_WASM64_BITSPERLONG_H
#define __BITS_PER_LONG 64
#include <asm-generic/bitsperlong.h>
#endif
BPLEOF
      cat > "$out/uapi-headers/include/asm/byteorder.h" <<'BOEOF'
#ifndef __ASM_WASM64_BYTEORDER_H
#define __ASM_WASM64_BYTEORDER_H
#include <linux/byteorder/little_endian.h>
#endif
BOEOF
    '' else ''
      mkdir -p "$out/uapi-headers/include/linux"
      cat > "$out/uapi-headers/include/linux/version.h" <<'VEREOF'
#define LINUX_VERSION_CODE 459520
#define KERNEL_VERSION(a,b,c) (((a) << 16) + ((b) << 8) + ((c) > 255 ? 255 : (c)))
#define LINUX_VERSION_MAJOR 7
#define LINUX_VERSION_PATCHLEVEL 3
#define LINUX_VERSION_SUBLEVEL 0
VEREOF
    ''}

    runHook postBuild
  '';

  installPhase = "true";
}
