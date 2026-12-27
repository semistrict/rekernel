# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# What programs of a `mkUnikernelPkgs` package set, [ { pkg, bins } ], are in an image: `apps`, and beside those a root
# directory with the rest of their packages: the other names in `bin/` that link to one of `bins`, `share/` without
# the documentation, and `/bin/sh` and `/bin/env` for scripts. `script` adds to it, in "$out".
{ pkgs }:
{
  name,
  programs,
  script ? "",
}:
let
  inherit (pkgs) lib;
  directories = sub: lib.concatMapStringsSep " " (program: "${lib.getBin program.pkg}/${sub}") programs;
in
{
  apps = lib.concatMap (program: map (bin: { inherit (program) pkg; name = bin; }) program.bins) programs;

  rootfs = pkgs.runCommand "${name}-rootfs" { } ''
    mkdir -p "$out"/{bin,tmp,usr/bin,usr/share}
    for bin in ${directories "bin"}; do
      for link in "$bin"/*; do
        [ ! -L "$link" ] || ln -sf "$(basename "$(readlink -f "$link")")" "$out/usr/bin/$(basename "$link")"
      done
    done
    ln -s /usr/bin/bash "$out/bin/sh"
    ln -s /usr/bin/bash "$out/bin/bash"
    ln -s /usr/bin/coreutils "$out/bin/env"
    for share in ${directories "share"}; do
      [ ! -d "$share" ] || cp -r --no-preserve=mode "$share/." "$out/usr/share/"
    done
    rm -rf "$out"/usr/share/{doc,info,man,locale,bash-completion,emacs,vim} "$out"/usr/share/cmake-*/Help
    ${script}
  '';
}
