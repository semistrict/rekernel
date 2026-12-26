#!/usr/bin/env bash
# The programs of main's `selfHostImage` in the new host: selfhost.sh OUT PROGRAMS ROOTFS, with the variables of build.sh.
#
#   PROGRAMS  a directory with the programs, linked with REKERNEL_LINK_MODE=pic-fork-window
#   ROOTFS    the files of selfHostImage: nix/mkSelfHostImage.nix, `rootfs`
#
# Both come from main at b494c2a with selfhost.patch applied and src/wasm_{pic,fork,window}.zig copied from this branch:
# `nix build` of .#windowPrograms and .#selfHostRootfs. .#selfHostImagePlain there is today's image without LTO and PGO.
#
# boot.py runs it as today's image runs, so that main's scripts/bench-selfhost.sh compares the two.
set -euo pipefail
out="$1" programs="$2" rootfs="$3"
args=("llvm=$programs/llvm@/usr/libexec/llvm/llvm" "toolchain=$programs/rekernel-toolchain@/usr/bin/rekernel-toolchain")
for name in bash coreutils make ninja cmake sed grep gawk find xargs diff cmp; do
	args+=("$name=$programs/$name@/usr/bin/$name")
done
# The flags of today's images, without LTO and PGO.
export GUEST_MEM="${GUEST_MEM:-4096}" SEGUE="${SEGUE-1}" OPT="${OPT:--O3}" ASSETS="$rootfs/bin:/bin $rootfs/usr:/usr"
exec "$(dirname "$0")/build.sh" "$out" "${args[@]}"
