#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# The life of containers (`rekernel run`, `exec`, `stop`, `start`, `ps` and `rm`), with a native image that has the
# program test/fixtures/contained.c as `contained`.
#
#   test/containers.sh REKERNEL IMAGE [FUSED]
#
# FUSED is an image without programs of their own, whose command is that program. A line for each test says how it
# went, and the status whether all did well. $ONLY names tests to run. $LOGS (a new directory) keeps what they
# printed, and is where the containers are. The ports here are those from $PORT (17900) on.
set -uo pipefail
[ $# -ge 2 ] || { sed -n '5,14s/^# \{0,1\}//p' "$0" >&2; exit 2; }
rekernel="$1" image="$2" fused="${3:-}"
logs="${LOGS:-$(mktemp -d)}" port="${PORT:-17900}"
export REKERNEL_HOME="$logs/home"
mkdir -p "$REKERNEL_HOME"
limit() { timeout -s KILL "${LIMIT:-60}" "$@"; } # what waits for ever fails
rk() { limit "$rekernel" "$@"; }

# Everything below is for a subshell with `set -e` whose output goes to the test's log.
is() { [ "$1" = "$2" ] || { echo "line ${BASH_LINENO[*]}: got '$1', not '$2'"; exit 1; }; }
fails() { # STATUS MESSAGE COMMAND...
	local status=0 said
	said=$(trap - ERR; "${@:3}" 2>&1) || status=$?
	is "$status" "$1"
	case "$said" in *"$2"*) ;; *) echo "line ${BASH_LINENO[*]}: said '$said', not '$2'"; exit 1 ;; esac
}
status_of() { rk ps | sed -n "s/^$1  *\([^/]*[^ /]\)  .*/\1/p"; }
until_true() { # COMMAND...
	local end=$((SECONDS + ${LIMIT:-60}))
	until (trap - ERR; "$@") 2>/dev/null; do
		[ "$SECONDS" -lt "$end" ] || { echo "line ${BASH_LINENO[*]}: never: $*"; exit 1; }
		sleep 0.05
	done
}
until_log() { # CONTAINER TEXT
	until_true grep -q "$2" "$REKERNEL_HOME/containers/$1/console.log"
}

test_exec() {
	rk run -d --name exec "$image" contained until-signal /ended 0
	fails 3 out rk exec exec contained say out err 3
	is "$(rk exec exec contained say out err 0 2>/dev/null)" out
	is "$(rk exec exec contained say out err 0 2>&1 >/dev/null)" err
	is "$(rk exec -e A=b=c -w /dev exec contained where A)" '/dev b=c'
	is "$(rk exec exec -- contained where A)" '/ (null)'
	fails 137 '' rk exec exec contained die
	fails 127 'No such file or directory' rk exec exec nothing
	fails 127 'No such file or directory' rk exec -w /nowhere exec contained copy
	fails 126 'Permission denied' rk exec exec /etc
	fails 2 'is not KEY=VALUE' rk exec -e A exec contained copy
	fails 255 'there is no container none' rk exec none contained copy
	# Without -i there is no input, not even one that does not end.
	mkfifo "$logs/no-input" && exec 4<>"$logs/no-input"
	is "$(rk exec exec contained copy <&4)" ''
	is "$(echo text | rk exec -i exec contained copy)" text
	rk rm -f exec
}

# More than all buffers on the way hold, in and out at once, for several programs.
test_streams() {
	rk run -d --name streams "$image" contained until-signal /ended 0
	head -c 20000000 /dev/urandom >"$logs/random"
	local i pids=()
	for i in 1 2 3 4; do
		(rk exec -i streams contained copy <"$logs/random" | cmp - "$logs/random") & pids+=($!)
	done
	for i in "${pids[@]}"; do wait "$i"; done
	# Nobody reads on, or waits for the program: it ends.
	fails 0 '' bash -c 'set +o pipefail; "$1" exec -i streams contained copy <"$2" | head -c 10000 | wc -c' - "$rekernel" "$logs/random"
	"$rekernel" exec streams contained until-signal /left 0 >"$logs/left" & i=$!
	until_true grep -q waiting "$logs/left"
	kill -KILL "$i"
	until_true rk exec streams contained get /left
	is "$(rk exec streams contained get /left)" Hangup
	rk rm -f streams
}

