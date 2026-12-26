#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Connections between the programs of a native image and this machine, tested from both ends by one program that is
# on both (unkernel/test/programs/sockets.c).
#
#   test/sockets.sh IMAGE SOCKETS [CPUS...]
#
# IMAGE runs that program as `sockets`, and SOCKETS is it for this machine. Every test boots with each number of CPUS
# (4), all at once. A line for each says how it went, and the status whether all did well; $LOGS (a new directory)
# keeps what they printed. $ONLY names one of the program's tests to run. The ports here are those from $PORT (17000)
# on.
set -uo pipefail
[ $# -ge 2 ] || { sed -n '5,15s/^# \{0,1\}//p' "$0" >&2; exit 2; }
image="$1" sockets="$2"
shift 2
[ $# -gt 0 ] || set -- 4
logs="${LOGS:-$(mktemp -d)}" port="${PORT:-17000}" only="${ONLY:-}"
mkdir -p "$logs"
limit() { timeout -s KILL "${LIMIT:-120}" "$@"; } # what waits for ever fails

finish() { # NAME STATUS: every test that it began was ok, and the kernel had no trouble
	local log="$logs/$1"
	if [ "$2" = 0 ] && grep -q '^ok ' "$log" &&
		! grep -E '^not ok|wasm trap|BUG:|WARNING:|Oops|Kernel panic' "$log" >&2; then
		echo "ok $1"
	else
		{ echo "$log:" && tail -n 40 "$log"; } >&2
		echo "not ok $1 (status $2)"
	fi
}

# The guest connects to a server here, which one rule lets it.
outward() { # NAME PORT CPUS
	local status=0 server
	"$sockets" serve 127.0.0.1 "$2" >"$logs/$1-server" 2>&1 &
	server=$!
	limit "$image" --cpus "$3" --allow-host "10.0.2.2:$2" -- sockets test 10.0.2.2 "$2" $only >"$logs/$1" 2>&1 </dev/null || status=$?
	limit "$sockets" stop 127.0.0.1 "$2" >/dev/null || kill "$server"
	wait "$server" || status="$status, the server's $?"
	finish "$1" "$status"
}

# Clients here connect to a published port, the first before anything in the guest listens on it. Only TCP ports are
# published.
inward() { # NAME PORT CPUS OPTION...
	local status=0 server
	limit "$image" --cpus "$3" -p "$2:7000" "${@:4}" -- sockets serve 0.0.0.0 7000 >"$logs/$1-server" 2>&1 </dev/null &
	server=$!
	until (exec 3<>"/dev/tcp/127.0.0.1/$2") 2>/dev/null; do
		kill -0 "$server" 2>/dev/null || break
		sleep 0.05
	done
	limit "$sockets" test 127.0.0.1 "$2" "${only:--datagrams}" >"$logs/$1" 2>&1 || status=$?
	limit "$sockets" stop 127.0.0.1 "$2" >/dev/null || kill "$server"
	wait "$server" || status="$status, the server's $?"
	finish "$1" "$status"
}

# Both ends in the guest, whose connections are its kernel's own.
within() { # NAME PORT CPUS
	local status=0
	limit "$image" --cpus "$3" -- sockets self >"$logs/$1" 2>&1 </dev/null || status=$?
	finish "$1" "$status"
}

fails() { # NAME HOW PORT OPTION...: to a port of this machine, by its address in the guest
	local status=0
	limit "$image" "${@:4}" -- sockets "$2" 10.0.2.2 "$3" >"$logs/$1" 2>&1 </dev/null || status=$?
	finish "$1" "$status"
}

all() {
	local cpus
	for cpus in "$@"; do
		outward "outward-$cpus" $((port + 100 + cpus)) "$cpus" &
		inward "inward-$cpus" $((port + 200 + cpus)) "$cpus" &
		within "within-$cpus" 0 "$cpus" &
	done
	"$sockets" serve 127.0.0.1 "$port" >"$logs/not-allowed-server" 2>&1 &
	inward no-way-out-inward $((port + 2)) "$1" --no-net &
	fails not-allowed refused "$port"
	fails nobody refused $((port + 1)) --allow-host "10.0.2.2:$((port + 1))"
	fails no-way-out unreachable "$port" --no-net
	limit "$sockets" stop 127.0.0.1 "$port" >/dev/null
	wait
}
all "$@" | sort | tee "$logs/results"
! grep -q '^not ok' "$logs/results"
