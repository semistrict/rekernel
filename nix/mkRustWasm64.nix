# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Hermetic Nix builder for pure-Wasm64 Linux (wasm64-unknown-linux-musl) Rust
# binaries using `pkgs.rustc` + `pkgs.rustPlatform.rustLibSrc` + vendored Cargo
# dependencies (`fetchCargoVendor`) + `rekernel _toolchain` standalone linker.
# Zero network access, zero rustup, zero ~/.cargo leakage inside the Nix sandbox.
{
  pkgs,
  rekernel,
  sysroot,
  targetSpec,
  patchesDir,
}:
let
  lib = pkgs.lib;
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  clangBin = "${llvmPkgs.clang-unwrapped}/bin/clang";
  llvmBin = "${llvmPkgs.llvm}/bin";
  wasmLdBin = "${llvmPkgs.lld}/bin/wasm-ld";
in
{
  pname,
  version,
  src,
  cargoHash,
  cargoRoot ? ".",
  cargoBuildFlags ? [ ],
  bins ? [ pname ],
  binSymlinks ? { },
  optLevel ? "s",
  lto ? "thin",
  linkMode ? "standalone",
  postPatch ? "",
}:
let
  cargoVendor = pkgs.rustPlatform.fetchCargoVendor {
    inherit pname version src;
    sourceRoot = null;
    hash = cargoHash;
  };
