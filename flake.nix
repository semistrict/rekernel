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
  };

  outputs = { self, nixpkgs, wabt, unkernel }:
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
              cp -r "${wabt}/third_party/simde" "$out/share/rekernel/wabt/third_party/simde"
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

          mkBrowserToolsDisk = import ./nix/mkBrowserToolsDisk.nix {
            inherit pkgs;
            rekernel = pkgSet.rekernel;
          };

          mkWasiGoPackage = import ./nix/mkWasiGoPackage.nix {
            inherit pkgs;
          };

          mkGuestTools = { kitDir, wasmLd ? null, clang ? null, llvmBin ? null }:
            let
              llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
              clangBin = if clang != null then "${clang}" else "${llvmPkgs.clang-unwrapped}/bin/clang";
              wasmLdBin =
                if wasmLd != null then "${wasmLd}"
                else if builtins.pathExists "${kitDir}/bin/wasm-ld" then "${kitDir}/bin/wasm-ld"
                else "${llvmPkgs.lld}/bin/wasm-ld";
              sysroot = "${kitDir}/sysroot";
            in
            pkgs.stdenv.mkDerivation {
              pname = "rekernel-guest-tools";
              version = "0.2.0";
              src = "${unkernel}/guest/src";
              dontUnpack = true;
              dontPatchELF = true;
              dontStrip = true;
              buildPhase = ''
                runHook preBuild
                mkdir -p "$out/bin" "$TMPDIR/build"
                CFLAGS="--target=wasm64-unknown-unknown --sysroot=${sysroot} -isystem ${sysroot}/include -isystem ${kitDir}/uapi-headers/include -matomics -mbulk-memory -mreference-types -mmultivalue -O2 -pthread -D_GNU_SOURCE"
                LDFLAGS="--no-entry --shared-memory --max-memory=4294967296 --import-memory --export-memory --export-table --allow-undefined --strip-all --export=_rk_init --export=_rk_exit --export=__main_argc_argv -L${sysroot}/lib"

                # kwbox (9P host directory mount helper)
                cat > "$TMPDIR/build/kwbox_9p.c" <<'KWBOX_EOF'
                #define main kw9p_main
                #include "${unkernel}/guest/src/kw9p.c"
                #undef main
                int main(int argc, char **argv) {
                  if (argc >= 2 && strcmp(argv[1], "9p") == 0) {
                    return kw9p_main(argc - 1, argv + 1);
                  }
                  fprintf(stderr, "usage: kwbox 9p NAME MOUNTPOINT [ro]\n");
                  return 2;
                }
                KWBOX_EOF
                "${clangBin}" $CFLAGS -c "$TMPDIR/build/kwbox_9p.c" -o "$TMPDIR/build/kwbox.o"
                "${clangBin}" $CFLAGS -c "${./examples/codex-wasm64/wasm64_crt0.c}" -o "$TMPDIR/build/crt0.o"
                "${wasmLdBin}" $LDFLAGS "$TMPDIR/build/crt0.o" "$TMPDIR/build/kwbox.o" -lc -o "$out/bin/kwbox"

                # kwwasi (wasm32-wasip1 host offload executor)
                "${clangBin}" $CFLAGS -c "${unkernel}/guest/src/kwwasi.c" -o "$TMPDIR/build/kwwasi.o"
                "${wasmLdBin}" $LDFLAGS "$TMPDIR/build/crt0.o" "$TMPDIR/build/kwwasi.o" -lc -o "$out/bin/kwwasi"

                # kwjs (host-JS / Node.js Worker executor)
                "${clangBin}" $CFLAGS -DRK_BROWSER_WASM64 -c "${unkernel}/guest/src/kwjs.c" -o "$TMPDIR/build/kwjs.o"
                "${wasmLdBin}" $LDFLAGS "$TMPDIR/build/crt0.o" "$TMPDIR/build/kwjs.o" -lc -o "$out/bin/kwjs"
                ln -sf kwjs "$out/bin/node"
                runHook postBuild
              '';
              installPhase = "true";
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
