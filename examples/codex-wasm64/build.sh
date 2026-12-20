#!/usr/bin/env bash
# Reproducible builder for pure-wasm64 codex-app-server (zero ARM emulator, zero V8).
#
# Prepares upstream sources, applies every patch queue via git-am (`patches.sh`),
# compiles codex-app-server for wasm64-unknown-linux-musl, and seals a pure-wasm64
# browser unikernel via `rekernel seal --target web`.
#
# Usage:
#   examples/codex-wasm64/build.sh [--workdir DIR] [--out FILE] [--opt-level s|z|2] [--lto thin|false]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PATCHES="$SCRIPT_DIR/patches.sh"

WORKDIR="${CODEX_WASM64_WORKDIR:-/tmp/codex-wasm64-work}"
OUT_WASM="${CODEX_WASM64_OUT:-$WORKDIR/codex-unikernel.wasm}"
OPT_LEVEL="${CODEX_WASM64_OPT_LEVEL:-s}"
LTO_MODE="${CODEX_WASM64_LTO:-thin}"
KIT_DIR="${REKERNEL_KIT:-$HOME/.rekernel/kits/unikernel-smp}"
CODEX_REPO="${CODEX_REPO:-https://github.com/openai/codex.git}"
CODEX_REV="${CODEX_REV:-ad29dc1}"
RUST_TOOLCHAIN="${CODEX_RUST_TOOLCHAIN:-1.99.1}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --workdir)   WORKDIR="$2"; shift 2 ;;
        --out)       OUT_WASM="$2"; shift 2 ;;
        --opt-level) OPT_LEVEL="$2"; shift 2 ;;
        --lto)       LTO_MODE="$2"; shift 2 ;;
        --kit)       KIT_DIR="$2"; shift 2 ;;
        *)           echo "unknown option: $1" >&2; exit 1 ;;
    esac
done

REKERNEL_BIN="${REKERNEL_BIN:-$REPO_ROOT/zig-out/bin/rekernel}"
if [[ ! -x "$REKERNEL_BIN" ]]; then
    echo "build.sh: building rekernel CLI..."
    (cd "$REPO_ROOT" && zig build)
fi

LLVM_BIN="${REKERNEL_LLVM_BIN:-}"
if [[ -z "$LLVM_BIN" ]]; then
    for cand in /opt/homebrew/opt/llvm@22/bin /opt/homebrew/opt/llvm/bin /usr/lib/llvm-22/bin /usr/bin; do
        if [[ -x "$cand/clang" && -x "$cand/llvm-ar" ]]; then
            LLVM_BIN="$cand"
            break
        fi
    done
fi
if [[ -z "$LLVM_BIN" ]]; then
    echo "build.sh: cannot find LLVM 22 bin directory (set REKERNEL_LLVM_BIN)" >&2
    exit 1
fi

mkdir -p "$WORKDIR"

# 1. Clone and patch openai/codex
CODEX_SRC="$WORKDIR/codex"
if [[ ! -d "$CODEX_SRC/.git" ]]; then
    echo "build.sh: cloning openai/codex ($CODEX_REV)..."
    git clone --depth 1 "$CODEX_REPO" "$CODEX_SRC"
    git -C "$CODEX_SRC" tag -f upstream HEAD
    "$PATCHES" apply codex "$CODEX_SRC"
fi

# 2. Prepare patched Rust std library
RUST_SYSROOT="$(rustc "+$RUST_TOOLCHAIN" --print sysroot)"
RUST_SRC_ORIG="$RUST_SYSROOT/lib/rustlib/src/rust/library"
if [[ ! -d "$RUST_SRC_ORIG" ]]; then
    echo "build.sh: installing rust-src for toolchain $RUST_TOOLCHAIN..."
    rustup component add rust-src --toolchain "$RUST_TOOLCHAIN"
fi

RUST_STD_DIR="$WORKDIR/rust-std/library"
if [[ ! -d "$RUST_STD_DIR/.git" ]]; then
    echo "build.sh: preparing patched rust-std..."
    mkdir -p "$WORKDIR/rust-std"
    cp -R "$RUST_SRC_ORIG" "$RUST_STD_DIR"
    "$PATCHES" apply rust-std "$RUST_STD_DIR"
fi

# 3. Fetch upstream crates.io sources and apply crate patch queues
echo "build.sh: fetching cargo dependencies..."
(cd "$CODEX_SRC/codex-rs" && cargo "+$RUST_TOOLCHAIN" fetch --quiet || true)

CARGO_REG="$(ls -d "$HOME/.cargo/registry/src"/index.crates.io-* | head -n 1)"
CRATES_DIR="$WORKDIR/crates"
mkdir -p "$CRATES_DIR"

prepare_crate() {
    local queue="$1" crate_dir="$2"
    local dst="$CRATES_DIR/$queue"
    if [[ ! -d "$dst/.git" ]]; then
        if [[ ! -d "$CARGO_REG/$crate_dir" ]]; then
            echo "build.sh: crate not found in Cargo registry: $CARGO_REG/$crate_dir" >&2
            exit 1
        fi
        cp -R "$CARGO_REG/$crate_dir" "$dst"
        "$PATCHES" apply "$queue" "$dst"
    fi
}

