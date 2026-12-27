# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# `nix build .#checks.<system>.<name>`: tests of native images, which run in the build sandbox.
#
#   cow-fork   fork(), exec, threads, signals and sockets of processes that are host processes
#              (test/fixtures/cow-fork-stress.c)
#   selfhost   `selfHostImage` builds a CMake project of C++ programs on 16 jobs, again and again
#
# and where programs can have address spaces of their own (Linux, and Macs with Apple silicon):
#
#   modes              programs that are a part of the kernel, and those that have address spaces of their own,
#                      in native images and in those for a browser (test/modes.sh)
#   programs           memory, files, fork(), signals, interrupts and CPUs of such programs, by the tests of
#                      those that a browser's guest runs (unkernel/test/programs) and of `cow-fork`,
#                      their connections with this machine (test/sockets.sh), and the life of
#                      containers that have them (test/containers.sh)
#   servers            PostgreSQL, Redis, git and make, with the scripts of test/servers.test.ts
#   selfhost-programs  as `selfhost`, by `selfHostProgramsImage`
{
  pkgs,
  mkUnikernel,
  rekernel,
  kernelKit,
  selfHostImage,
  selfHostProgramsImage,
  # Nixpkgs for the guest.
  guestPkgs,
  # unkernel's `test/programs` and `js`.
  testPrograms,
  browserHost,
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
    mode = "fused";
    apps = [ { name = "cow-fork-stress"; path = "${../test/fixtures/cow-fork-stress.c}"; } ];
    entrypoint = [ "/usr/bin/cow-fork-stress" ];
  };

  # The same as a library, and a program around it.
  cowForkLib = cowForkImage.override { emitLib = true; };
  embedded = pkgs.runCommandCC "rekernel-embedded" { } ''
    $CC -Wall -Werror -I${cowForkLib}/include ${../test/fixtures/embed.c} \
      ${cowForkLib}/lib/libcow-fork-stress.a -lm -lpthread -o "$out"
  '';

  programs = lib.genAttrs [ "mmu" "forks" "interrupts" "cpus" "files" "sockets" ] (name: "${testPrograms}/${name}.c") // {
    cow-fork-stress = "${../test/fixtures/cow-fork-stress.c}";
    contained = containedSource;
    other = containedSource;
  };
  containedSource = "${../test/fixtures/contained.c}";
  linkedPrograms = guestPkgs.runCommandCC "rekernel-test-programs" { } (
    ''
      mkdir -p "$out/bin"
    ''
    + lib.concatStrings (lib.mapAttrsToList (name: source: ''
      $CC -Wall -O2 -DOWN_ADDRESSES ${source} -o "$out/bin/${name}"
    '') programs)
  );
  programsImage = lib.makeOverridable mkUnikernel {
    name = "rekernel-programs";
    kitDir = kernelKit;
    opt = "O2";
    memoryMiB = 2048;
    inherit cmdline;
    mode = "separate";
    # Some are given as any other files.
    apps = map (name: { inherit name; path = "${linkedPrograms}/bin/${name}"; })
      (lib.subtractLists programFiles (lib.attrNames programs));
    assets = lib.listToAttrs (map (name: lib.nameValuePair "/usr/bin/${name}" "${linkedPrograms}/bin/${name}") programFiles);
  };
  programFiles = [ "cow-fork-stress" "other" "sockets" ];

  # Optimised as a whole, as `selfHostProgramsImage` is: the compiler looks from a program into the kernel, and back.
  programsLtoImage = programsImage.override { name = "rekernel-programs-lto"; lto = true; };

  # A container whose image has the program in the kernel.
  fusedImage = mkUnikernel {
    name = "contained";
    kitDir = kernelKit;
    opt = "O2";
    inherit cmdline;
    mode = "fused";
    apps = [ { name = "contained"; path = containedSource; } ];
    entrypoint = [ "/usr/bin/contained" ];
  };

  # For test/modes.sh, which knows the mode by the name.
  modeImages = pkgs.linkFarm "rekernel-mode-images" (lib.concatLists (lib.mapAttrsToList (name: { mode, apps }:
    map (target:
      let
        file = "${name}${lib.optionalString (target == "web") ".wasm"}";
        image = mkUnikernel {
          inherit name mode target cmdline;
          kitDir = kernelKit;
          opt = "O1";
          apps = map (app: { name = app; path = "${../test/fixtures/modes}/${app}.c"; }) apps;
        };
      in
      { name = file; path = "${image}/bin/${file}"; }) [ "native" "web" ]) {
    alone-fused = { mode = "fused"; apps = [ "alone" ]; };
    alone-separate = { mode = "separate"; apps = [ "alone" ]; };
    forks-separate = { mode = "separate"; apps = [ "forks" ]; };
    spawns-separate = { mode = "separate"; apps = [ "spawns" ]; };
    both-separate = { mode = "separate"; apps = [ "alone" "forks" ]; };
  }));

  serversFiles = import ./programFiles.nix { inherit pkgs; } {
    name = "rekernel-servers";
    programs = [
      { pkg = guestPkgs.gnuBash; bins = [ "bash" ]; }
      { pkg = guestPkgs.coreutils; bins = [ "coreutils" ]; }
      { pkg = guestPkgs.gnugrep; bins = [ "grep" ]; }
      { pkg = guestPkgs.gnused; bins = [ "sed" ]; }
      { pkg = guestPkgs.gnumake; bins = [ "make" ]; }
      { pkg = guestPkgs.git; bins = [ "git" ]; }
      { pkg = guestPkgs.postgresql_17; bins = [ "postgres" "initdb" "pg_ctl" "pg_isready" "psql" ]; }
      { pkg = guestPkgs.redis; bins = [ "redis-server" "redis-cli" ]; }
    ];
    script = ''
      # PostgreSQL does not start without the directory of its libraries, though it has none.
      mkdir -p "$out/etc" "$out/usr/lib" "$out/usr/libexec/git-core"
      for name in ${guestPkgs.git}/libexec/git-core/*; do
        [ "$(basename "$(readlink -f "$name")")" != git ] || ln -s /usr/bin/git "$out/usr/libexec/git-core/$(basename "$name")"
      done
      echo "root:x:0:0:root:/tmp:/bin/sh" > "$out/etc/passwd"
      echo "root:x:0:" > "$out/etc/group"
      echo "127.0.0.1 localhost" > "$out/etc/hosts"
    '';
  };
  serversImage = mkUnikernel {
    name = "rekernel-servers";
    kitDir = kernelKit;
    opt = "O2";
    memoryMiB = 2048;
    inherit cmdline;
    mode = "separate";
    inherit (serversFiles) apps;
    assets = lib.genAttrs [ "/bin" "/etc" "/tmp" "/usr" ] (directory: "${serversFiles.rootfs}${directory}") // {
      "/tests" = "${../test/servers}";
    };
    env = {
      HOME = "/tmp";
      TMPDIR = "/tmp";
      USER = "root";
      LC_ALL = "C";
    };
    entrypoint = [ "/usr/bin/bash" ];
  };

  # The other end of the image's connections.
  sockets = pkgs.runCommandCC "rekernel-sockets" { } ''
    $CC -Wall -O2 ${testPrograms}/sockets.c -lpthread -o "$out"
  '';

  # A test script, with `run NAME IMAGE ARGUMENT...`: the image has to end well and print PASS,
  # and nothing that a kernel in trouble does. `suite` is for the programs that print "ok TEST" or
  # "not ok TEST" for each of COUNT tests.
  mkCheck = name: script: pkgs.runCommand "rekernel-check-${name}" {
    nativeBuildInputs = [ pkgs.e2fsprogs pkgs.procps rekernel ] ++ lib.optional isLinux pkgs.util-linux; # unshare
  } ''
    export HOME="$TMPDIR"
    finish() { # NAME STATUS PASSED
      cat "$1.log"
      if [ "$2" -ne 0 ] || [ "$3" -eq 0 ] ||
        grep -E 'wasm trap|BUG:|WARNING:|Oops|Kernel panic|no free SMP|does not go down' "$1.log"; then
        echo "not ok $1 (status $2)" >&2
        exit 1
      fi
      echo "ok $1" | tee -a "$out"
    }
    boot() { # NAME IMAGE ARGUMENT...
      local name="$1" status=0
      shift
      # A process that waits for ever fails the check, not the builder.
      timeout -s KILL 600 "$@" > "$name.log" 2>&1 < /dev/null || status=$?
      return "$status"
    }
    run() { # NAME IMAGE ARGUMENT...
      local status=0
      boot "$@" || status=$?
      finish "$1" "$status" "$(grep -c '^PASS' "$1.log")"
    }
    suite() { # NAME COUNT IMAGE ARGUMENT...
      local name="$1" count="$2" status=0
      shift 2
      boot "$name" "$@" || status=$?
      finish "$name" "$status" $(($(grep -c '^ok ' "$name.log") >= count && ! $(grep -c '^not ok ' "$name.log")))
    }
    ${script}
  '';

  buildAgain = image: ''
    for round in 1 2 3; do
      run "round-$round" ${image}/bin/rekernel-selfhost --cmdline '${cmdline}' --cpus 32 -- \
        -c "$(cat ${../test/fixtures/selfhost-build.sh})"
    done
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
    finish sockets "$status" "$(grep -c '^PASS' sockets.log)"
  '';

  selfhost = mkCheck "selfhost" (buildAgain selfHostImage);
}
// lib.optionalAttrs (isLinux || pkgs.stdenv.hostPlatform.isAarch64) {
  modes = mkCheck "modes" ''
    PATH="$PATH:${lib.makeBinPath [ pkgs.nodejs_24 ]}" LOGS="$PWD/logs" \
      bash ${../test}/modes.sh ${modeImages} ${browserHost} | tee -a "$out"
  '';

  programs = mkCheck "programs" ''
    image=${programsImage}/bin/rekernel-programs
    # Boots that have little to do with each other, all at once.
    boots=()
    suites() { # IMAGE CPUS TICK
      local test program count arguments
      for test in "mmu 17 suite $2" "forks 16 suite" "interrupts 7 suite" "cpus 9 suite $2"; do
        read -r program count arguments <<< "$test"
        REKERNEL_TICK_US="$3" suite "$(basename "$1")-$program-$2-''${3:-usual}" "$count" \
          "$1" --cpus "$2" -- "$program" $arguments &
        boots+=($!)
      done
    }
    # Programs are stopped as often as usual, and far more often.
    for tick in "" 50; do
      for cpus in 1 4 32; do suites "$image" "$cpus" "$tick"; done
      suites ${programsLtoImage}/bin/rekernel-programs-lto 8 "$tick"
    done
    for boot in "''${boots[@]}"; do wait "$boot"; done

    # All of the memory is for programs, but for the little that the kernel needs.
    suite small 17 "$image" --cpus 4 --mem 48 -- mmu suite 4

    # The disk itself is what is mapped with DAX, and copies in memory otherwise.
    rekernel mkdisk files.img --size 512 --fs xfs
    suite files-dax 3 "$image" --cpus 4 --dax "$PWD/files.img" --env REKERNEL_DAX_MOUNT=/data -- files suite /data
    suite files-block 3 "$image" --cpus 4 --disk "$PWD/files.img" --env REKERNEL_DISK_MOUNT=/data -- files suite /data

    mkdir logs
    LOGS="$PWD/logs" bash ${../test/sockets.sh} "$image" ${sockets} 1 4 32
    echo "ok sockets" | tee -a "$out"
    LOGS="$PWD/containers" bash ${../test/containers.sh} rekernel "$image" ${fusedImage}/bin/contained
    echo "ok containers" | tee -a "$out"

    run cpus-8 "$image" --cpus 8 -- /usr/bin/cow-fork-stress
    run cpus-32 "$image" --cpus 32 -- /usr/bin/cow-fork-stress
    rekernel mkdisk disk.img --size 64 --fs ext4
    run calls "$image" --cpus 8 --disk "$PWD/disk.img" -- /usr/bin/cow-fork-stress calls /dev/wda
    rekernel mkdisk xfs.img --size 512 --fs xfs
    run files "$image" --cpus 16 --disk "$PWD/xfs.img" -- /usr/bin/cow-fork-stress files /dev/wda
  '';

  servers = mkCheck "servers" ''
    for cpus in 2 4 32; do
      for test in "postgres 9" "redis 6" "git-make 4"; do
        read -r name count <<< "$test"
        suite "$name-$cpus" "$count" ${serversImage}/bin/rekernel-servers --cpus "$cpus" -- "/tests/test-$name.sh"
      done
    done
  '';

  selfhost-programs = mkCheck "selfhost-programs" (buildAgain selfHostProgramsImage);
}