in
pkgs.stdenv.mkDerivation {
  inherit pname version src;

  nativeBuildInputs = [
    pkgs.rustc
    pkgs.cargo
    pkgs.python3
    pkgs.patch
    rekernel
    llvmPkgs.clang-unwrapped
    llvmPkgs.lld
    llvmPkgs.llvm
  ];

  dontConfigure = true;
  dontPatchELF = true;
  dontStrip = true;

  postPatch = postPatch;

  buildPhase = ''
    runHook preBuild

    WORK="$TMPDIR/wasm64-rust"
    mkdir -p "$WORK/bin" "$WORK/rust-std" "$WORK/vendor"

    # 1. Create standalone wasm64-unknown-linux-musl cc/ar shims backed by rekernel _toolchain.
    cat > "$WORK/bin/wasm64-cc" <<EOF
#!${pkgs.runtimeShell}
export REKERNEL_KIT="${sysroot}"
export REKERNEL_WASM_LD="${wasmLdBin}"
export REKERNEL_WASM_CLANG="${clangBin}"
export REKERNEL_LLVM_BIN="${llvmBin}"
export REKERNEL_LINK_MODE="${linkMode}"
export REKERNEL_CRT0="${sysroot}/sysroot/lib/wasm64_crt0.o"
exec "${rekernel}/bin/rekernel" _toolchain cc "\$@"
EOF
    cat > "$WORK/bin/wasm64-ar" <<EOF
#!${pkgs.runtimeShell}
export REKERNEL_KIT="${sysroot}"
export REKERNEL_LLVM_BIN="${llvmBin}"
exec "${rekernel}/bin/rekernel" _toolchain ar "\$@"
EOF
    chmod +x "$WORK/bin/wasm64-cc" "$WORK/bin/wasm64-ar"
    ln -sf wasm64-cc "$WORK/bin/rekernel-wasm64-cc"
    ln -sf wasm64-ar "$WORK/bin/rekernel-wasm64-ar"
    export PATH="$WORK/bin:$PATH"

    # 2. Prepare writable, patched rust-std from nixpkgs' rustLibSrc.
    cp -r "${pkgs.rustPlatform.rustLibSrc}/." "$WORK/rust-std/"
    chmod -R u+w "$WORK/rust-std"
    for p in "${patchesDir}/rust-std/"*.patch; do
      [ -f "$p" ] || continue
      patch -d "$WORK/rust-std" -p1 < "$p"
    done

    # 3. Prepare writable vendored crates and apply wasm64 compatibility patches.
    cp -r "${cargoVendor}/." "$WORK/vendor/"
    chmod -R u+w "$WORK/vendor"

    CRATES_ROOT="$WORK/vendor"
    if [ -d "$WORK/vendor/source-registry-0" ]; then
      CRATES_ROOT="$WORK/vendor/source-registry-0"
    fi

    # Merge rust-std's bundled vendor crates (e.g. cfg-if, gimli, miniz_oxide, libc) so -Z build-std works 100% offline.
    if [ -d "$WORK/rust-std/vendor" ]; then
      for d in "$WORK/rust-std/vendor/"*; do
        [ -d "$d" ] || continue
        b="$(basename "$d")"
        if [ ! -e "$CRATES_ROOT/$b" ]; then
          cp -r "$d" "$CRATES_ROOT/$b"
          chmod -R u+w "$CRATES_ROOT/$b"
        fi
      done
    fi

    python3 - "$CRATES_ROOT" "$WORK/rust-std" "${patchesDir}" <<'PYEOF'
import glob, json, os, re, subprocess, sys

vendor_dir, rust_std_dir, patches_dir = sys.argv[1], sys.argv[2], sys.argv[3]

def clear_checksum(crate_dir):
    cs = os.path.join(crate_dir, ".cargo-checksum.json")
    if os.path.exists(cs):
        d = json.load(open(cs))
        d["files"] = {}
        json.dump(d, open(cs, "w"))

# Patch all vendored libc-* crates (both app's libc and rust-std's locked libc)
for d in sorted(glob.glob(os.path.join(vendor_dir, "libc-*"))):
    if not os.path.isdir(d):
        continue
    for p in sorted(glob.glob(os.path.join(patches_dir, "libc", "*.patch"))):
        subprocess.run(["patch", "-d", d, "-p1"], stdin=open(p, "rb"), check=True)
    clear_checksum(d)

# Patch linux-raw-sys-* crates
for d in sorted(glob.glob(os.path.join(vendor_dir, "linux-raw-sys-*"))):
    if not os.path.isdir(d):
        continue
    for p in sorted(glob.glob(os.path.join(patches_dir, "linux-raw-sys", "*.patch"))):
        rc = subprocess.run(["patch", "-d", d, "-p1", "--forward"], stdin=open(p, "rb")).returncode
        if rc != 0:
            raise SystemExit(f"failed to patch {d}")
    clear_checksum(d)

# Patch rustix-* crates (version-agnostic: add wasm64 to ioctl/linux.rs + guard statx_flags if present)
for d in sorted(glob.glob(os.path.join(vendor_dir, "rustix-*"))):
    if not os.path.isdir(d):
        continue
    ioctl = os.path.join(d, "src/ioctl/linux.rs")
    if os.path.isfile(ioctl):
        s = open(ioctl).read()
        if 'target_arch = "wasm64"' not in s and 'target_arch = "aarch64",' in s:
            s = s.replace('target_arch = "aarch64",', 'target_arch = "aarch64",\n    target_arch = "wasm64",', 1)
            open(ioctl, "w").write(s)
    c_rs = os.path.join(d, "src/backend/libc/c.rs")
    if os.path.isfile(c_rs):
        s = open(c_rs).read()
        if "mod statx_flags {" in s and '#[cfg(not(target_arch = "wasm64"))]' not in s:
            s = s.replace("mod statx_flags {", '#[cfg(not(target_arch = "wasm64"))]\nmod statx_flags {', 1)
            s = s.replace("pub(crate) use statx_flags::*;", '#[cfg(not(target_arch = "wasm64"))]\npub(crate) use statx_flags::*;', 1)
            open(c_rs, "w").write(s)
    clear_checksum(d)

# Patch backtrace-* crates (noop backend on wasm64)
for d in sorted(glob.glob(os.path.join(vendor_dir, "backtrace-*"))):
    if not os.path.isdir(d):
        continue
    bm = os.path.join(d, "src/backtrace/mod.rs")
    if os.path.isfile(bm):
        s = open(bm).read()
        if 'target_arch = "wasm64"' not in s and "if #[cfg(miri)] {" in s:
            s = s.replace(
                "if #[cfg(miri)] {",
                'if #[cfg(target_arch = "wasm64")] {\n        pub(crate) mod noop;\n        use self::noop::trace as trace_imp;\n        pub(crate) use self::noop::Frame as FrameImp;\n    } else if #[cfg(miri)] {',
                1,
            )
            open(bm, "w").write(s)
    clear_checksum(d)
PYEOF

    # 4. Write offline Cargo config pointing at vendored sources & wasm64 linker.
    cat > "$WORK/cargo-config.toml" <<EOF
[source.crates-io]
replace-with = "vendored-sources"

[source.vendored-sources]
directory = "$CRATES_ROOT"

[target.wasm64-unknown-linux-musl]
linker = "$WORK/bin/wasm64-cc"
ar = "$WORK/bin/wasm64-ar"
EOF

    export CC_wasm64_unknown_linux_musl="$WORK/bin/wasm64-cc"
    export AR_wasm64_unknown_linux_musl="$WORK/bin/wasm64-ar"
    export RUSTC_BOOTSTRAP=1
    export __CARGO_TESTS_ONLY_SRC_ROOT="$WORK/rust-std"
    export CARGO_HOME="$WORK/cargo-home"
    mkdir -p "$CARGO_HOME"

    cp "${targetSpec}" "$WORK/wasm64-unknown-linux-musl.json"

    (
      cd "${cargoRoot}"
      cargo build \
        --offline \
        --release \
        --config "$WORK/cargo-config.toml" \
        --config 'profile.release.debug=0' \
        --config 'profile.release.opt-level="${optLevel}"' \
        --config 'profile.release.lto="${lto}"' \
        --target "$WORK/wasm64-unknown-linux-musl.json" \
        -Z json-target-spec \
        -Z build-std=core,alloc,std,panic_abort \
        ${lib.escapeShellArgs cargoBuildFlags}
    )

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin"
    TARGET_OUT="${cargoRoot}/target/wasm64-unknown-linux-musl/release"
    for b in ${lib.concatMapStringsSep " " lib.escapeShellArg bins}; do
      cp "$TARGET_OUT/$b" "$out/bin/$b"
      chmod 0755 "$out/bin/$b"
    done
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (linkName: target: ''
      ln -sf ${lib.escapeShellArg target} "$out/bin/${linkName}"
    '') binSymlinks)}
    runHook postInstall
  '';
}
