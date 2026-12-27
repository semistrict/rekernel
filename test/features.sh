#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# features.sh IMAGES REKERNEL: what a native image can do beside running its programs. IMAGES has images of
# test/fixtures/features, by the names of their programs and their modes:
#
#   replay-MODE     --deterministic: the same seed gives the same run, to the last bit of its memory
#   node-MODE       `rekernel cluster`: the same of machines that are connected
#   picture-MODE    --display-headless and --display-screenshot
#   resumed-MODE    sealed with --snapshot and room for a disk, which is on /disk
#   embedded-fused  a program of which a thread traps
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

# Whether what the program says only with children is there, for its mode.
has_children() { # LOG MODE LINE
	local want=0 found
	[ "$2" = fused ] || want=1
	grep -q "$3" "$logs/$1.log" && found=1 || found=0
	[ "$found" -eq "$want" ] || fail "'$3' of mode $2: $found"
}

replay() { # LOG MODE CPUS OPTIONS...
	run "$1" "$images/replay-$2" --cpus "$3" --deterministic "${@:4}" --verify-hash || return
	grep -qx PASS "$logs/$1.log" || fail "no PASS" || return
	[ -n "$(value "$1" REKERNEL_DET_HASH)" ] || fail "no hash" || return
	has_children "$1" "$2" "^children "
}

test_replay() { # MODE
	local cpus log
	for cpus in 1 4; do
		log="replay-$1-$cpus"
		replay "$log" "$1" "$cpus" --seed 42 --epoch 1704067200 &&
			replay "$log-again" "$1" "$cpus" --seed 42 --epoch 1704067200 &&
			replay "$log-other" "$1" "$cpus" --seed 43 --epoch 1704067200 || return
		cmp "$logs/$log.log" "$logs/$log-again.log" || return
		[ "$(value "$log" random)" != "$(value "$log-other" random)" ] || fail "random numbers of another seed" || return
		case "$(value "$log" date)" in 1704067200.*) ;; *) fail "date $(value "$log" date)" || return ;; esac
	done
}

# Threads and children that would run on in another order.
test_schedule() { # MODE
	local schedule log="schedule-$1" players
	for schedule in 0 1 2; do
		replay "$log-$schedule" "$1" 4 --schedule "$schedule" --fuel-quantum 10000 &&
			replay "$log-$schedule-again" "$1" 4 --schedule "$schedule" --fuel-quantum 10000 || return
		cmp "$logs/$log-$schedule.log" "$logs/$log-$schedule-again.log" || return
	done
	for players in order children; do
		[ "$players $1" != "children fused" ] || continue
		[ "$(for schedule in 0 1 2; do value "$log-$schedule" "$players"; done | sort -u | wc -l)" -gt 1 ] ||
			fail "$players: always the same" || return
	done
}

test_cluster() { # MODE
	local nodes=4 log="cluster-$1" one=(--nodes 4 --seed 42 --epoch 1704067200 --verify-hash)
	run "$log" "$rekernel" cluster "${one[@]}" "$images/node-$1" &&
		run "$log-again" "$rekernel" cluster "${one[@]}" "$images/node-$1" || return
	[ "$(grep -c 'PASS$' "$logs/$log.log")" -eq "$nodes" ] || fail "$(cat "$logs/$log.log")" || return
	has_children "$log" "$1" 'in a child$' || return
	[ -n "$(value "$log" REKERNEL_CLUSTER_HASH)" ] || fail "no hash" || return
	[ "$(value "$log" REKERNEL_CLUSTER_HASH)" = "$(value "$log-again" REKERNEL_CLUSTER_HASH)" ] || fail "another hash"
}

# Only what has an address space of its own can have the screen in it.
test_picture() { # MODE
	local image="picture-$1" arguments=()
	[ "$1" = fused ] || arguments=(mapped)
	run "$image" "$images/$image" --display-headless=320x200 --display-screenshot "$logs/$image.png" ${arguments[@]+"${arguments[@]}"} || return
	grep -qx "PASS 320x200" "$logs/$image.log" || fail "$(cat "$logs/$image.log")" || return
	node "$here/fixtures/features/picture.mjs" "$logs/$image.png" 320 200
}

new_disk() { # NAME
	rm -f "$logs/$1.img"
	"$rekernel" mkdisk "$logs/$1.img" --size 512 >"$logs/$1.mkdisk" 2>&1 || fail "$(cat "$logs/$1.mkdisk")"
}

resume() { # LOG MODE DISK CPUS RUN OPTIONS...
	run "$1" "$images/resumed-$2" --dax "$logs/$3.img" --env "WORD=two words" --cpus "$4" "${@:6}" -- "$(date +%s)" "$4" || return
	grep -qx PASS "$logs/$1.log" && grep -qx "run $5" "$logs/$1.log" || fail "$(cat "$logs/$1.log")" || return
	has_children "$1" "$2" "^in a child"
}

test_resumed() { # MODE
	local log="resumed-$1"
	new_disk "$log" && resume "$log" "$1" "$log" 1 1 && resume "$log-again" "$1" "$log" 4 2 || return
	[ "$(value "$log" random)" != "$(value "$log-again" random)" ] || fail "the same random numbers"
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

test_ports() { # MODE
	local image asked=0 log="ports-$1" port=17190
	[ "$1" = fused ] || port=17192
	new_disk "$log" || return
	resume "$log" "$1" "$log" 32 1 -p "$port:7070" --env PORT=7070 &
	image=$!
	ask "$log" "$port" "hello there" || asked=$?
	wait "$image" && [ "$asked" -eq 0 ]
}

# In the kernel, or in a program that is a part of it. The other CPUs wait for whatever there is to wait for.
test_trap() {
	! run trap "$images/embedded-fused" --cpus 4 -p 17191:7070 -- trap 2>"$logs/trap.status" || fail "nobody noticed the trap" || return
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

# Those of images of both modes, and those that are only for `fused`.
tests=(trap library)
for name in replay schedule cluster picture resumed ports; do tests+=("$name fused" "$name separate"); done
pids=() failed=0
for test in "${tests[@]}"; do
	read -r name mode <<<"$test"
	("test_$name" $mode) >"$logs/${test/ /-}.result" 2>&1 &
	pids+=($!)
done
for i in "${!tests[@]}"; do
	if wait "${pids[i]}"; then
		echo "ok ${tests[i]}"
	else
		echo "not ok ${tests[i]}"
		cat "$logs/${tests[i]/ /-}.result"
		failed=1
	fi
done
exit "$failed"
