#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Build a CMake project with Ninja in `selfHostImage`, a new boot each round, and compare with
# native toolchains. Rounds take turns, so that all of them see the same load of the host:
#
#   scripts/bench-selfhost.sh IMAGE SOURCE_DIR TARGET [ROUNDS]
#
#   JOBS, CPUS    ninja's jobs (16) and the CPUs of the guest (32)
#   CMAKE_FLAGS   for all builds (-DCMAKE_BUILD_TYPE=Release)
#   NATIVE        native builds to compare with, one a line: NAME CMAKE_FLAG...
#                 The compilers of the same objects as in the image are those of
#                 `mkUnikernelPkgs { cxxSysroot = ...; }` with the libc++ of the image: its
#                 stdenv.cc, with -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SKIP_RPATH=ON.
#
# Prints the milliseconds of cmake and of ninja, and the sum of what they built. Exit status 1:
# a build failed, or the guest's kernel complained.
set -euo pipefail

[ $# -ge 3 ] || { sed -n '5,18s/^# \{0,1\}//p' "$0" >&2; exit 2; }
image="$1" source="$(cd "$2" && pwd)" target="$3" rounds="${4:-10}"
jobs="${JOBS:-16}" cpus="${CPUS:-32}" cmake_flags="${CMAKE_FLAGS:--DCMAKE_BUILD_TYPE=Release}"

tmp="$(mktemp -d "${BENCH_TMPDIR:-/dev/shm}/rekernel-bench.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
tar -C "$source" -cf "$tmp/source.tar" .

# build SOURCE_DIR BUILD_DIR CMAKE_FLAG...: the same on both sides.
build="$(cat <<'EOF'
build() {
  local source="$1" out="$2" start configured built
  shift 2
  start=$(date +%s%N)
  cmake -S "$source" -B "$out" -G Ninja "$@" > "$out.log" 2>&1 || { tail -30 "$out.log"; return 1; }
  configured=$(date +%s%N)
  ninja -C "$out" -j"$jobs" "$target" > "$out.log" 2>&1 || { tail -30 "$out.log"; return 1; }
  built=$(date +%s%N)
  set -- $(cksum < "$(find "$out" -name "$target" -type f)")
  echo "BUILT $(((configured - start) / 1000000)) $(((built - configured) / 1000000)) $1"
}
EOF
)"
guest="jobs=$jobs target=$target
$build
mkdir /tmp/source && cd /tmp/source && cmake -E tar xf /dev/wda && build /tmp/source /tmp/out $cmake_flags"

failed=0
report() { # NAME ROUND LOG STATUS
	local line
	line="$(tr -d '\r' < "$3" | sed -n 's/^BUILT //p')"
	if [ "$4" -ne 0 ] || [ -z "$line" ] || grep -qE 'wasm trap|BUG:|WARNING:|Oops|Kernel panic|no free SMP' "$3"; then
		failed=$((failed + 1))
		echo "$1 round $2 FAILED (exit status $4)"
		tail -30 "$3"
		return
	fi
	set -- "$1" "$2" $line
	echo "$1 round $2 cmake $3 ninja $4 total $(($3 + $4)) cksum $5"
	echo $(($3 + $4)) >> "$tmp/times.$1"
}

eval "$build"
for round in $(seq "$rounds"); do
	while read -r name flags; do
		[ -n "$name" ] || continue
		rm -rf "$tmp/out"
		# shellcheck disable=SC2086 # flags are words
		status=0
		build "$source" "$tmp/out" $cmake_flags $flags > "$tmp/log" 2>&1 < /dev/null || status=$?
		report "$name" "$round" "$tmp/log" "$status"
	done <<< "${NATIVE:-}"
	rm -rf "$tmp/out"
	status=0
	"$image" --cpus "$cpus" --cmdline 'console=hvc0 loglevel=5' --disk "$tmp/source.tar:ro" \
		-- -c "$guest" > "$tmp/log" 2>&1 < /dev/null || status=$?
	report image "$round" "$tmp/log" "$status"
done

echo
for times in "$tmp"/times.*; do
	sort -n "$times" | awk -v name="${times##*/times.}" -v rounds="$rounds" '
		{ t[NR] = $1 }
		END { printf "%s: %d/%d built, median %d ms, fastest %d ms, slowest %d ms\n",
			name, NR, rounds, (t[int((NR + 1) / 2)] + t[int(NR / 2) + 1]) / 2, t[1], t[NR] }'
done
[ "$failed" -eq 0 ]
