# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for zero-patch Go `wasm32-wasip1` (`GOOS=wasip1 GOARCH=wasm`)
# CLI tools (e.g. `microsoft/typescript-go` `tsgo.wasm`) executed via `kwwasi`.
{
  pkgs,
}:
{
  pname,
  version ? "0.1.0",
  src,
  vendorHash,
  subPackages ? [ "." ],
  outName ? "${pname}.wasm",
  ldflags ? [ "-s" "-w" ],
  go ? pkgs.go,
  extraBuildArgs ? { },
}:
(pkgs.buildGoModule.override { inherit go; }) ({
  inherit pname version src vendorHash subPackages ldflags;
  env = {
    GOOS = "wasip1";
    GOARCH = "wasm";
    CGO_ENABLED = "0";
  };
  doCheck = false;
  dontStrip = true;
  dontPatchELF = true;
  postInstall = ''
    mkdir -p "$out/bin"
    for f in "$out/bin"/*; do
      if [ -f "$f" ] && [ "$(basename "$f")" != "${outName}" ]; then
        mv "$f" "$out/bin/${outName}"
        break
      fi
    done
  '';
} // extraBuildArgs)
