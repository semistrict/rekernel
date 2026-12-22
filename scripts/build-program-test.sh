#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Build the kernel of unkernel/test/programs.test.ts, which tests native wasm64
# programs run from files: its init is linked in, the program is in its initramfs.
#
#   scripts/build-program-test.sh [OUT.wasm] [seal options, e.g. -O1]
#   cd unkernel && UNKERNEL_TEST_PROGRAMS_KERNEL=OUT.wasm pnpm test:programs
#
#   REKERNEL_KIT          kernel kit (default: ~/.rekernel/kits/unikernel-smp)
#   REKERNEL_PROGRAM_KIT  sysroot of programs (default: nix build .#programSysroot)
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$repo/unkernel/vendor/build/programs.wasm}"
[ $# -eq 0 ] || shift
kit="${REKERNEL_KIT:-$HOME/.rekernel/kits/unikernel-smp}"
program_kit="${REKERNEL_PROGRAM_KIT:-$(nix build --no-link --print-out-paths "$repo#programSysroot")}"
rekernel="$repo/zig-out/bin/rekernel"
[ -x "$rekernel" ] || (cd "$repo" && zig build)

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$(dirname "$out")"

# From a library: the linker has to find main() there.
export REKERNEL_LINK_MODE=pic
REKERNEL_KIT="$program_kit" "$rekernel" _toolchain cc -O2 -c "$repo/unkernel/test/programs/prog.c" -o "$tmp/prog.o"
"$rekernel" _toolchain ar rcs "$tmp/libprog.a" "$tmp/prog.o"
REKERNEL_KIT="$program_kit" "$rekernel" _toolchain cc "$tmp/libprog.a" -o "$tmp/prog"
unset REKERNEL_LINK_MODE
"$rekernel" seal --target web --kit "$kit" \
	--app "init=$repo/unkernel/test/programs/init.c" --cmd init \
	--asset "$tmp/prog:/bin/prog" --mem 256 "$@" -o "$out"
