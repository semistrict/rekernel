#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Build the --target web kernel and ext4 self-hosting disk for test/pic-mmu-selfhost.test.ts:
#   scripts/build-selfhost-test.sh [OUT_DIR]
#   REKERNEL_SELFHOST_TEST_KERNEL=OUT_DIR/selfhost-test.wasm \
#   REKERNEL_SELFHOST_TEST_DISK=OUT_DIR/selfhost-test-tools.img \
#   node --test test/pic-mmu-selfhost.test.ts
#
#   REKERNEL_KIT  kernel kit (default: ~/.rekernel/kits/unikernel-smp)
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
out_dir="${1:-$repo/build}"
kit="${REKERNEL_KIT:-$HOME/.rekernel/kits/unikernel-smp}"
rekernel="$repo/zig-out/bin/rekernel"
[ -x "$rekernel" ] || (cd "$repo" && zig build -Doptimize=ReleaseSafe)

mkdir -p "$out_dir"

# 1. Seal the --target web kernel with test/pic-mmu-servers/init.c as PID 1 and
#    embed test/pic-mmu-selfhost/test-selfhost.sh in the initramfs at /test-selfhost.sh.
"$rekernel" seal --target web --fuse always --kit "$kit" \
	--app "init=$repo/test/pic-mmu-servers/init.c" \
	--asset "$repo/test/pic-mmu-selfhost/test-selfhost.sh:/test-selfhost.sh" \
	--cmd init \
	--mem 2000 -o "$out_dir/selfhost-test.wasm"

# 2. Build the declarative selfHostDisk from the flake.
flake_ref="path:$repo"
if [ -e "$repo/.git" ]; then
	flake_ref="git+file://$repo"
fi

disk_out="$(nix build --no-link --print-out-paths "${flake_ref}#selfHostDisk")"
cp -f "$disk_out/tools.img" "$out_dir/selfhost-test-tools.img"
chmod 0644 "$out_dir/selfhost-test-tools.img"
echo "Built $out_dir/selfhost-test.wasm and $out_dir/selfhost-test-tools.img"
