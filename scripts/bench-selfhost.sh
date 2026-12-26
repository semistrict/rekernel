#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Build a CMake project with Ninja in self-hosting images (`selfHostImage`), a new boot each
# round, and compare them with each other and with native toolchains. They take turns, so that all
# of them see the same load of the host, and every other round goes the other way around:
#
#   scripts/bench-selfhost.sh SOURCE_DIR TARGET [NAME=]IMAGE...
#
#   ROUNDS        how often each builds it (10)
#   JOBS, CPUS    ninja's jobs (16) and the CPUs of the guests (32)
#   CMAKE_FLAGS   for all builds (-DCMAKE_BUILD_TYPE=Release)
#   NATIVE        native builds to compare with, one a line: NAME CMAKE_FLAG...
#                 The compilers of the same objects as in the image are those of
#                 `mkUnikernelPkgs { cxxSysroot = ...; }` with the libc++ of the image: its
#                 stdenv.cc, with -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SKIP_RPATH=ON.
#   LOGS          where the whole logs of failed builds stay (./bench-selfhost-logs)
#
# Prints the milliseconds of cmake and of ninja, and the checksum of what they built. Exit status 1:
# a build failed, or the guest's kernel complained.
set -euo pipefail

[ $# -ge 3 ] || { sed -n '5,22s/^# \{0,1\}//p' "$0" >&2; exit 2; }
source="$(cd "$1" && pwd)" target="$2"
shift 2
rounds="${ROUNDS:-10}" jobs="${JOBS:-16}" cpus="${CPUS:-32}"
cmake_flags="${CMAKE_FLAGS:--DCMAKE_BUILD_TYPE=Release}" logs="${LOGS:-bench-selfhost-logs}"

tmp="$(mktemp -d "${BENCH_TMPDIR:-/dev/shm}/rekernel-bench.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
tar -C "$source" -cf "$tmp/source.tar" .

# build SOURCE_DIR BUILD_DIR CMAKE_FLAG...: the same on both sides.
build="$(cat <<'EOF'
build() {
  local source="$1" out="$2" start configured built
  shift 2
  start=$(date +%s%N)
  cmake -S "$source" -B "$out" -G Ninja "$@" > "$out.log" 2>&1 || { cat "$out.log"; return 1; }
  configured=$(date +%s%N)
  ninja -C "$out" -j"$jobs" "$target" > "$out.log" 2>&1 || { cat "$out.log"; return 1; }
  built=$(date +%s%N)
  set -- $(cksum < "$(find "$out" -name "$target" -type f)")
  echo "BUILT $(((configured - start) / 1000000)) $(((built - configured) / 1000000)) $1"
}
EOF
)"
guest="jobs=$jobs target=$target
$build
mkdir /tmp/source && cd /tmp/source && cmake -E tar xf /dev/wda && build /tmp/source /tmp/out $cmake_flags"

eval "$build"
native() { # CMAKE_FLAG...
	# shellcheck disable=SC2086 # flags are words
	build "$source" "$tmp/out" $cmake_flags "$@"
}
image() { # IMAGE
	"$1" --cpus "$cpus" --cmdline 'console=hvc0 loglevel=5' --disk "$tmp/source.tar:ro" -- -c "$guest"
}

failed=0
measure() { # NAME COMMAND...
	local name="$1" status=0 line
	shift
	"$@" > "$tmp/log" 2>&1 < /dev/null || status=$?
	rm -rf "$tmp/out"
	line="$(tr -d '\r' < "$tmp/log" | sed -n 's/^BUILT //p')"
	if [ "$status" -ne 0 ] || [ -z "$line" ] || grep -qE 'wasm trap|BUG:|WARNING:|Oops|Kernel panic|no free SMP' "$tmp/log"; then
		failed=$((failed + 1))
		mkdir -p "$logs"
		cp "$tmp/log" "$logs/$name-$round.log"
		echo "$name round $round FAILED (exit status $status), the end of $logs/$name-$round.log:"
		tail -30 "$tmp/log"
		return
	fi
	# shellcheck disable=SC2086 # words
	set -- $line
	echo "$name round $round cmake $1 ninja $2 total $(($1 + $2)) cksum $3"
	echo $(($1 + $2)) >> "$tmp/times.$name"
}

builds=()
while read -r name flags; do
	[ -z "$name" ] || builds+=("$name native $flags")
done <<< "${NATIVE:-}"
for image in "$@"; do
	path="${image#*=}" name="${image%%=*}"
	builds+=("$(basename "$name") image $path")
done

for round in $(seq "$rounds"); do
	for i in $(seq 0 $((${#builds[@]} - 1))); do
		[ $((round % 2)) -eq 1 ] || i=$((${#builds[@]} - 1 - i))
		# shellcheck disable=SC2086 # words
		measure ${builds[i]}
	done
done

echo
for times in "$tmp"/times.*; do
	[ -e "$times" ] || continue
	sort -n "$times" | awk -v name="${times##*/times.}" -v rounds="$rounds" '
		{ t[NR] = $1 }
		END { printf "%s: %d/%d built, median %d ms, fastest %d ms, slowest %d ms\n",
			name, NR, rounds, (t[int((NR + 1) / 2)] + t[int(NR / 2) + 1]) / 2, t[1], t[NR] }'
done
[ "$failed" -eq 0 ]
