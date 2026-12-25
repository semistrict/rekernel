# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Host LLVM 22 `lld` (`wasm-ld`) with unkernel's `kernel/patches/llvm` applied
# (GNU ld-style linker script support for `arch/wasm/kernel/vmlinux.lds`).
{
  pkgs,
  llvmPatches,
}:
let
  lib = pkgs.lib;
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  patchFiles =
    map (name: "${llvmPatches}/${name}")
      (builtins.sort builtins.lessThan
        (lib.filter (lib.hasSuffix ".patch")
          (builtins.attrNames (builtins.readDir llvmPatches))));
in
llvmPkgs.lld.overrideAttrs (old: {
  pname = "rekernel-lld";
  postPatch = (old.postPatch or "") + ''
    pflag="-p1"
    if [ -d wasm ] && [ ! -d lld ]; then
      pflag="-p2"
    fi
    for p in ${lib.escapeShellArgs patchFiles}; do
      echo "rekernel-lld: applying $p ($pflag)"
      patch "$pflag" --force --no-backup-if-mismatch --fuzz=0 -i "$p"
    done
  '';
})