# What a container writes stays, and the image stays as it is. The command ends in good order.
stays() { # NAME OPTION...
	rk run -d --name "$1" "${@:2}" "$image" contained until-signal /ended 5
	until_log "$1" waiting
	is "$(status_of "$1")" running
	rk exec "$1" contained put /kept text
	rk exec "$1" contained put /usr/bin/kept text
	rk exec "$1" contained remove /usr/bin/other
	fails 1 'is running' rk start "$1"
	fails 1 'is running' rk rm "$1"
	fails 1 'already' rk run --name "$1" "$image"
	rk stop "$1"
	rk stop "$1"
	is "$(status_of "$1")" 'exited (5)'
	fails 255 'is not running' rk exec "$1" contained copy
	rk start "$1"
	is "$(rk exec "$1" contained get /ended)" Terminated
	is "$(rk exec "$1" contained get /kept)" text
	is "$(rk exec "$1" contained get /usr/bin/kept)" text
	fails 127 'No such file' rk exec "$1" other say
	rk rm -f "$1"
	is "$(status_of "$1")" ''
	fails 1 'there is no container' rk rm "$1"
	rk run -d --name "$1" "${@:2}" "$image" contained until-signal /ended 5
	fails 1 'No such file' rk exec "$1" contained get /kept
	rk exec "$1" other say a b 0
	rk rm -f "$1"
}
test_stays() { stays stays; }
test_stays_blk() { stays stays-blk --root-mode blk --root-size 64; }

test_foreground() {
	fails 3 out rk run --name foreground "$image" contained say out err 3
	is "$(status_of foreground)" 'exited (3)'
	rk rm foreground
	# What is no program is an argument of the image's own command.
	fails 2 'what is nothing?' rk run --name foreground "$image" nothing
	rk rm foreground
	"$rekernel" run --name foreground "$image" contained until-signal /ended 4 >"$logs/output" & local pid=$! status=0
	until_true grep -q waiting "$logs/output"
	is "$(rk exec foreground contained say out err 0 2>/dev/null)" out
	kill "$pid"
	wait "$pid" || status=$?
	is "$status" 4
	rk rm foreground
}

# The command reads what `run` has for standard input, up to its end. In the background there is no input, and no end.
reads() { # TEXT CONTAINER IMAGE COMMAND...
	fails 0 "$1" rk run --name "${@:2}"
	rk rm "$2"
}
test_input() {
	reads 'read: text' input "$image" contained line <<<text
	reads 'read 7 bytes, then 0' input "$image" contained count < <(printf 'one\ntwo')
	reads 'read 108894 bytes, then 0' input "$image" contained count < <(seq 1 20000)
	reads 'read 0 bytes, then 0' input "$image" contained count </dev/null
	rk run -d --name input "$image" contained count
	sleep 0.5
	is "$(status_of input)" running
	rk rm -f input
}

# There is no container after a `run` that failed.
test_failures() {
	fails 1 'cannot be a name' rk run --name ../x "$image"
	fails 1 'cannot be a name' rk rm -f ..
	fails 1 'no such image' rk run --name failures "$logs/nothing"
	fails 1 'not one that this rekernel has sealed' rk run --name failures /bin/ls
	fails 1 'has to be 64' rk run --name failures --root-size 10 "$image"
	fails 1 'disk.img: No such file' rk run -d --name failures --dax "$logs/no-disk.img" "$image"
	is "$(status_of failures)" ''
	# Such a command has done what it was to do.
	rk run -d --name failures "$image" contained say out err 0
	rk rm -f failures
}

test_never_ends() {
	rk run -d --name never "$image" contained never
	rk stop never
	is "$(status_of never)" 'exited (137)'
	rk rm never
}

# A supervisor that is killed takes the container along, whose disk stays usable.
test_killed() {
	rk run -d --name killed "$image" contained until-signal /ended 0
	until_log killed waiting
	rk exec killed contained put /kept text
	pkill -KILL -f '_supervise killed '
	until_log killed Terminated
	until_true rk start killed
	is "$(rk exec killed contained get /kept)" text
	is "$(rk exec killed contained get /ended)" Terminated
	rk rm -f killed
}

