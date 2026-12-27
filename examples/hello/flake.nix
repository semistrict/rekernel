# SPDX-License-Identifier: GPL-2.0-or-later
# Minimal declarative pure-Wasm64 SMP Linux 7.3 unikernel.
#
# Build with:
#   REKERNEL_KIT=/path/to/unikernel-smp nix build --impure
{
  description = "Minimal hello unikernel built with rekernel";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rekernel.url = "path:../..";
  };

  outputs = { self, nixpkgs, rekernel }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" "x86_64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);
    in
    {
      packages = forAllSystems (system:
        let
          kitDir = builtins.getEnv "REKERNEL_KIT";
        in
        {
          default = rekernel.lib.${system}.mkUnikernel {
            name = "hello-unikernel";
            inherit kitDir;
            mode = "fused";
            apps = [
              { name = "hello"; path = ./hello.c; }
            ];
            env = {
              GREET_WHO = "nix-wasm64";
            };
            entrypoint = [ "/usr/bin/hello" ];
            memoryMiB = 128;
          };
        });
    };
}
