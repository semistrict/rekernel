# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# `nix build .#checks.<system>.<name>`: tests of images, which run in the build sandbox. They are native ones, but for
# `browser`, and some of `modes`.
#
#   modes      programs that are a part of the kernel, and those that have address spaces of their own, in native
#              images and in those for a browser (test/modes.sh)
#   features   snapshots, deterministic runs, clusters, the display, and images that are libraries (test/features.sh)
#   programs   memory, files, fork(), signals, interrupts and CPUs of programs with address spaces of their own, by
#              the tests of those that a browser's guest runs (unkernel/test/programs) and by
#              test/fixtures/cow-fork-stress.c, their connections with this machine (test/sockets.sh), and the life
#              of containers that have them (test/containers.sh)
#   servers    PostgreSQL, Redis, git and make, with the scripts of test/servers.test.ts
#   selfhost   `selfHostImage` builds a CMake project of C++ programs on 16 jobs, again and again
#   browser    guests of a browser, in Node.js: those servers, a toolchain that builds C, C++ and Zig (the scripts of
#              test/selfhost.test.ts), and codex (test/e2e/codex-guest.test.ts); and whether the browser lets every
#              program of their disks run (test/verify-programs.mjs)
#   hostile    the host against a kernel that somebody else took over (test/fuzz, --phase hostile)
#
# There are none for Macs without Apple silicon, where programs cannot have address spaces of their own.
{
  pkgs,
  mkUnikernel,
  mkKernelKit,
  mkBrowserGuest,
  rekernel,
  wasm2c,
  kernelKit,
  selfHostImage,
  selfHostDisk,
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
      $CC -Wall -O2 ${source} -o "$out/bin/${name}"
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

  # Optimised as a whole, as `selfHostImage` is: the compiler looks from a program into the kernel, and back.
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
          apps = map (app: { name = app; path = modePrograms.${app} or "${../test/fixtures/modes}/${app}.c"; }) apps;
        };
      in
      { name = file; path = "${image}/bin/${file}"; }) [ "native" "web" ]) {
    alone-fused = { mode = "fused"; apps = [ "alone" ]; };
    alone-separate = { mode = "separate"; apps = [ "alone" ]; };
    atomics-fused = { mode = "fused"; apps = [ "atomics" ]; };
    atomics-separate = { mode = "separate"; apps = [ "atomics" ]; };
    vectors-fused = { mode = "fused"; apps = [ "vectors" ]; };
    vectors-separate = { mode = "separate"; apps = [ "vectors" ]; };
    forks-separate = { mode = "separate"; apps = [ "forks" ]; };
    spawns-separate = { mode = "separate"; apps = [ "spawns" ]; };
    both-separate = { mode = "separate"; apps = [ "alone" "forks" ]; };
    unforking-separate = { mode = "separate"; apps = [ "unforking" ]; };
  }));
  # Those that are linked with more than `seal` would.
  modePrograms.unforking = guestPkgs.runCommandCC "unforking" { } ''
    $CC -Wall -O2 ${../test/fixtures/modes}/unforking.c -Wl,--wrap=fork -o "$out"
  '';

  # For test/features.sh, by the names of their programs and their modes.
  featureImages = pkgs.linkFarm "rekernel-feature-images" (lib.concatMapAttrs (program: options:
    lib.listToAttrs (map (mode: rec {
      name = "${program}-${mode}";
      value = "${featureImage program mode options}/bin/${name}";
    }) [ "fused" "separate" ])) {
    replay = { deterministicFuel = true; };
    node = { deterministicFuel = true; };
    picture = { kitDir = displayKit; };
    resumed = {
      snapshot = true;
      snapshotDaxMiB = 512;
      env = { DISK = "/disk/runs"; REKERNEL_DAX_MOUNT = "/disk"; };
    };
  } // {
    embedded-fused = "${featureImage "embedded" "fused" { }}/bin/embedded-fused";
    library = "${embeddingProgram}/bin/library";
  });
  embeddingProgram = pkgs.runCommandCC "library" { } ''
    mkdir -p "$out/bin"
    $CC -Wall -Werror -I${embeddedLibrary}/include ${../test/fixtures/features/embed.c} \
      ${embeddedLibrary}/lib/libembedded.a -lm -lpthread -o "$out/bin/library"
  '';
  embeddedLibrary = featureImage "embedded" "fused" { name = "embedded"; emitLib = true; };
  featureImage = program: mode: options: mkUnikernel ({
    name = "${program}-${mode}";
    kitDir = kernelKit;
    opt = "O2";
    memoryMiB = 512;
    inherit cmdline mode;
    apps = [ { name = program; path = "${../test/fixtures/features}/${program}.c"; } ];
  } // options);
  displayKit = mkKernelKit {
    name = "rekernel-kernel-kit-display";
    extraConfig = lib.genAttrs [
      "CONFIG_FB" "CONFIG_FB_KWFB" "CONFIG_INPUT" "CONFIG_INPUT_EVDEV" "CONFIG_INPUT_KWINPUT"
    ] (_: "y");
  };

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

  # A kernel for the tests whose scripts run in the guest, and a disk with the programs of test/servers.
  scriptedGuest = mkBrowserGuest {
    name = "rekernel-scripted-guest";
    init = "${../test/servers/init.c}";
    initAssets."/test-selfhost.sh" = "${../test/selfhost/test-selfhost.sh}";
    programs = p: [ p.gnuBash p.coreutils p.gnugrep p.gnused p.procps p.git p.gnumake p.postgresql_17 p.redis ];
    sizeMiB = 384;
    extraFiles = lib.listToAttrs (map (name:
      lib.nameValuePair "/share/server-tests/${name}" "${../test/servers}/${name}"
    ) [ "test-postgres.sh" "test-redis.sh" "test-git-make.sh" ]);
  };
  # One as it is if nobody says otherwise.
  codexGuest = mkBrowserGuest { name = "rekernel-codex-guest"; };
  browserTests = pkgs.runCommand "rekernel-browser-tests" { } ''
    mkdir -p "$out/unkernel"
    cp -r ${../test} "$out/test"
    ln -s ${browserHost} "$out/unkernel/js"
  '';

  # The other end of the image's connections.
  sockets = pkgs.runCommandCC "rekernel-sockets" { } ''
    $CC -Wall -O2 ${testPrograms}/sockets.c -lpthread -o "$out"
  '';

  # A test script, with `run NAME IMAGE ARGUMENT...`: the image has to end well and print PASS,
  # and nothing that a kernel in trouble does. `suite` is for the programs that print "ok TEST" or
  # "not ok TEST" for each of COUNT tests.
  mkCheck = name: script: mkCheckWith [ ] name script;
  mkCheckWith = tools: name: script: pkgs.runCommand "rekernel-check-${name}" {
    nativeBuildInputs = [ pkgs.procps rekernel ] ++ tools;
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

  # What test/fuzz makes its images with: that does so while it runs.
  llvmPkgs = pkgs.llvmPackages_22;
  wasmLlvm = pkgs.symlinkJoin { name = "rekernel-wasm-llvm"; paths = [ llvmPkgs.clang-unwrapped llvmPkgs.lld ]; };
  fuzzers = lib.fileset.toSource { root = ../.; fileset = lib.fileset.unions [ ../test/fuzz ../runtime ]; };
in
lib.optionalAttrs (isLinux || pkgs.stdenv.hostPlatform.isAarch64) {
  modes = mkCheck "modes" ''
    PATH="$PATH:${lib.makeBinPath [ pkgs.nodejs_24 ]}" LOGS="$PWD/logs" \
      bash ${../test}/modes.sh ${modeImages} ${browserHost} | tee -a "$out"
  '';

  features = mkCheck "features" ''
    PATH="$PATH:${lib.makeBinPath [ pkgs.nodejs_24 ]}" LOGS="$PWD/logs" \
      bash ${../test}/features.sh ${featureImages} ${rekernel}/bin/rekernel | tee -a "$out"
  '';

  programs = mkCheck "programs" ''
    image=${programsImage}/bin/rekernel-programs
    # Boots that have little to do with each other, all at once.
    boots=()
    suites() { # IMAGE CPUS TICK
      local test program count arguments
      for test in "mmu 17 suite $2" "forks 16 suite" "interrupts 8 suite" "cpus 9 suite $2"; do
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

    run args "$image" -- /usr/bin/cow-fork-stress args 1000 $(seq -f argument-%g 1000)
    refuses() { # NAME MESSAGE COUNT: neither the host nor the guest takes COUNT arguments
      if "$image" -- /usr/bin/cow-fork-stress args "$3" $(seq -f argument-%g "$3") > "$1.log" 2>&1; then
        echo "not ok $1: more arguments than fit were taken" >&2
        exit 1
      fi
      grep "$2" "$1.log"
    }
    refuses too-long 'arguments and environment of more than' 5000
    refuses too-many 'Too many boot init vars' 1100

    timeout -s KILL 600 "$image" --cpus 4 -p 17070:7070 -- /usr/bin/cow-fork-stress inetd 7070 8 > inetd.log 2>&1 < /dev/null &
    server=$!
    until grep -q '^listening' inetd.log; do
      kill -0 "$server"
      sleep 0.1
    done
    for i in $(seq 8); do
      exec 3<>/dev/tcp/127.0.0.1/17070
      echo "hello $i" >&3
      read -r -t 60 reply <&3
      exec 3>&-
      [ "$reply" = "exec: hello $i" ] || { cat inetd.log; echo "got '$reply'" >&2; exit 1; }
    done
    status=0
    wait "$server" || status=$?
    finish inetd "$status" "$(grep -c '^PASS' inetd.log)"
  '';

  servers = mkCheck "servers" ''
    for cpus in 2 4 32; do
      for test in "postgres 9" "redis 6" "git-make 4"; do
        read -r name count <<< "$test"
        suite "$name-$cpus" "$count" ${serversImage}/bin/rekernel-servers --cpus "$cpus" -- "/tests/test-$name.sh"
      done
    done
  '';

  browser = mkCheckWith [ pkgs.nodejs_24 pkgs.e2fsprogs ] "browser" ''
    # Every program that is on the disks, once
    for disk in ${scriptedGuest} ${selfHostDisk} ${codexGuest}; do
      mkdir -p "disks/$(basename "$disk")"
      debugfs -R "rdump / disks/$(basename "$disk")" "$disk/tools.img" 2>/dev/null
    done
    find disks -type f -size +4k -print0 | xargs -0 sha256sum | sort | awk '!seen[$1]++ { print substr($0, 67) }' |
      tr '\n' '\0' | xargs -0 -P "$NIX_BUILD_CORES" -n 16 node ${browserTests}/test/verify-programs.mjs > programs.log || {
        cat programs.log
        exit 1
      }
    [ "$(grep -c '^ok verify' programs.log)" -gt 100 ]
    tee -a "$out" < programs.log

    export REKERNEL_SERVER_TEST_KERNEL=${scriptedGuest}/kernel.wasm REKERNEL_SERVER_TEST_DISK=${scriptedGuest}/tools.img
    export REKERNEL_SELFHOST_TEST_KERNEL=${scriptedGuest}/kernel.wasm REKERNEL_SELFHOST_TEST_DISK=${selfHostDisk}/tools.img
    export REKERNEL_E2E_KERNEL=${codexGuest}/kernel.wasm REKERNEL_E2E_TOOLS_DISK=${codexGuest}/tools.img
    node --test --test-reporter=spec ${browserTests}/test/{servers,selfhost,e2e/codex-guest}.test.ts | tee -a "$out"
  '';

  hostile = mkCheckWith [ pkgs.python3 pkgs.zig llvmPkgs.clang wasm2c ] "hostile" ''
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache" ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
    export REKERNEL_WASM_CLANG=${wasmLlvm}/bin/clang REKERNEL_LLVM_BIN=${wasmLlvm}/bin
    for seed in 1 2 3; do
      python3 ${fuzzers}/test/fuzz --phase hostile --kit ${kernelKit} --iters 32 --seed "$seed"
      echo "ok seed $seed" | tee -a "$out"
    done
  '';

  selfhost = mkCheck "selfhost" ''
    for round in 1 2 3; do
      run "round-$round" ${selfHostImage}/bin/rekernel-selfhost --cmdline '${cmdline}' --cpus 32 -- \
        -c "$(cat ${../test/fixtures/selfhost-build.sh})"
    done
  '';
}
