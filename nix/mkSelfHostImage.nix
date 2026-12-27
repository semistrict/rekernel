# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for a native unikernel that builds software for itself: bash, the GNU
# userland, CMake, Ninja, LLVM 22 and rekernel's own toolchain driver in one image, with the sysroot
# and libc++ they compile against. What it builds are relocatable wasm64 objects, for the next image:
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
  # What it builds is compiled with these.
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
  files = import ./programFiles.nix { inherit pkgs; } {
    inherit name;
    programs = programs ++ [ { pkg = guestToolchain; bins = [ "rekernel-toolchain" ]; } ];
    script = ''
      mkdir -p "$out"/usr/{include,lib/clang} "$out${llvmDir}"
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
    '';
  };
  inherit (files) rootfs;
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
    # Its programs run each other.
    mode = "separate";
    apps = files.apps ++ [ { name = "llvm"; guestPath = "${llvmDir}/llvm"; path = "${llvm}/libexec/llvm/llvm"; } ];
    assets = {
      "/bin" = "${rootfs}/bin";
      "/usr" = "${rootfs}/usr";
      "/tmp" = "${rootfs}/tmp";
    } // assets;
  }
)
