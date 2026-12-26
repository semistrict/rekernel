# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Construct a full Nixpkgs `crossSystem` package set for SMP
# `wasm64-unknown-linux-musl` using rekernel's pure-Zig `_toolchain` driver
# (zero Node.js dependency). Its executables are relocatable wasm64 `.o` files to
# fuse into multi-app unikernels via `mkUnikernel` / `rekernel seal`, or programs
# that the kernel runs from files (`linkMode`).
{
  nixpkgs,
  # `rekernel-toolchain`, the compiler driver.
  driver,
  localSystem ? builtins.currentSystem,
  kitDir,
  cxxSysroot ? null,
  wasmLd ? null,
  clang ? null,
  llvmBin ? null,
  # "relocatable": objects to fuse into a unikernel.
  # "pic": plain position-independent programs without fork() instrumentation (`kitDir` and
  # `cxxSysroot` have to be `pic` ones then, as for "pic-fork").
  # "pic-fork" / "pic-mmu" / "pic-fork-mmu": auto-detect and instrument `fork()` at link time;
  # "pic-mmu" / "pic-fork-mmu" also add software-MMU isolation + CoW fork().
  linkMode ? "relocatable",
  extraOverlays ? [ ],
}:
let
  targetPrefix = "wasm64-unknown-linux-musl-";

  mkToolchain = buildPackages:
    let
      llvmPkgs = buildPackages.llvmPackages_22 or buildPackages.llvmPackages_21 or buildPackages.llvmPackages;
      clangBin = if clang != null then "${clang}" else "${llvmPkgs.clang-unwrapped}/bin/clang";
      llvmToolsDir = if llvmBin != null then "${llvmBin}" else "${llvmPkgs.llvm}/bin";
      pkgConfigBin = "${buildPackages.pkg-config-unwrapped}/bin/pkg-config";
      driverBin = "${driver}/bin/rekernel-toolchain";
      kitStr = "${kitDir}";
      wasmLdStr = if wasmLd != null then "${wasmLd}" else "${llvmPkgs.lld}/bin/wasm-ld";

      mkShim = mode: ''
        cat > "$out/bin/${targetPrefix}${mode}" <<'EOF'
        #!${buildPackages.runtimeShell}
        export REKERNEL_KIT="${kitStr}"
        ${buildPackages.lib.optionalString (cxxSysroot != null) ''export REKERNEL_CXX_SYSROOT="${cxxSysroot}"''}
        export REKERNEL_WASM_LD="${wasmLdStr}"
        export REKERNEL_WASM_CLANG="${clangBin}"
        export REKERNEL_LLVM_BIN="${llvmToolsDir}"
        export REKERNEL_PKG_CONFIG="${pkgConfigBin}"
        export REKERNEL_LINK_MODE="''${REKERNEL_LINK_MODE:-${linkMode}}"
        exec "${driverBin}" "${mode}" "$@"
        EOF
        chmod +x "$out/bin/${targetPrefix}${mode}"
      '';

      bintools = buildPackages.runCommand "rekernel-wasm64-bintools" {
        passthru = {
          inherit targetPrefix;
          version = llvmPkgs.clang-unwrapped.version;
          isLLVM = true;
          isGNU = false;
          isCCTools = false;
          bintools = bintools;
          bintools_bin = bintools;
        };
      } ''
        mkdir -p "$out/bin" "$out/nix-support"
        ${mkShim "ld"}
        ${mkShim "ar"}
        ${mkShim "ranlib"}
        ${mkShim "nm"}
        ${mkShim "strip"}
        ${mkShim "objdump"}
        ${mkShim "readelf"}
        for t in ld ar ranlib nm strip objdump readelf; do
          ln -sf "${targetPrefix}$t" "$out/bin/$t"
        done
        cat > "$out/nix-support/setup-hook" <<'EOF'
        export LD="${targetPrefix}ld"
        export AR="${targetPrefix}ar"
        export RANLIB="${targetPrefix}ranlib"
        export NM="${targetPrefix}nm"
        export STRIP="${targetPrefix}strip"
        export OBJDUMP="${targetPrefix}objdump"
        export READELF="${targetPrefix}readelf"
        EOF
      '';

      cc = buildPackages.runCommand "rekernel-wasm64-cc" {
        passthru = {
          inherit bintools targetPrefix;
          version = llvmPkgs.clang-unwrapped.version;
          isClang = true;
          isGNU = false;
          cc = cc;
          lib = cc;
          libc = cc;
          libc_dev = cc;
          libgcc = null;
        };
      } ''
        mkdir -p "$out/bin" "$out/nix-support"
        ${mkShim "cc"}
        ${mkShim "c++"}
        ${mkShim "pkg-config"}
        ln -sf "${targetPrefix}cc" "$out/bin/${targetPrefix}clang"
        ln -sf "${targetPrefix}cc" "$out/bin/${targetPrefix}gcc"
        ln -sf "${targetPrefix}c++" "$out/bin/${targetPrefix}clang++"
        ln -sf "${targetPrefix}c++" "$out/bin/${targetPrefix}g++"
        for t in cc clang gcc c++ clang++ g++ pkg-config; do
          ln -sf "${targetPrefix}$t" "$out/bin/$t"
        done
        for t in ld ar ranlib nm strip objdump readelf; do
          ln -sf "${bintools}/bin/${targetPrefix}$t" "$out/bin/${targetPrefix}$t"
          ln -sf "${bintools}/bin/$t" "$out/bin/$t"
        done
        cat > "$out/nix-support/setup-hook" <<'EOF'
        export CC="${targetPrefix}cc"
        export CXX="${targetPrefix}c++"
        export LD="${targetPrefix}ld"
        export AR="${targetPrefix}ar"
        export RANLIB="${targetPrefix}ranlib"
        export NM="${targetPrefix}nm"
        export STRIP="${targetPrefix}strip"
        export OBJDUMP="${targetPrefix}objdump"
        export READELF="${targetPrefix}readelf"
        export PKG_CONFIG="${targetPrefix}pkg-config"
        export CC_FOR_BUILD="${buildPackages.stdenv.cc}/bin/cc"
        export CXX_FOR_BUILD="${buildPackages.stdenv.cc}/bin/c++"
        export AR_FOR_BUILD="${buildPackages.stdenv.cc.bintools}/bin/ar"
        export LD_FOR_BUILD="${buildPackages.stdenv.cc.bintools}/bin/ld"
        export BUILD_CC="$CC_FOR_BUILD"
        export HOST_CC="$CC_FOR_BUILD"

        _rekernelDepHook() {
          if [ -d "$1/include" ]; then
            export NIX_CFLAGS_COMPILE="''${NIX_CFLAGS_COMPILE:-} -isystem $1/include"
          fi
          if [ -d "$1/lib" ]; then
            export NIX_LDFLAGS="''${NIX_LDFLAGS:-} -L$1/lib"
          fi
          if [ -d "$1/lib/pkgconfig" ]; then
            export PKG_CONFIG_PATH="''${PKG_CONFIG_PATH:+$PKG_CONFIG_PATH:}$1/lib/pkgconfig"
          fi
          if [ -d "$1/share/pkgconfig" ]; then
            export PKG_CONFIG_PATH="''${PKG_CONFIG_PATH:+$PKG_CONFIG_PATH:}$1/share/pkgconfig"
          fi
        }
        addEnvHooks "$targetOffset" _rekernelDepHook
        EOF
      '';
    in
    { inherit cc bintools; };
in
import nixpkgs {
  inherit localSystem;
  crossSystem = {
    config = "wasm64-unknown-linux-musl";
    isStatic = true;
    useLLVM = true;
    linker = "lld";
    libc = "musl";
  };
  config = {
    allowUnsupportedSystem = true;
    replaceCrossStdenv = { buildPackages, baseStdenv }:
      let
        tc = mkToolchain buildPackages;
        cleanStdenv = baseStdenv.override (old: {
          cc = tc.cc;
          hasCC = true;
          extraNativeBuildInputs =
            (buildPackages.lib.filter (p: (p.pname or p.name or "") != "patchelf") (old.extraNativeBuildInputs or [ ]))
            ++ [ buildPackages.pkg-config ];
        });
      in
      buildPackages.stdenvAdapters.addAttrsToDerivation {
        hardeningDisable = [ "all" ];
        dontPatchELF = true;
        dontStrip = true;
      } cleanStdenv;
  };
  crossOverlays = [
    (final: prev: { rekernelLinkMode = linkMode; })
    (import ./overlay.nix)
  ] ++ extraOverlays;
}
