#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Build the kernel of unkernel/test/programs.test.ts, which tests native wasm64
# programs run from files: its init is linked in, the programs are in its initramfs.
#
#   scripts/build-program-test.sh [OUT.wasm] [seal options, e.g. -O1]
#   cd unkernel && UNKERNEL_TEST_PROGRAMS_KERNEL=OUT.wasm pnpm test:programs
#
#   REKERNEL_KIT          kernel kit (default: ~/.rekernel/kits/unikernel-smp)
#   REKERNEL_PROGRAM_KIT  sysroot of programs (default: nix build .#picSysroot)
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$repo/unkernel/vendor/build/programs.wasm}"
[ $# -eq 0 ] || shift
kit="${REKERNEL_KIT:-$HOME/.rekernel/kits/unikernel-smp}"
program_kit="${REKERNEL_PROGRAM_KIT:-$(nix build --no-link --print-out-paths "$repo#picSysroot")}"
rekernel="$repo/zig-out/bin/rekernel"
[ -x "$rekernel" ] || (cd "$repo" && zig build)

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$(dirname "$out")"

program_cc() { # LINK_MODE ARGUMENT...
	REKERNEL_LINK_MODE="$1" REKERNEL_KIT="$program_kit" "$rekernel" _toolchain cc -O2 "${@:2}"
}
# From a library: the linker has to find main() there.
program_cc pic -c "$repo/unkernel/test/programs/prog.c" -o "$tmp/prog.o"
"$rekernel" _toolchain ar rcs "$tmp/libprog.a" "$tmp/prog.o"
program_cc pic "$tmp/libprog.a" -o "$tmp/prog"
program_cc pic-fork "$repo/unkernel/test/programs/forks.c" -o "$tmp/forks"
for program in mmu interrupts; do
	program_cc pic-fork-mmu "$repo/unkernel/test/programs/$program.c" -o "$tmp/$program"
done
# The same tests of fork(), where a process has an address space.
program_cc pic-fork-mmu -DOWN_ADDRESSES "$repo/unkernel/test/programs/forks.c" -o "$tmp/mmu-forks"
"$rekernel" seal --target web --fuse always --kit "$kit" \
	--app "init=$repo/unkernel/test/programs/init.c" --cmd init \
	--asset "$tmp/prog:/bin/prog" --asset "$tmp/forks:/bin/forks" --asset "$tmp/mmu:/bin/mmu" \
	--asset "$tmp/mmu-forks:/bin/mmu-forks" --asset "$tmp/interrupts:/bin/interrupts" --mem 256 "$@" -o "$out"
