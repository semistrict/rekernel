# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
{
  description = "rekernel — Nix-driven pure-Wasm64 SMP Linux 7.3 unikernel builder & real-disk container runtime";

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
    picosha2 = {
      url = "github:okdshin/PicoSHA2";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, wabt, unkernel, picosha2 }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" "x86_64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);
    in
    {
      overlays.wasm64 = import ./nix/overlay.nix;

      packages = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };

          wasm2c = pkgs.stdenv.mkDerivation {
            pname = "rekernel-wasm2c";
            version = "1.0.36-rekernel";
            src = wabt;
            nativeBuildInputs = [ pkgs.cmake pkgs.ninja pkgs.python3 ];
            preConfigure = ''
              mkdir -p third_party/picosha2
              cp "${picosha2}/picosha2.h" third_party/picosha2/
            '';
            cmakeFlags = [
              "-DBUILD_TESTS=OFF"
              "-DBUILD_LIBWASM=OFF"
              "-DUSE_SYSTEM_GTEST=OFF"
            ];
            ninjaFlags = [ "wasm2c" ];
            installPhase = ''
              mkdir -p "$out/bin" "$out/share/wabt/wasm2c"
              cp wasm2c "$out/bin/wasm2c"
              cp -r "$src/wasm2c"/* "$out/share/wabt/wasm2c/"
            '';
          };

          rekernel = pkgs.stdenv.mkDerivation {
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
                || pkgs.lib.hasPrefix "runtime" rel
                || pkgs.lib.hasPrefix "scripts" rel;
            };
            nativeBuildInputs = [ pkgs.zig ];
            dontConfigure = true;
            buildPhase = ''
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
              mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
              zig build -Doptimize=ReleaseSafe --prefix "$out"
            '';
            installPhase = ''
              mkdir -p "$out/share/rekernel/runtime" "$out/share/rekernel/scripts" "$out/share/rekernel/wabt/wasm2c" "$out/share/rekernel/wabt/third_party" "$out/share/rekernel/unkernel/kernel/patches" "$out/share/licenses/rekernel"
              cp LICENSE "$out/share/licenses/rekernel/LICENSE"
              cp -r runtime/* "$out/share/rekernel/runtime/"
              cp -r scripts/* "$out/share/rekernel/scripts/"
              cp -r "${wabt}/wasm2c/"* "$out/share/rekernel/wabt/wasm2c/"
              cp -r "${pkgs.simde}/include" "$out/share/rekernel/wabt/third_party/simde"
              cp -r "${unkernel}/kernel/patches/linux" "$out/share/rekernel/unkernel/kernel/patches/linux"
            '';
            meta = {
              description = "Nix-driven pure-Wasm64 SMP Linux 7.3 unikernel builder & real-disk container runtime";
              license = pkgs.lib.licenses.gpl2Plus;
              mainProgram = "rekernel";
            };
          };
        in
        {
          inherit rekernel wasm2c;
          default = rekernel;
        });

      lib = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };
          pkgSet = self.packages.${system};
        in
        {
          mkUnikernelPkgs = args:
            import ./nix/pkgs.nix ({
              inherit nixpkgs;
              rekernel = pkgSet.rekernel;
              localSystem = system;
            } // args);

          mkUnikernel = import ./nix/mkUnikernel.nix {
            inherit pkgs;
            rekernel = pkgSet.rekernel;
            wasm2c = pkgSet.wasm2c;
          };

          mkKernelKit = import ./nix/mkKernelKit.nix {
            inherit pkgs;
            rekernel = pkgSet.rekernel;
          };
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
