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
          sysroot = import ./nix/mkSysroot.nix {
            inherit pkgs unkernel;
            crt0Src = ./runtime/wasm64_crt0.c;
          } {};

          distroPkgs = import ./nix/pkgs.nix {
            inherit nixpkgs rekernel;
            localSystem = system;
            kitDir = sysroot;
            linkMode = "standalone";
          };

          mkRustWasm64 = import ./nix/mkRustWasm64.nix {
            inherit pkgs rekernel sysroot;
            targetSpec = ./examples/codex-wasm64/wasm64-unknown-linux-musl.json;
            patchesDir = ./examples/codex-wasm64/patches;
          };

          brush = mkRustWasm64 {
            pname = "brush";
            version = "0.5.0";
            src = pkgs.fetchFromGitHub {
              owner = "reubeno";
              repo = "brush";
              rev = "542727c603a8ba6ec71adc93f2c34957f8b678dc";
              hash = "sha256-v9JK8FPr0qH+bTWvZr2rkUupvHcUfnMXynDr158IcXg=";
            };
            cargoHash = "sha256-04g1hJl1ms0t1VNUAf77kTm3eJmE8Vt2JPqBmvRglc4=";
            cargoBuildFlags = [
              "--no-default-features"
              "--features" "minimal,basic,vt"
              "-p" "brush-shell"
              "--bin" "brush"
            ];
            bins = [ "brush" ];
            binSymlinks = {
              bash = "brush";
              sh = "brush";
            };
            postPatch = ''
              python3 - brush-core/src/sys/unix/commands.rs brush-core/src/sys/tokio_process.rs <<'PYEOF'
import sys

p = sys.argv[1]
s = open(p).read()
# On wasm64 (kwwasm64), avoid pre_exec hooks which force Rust std::process::Command
# off the posix_spawn fast path onto fork().
old_inject = """impl CommandFdInjectionExt for std::process::Command {
    fn inject_fds(
        &mut self,
        open_files: impl Iterator<Item = (ShellFd, openfiles::OpenFile)>,
    ) -> Result<(), error::Error> {"""
new_inject = old_inject + """
        #[cfg(target_arch = "wasm64")]
        {
            let _ = open_files;
            return Ok(());
        }"""
assert old_inject in s, "could not find inject_fds"
s = s.replace(old_inject, new_inject, 1)
s = s.replace(
    "self.pre_exec(pre_exec_take_foreground);",
    '#[cfg(not(target_arch = "wasm64"))]\n            self.pre_exec(pre_exec_take_foreground);',
)
s = s.replace(
    "self.pre_exec(pre_exec_lead_session);",
    '#[cfg(not(target_arch = "wasm64"))]\n            self.pre_exec(pre_exec_lead_session);',
)
open(p, "w").write(s)

# On wasm64 (kwwasm64), wait via blocking wait4() on a Tokio blocking thread
# instead of tokio::process's SIGCHLD epoll driver.
tp = sys.argv[2]
ts = open(tp).read()
old_spawn = """    let mut command = tokio::process::Command::from(compose_std_command(command)?);
    command.kill_on_drop(kill_on_drop);
    let child = command.spawn()?;"""
new_spawn = """    #[cfg(target_arch = "wasm64")]
    {
        let _ = kill_on_drop;
        let mut child = compose_std_command(command)?.spawn()?;
        #[expect(clippy::cast_possible_wrap)]
        let pid = Some(child.id() as ProcessId);
        let pgid = match process_group {
            ProcessGroup::Inherit => None,
            ProcessGroup::Join(pgid) => Some(pgid),
            ProcessGroup::New { .. } | ProcessGroup::NewSession => pid,
        };
        let exited = tokio::task::spawn_blocking(move || {
            let status = child.wait()?;
            Ok(ExecutionResult::from(std::process::Output {
                status,
                stdout: Vec::new(),
                stderr: Vec::new(),
            }))
        })
        .map(|res| match res {
            Ok(inner) => inner,
            Err(e) => Err(std::io::Error::other(e)),
        });
        return Ok(ChildProcess::from_future(exited).native_child(pid, pgid));
    }

    #[cfg(not(target_arch = "wasm64"))]
    {
        let mut command = tokio::process::Command::from(compose_std_command(command)?);
        command.kill_on_drop(kill_on_drop);
        let child = command.spawn()?;
        #[expect(clippy::cast_possible_wrap)]
        let pid = child.id().map(|id| id as ProcessId);
        if pid.is_none() {
            tracing::warn!("could not retrieve pid for child process");
        }
        let pgid = match process_group {
            ProcessGroup::Inherit => None,
            ProcessGroup::Join(pgid) => Some(pgid),
            ProcessGroup::New { .. } | ProcessGroup::NewSession => pid,
        };
        let exited = child
            .wait_with_output()
            .map(|output| output.map(ExecutionResult::from));
        return Ok(ChildProcess::from_future(exited).native_child(pid, pgid));
    }"""
old_end = "    Ok(ChildProcess::from_future(exited).native_child(pid, pgid))"
i0 = ts.index(old_spawn)
i1 = ts.index(old_end, i0) + len(old_end)
ts = ts[:i0] + new_spawn + ts[i1:]
open(tp, "w").write(ts)
PYEOF
            '';
          };

          gnuUserlandPackages = [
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
          ];

          gnuUserland = pkgs.symlinkJoin {
            name = "rekernel-wasm64-gnu-userland";
            paths = gnuUserlandPackages;
          };

          guestTools = self.lib.${system}.mkGuestTools {
            kitDir = sysroot;
          };

          distroDisk = self.lib.${system}.mkBrowserToolsDisk {
            name = "rekernel-wasm64-distro";
            sizeMiB = 128;
            wasm64Packages = gnuUserlandPackages ++ [
              brush
              guestTools
            ];
            extraFiles = {
              "/etc/ssl/certs/ca-certificates.crt" = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
            };
          };
        in
        {
          inherit rekernel wasm2c sysroot gnuUserland brush guestTools distroDisk;
          default = rekernel;
        });

      lib = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };
          pkgSet = self.packages.${system};
        in
        {
          mkSysroot = import ./nix/mkSysroot.nix {
            inherit pkgs unkernel;
            crt0Src = ./runtime/wasm64_crt0.c;
          };

          mkUnikernelPkgs = args:
            import ./nix/pkgs.nix ({
              inherit nixpkgs;
              rekernel = pkgSet.rekernel;
              localSystem = system;
              kitDir = pkgSet.sysroot;
            } // args);

          mkDistroPkgs = args:
            import ./nix/pkgs.nix ({
              inherit nixpkgs;
              rekernel = pkgSet.rekernel;
              localSystem = system;
              kitDir = pkgSet.sysroot;
              linkMode = "standalone";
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

          mkRustWasm64 = import ./nix/mkRustWasm64.nix {
            inherit pkgs;
            rekernel = pkgSet.rekernel;
            sysroot = pkgSet.sysroot;
            targetSpec = ./examples/codex-wasm64/wasm64-unknown-linux-musl.json;
            patchesDir = ./examples/codex-wasm64/patches;
          };

          mkGuestTools = { kitDir, wasmLd ? null, clang ? null, llvmBin ? null }:
            let
              llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
              clangBin = if clang != null then "${clang}" else "${llvmPkgs.clang-unwrapped}/bin/clang";
              wasmLdArg = if wasmLd != null then "${wasmLd}" else "";
              defaultWasmLd = "${llvmPkgs.lld}/bin/wasm-ld";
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
                if [ -n "${wasmLdArg}" ]; then
                  WASM_LD="${wasmLdArg}"
                elif [ -x "${kitDir}/bin/wasm-ld" ]; then
                  WASM_LD="${kitDir}/bin/wasm-ld"
                else
                  WASM_LD="${defaultWasmLd}"
                fi
                CLANG_RES="$("${clangBin}" -print-resource-dir)"
                CFLAGS="--target=wasm64-unknown-unknown -nostdinc -isystem ${sysroot}/include -isystem ${kitDir}/uapi-headers/include -isystem $CLANG_RES/include -matomics -mbulk-memory -msimd128 -mtail-call -mextended-const -mexception-handling -mllvm -wasm-enable-sjlj -mllvm -wasm-use-legacy-eh=false -O2 -D_GNU_SOURCE -D__linux__=1 -D__unix__=1"
                LDFLAGS="-mwasm64 --no-entry --shared-memory --max-memory=2147483648 --import-memory --export-table --allow-undefined --gc-sections --strip-all --no-check-features --export=_rk_init --export=_rk_exit --export=__stack_pointer --export=__main_argc_argv -L${sysroot}/lib"

                if [ -f "${sysroot}/lib/wasm64_crt0.o" ]; then
                  CRT0="${sysroot}/lib/wasm64_crt0.o"
                else
                  "${clangBin}" $CFLAGS -c "${./runtime/wasm64_crt0.c}" -o "$TMPDIR/build/crt0.o"
                  CRT0="$TMPDIR/build/crt0.o"
                fi
                LIBRT=""
                if [ -f "${sysroot}/lib/libcompiler_rt.a" ]; then
                  LIBRT="${sysroot}/lib/libcompiler_rt.a"
                fi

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
                "$WASM_LD" $LDFLAGS "$CRT0" "$TMPDIR/build/kwbox.o" "${sysroot}/lib/libc.a" $LIBRT -o "$out/bin/kwbox"

                # kwwasi (wasm32-wasip1 host offload executor)
                "${clangBin}" $CFLAGS -c "${unkernel}/guest/src/kwwasi.c" -o "$TMPDIR/build/kwwasi.o"
                "$WASM_LD" $LDFLAGS "$CRT0" "$TMPDIR/build/kwwasi.o" "${sysroot}/lib/libc.a" $LIBRT -o "$out/bin/kwwasi"

                # kwjs (host-JS / Node.js Worker executor)
                "${clangBin}" $CFLAGS -DRK_BROWSER_WASM64 -c "${unkernel}/guest/src/kwjs.c" -o "$TMPDIR/build/kwjs.o"
                "$WASM_LD" $LDFLAGS "$CRT0" "$TMPDIR/build/kwjs.o" "${sysroot}/lib/libc.a" $LIBRT -o "$out/bin/kwjs"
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