prepare_crate libc          libc-0.2.191
prepare_crate linux-raw-sys linux-raw-sys-0.12.1
prepare_crate rustix        rustix-1.1.4
prepare_crate zlib-rs-0.5   zlib-rs-0.5.5
prepare_crate zlib-rs-0.6   zlib-rs-0.6.3
prepare_crate aws-lc-sys    aws-lc-sys-0.45.0
prepare_crate backtrace     backtrace-0.3.76

# Point rust-std's libc dependency at our patched libc (needed for -Z build-std)
for toml in std unwind panic_unwind panic_abort backtrace std_detect; do
    f="$RUST_STD_DIR/$toml/Cargo.toml"
    if [[ -f "$f" ]] && ! grep -q "$CRATES_DIR/libc" "$f"; then
        python3 - "$f" "$CRATES_DIR/libc" <<'PY'
import re, sys
p, libc_path = sys.argv[1], sys.argv[2]
s = open(p).read()
s2 = re.sub(r'libc\s*=\s*\{', f'libc = {{ path = "{libc_path}", ', s, count=1)
open(p, "w").write(s2)
PY
    fi
done

# 4. Generate path-agnostic Cargo config with [patch.crates-io]
CARGO_CFG="$WORKDIR/cargo-config.toml"
cat > "$CARGO_CFG" <<EOF
[patch.crates-io]
libc = { path = "$CRATES_DIR/libc" }
linux-raw-sys = { path = "$CRATES_DIR/linux-raw-sys" }
rustix = { path = "$CRATES_DIR/rustix" }
zlib-rs-05 = { package = "zlib-rs", path = "$CRATES_DIR/zlib-rs-0.5" }
zlib-rs = { path = "$CRATES_DIR/zlib-rs-0.6" }
aws-lc-sys = { path = "$CRATES_DIR/aws-lc-sys" }
backtrace = { path = "$CRATES_DIR/backtrace" }

[target.wasm64-unknown-linux-musl]
linker = "$SCRIPT_DIR/bin/rekernel-wasm64-cc"
ar = "$SCRIPT_DIR/bin/rekernel-wasm64-ar"
EOF

# 5. Compile codex-app-server as pure wasm64-unknown-linux-musl
export PATH="$SCRIPT_DIR/bin:$PATH"
export REKERNEL_BIN="$REKERNEL_BIN"
export REKERNEL_KIT="$KIT_DIR"
export REKERNEL_LLVM_BIN="$LLVM_BIN"
export REKERNEL_WASM_CLANG="$LLVM_BIN/clang"
export REKERNEL_WASM_LD="$KIT_DIR/bin/wasm-ld"
export CC_wasm64_unknown_linux_musl="$SCRIPT_DIR/bin/rekernel-wasm64-cc"
export AR_wasm64_unknown_linux_musl="$SCRIPT_DIR/bin/rekernel-wasm64-ar"
export CMAKE_AR="$LLVM_BIN/llvm-ar"
export CMAKE_RANLIB="$LLVM_BIN/llvm-ranlib"
export RUSTC_BOOTSTRAP=1
export __CARGO_TESTS_ONLY_SRC_ROOT="$RUST_STD_DIR"
export AWS_LC_SYS_CMAKE_BUILDER=1

echo "build.sh: compiling codex (wasm64-unknown-linux-musl, opt-level=$OPT_LEVEL, lto=$LTO_MODE)..."
(
    cd "$CODEX_SRC/codex-rs"
    cargo "+$RUST_TOOLCHAIN" build \
        --release \
        --config "$CARGO_CFG" \
        --config 'profile.release.debug=0' \
        --config "profile.release.opt-level=\"$OPT_LEVEL\"" \
        --config "profile.release.lto=\"$LTO_MODE\"" \
        --target "$SCRIPT_DIR/wasm64-unknown-linux-musl.json" \
        -Z json-target-spec \
        -Z build-std=core,alloc,std,panic_abort \
        -p codex-cli \
        --bin codex
)

APP_OBJ="$CODEX_SRC/codex-rs/target/wasm64-unknown-linux-musl/release/codex"
echo "build.sh: built relocatable wasm64 object: $(du -h "$APP_OBJ" | awk '{print $1}')"

# 6. Seal pure-wasm64 browser unikernel (zero ARM emulator)
mkdir -p "$(dirname "$OUT_WASM")"
"$REKERNEL_BIN" seal \
    --kit "$KIT_DIR" \
    --target web \
    --app "/usr/bin/codex=$APP_OBJ" \
    --entrypoint /usr/bin/codex \
    --cmd --version \
    -o "$OUT_WASM"

echo "build.sh: sealed pure-wasm64 unikernel -> $OUT_WASM ($(du -h "$OUT_WASM" | awk '{print $1}'))"
