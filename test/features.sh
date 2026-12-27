#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# features.sh IMAGES REKERNEL: what a native image can do beside running its programs. IMAGES has images of
# test/fixtures/features, by the names of their programs:
#
#   replay    --deterministic: the same seed gives the same run, to the last bit of its memory
#   node      `rekernel cluster`: the same of machines that are connected
#   picture   --display-headless and --display-screenshot
#   mapped    the same of a program with an address space of its own
#   resumed   sealed with --snapshot and room for a disk, which is on /disk
#   embedded  a program of which a thread traps
#
# and `library`, which is embed.c with that image in it, sealed with --lib.
#
# $LOGS has their output afterwards.
set -uo pipefail
images="$(cd "$1" && pwd)" rekernel="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")" here="$(cd "$(dirname "$0")" && pwd)"
logs="${LOGS:-$(mktemp -d)}"
mkdir -p "$logs"
logs="$(cd "$logs" && pwd)"

fail() { # WHY
	echo "$1" >&2
	return 1
}

# Its output, in which the guest's lines end as a terminal's do.
run() { # LOG COMMAND...
	local log="$logs/$1.log" status=0
	shift
	timeout -s KILL 60 "$@" >"$log.raw" 2>&1 </dev/null || status=$?
	tr -d '\r' <"$log.raw" >"$log"
	rm "$log.raw"
	[ "$status" -eq 0 ] || fail "status $status: $(tail -n 20 "$log")"
}

value() { # LOG NAME
	sed -n "s/^$2[ =]\([^ ]*\).*/\1/p" "$logs/$1.log"
}

test_replay() {
	local cpus
	for cpus in 1 4; do
		run "replay-$cpus" "$images/replay" --cpus "$cpus" --deterministic --seed 42 --epoch 1704067200 --verify-hash &&
			run "replay-$cpus-again" "$images/replay" --cpus "$cpus" --deterministic --seed 42 --epoch 1704067200 --verify-hash &&
			run "replay-$cpus-other" "$images/replay" --cpus "$cpus" --deterministic --seed 43 --epoch 1704067200 --verify-hash || return
		grep -qx PASS "$logs/replay-$cpus.log" || fail "no PASS" || return
		[ -n "$(value "replay-$cpus" REKERNEL_DET_HASH)" ] || fail "no hash" || return
		cmp "$logs/replay-$cpus.log" "$logs/replay-$cpus-again.log" || return
		[ "$(value "replay-$cpus" random)" != "$(value "replay-$cpus-other" random)" ] || fail "random numbers of another seed" || return
		case "$(value "replay-$cpus" date)" in 1704067200.*) ;; *) fail "date $(value "replay-$cpus" date)" || return ;; esac
	done
}

# Threads that would run on in another order.
test_schedule() {
	local schedule
	for schedule in 0 1 2; do
		run "schedule-$schedule" "$images/replay" --cpus 4 --deterministic --schedule "$schedule" --fuel-quantum 10000 --verify-hash &&
			run "schedule-$schedule-again" "$images/replay" --cpus 4 --deterministic --schedule "$schedule" --fuel-quantum 10000 --verify-hash || return
		grep -qx PASS "$logs/schedule-$schedule.log" || fail "no PASS" || return
		cmp "$logs/schedule-$schedule.log" "$logs/schedule-$schedule-again.log" || return
	done
	[ "$(for schedule in 0 1 2; do value "schedule-$schedule" order; done | sort -u | wc -l)" -gt 1 ] || fail "always the same order"
}

test_cluster() {
	local nodes=4 one=(--nodes 4 --seed 42 --epoch 1704067200 --verify-hash)
	run cluster "$rekernel" cluster "${one[@]}" "$images/node" &&
		run cluster-again "$rekernel" cluster "${one[@]}" "$images/node" || return
	[ "$(grep -c 'PASS$' "$logs/cluster.log")" -eq "$nodes" ] || fail "$(cat "$logs/cluster.log")" || return
	[ -n "$(value cluster REKERNEL_CLUSTER_HASH)" ] || fail "no hash" || return
	[ "$(value cluster REKERNEL_CLUSTER_HASH)" = "$(value cluster-again REKERNEL_CLUSTER_HASH)" ] || fail "another hash"
}

