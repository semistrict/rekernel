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
  rekernel,
  kernelKit,
  selfHostImage,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) isLinux;

  # With the kernel's warnings.
  cmdline = "console=hvc0 loglevel=5";

  cowForkImage = lib.makeOverridable mkUnikernel {
    name = "cow-fork-stress";
    kitDir = kernelKit;
    opt = "O2";
    memoryMiB = 2048;
    inherit cmdline;
    apps = [ { name = "cow-fork-stress"; path = "${../test/fixtures/cow-fork-stress.c}"; } ];
    entrypoint = [ "/usr/bin/cow-fork-stress" ];
  };

  # The same as a library, and a program around it.
  cowForkLib = cowForkImage.override { emitLib = true; };
  embedded = pkgs.runCommandCC "rekernel-embedded" { } ''
    $CC -Wall -Werror -I${cowForkLib}/include ${../test/fixtures/embed.c} \
      ${cowForkLib}/lib/libcow-fork-stress.a -lm -lpthread -o "$out"
  '';

  # A test script, with `run NAME IMAGE ARGUMENT...`: the image has to end well and print PASS,
  # and nothing that a kernel in trouble does.
  mkCheck = name: script: pkgs.runCommand "rekernel-check-${name}" {
    nativeBuildInputs = [ pkgs.e2fsprogs rekernel ] ++ lib.optional isLinux pkgs.util-linux; # unshare
  } ''
    export HOME="$TMPDIR"
    finish() { # NAME STATUS
      cat "$1.log"
      if [ "$2" -ne 0 ] || ! grep -q '^PASS' "$1.log" ||
        grep -E 'wasm trap|BUG:|WARNING:|Oops|Kernel panic|no free SMP|does not go down' "$1.log"; then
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
    # As a library, with the CPUs that it has when nobody says how many, and without a sandbox.
    run library ${embedded} rescue killed threads deep exec execlive state spawn orphan twice busy

    truncate -s 64M disk.img
    mke2fs -q -t ext4 disk.img
    run calls "$image" --cpus 8 --disk "$PWD/disk.img" -- calls /dev/wda
    rekernel mkdisk xfs.img --size 512 --fs xfs
    run files "$image" --cpus 16 --disk "$PWD/xfs.img" -- files /dev/wda

    ${lib.optionalString isLinux ''
      # The host makes no more processes, though the guest has CPUs for them: counted in a user
      # namespace of its own, where the limit is not one of the builder's other processes too.
      run refused unshare --user bash -c 'ulimit -u 30; exec "$@"' bash \
        "$image" --cpus 32 -- refused 31
    ''}

    # A process that traps ends the image, and whoever ran that gets to know it, once.
    traps() { # NAME STATUS MESSAGE COMMAND...
      local name="$1" want="$2" message="$3" status=0
      shift 3
      timeout -s KILL 60 "$@" > "$name.log" 2>&1 < /dev/null || status=$?
      cat "$name.log"
      if [ "$status" -ne "$want" ] || [ "$(grep -c 'wasm trap' "$name.log")" -ne 1 ] ||
        ! grep "$message" "$name.log"; then
        echo "not ok $name (status $status)" >&2
        exit 1
      fi
      echo "ok $name" | tee -a "$out"
    }
    traps trap 254 'cpu [0-9]* wasm trap 5' "$image" --cpus 4 -- trap
    traps trap-network 254 'cpu [0-9]* wasm trap 5' "$image" --cpus 4 -p 17070:7070 -- trap 7070
    traps trap-library 1 'boot 1 ended with -2, trap 5' ${embedded} trap

    run args "$image" -- args 1000 $(seq -f argument-%g 1000)
    refuses() { # NAME MESSAGE COUNT: neither the host nor the guest takes COUNT arguments
      if "$image" -- args "$3" $(seq -f argument-%g "$3") > "$1.log" 2>&1; then
        echo "not ok $1: more arguments than fit were taken" >&2
        exit 1
      fi
      grep "$2" "$1.log"
    }
    refuses too-long 'arguments and environment of more than' 5000
    refuses too-many 'Too many boot init vars' 1100

    timeout -s KILL 600 "$image" --cpus 4 -p 17070:7070 -- inetd 7070 8 > sockets.log 2>&1 < /dev/null &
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
