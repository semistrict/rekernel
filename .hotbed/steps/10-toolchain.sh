#!/usr/bin/env bash
set -eo pipefail

# Ensure Zig 0.17.1 is installed into $HOTBED_BIN (idempotent across Linux & macOS).
ZIG_VER="0.17.1"
mkdir -p "${HOTBED_BIN:-$HOME/.local/bin}"
BIN_DIR="${HOTBED_BIN:-$HOME/.local/bin}"

if ! command -v zig >/dev/null 2>&1 || ! zig version 2>/dev/null | grep -q "^${ZIG_VER}"; then
  OS="$(uname -s)"
  ARCH="$(uname -m)"
  case "${OS}-${ARCH}" in
    Linux-x86_64)  ZIG_SLUG="zig-x86_64-linux-${ZIG_VER}" ;;
    Linux-aarch64) ZIG_SLUG="zig-aarch64-linux-${ZIG_VER}" ;;
    Darwin-arm64)  ZIG_SLUG="zig-aarch64-macos-${ZIG_VER}" ;;
    Darwin-x86_64) ZIG_SLUG="zig-x86_64-macos-${ZIG_VER}" ;;
    *) echo "Unsupported host ${OS}-${ARCH}" >&2; exit 1 ;;
  esac
  ZIG_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/zig-${ZIG_VER}"
  if [ ! -x "${ZIG_DIR}/zig" ]; then
    TMP_TAR="$(mktemp)"
    curl -fsSL "https://ziglang.org/download/${ZIG_VER}/${ZIG_SLUG}.tar.xz" -o "$TMP_TAR"
    rm -rf "$ZIG_DIR"
    mkdir -p "$ZIG_DIR"
    tar -xJf "$TMP_TAR" -C "$ZIG_DIR" --strip-components=1
    rm -f "$TMP_TAR"
  fi
  ln -sf "${ZIG_DIR}/zig" "${BIN_DIR}/zig"
fi

if [ "$(uname -s)" = "Linux" ]; then
  MISSING=()
  for pkg in cmake ninja-build clang lld python3; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      MISSING+=("$pkg")
    fi
  done
  if [ "${#MISSING[@]}" -gt 0 ] && command -v sudo >/dev/null 2>&1; then
    sudo apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${MISSING[@]}"
  fi
fi