test_picture() { # [IMAGE ARGUMENTS...]
	local image="${1:-picture}"
	run "$image" "$images/$image" --display-headless=320x200 --display-screenshot "$logs/$image.png" "${@:2}" || return
	grep -qx "PASS 320x200" "$logs/$image.log" || fail "$(cat "$logs/$image.log")" || return
	node "$here/fixtures/features/picture.mjs" "$logs/$image.png" 320 200
}

test_mapped() {
	test_picture mapped mapped
}

new_disk() { # NAME
	rm -f "$logs/$1.img"
	"$rekernel" mkdisk "$logs/$1.img" --size 512 >"$logs/$1.mkdisk" 2>&1 || fail "$(cat "$logs/$1.mkdisk")"
}

resume() { # LOG DISK CPUS OPTIONS...
	run "$1" "$images/resumed" --dax "$logs/$2.img" --env "WORD=two words" --cpus "$3" "${@:4}" -- "$(date +%s)" "$3"
}

test_resumed() {
	new_disk resumed && resume resumed resumed 1 && resume resumed-again resumed 4 || return
	grep -qx "PASS 1" "$logs/resumed.log" && grep -qx "PASS 2" "$logs/resumed-again.log" ||
		fail "$(cat "$logs/resumed.log" "$logs/resumed-again.log")" || return
	[ "$(value resumed random)" != "$(value resumed-again random)" ] || fail "the same random numbers"
}

# What it says to the image that listens on a port of the host.
ask() { # LOG PORT WORDS
	local tries answer=
	for ((tries = 0; tries < 300; tries++)); do
		! grep -q listening "$logs/$1.log.raw" 2>/dev/null || break
		sleep 0.1
	done
	exec 3<>"/dev/tcp/127.0.0.1/$2" || return
	echo "$3" >&3
	read -r -t 20 answer <&3
	exec 3>&-
	[ "$answer" = "$3" ] || fail "the answer was '$answer'"
}

test_ports() {
	local image asked=0
	new_disk ports || return
	resume ports ports 32 -p 17190:7070 --env PORT=7070 &
	image=$!
	ask ports 17190 "hello there" || asked=$?
	wait "$image" && [ "$asked" -eq 0 ] && grep -qx "PASS 1" "$logs/ports.log"
}

# In the kernel, or in a program that is a part of it. The other CPUs wait for whatever there is to wait for.
test_trap() {
	! run trap "$images/embedded" --cpus 4 -p 17191:7070 -- trap 2>"$logs/trap.status" || fail "nobody noticed the trap" || return
	grep -q '^status 254:' "$logs/trap.status" && traps_once trap || fail "$(cat "$logs/trap.status")"
}

traps_once() { # LOG
	[ "$(grep -c 'wasm trap 5: ' "$logs/$1.log")" -eq 1 ]
}

test_library() {
	run library "$images/library" || return
	grep -qx PASS "$logs/library.log" || fail "no PASS" || return
	# The program that it is in goes on.
	! run library-trap "$images/library" trap 2>/dev/null || fail "nobody noticed the trap" || return
	grep -qx 'boot 1 ended with -2, trap 5' "$logs/library-trap.log" && traps_once library-trap || fail "$(cat "$logs/library-trap.log")"
}

failed=0 tests=(replay schedule cluster picture mapped resumed ports trap library)
for name in "${tests[@]}"; do
	(test_"$name") >"$logs/$name.result" 2>&1 &
	eval "pid_$name=$!"
done
for name in "${tests[@]}"; do
	pid="pid_$name"
	if wait "${!pid}"; then
		echo "ok $name"
	else
		echo "not ok $name"
		cat "$logs/$name.result"
		failed=1
	fi
done
exit "$failed"
