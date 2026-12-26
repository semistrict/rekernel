# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
{
  description = "rekernel — Nix-driven pure-Wasm64 SMP Linux 7.4 unikernel builder & real-disk container runtime";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    wabt = {
      url = "github:semistrict/wabt";
      flake = false;
    };
    unkernel = {
      url = "github:semistrict/unkernel/t3/build-wasm-unikernels";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, wabt, unkernel }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" "x86_64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);
      # A directory of unkernel by itself, so that what needs it is built again only when it changes.
      unkernelDir = dir: builtins.path {
        path = "${unkernel}/${dir}";
        name = "unkernel-" + builtins.replaceStrings [ "/" ] [ "-" ] dir;
      };
    in
    {
      overlays.wasm64 = import ./nix/overlay.nix;

      packages = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };

          wasm2c = pkgs.stdenv.mkDerivation {
            pname = "rekernel-wasm2c";
            version = "1.0.42-rekernel";
            src = wabt;
            nativeBuildInputs = [ pkgs.cmake pkgs.ninja pkgs.python3 ];
            cmakeFlags = [
              "-DBUILD_TESTS=OFF"
              "-DBUILD_LIBWASM=OFF"
              "-DUSE_INTERNAL_SHA256=ON"
              "-DUSE_SYSTEM_GTEST=OFF"
            ];
            ninjaFlags = [ "wasm2c" ];
            installPhase = ''
              mkdir -p "$out/bin" "$out/share/wabt/wasm2c"
              cp wasm2c "$out/bin/wasm2c"
              cp -r "$src/wasm2c"/* "$out/share/wabt/wasm2c/"
            '';
          };

          # What compiles everything for the guest, from only the sources that it needs: all of it,
          # LLVM among it, is built again when this changes.
          compilerDriver = pkgs.stdenv.mkDerivation {
            pname = "rekernel-toolchain";
            version = "0.2.0";
            src = pkgs.lib.fileset.toSource {
              root = ./.;
              fileset = pkgs.lib.fileset.unions [
                ./src/toolchain.zig
                ./src/toolchain_host_main.zig
                ./src/toolchain_guest_main.zig
                ./src/tc_os.zig
                ./src/tc_guest_posix.c
                ./src/wasm_obj.zig
                ./src/wasm_pic.zig
                ./src/wasm_fork.zig
                ./src/wasm_mmu.zig
                ./src/wasm_window.zig
              ];
            };
            nativeBuildInputs = [ pkgs.zig ];
            dontConfigure = true;
            buildPhase = ''
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
              mkdir -p "$out/bin"
              # Zig's own default is the CPU that it runs on, and this runs on others too.
              zig build-exe -OReleaseSafe -mcpu=baseline -lc -femit-bin="$out/bin/rekernel-toolchain" src/toolchain_host_main.zig
            '';
            installPhase = "true";
            meta.mainProgram = "rekernel-toolchain";
          };

          # The `rekernel` that builds images.
          toolchain = pkgs.stdenv.mkDerivation {
            pname = "rekernel";
            version = "0.2.0";
            src = pkgs.lib.cleanSourceWith {
              src = ./.;
              filter = path: type:
                let rel = pkgs.lib.removePrefix (toString ./. + "/") (toString path); in
                rel == "LICENSE"
                || rel == "build.zig"
                || rel == "build.zig.zon"
                || pkgs.lib.hasPrefix "src" rel
                || pkgs.lib.hasPrefix "runtime" rel;
            };
            nativeBuildInputs = [ pkgs.zig ];
            dontConfigure = true;
            buildPhase = ''
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
              mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
              zig build -Doptimize=ReleaseSafe -Dcpu=baseline --prefix "$out"
            '';
            installPhase = ''
              mkdir -p "$out/share/rekernel/runtime" "$out/share/rekernel/wabt/wasm2c" "$out/share/rekernel/wabt/third_party" "$out/share/rekernel/unkernel/unikernel" "$out/share/licenses/rekernel"
              cp LICENSE "$out/share/licenses/rekernel/LICENSE"
              cp -r runtime/* "$out/share/rekernel/runtime/"
              cp -r "${wabt}/wasm2c/"* "$out/share/rekernel/wabt/wasm2c/"
              cp -r "${wabt}/third_party/simde" "$out/share/rekernel/wabt/third_party/simde"
              cp -r "${unkernelDir "unikernel/include"}" "$out/share/rekernel/unkernel/unikernel/include"
            '';
            meta = {
              description = "Nix-driven pure-Wasm64 SMP Linux 7.4 unikernel builder & real-disk container runtime";
              license = pkgs.lib.licenses.gpl2Plus;
              mainProgram = "rekernel";
            };
          };

          # The same, installed, with `rekernel patch-kernel`.
          rekernel = pkgs.symlinkJoin {
            inherit (toolchain) name meta;
            paths = [ toolchain ];
            nativeBuildInputs = [ pkgs.makeWrapper ];
            postBuild = ''
              share="$out/share/rekernel"
              mkdir -p "$share/scripts" "$share/unkernel/kernel/patches"
              cp ${./scripts/apply-kernel-patches.py} "$share/scripts/apply-kernel-patches.py"
              ln -s "${unkernelDir "kernel/patches/linux"}" "$share/unkernel/kernel/patches/linux"
              wrapProgram "$out/bin/rekernel" --set-default REKERNEL_SHARE_DIR "$share"
            '';
          };

          # Host LLVM 22 lld patched with unkernel's kernel/patches/llvm (GNU ld script support for vmlinux.lds).
          kernelLld = import ./nix/mkKernelLld.nix {
            inherit pkgs;
            llvmPatches = unkernelDir "kernel/patches/llvm";
          };

          # Standard Linux 7.4 SMP pure-wasm64 kernel kit (vmlinux.o + sysroot + patched wasm-ld).
          kernelKit = self.lib.${system}.mkKernelKit { };

          # For programs that are fused into the kernel, and for those that it runs from files.
          sysroot = self.lib.${system}.mkSysroot { };
          programSysroot = self.lib.${system}.mkSysroot { pic = true; };
          libcxx = self.lib.${system}.mkLibcxx { sysroot = programSysroot; };
          llvmWasm64 = self.lib.${system}.mkLlvmWasm64 {
            sysroot = programSysroot;
            inherit libcxx;
          };
          guestToolchain = self.lib.${system}.mkGuestToolchain { sysroot = programSysroot; };
          zigWasm64 = self.lib.${system}.mkZigWasm64 {
            sysroot = programSysroot;
            inherit libcxx llvmWasm64;
          };

          distroPkgs = self.lib.${system}.mkDistroPkgs { };

          codex = self.lib.${system}.mkRustWasm64 {
            pname = "codex";
            version = "0.180.0";
            src = pkgs.fetchFromGitHub {
              owner = "openai";
              repo = "codex";
              rev = "cc8ab2ea5654c15673ca3095fee461c88429a0c3";
              hash = "sha256-IrqQhxqJkGYSq58Ve0Tm8qFMx3lUIv/nmCOewzOuFM4=";
            };
            patches =
              let queue = ./examples/codex-wasm64/patches/codex; in
              map (name: queue + "/${name}")
                (pkgs.lib.filter (name: name != "") (pkgs.lib.splitString "\n" (builtins.readFile (queue + "/series"))));
            cargoRoot = "codex-rs";
            cargoHash = "sha256-HxXuTtyHqKRqdNA0xrWYJi3XlVxj4KK2R7KBLaGHy3U=";
            cargoBuildFlags = [ "-p" "codex-cli" "--bin" "codex" ];
            # aws-lc-sys
            extraNativeBuildInputs = [ pkgs.cmake ];
            env.AWS_LC_SYS_CMAKE_BUILDER = "1";
          };

          # The minimal Python, with the modules that programs expect. The one that helps to build it
          # needs none of them.
          python = distroPkgs.python3Minimal.override {
            withOpenssl = true;
            withSqlite = true;
            withZlib = true;
            __splices = { inherit (distroPkgs.python3Minimal) pythonOnBuildForHost; };
          };

          gnuUserlandPackages = [
            distroPkgs.gnuBash
            distroPkgs.coreutils
            distroPkgs.gnugrep
            distroPkgs.gnused
            distroPkgs.gawk
            distroPkgs.diffutils
            distroPkgs.gnupatch
            distroPkgs.gnutar
            distroPkgs.gzip
            distroPkgs.findutils
            distroPkgs.gnumake
            distroPkgs.jq
            distroPkgs.curl
            distroPkgs.procps
            distroPkgs.which
            distroPkgs.unzip
            distroPkgs.less
            distroPkgs.ncurses
            distroPkgs.util-linuxMinimal
            distroPkgs.binutils-unwrapped
            distroPkgs.vim
            distroPkgs.git
            python
          ];

          gnuUserland = pkgs.symlinkJoin {
            name = "rekernel-wasm64-gnu-userland";
            paths = gnuUserlandPackages;
          };

          guestTools = self.lib.${system}.mkGuestTools { pkgsWasm64 = distroPkgs; };

          postgresql_17 = distroPkgs.postgresql_17;
          redis = distroPkgs.redis;

          distroDisk = self.lib.${system}.mkBrowserToolsDisk {
            name = "rekernel-wasm64-distro";
            sizeMiB = 896;
            wasm64Packages = gnuUserlandPackages ++ [
              codex
              guestTools
              postgresql_17
              redis
            ];
            extraFiles = {
              "/etc/ssl/certs/ca-certificates.crt" = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
            };
          };

          selfHostBuildPackages = [
            distroPkgs.gnum4
            distroPkgs.bison
            distroPkgs.flex
            distroPkgs.pkgconf-unwrapped
            distroPkgs.readline
            distroPkgs.bc
            distroPkgs.file
            distroPkgs.e2fsprogs
            distroPkgs.perl
            distroPkgs.ninja
            distroPkgs.cmake
            llvmWasm64
            guestToolchain
            zigWasm64
          ];

          selfHostDisk = self.lib.${system}.mkBrowserToolsDisk {
            name = "rekernel-wasm64-selfhost";
            sizeMiB = 1536;
            wasm64Packages = gnuUserlandPackages ++ [
              guestTools
            ] ++ selfHostBuildPackages;
            devPackages = [
              distroPkgs.zlib
              distroPkgs.openssl
              distroPkgs.ncurses
              distroPkgs.readline
              distroPkgs.sqlite
              distroPkgs.curl
            ];
            sysrootDir = programSysroot;
            libcxxDir = libcxx;
            extraFiles = {
              "/etc/ssl/certs/ca-certificates.crt" = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
            };
          };

          # The same tools, but fused into a native image with a kernel, which builds what goes into
          # the next one: LLVM runs at native speed, on as many CPUs as there are.
          fusedLibcxx = self.lib.${system}.mkLibcxx { inherit sysroot; pic = false; };
          fusedPkgs = self.lib.${system}.mkUnikernelPkgs { cxxSysroot = fusedLibcxx; };
          # Comparison for prototype/host-mmu: the image without LTO and PGO, and its programs for windows.
          selfHostImagePlain = self.lib.${system}.mkSelfHostImage (selfHostImageArgs // { lto = false; pgoWorkload = null; });
          selfHostRootfs = selfHostImagePlain.rootfs;
          windowPkgs = self.lib.${system}.mkDistroPkgs { linkMode = "pic-fork-window"; };
          windowLlvm = self.lib.${system}.mkLlvmWasm64 {
            sysroot = programSysroot;
            inherit libcxx;
            linkMode = "pic-fork-window";
            buildDevLibs = false;
          };
          windowToolchain = self.lib.${system}.mkGuestToolchain { sysroot = programSysroot; linkMode = "pic-fork-window"; };
          windowPrograms = pkgs.linkFarm "rekernel-window-programs" (map (p: { name = p.name; path = p.path; }) ([
            { name = "llvm"; path = "${windowLlvm}/libexec/llvm/llvm"; }
            { name = "rekernel-toolchain"; path = "${windowToolchain}/bin/rekernel-toolchain"; }
          ] ++ nixpkgs.lib.concatMap (p: map (bin: { name = bin; path = "${nixpkgs.lib.getBin windowPkgs.${p.attr}}/bin/${bin}"; }) p.bins) [
            { attr = "gnuBash"; bins = [ "bash" ]; }
            { attr = "coreutils"; bins = [ "coreutils" ]; }
            { attr = "gnumake"; bins = [ "make" ]; }
            { attr = "ninja"; bins = [ "ninja" ]; }
            { attr = "cmake"; bins = [ "cmake" ]; }
            { attr = "gnused"; bins = [ "sed" ]; }
            { attr = "gnugrep"; bins = [ "grep" ]; }
            { attr = "gawk"; bins = [ "gawk" ]; }
            { attr = "findutils"; bins = [ "find" "xargs" ]; }
            { attr = "diffutils"; bins = [ "diff" "cmp" ]; }
          ]));
          selfHostImage = self.lib.${system}.mkSelfHostImage selfHostImageArgs;
          selfHostImageArgs = {
            name = "rekernel-selfhost";
            kitDir = kernelKit;
            inherit sysroot;
            libcxx = fusedLibcxx;
            llvm = self.lib.${system}.mkLlvmWasm64 {
              inherit sysroot;
              libcxx = fusedLibcxx;
              linkMode = "relocatable";
              buildDevLibs = false;
            };
            guestToolchain = self.lib.${system}.mkGuestToolchain { inherit sysroot; linkMode = "relocatable"; };
            programs = [
              { pkg = fusedPkgs.gnuBash; bins = [ "bash" ]; }
              { pkg = fusedPkgs.coreutils; bins = [ "coreutils" ]; }
              { pkg = fusedPkgs.gnumake; bins = [ "make" ]; }
              { pkg = fusedPkgs.ninja; bins = [ "ninja" ]; }
              { pkg = fusedPkgs.cmake; bins = [ "cmake" ]; }
              { pkg = fusedPkgs.gnused; bins = [ "sed" ]; }
              { pkg = fusedPkgs.gnugrep; bins = [ "grep" ]; }
              { pkg = fusedPkgs.gawk; bins = [ "gawk" ]; }
              { pkg = fusedPkgs.findutils; bins = [ "find" "xargs" ]; }
              { pkg = fusedPkgs.diffutils; bins = [ "diff" "cmp" ]; }
            ];
            pgoWorkload = ''
              "$REKERNEL_PGO_BIN" --cpus 32 -- -c "$(cat ${./test/fixtures/selfhost-build.sh})" < /dev/null
            '';
          };
        in
        {
          inherit rekernel toolchain compilerDriver wasm2c kernelLld kernelKit sysroot programSysroot libcxx llvmWasm64 guestToolchain zigWasm64 python gnuUserland codex guestTools postgresql_17 redis distroDisk selfHostDisk selfHostImage selfHostImagePlain selfHostRootfs windowPrograms windowLlvm;
          default = rekernel;
        });

      checks = forAllSystems (system: import ./nix/checks.nix {
        pkgs = import nixpkgs { inherit system; };
        inherit (self.lib.${system}) mkUnikernel;
        inherit (self.packages.${system}) rekernel kernelKit selfHostImage;
      });

      # Individual pure-wasm64 distro packages (every package from `mkDistroPkgs`, plus
      # the overridden `python`, `codex`, `guestTools`, `gnuUserland`, and `gnuUserlandPackages`)
      # so downstream flakes can pick packages one by one.
      legacyPackages = forAllSystems (system:
        let
          pkgSet = self.packages.${system};
          distroPkgs = self.lib.${system}.mkDistroPkgs { };
          gnuUserlandPackages = [
            distroPkgs.gnuBash
            distroPkgs.coreutils
            distroPkgs.gnugrep
            distroPkgs.gnused
            distroPkgs.gawk
            distroPkgs.diffutils
            distroPkgs.gnupatch
            distroPkgs.gnutar
            distroPkgs.gzip
            distroPkgs.findutils
            distroPkgs.gnumake
            distroPkgs.jq
            distroPkgs.curl
            distroPkgs.procps
            distroPkgs.which
            distroPkgs.unzip
            distroPkgs.less
            distroPkgs.ncurses
            distroPkgs.util-linuxMinimal
            distroPkgs.binutils-unwrapped
            distroPkgs.vim
            distroPkgs.git
            pkgSet.python
          ];
        in
        distroPkgs // {
          inherit (pkgSet) python codex guestTools gnuUserland postgresql_17 redis libcxx llvmWasm64 guestToolchain zigWasm64;
          inherit gnuUserlandPackages;
        });

      lib = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };
          pkgSet = self.packages.${system};
        in
        {
          distroPackages = self.legacyPackages.${system};

          mkSysroot = import ./nix/mkSysroot.nix { inherit pkgs; unikernel = unkernelDir "unikernel"; };

          mkLibcxx = import ./nix/mkLibcxx.nix { inherit pkgs; };

          mkLlvmWasm64 = import ./nix/mkLlvmWasm64.nix {
            inherit pkgs;
            driver = pkgSet.compilerDriver;
          };

          mkGuestToolchain = import ./nix/mkGuestToolchain.nix {
            inherit pkgs;
            driver = pkgSet.compilerDriver;
            src = pkgSet.compilerDriver.src;
          };

          mkZigWasm64 = import ./nix/mkZigWasm64.nix {
            inherit pkgs;
            driver = pkgSet.compilerDriver;
            patchZigWasm64 = ./scripts/patch-zig-wasm64.py;
          };

          mkUnikernelPkgs = args:
            import ./nix/pkgs.nix ({
              inherit nixpkgs;
              driver = pkgSet.compilerDriver;
              localSystem = system;
              kitDir = pkgSet.sysroot;
            } // args);

          # The same, but with programs that the kernel runs from files
          # (software-MMU isolated with automatic CoW fork() detection).
          mkDistroPkgs = args:
            import ./nix/pkgs.nix ({
              inherit nixpkgs;
              driver = pkgSet.compilerDriver;
              localSystem = system;
              kitDir = pkgSet.programSysroot;
              cxxSysroot = pkgSet.libcxx;
              linkMode = "pic-mmu";
            } // args);

          mkUnikernel = import ./nix/mkUnikernel.nix {
            inherit pkgs;
            rekernel = pkgSet.toolchain;
            wasm2c = pkgSet.wasm2c;
            kernelLld = pkgSet.kernelLld;
          };

          mkSelfHostImage = import ./nix/mkSelfHostImage.nix {
            inherit pkgs;
            inherit (self.lib.${system}) mkUnikernel;
          };

          mkKernelKit = import ./nix/mkKernelKit.nix {
            inherit pkgs;
            applyPatches = ./scripts/apply-kernel-patches.py;
            kernelPatches = unkernelDir "kernel/patches/linux";
            kernelLld = pkgSet.kernelLld;
            fakeLlvmSrc = unkernelDir "kernel/tools/fake-llvm";
            defaultSysroot = pkgSet.sysroot;
          };

          mkBrowserToolsDisk = import ./nix/mkBrowserToolsDisk.nix {
            inherit pkgs;
            rekernel = pkgSet.toolchain;
          };

          mkBrowserGuest = import ./nix/mkBrowserGuest.nix {
            inherit pkgs;
            distroPackages = self.legacyPackages.${system};
            sysroot = pkgSet.sysroot;
            defaultKernelKit = pkgSet.kernelKit;
            mkKernelKit = self.lib.${system}.mkKernelKit;
            mkUnikernel = self.lib.${system}.mkUnikernel;
            mkBrowserToolsDisk = self.lib.${system}.mkBrowserToolsDisk;
            guestSrc = unkernelDir "guest/src";
          };

          mkWasiGoPackage = import ./nix/mkWasiGoPackage.nix {
            inherit pkgs;
          };

          mkRustWasm64 = import ./nix/mkRustWasm64.nix {
            inherit pkgs;
            driver = pkgSet.compilerDriver;
            sysroot = pkgSet.programSysroot;
            targetSpec = ./examples/codex-wasm64/wasm64-unknown-linux-musl.json;
            patchesDir = ./examples/codex-wasm64/patches;
          };

          mkGuestTools = import ./nix/mkGuestTools.nix { guestSrc = unkernelDir "guest/src"; };
        });

      devShells = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };
          llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.zig
              llvmPkgs.clang
              llvmPkgs.lld
              llvmPkgs.llvm
              pkgs.cmake
              pkgs.ninja
              pkgs.python3
            ];
          };
        });
    };
}
