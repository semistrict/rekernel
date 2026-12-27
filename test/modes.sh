#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# fuse.sh IMAGES [UNKERNEL_JS]: whether `rekernel seal` made each program a part of the kernel or gave it an address
# space of its own, and whether it works as that. IMAGES has images of test/fixtures/fuse, called NAME-fused or
# NAME-separate for what they have to be, and NAME-fused.wasm or NAME-separate.wasm for a browser, which Node.js boots
# by UNKERNEL_JS (unkernel/js). $LOGS has the output of each afterwards.
#
# With one CPU a browser's kernel is another. A native fused program can only fork() with a CPU for each process.
set -uo pipefail
images="$1" js="${2:-}" here="$(cd "$(dirname "$0")" && pwd)"
logs="${LOGS:-$(mktemp -d)}"
mkdir -p "$logs"

check() { # IMAGE CPUS
	local name kind log status=0
	name="$(basename "$1")"
	kind="${name%.wasm}" kind="${kind##*-}" log="$logs/$name-$2.log"
	case "$name" in
	*.wasm) timeout -s KILL 60 node "$here/browser-boot.mjs" "$js" "$1" "$2" ;;
	*) timeout -s KILL 60 "$1" --cpus "$2" ;;
	esac >"$log" 2>&1 </dev/null || status=$?
	if [ "$status" -eq 0 ] && tr -d '\r' <"$log" | grep -qx "PASS $kind"; then
		echo "ok $name, $2 CPUs"
	else
		echo "not ok $name, $2 CPUs (status $status)"
		tail -n 20 "$log"
		return 1
	fi
}

boots=()
for image in "$images"/*-fused "$images"/*-separate ${js:+"$images"/*.wasm}; do
	case "$image" in *.wasm) few=1 ;; *) few=2 ;; esac
	for cpus in "$few" 4; do
		check "$image" "$cpus" &
		boots+=($!)
	done
done
failed=0
for boot in "${boots[@]}"; do wait "$boot" || failed=1; done
exit "$failed"
