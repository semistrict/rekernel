# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# `nix build .#checks.<system>.<name>`: tests of native images, which run in the build sandbox.
#
#   cow-fork   fork(), exec, threads, signals and sockets of processes that are host processes
#              (test/fixtures/cow-fork-stress.c)
#   selfhost   `selfHostImage` builds a CMake project of C++ programs on 16 jobs, again and again
{
  pkgs,
  mkUnikernel,
  kernelKit,
  selfHostImage,
}:
let
  # With the kernel's warnings.
  cmdline = "console=hvc0 loglevel=5";

  cowForkImage = mkUnikernel {
    name = "cow-fork-stress";
    kitDir = kernelKit;
    opt = "O2";
    memoryMiB = 2048;
    inherit cmdline;
    apps = [ { name = "cow-fork-stress"; path = "${../test/fixtures/cow-fork-stress.c}"; } ];
    entrypoint = [ "/usr/bin/cow-fork-stress" ];
  };

  # A test script, with `run NAME IMAGE ARGUMENT...`: the image has to end well and print PASS,
  # and nothing that a kernel in trouble does.
  mkCheck = name: script: pkgs.runCommand "rekernel-check-${name}" { } ''
    export HOME="$TMPDIR"
    finish() { # NAME STATUS
      cat "$1.log"
      if [ "$2" -ne 0 ] || ! grep -q '^PASS' "$1.log" ||
        grep -E 'wasm trap|BUG:|WARNING:|Oops|Kernel panic|no free SMP' "$1.log"; then
        echo "not ok $1 (status $2)" >&2
        exit 1
      fi
      echo "ok $1" | tee -a "$out"
    }
    run() { # NAME IMAGE ARGUMENT...
      local name="$1" status=0
      shift
      # A process that waits for ever fails the check, not the builder.
      timeout -s KILL 600 "$@" > "$name.log" 2>&1 < /dev/null || status=$?
      finish "$name" "$status"
    }
    ${script}
  '';
in
{
  cow-fork = mkCheck "cow-fork" ''
    image=${cowForkImage}/bin/cow-fork-stress
    # Few CPUs run out, and many are more than the host has.
    run cpus-8 "$image" --cpus 8
    run cpus-32 "$image" --cpus 32

    # The host makes no more processes: counted in a user namespace of its own, where the limit
    # is not one of the builder's other processes too.
    run refused unshare --user bash -c 'ulimit -u 40; exec "$@"' bash \
      "$image" --cpus 32 -- refused 24

    run args "$image" -- args 1000 $(seq -f argument-%g 1000)
    if "$image" -- args 5000 $(seq -f argument-%g 5000) > too-long.log 2>&1; then
      echo "not ok too-long: more arguments than fit were taken" >&2
      exit 1
    fi
    grep 'arguments and environment of more than' too-long.log

    "$image" --cpus 4 -p 17070:7070 -- inetd 7070 8 > sockets.log 2>&1 < /dev/null &
    server=$!
    until grep -q '^listening' sockets.log; do
      kill -0 "$server"
      sleep 0.1
    done
    for i in $(seq 8); do
      exec 3<>/dev/tcp/127.0.0.1/17070
      echo "hello $i" >&3
      read -r -t 60 reply <&3
      exec 3>&-
      [ "$reply" = "exec: hello $i" ] || { cat sockets.log; echo "got '$reply'" >&2; exit 1; }
    done
    status=0
    wait "$server" || status=$?
    finish sockets "$status"
  '';

  selfhost = mkCheck "selfhost" ''
    for round in 1 2 3; do
      run "round-$round" ${selfHostImage}/bin/rekernel-selfhost --cmdline '${cmdline}' --cpus 32 -- \
        -c "$(cat ${../test/fixtures/selfhost-build.sh})"
    done
  '';
}
