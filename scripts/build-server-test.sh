#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Build the --target web kernel and ext4 tools disk for test/pic-mmu-servers.test.ts:
#   scripts/build-server-test.sh [OUT_DIR]
#   REKERNEL_SERVER_TEST_KERNEL=OUT_DIR/server-test.wasm \
#   REKERNEL_SERVER_TEST_DISK=OUT_DIR/server-test-tools.img \
#   node --test test/pic-mmu-servers.test.ts
#
#   REKERNEL_KIT  kernel kit (default: ~/.rekernel/kits/unikernel-smp)
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
out_dir="${1:-$repo/build}"
kit="${REKERNEL_KIT:-$HOME/.rekernel/kits/unikernel-smp}"
rekernel="$repo/zig-out/bin/rekernel"
[ -x "$rekernel" ] || (cd "$repo" && zig build -Doptimize=ReleaseSafe)

mkdir -p "$out_dir"

# 1. Seal the --target web kernel with test/pic-mmu-servers/init.c as PID 1.
"$rekernel" seal --target web --fuse always --kit "$kit" \
	--app "init=$repo/test/pic-mmu-servers/init.c" --cmd init \
	--mem 512 -o "$out_dir/server-test.wasm"

# 2. Build a minimal ext4 tools disk containing pic-mmu PostgreSQL 17, Redis 8,
#    git, GNU make, and core GNU shell utilities plus the test scripts.
tmp_nix="$(mktemp "${TMPDIR:-/tmp}/rekernel-server-test-disk.XXXXXX.nix")"
trap 'rm -f "$tmp_nix"' EXIT
flake_ref="path:$repo"
if [ -e "$repo/.git" ]; then
	flake_ref="git+file://$repo"
fi

cat > "$tmp_nix" <<EOF
let
  f = builtins.getFlake "$flake_ref";
  system = builtins.currentSystem;
  d = f.lib.\${system}.mkDistroPkgs { };
in
f.lib.\${system}.mkBrowserToolsDisk {
  name = "rekernel-server-test-tools";
  sizeMiB = 384;
  wasm64Packages = [
    d.gnuBash
    d.coreutils
    d.gnugrep
    d.gnused
    d.procps
    d.git
    d.gnumake
    d.postgresql_17
    d.redis
  ];
  extraFiles = {
    "/share/server-tests/test-postgres.sh" = $repo/test/pic-mmu-servers/test-postgres.sh;
    "/share/server-tests/test-redis.sh" = $repo/test/pic-mmu-servers/test-redis.sh;
    "/share/server-tests/test-git-make.sh" = $repo/test/pic-mmu-servers/test-git-make.sh;
  };
  extraCommands = ''
    chmod 0755 "\$STAGE/share/server-tests/"*.sh
  '';
}
EOF

disk_out="$(nix build --impure --no-link --print-out-paths -f "$tmp_nix")"
cp -f "$disk_out/tools.img" "$out_dir/server-test-tools.img"
chmod 0644 "$out_dir/server-test-tools.img"
echo "Built $out_dir/server-test.wasm and $out_dir/server-test-tools.img"
