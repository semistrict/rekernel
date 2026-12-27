# SPDX-License-Identifier: GPL-2.0-or-later
# Example: declarative multi-process SMP PostgreSQL 17 pure-Wasm64 unikernel.
#
# Build with:
#   REKERNEL_KIT=/path/to/unikernel-smp nix build --impure
{
  description = "Pure-Wasm64 SMP PostgreSQL 17 unikernel built with rekernel";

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
          pkgs = nixpkgs.legacyPackages.${system};
          kitDir = builtins.getEnv "REKERNEL_KIT";
          pkgsWasm64 = rekernel.lib.${system}.mkUnikernelPkgs {
            inherit kitDir;
          };
          pg = pkgsWasm64.postgresql_17;
          emptyLib = pkgs.runCommand "postgres-empty-lib" { } ''mkdir -p "$out"'';
        in
        {
          default = rekernel.lib.${system}.mkUnikernel {
            name = "postgres-unikernel";
            inherit kitDir;
            mode = "separate";
            apps = [
              { name = "postgres"; pkg = pg; bin = "postgres"; }
              { name = "initdb";   pkg = pg; bin = "initdb"; }
            ];
            assets = {
              "/usr/share/postgresql" = "${pg}/share/postgresql";
              # postgres opens its relocatable pkglibdir (/usr/lib) on startup.
              "/usr/lib" = emptyLib;
            };
            env = {
              PGDATA = "/var/lib/postgresql/data";
            };
            ports = [ "5432:5432" ];
            entrypoint = [ "/usr/bin/postgres" ];
            cmd = [ "-D" "/var/lib/postgresql/data" ];
            memoryMiB = 512;
          };
        });
    };
}
