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
#   REKERNEL_PROGRAM_KIT  sysroot of programs (default: nix build .#sysroot)
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$repo/unkernel/vendor/build/programs.wasm}"
[ $# -eq 0 ] || shift
kit="${REKERNEL_KIT:-$HOME/.rekernel/kits/unikernel-smp}"
program_kit="${REKERNEL_PROGRAM_KIT:-$(nix build --no-link --print-out-paths "$repo#sysroot")}"
rekernel="$repo/zig-out/bin/rekernel"
[ -x "$rekernel" ] || (cd "$repo" && zig build)

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$(dirname "$out")"

program_cc() {
	REKERNEL_LINK_MODE=program REKERNEL_KIT="$program_kit" "$rekernel" _toolchain cc -O2 "$@"
}
assets=()
for program in prog forks mmu interrupts; do
	program_cc -c "$repo/unkernel/test/programs/$program.c" -o "$tmp/$program.o"
	# From a library: the linker has to find main() there.
	"$rekernel" _toolchain ar rcs "$tmp/lib$program.a" "$tmp/$program.o"
	program_cc "$tmp/lib$program.a" -o "$tmp/$program"
	assets+=(--asset "$tmp/$program:/bin/$program")
done
"$rekernel" seal --target web --mode separate --kit "$kit" \
	--init "$repo/unkernel/test/programs/init.c" \
	"${assets[@]}" --mem 256 "$@" -o "$out"
