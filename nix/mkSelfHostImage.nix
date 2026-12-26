# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for a native unikernel that builds software for itself: bash, the GNU
# userland, CMake, Ninja, LLVM 22 and rekernel's own toolchain driver fused into one image, with
# the sysroot and libc++ they compile against. What it builds are relocatable wasm64 objects, to
# fuse into the next image:
#
#   selfHostImage --cpus 32 -- -c 'cmake -S /src -B /tmp/b -G Ninja && ninja -C /tmp/b -j16'
{
  pkgs,
  mkUnikernel,
}:
let
  lib = pkgs.lib;
in
{
  name ? "rekernel-selfhost",
  kitDir,
  # All built to be fused: the sysroot and libc++ without `pic`, the rest with
  # `linkMode = "relocatable"`.
  sysroot,
  libcxx,
  llvm,
  guestToolchain,
  # Programs of a `mkUnikernelPkgs` package set: { pkg, bins }. The other names in the package's
  # `bin/` that link to one of `bins` are links in the image too.
  programs,
  # Files and directories to add, as in `mkUnikernel`: { "/src/wabt" = ...; }
  assets ? { },
  memoryMiB ? 4096,
  # The rest goes to `mkUnikernel` (`lto`, `pgoWorkload`, `opt`, ...).
  ...
}@args:
let
  # LLVM is one program, which the driver looks for in its own directory: `cc` and `ld` in
  # /usr/bin are the driver.
  llvmDir = "/usr/libexec/llvm";
  binPrograms = programs ++ [ { pkg = guestToolchain; bins = [ "rekernel-toolchain" ]; } ];

  rootfs = pkgs.runCommand "${name}-rootfs" { } ''
    mkdir -p "$out"/{bin,tmp,usr/bin,usr/include,usr/lib/clang,usr/share,usr/libexec/llvm}

    for bin in ${lib.concatMapStringsSep " " (p: "${lib.getBin p.pkg}/bin") binPrograms}; do
      for link in "$bin"/*; do
        [ ! -L "$link" ] || ln -sf "$(basename "$(readlink -f "$link")")" "$out/usr/bin/$(basename "$link")"
      done
    done
    ln -s /usr/bin/bash "$out/bin/sh"
    ln -s /usr/bin/bash "$out/bin/bash"
    ln -s /usr/bin/coreutils "$out/bin/env"

    for link in ${llvm}/libexec/llvm/*; do
      [ ! -L "$link" ] || ln -s llvm "$out${llvmDir}/$(basename "$link")"
    done
    for link in ${llvm}/bin/*; do
      ln -sf ../libexec/llvm/llvm "$out/usr/bin/$(basename "$link")"
    done
    cp -r --no-preserve=mode ${llvm}/lib/clang/. "$out/usr/lib/clang/"

    for include in ${sysroot}/uapi-headers/include ${sysroot}/sysroot/include ${libcxx}/include; do
      cp -r --no-preserve=mode "$include/." "$out/usr/include/"
    done
    cp -r --no-preserve=mode ${sysroot}/sysroot/lib/. ${libcxx}/lib/. "$out/usr/lib/"

    for share in ${lib.concatMapStringsSep " " (p: "${lib.getBin p.pkg}/share") programs}; do
      [ ! -d "$share" ] || cp -r --no-preserve=mode "$share/." "$out/usr/share/"
    done
    rm -rf "$out"/usr/share/{doc,info,man,locale,bash-completion,emacs,vim} "$out"/usr/share/cmake-*/Help
  '';
in
{ inherit rootfs; } // mkUnikernel (
  {
    lto = true;
    env = {
      PATH = "/usr/bin:${llvmDir}:/bin";
      HOME = "/tmp";
      TMPDIR = "/tmp";
      CC = "cc";
      CXX = "c++";
      REKERNEL_KIT = "/usr";
      REKERNEL_SYSROOT = "/usr";
      REKERNEL_CXX_SYSROOT = "/usr";
      REKERNEL_WASM_CLANG = "${llvmDir}/clang";
      REKERNEL_WASM_LD = "${llvmDir}/wasm-ld";
      REKERNEL_LLVM_BIN = llvmDir;
      REKERNEL_CLANG_RESOURCE_DIR = "/usr/lib/clang/${lib.versions.major llvm.version}";
      REKERNEL_LINK_MODE = "relocatable";
    } // (args.env or { });
    entrypoint = [ "/usr/bin/bash" ];
  }
  // removeAttrs args [
    "sysroot"
    "libcxx"
    "llvm"
    "guestToolchain"
    "programs"
    "env"
  ]
  // {
    inherit name memoryMiB;
    apps = lib.concatMap
      (p: map (bin: { inherit (p) pkg; name = bin; }) p.bins)
      binPrograms
    ++ [ { name = "llvm"; guestPath = "${llvmDir}/llvm"; path = "${llvm}/libexec/llvm/llvm"; } ];
    assets = {
      "/bin" = "${rootfs}/bin";
      "/usr" = "${rootfs}/usr";
      "/tmp" = "${rootfs}/tmp";
    } // assets;
  }
)
