# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Hermetic Nix builder for pure-Wasm64 Linux (wasm64-unknown-linux-musl) Rust
# binaries using the pinned Rust release of rustToolchain.nix + its std, patched + vendored
# Cargo dependencies (`fetchCargoVendor`) + the `rekernel _toolchain` linker. The result
# is a program that a guest in the browser runs from a file, or with another `linkMode` an
# object for `rekernel seal`.
# Zero network access, zero rustup, zero ~/.cargo leakage inside the Nix sandbox.
{
  pkgs,
  # `rekernel-toolchain`, the compiler driver.
  driver,
  sysroot,
  targetSpec,
  patchesDir,
}:
let
  lib = pkgs.lib;
  rust = import ./rustToolchain.nix { inherit pkgs; };
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  clangBin = "${llvmPkgs.clang-unwrapped}/bin/clang";
  llvmBin = "${llvmPkgs.llvm}/bin";
  wasmLdBin = "${llvmPkgs.lld}/bin/wasm-ld";
in
{
  pname,
  version,
  src,
  # Of the dependencies that the lock file of the patched source names.
  cargoHash,
  cargoRoot ? ".",
  cargoBuildFlags ? [ ],
  bins ? [ pname ],
  binSymlinks ? { },
  optLevel ? "s",
  lto ? "thin",
  linkMode ? "program",
  # Whether it calls `fork()`, for which it has to have nearly all of its functions twice. Rust's `Command` does not.
  forks ? false,
  # Applied to `src`, in this order.
  patches ? [ ],
  extraNativeBuildInputs ? [ ],
  env ? { },
}:
let
  cargoVendor = rust.rustPlatform.fetchCargoVendor {
    inherit pname version src patches cargoRoot;
    hash = cargoHash;
  };
  rustflags = [
    # The musl of the sysroot is newer than what the libc crate assumes without being told. Its
    # versions want to be told differently: from 0.2.190, 0.2.189, and older (RUST_LIBC_UNSTABLE_MUSL_V1_2_3).
    "--cfg=libc_unstable_musl_v1_2"
    "--cfg=libc_unstable_musl_v1_2_3"
  ] ++ lib.optional (!forks) "-Clink-arg=-Wl,--wrap=fork";
in
pkgs.stdenv.mkDerivation {
  inherit pname version src patches env;

  nativeBuildInputs = extraNativeBuildInputs ++ [
    rust.rustc
    rust.cargo
    pkgs.python3
    pkgs.patch
    driver
    llvmPkgs.clang-unwrapped
    llvmPkgs.lld
    llvmPkgs.llvm
  ];

  dontConfigure = true;
  dontPatchELF = true;
  dontStrip = true;

  buildPhase = ''
    runHook preBuild

    WORK="$TMPDIR/wasm64-rust"
    mkdir -p "$WORK/bin" "$WORK/rust-std" "$WORK/vendor"

    # 1. Create wasm64-unknown-linux-musl cc/ar shims backed by rekernel _toolchain.
    cat > "$WORK/bin/wasm64-cc" <<EOF
#!${pkgs.runtimeShell}
export REKERNEL_KIT="${sysroot}"
export REKERNEL_WASM_LD="${wasmLdBin}"
export REKERNEL_WASM_CLANG="${clangBin}"
export REKERNEL_LLVM_BIN="${llvmBin}"
export REKERNEL_LINK_MODE="${linkMode}"
exec "${driver}/bin/rekernel-toolchain" cc "\$@"
EOF
    cat > "$WORK/bin/wasm64-ar" <<EOF
#!${pkgs.runtimeShell}
export REKERNEL_KIT="${sysroot}"
export REKERNEL_LLVM_BIN="${llvmBin}"
exec "${driver}/bin/rekernel-toolchain" ar "\$@"
EOF
    chmod +x "$WORK/bin/wasm64-cc" "$WORK/bin/wasm64-ar"
    ln -sf wasm64-cc "$WORK/bin/rekernel-wasm64-cc"
    ln -sf wasm64-ar "$WORK/bin/rekernel-wasm64-ar"
    export PATH="$WORK/bin:$PATH"

    # 2. Prepare writable, patched rust-std.
    cp -r "${rust.libSrc}/." "$WORK/rust-std/"
    chmod -R u+w "$WORK/rust-std"
    for p in "${patchesDir}/rust-std/"*.patch; do
      [ -f "$p" ] || continue
      patch -d "$WORK/rust-std" -p1 --fuzz=0 < "$p"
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

# Patch the crates that have a queue of patches: libc for every version of it (the app's and
# rust-std's), zlib-rs-0.5 for the 0.5 versions of zlib-rs.
for queue in sorted(os.listdir(patches_dir)):
    if queue in ("codex", "rust-std", "rustix", "backtrace"):
        continue  # not crates, or below
    for d in sorted(glob.glob(os.path.join(vendor_dir, "*"))):
        if not re.match(re.escape(queue) + r"[-.][0-9]", os.path.basename(d)):
            continue
        for p in sorted(glob.glob(os.path.join(patches_dir, queue, "*.patch"))):
            if subprocess.run(["patch", "-d", d, "-p1", "--fuzz=0", "--forward"], stdin=open(p, "rb")).returncode != 0:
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
$(sed "s|@vendor@|$WORK/vendor|g" "$WORK/vendor/.cargo/config.toml")

[target.wasm64-unknown-linux-musl]
linker = "$WORK/bin/wasm64-cc"
ar = "$WORK/bin/wasm64-ar"
rustflags = ${builtins.toJSON rustflags}
EOF

    export CC_wasm64_unknown_linux_musl="$WORK/bin/wasm64-cc"
    export AR_wasm64_unknown_linux_musl="$WORK/bin/wasm64-ar"
    export RANLIB_wasm64_unknown_linux_musl="${llvmBin}/llvm-ranlib"
    export RUSTC_BOOTSTRAP=1
    export RUST_LIBC_UNSTABLE_MUSL_V1_2_3=1
    export __CARGO_TESTS_ONLY_SRC_ROOT="$WORK/rust-std"
    export CARGO_HOME="$WORK/cargo-home"
    mkdir -p "$CARGO_HOME"

    cp "${targetSpec}" "$WORK/wasm64-unknown-linux-musl.json"

    (
      cd "${cargoRoot}"
      cargo build \
        -j "$NIX_BUILD_CORES" \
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
