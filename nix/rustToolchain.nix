# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# The Rust that wasm64 programs are built with: the official binaries of one release, and the
# source of its std, which is patched and built for wasm64 (mkRustWasm64.nix). They are pinned
# here, not taken from nixpkgs, because the patches are for this version of std and nixpkgs
# gets a release weeks later.
#
# To update: `version`, the hashes (of `rust` and `rust-src` in
# https://static.rust-lang.org/dist/channel-rust-VERSION.toml), and the `rust-std` and `libc`
# patches (examples/codex-wasm64/README.md).
{ pkgs }:
let
  version = "1.101.0";

  # nixpkgs' packaging of the binaries that it builds its own Rust with.
  prebuilt = pkgs.callPackage "${pkgs.path}/pkgs/development/compilers/rust/bootstrap.nix" {
    inherit version;
    hashes = {
      x86_64-unknown-linux-gnu = "1b475e3379079ae73240afe6dac0bef2c2319a8d999cd5a8f7eea708b59168fd";
      aarch64-unknown-linux-gnu = "d0f91aacd377d8f16d4b8eb6bb22e82bba763ac55764bcce113c94c10704e4f7";
      x86_64-apple-darwin = "3da994617efc98c3c440257e1791ef0cce94c7eac314d5e6bdadcaa8baa1be49";
      aarch64-apple-darwin = "14542a187258f8635fb61a0b37efed2df5b02026fe1fa09f35be7e2187c694b4";
    };
  };
in
{
  inherit version;
  inherit (prebuilt) rustc cargo;

  rustPlatform = pkgs.makeRustPlatform { inherit (prebuilt) rustc cargo; };

  # `library/` of the Rust source, with the crates that std depends on in `vendor/`.
  libSrc = pkgs.stdenvNoCC.mkDerivation {
    pname = "rust-lib-src";
    inherit version;
    src = pkgs.fetchurl {
      url = "https://static.rust-lang.org/dist/rust-src-${version}.tar.xz";
      hash = "sha256-Owen3q1CSl8h7YoJ5bZUcYDbk08SNria081yot9nclY=";
    };
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      cp -r rust-src/lib/rustlib/src/rust/library "$out"
    '';
  };
}