# The options are those of every start. Beside its disk for the root a container has others, which are for one at a
# time.
test_options() {
	local address=10.0.2.2
	"$rekernel" mkdisk "$logs/data.img" --size 64
	rk run -d --name options --no-net --cpus 2 -e A=b --dax "$logs/data.img" -e REKERNEL_DAX_MOUNT=/data \
		"$image" contained until-signal /ended 0
	fails 1 'unreachable' rk exec options contained connect $address "$port"
	is "$(rk exec options contained where A)" '/ b'
	rk exec options contained put /data/file text
	rk stop options && rk start options
	fails 1 'unreachable' rk exec options contained connect $address "$port"
	is "$(rk exec options contained where A)" '/ b'
	is "$(rk exec options contained get /data/file)" text
	fails 1 'another machine uses the disk' rk run -d --name options-2 --dax "$logs/data.img" "$image"
	rk rm -f options
}

hears() { # PORT TEXT
	local got
	exec 3<>"/dev/tcp/127.0.0.1/$1" && read -r -t 10 got <&3 && [ "$got" = "$2" ]
}
test_ports() {
	rk run -d --name ports -p "$port:7000" "$image" contained until-signal /ended 0
	rk exec ports contained listen 7000 & local pid=$!
	until_true hears "$port" hello
	wait "$pid"
	rk rm -f ports
}

# Connections come though the CPU always has something to run. (Threads stay on theirs in a fused image, and with more
# CPUs one could have none.)
hears_busy() { # NAME PORT IMAGE COMMAND...
	rk run -d --name "$1" --cpus 1 -p "$2:7000" "${@:3}" listen-busy 7000
	until_log "$1" listening
	local i
	for i in 1 2 3 4 5; do hears "$2" hello; done
	rk rm -f "$1"
}
test_busy() { hears_busy busy $((port + 1)) "$image" contained; }
test_busy_fused() {
	[ "$fused" ] || return 0
	hears_busy busy-fused $((port + 2)) "$fused"
}

# What is stopped while it starts ends in good order too, with or without its command, which may not have its handler
# yet.
stops_early() { # NAME IMAGE COMMAND...
	local i status
	for i in 1 2 3 4 5; do
		rk run -d --name "$1" "${@:2}" until-signal /ended 5
		rk stop "$1"
		status=$(status_of "$1")
		[ "$status" = 'exited (143)' ] || is "$status" 'exited (5)'
		rk rm "$1"
	done
}
test_stops_early() { stops_early early "$image" contained; }
test_stops_early_fused() {
	[ "$fused" ] || return 0
	stops_early early-fused "$fused"
}

# Without programs of their own there is the command alone.
test_fused() {
	[ "$fused" ] || return 0
	rk run -d --name fused "$fused" until-signal /ended 5
	fails 255 'no other programs' rk exec fused contained copy
	until_log fused waiting
	rk stop fused
	rk rm fused
	rk run --name fused "$fused" put /kept text
	rk rm fused
	reads 'read 7 bytes, then 0' fused "$fused" count < <(printf 'one\ntwo')
}

run() { # TEST
	local log="$logs/$1"
	# Not before a `||` or in an `if`: `set -e` would do nothing there.
	(set -eE; trap 'echo "line $LINENO: status $?" >&9' ERR; "test_$1") >"$log" 2>&1 9>&1
	if [ $? = 0 ]; then echo "ok $1"; else
		{ echo "$log:" && tail -n 30 "$log"; } >&2
		echo "not ok $1"
	fi
}
for test in ${ONLY:-$(declare -F | sed -n 's/^declare -f test_//p')}; do run "$test" & done | sort | tee "$logs/results"
# What a test that failed has left would go on, and keep its port.
for left in "$REKERNEL_HOME"/containers/*/; do
	[ ! -d "$left" ] || rk stop "$(basename "$left")" >/dev/null 2>&1
done
! grep -q '^not ok' "$logs/results"
