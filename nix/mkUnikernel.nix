# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for pure-Wasm64 SMP sandboxed Linux 7.3 unikernels.
#
# Example:
#   rekernel.lib.${system}.mkUnikernel {
#     name = "my-postgres";
#     kitDir = /path/to/unikernel-smp;
#     apps = [
#       { name = "postgres"; pkg = pkgsWasm64.postgresql_17; bin = "postgres"; }
#       { name = "initdb";   pkg = pkgsWasm64.postgresql_17; bin = "initdb"; }
#     ];
#     assets = {
#       "/usr/share/postgresql" = "${pkgsWasm64.postgresql_17}/share/postgresql";
#     };
#     env = { PGDATA = "/var/lib/postgresql/data"; };
#     ports = [ "5432:5432" ];
#     entrypoint = [ "/usr/bin/postgres" ];
#     cmd = [ "-D" "/var/lib/postgresql/data" ];
#     memoryMiB = 256;
#   }
{
  pkgs,
  rekernel,
  wasm2c,
  zig ? pkgs.zig,
}:
let
  lib = pkgs.lib;
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;

  normalizeApp = item:
    if builtins.isPath item || builtins.isString item then
      { path = "${item}"; }
    else if lib.isDerivation item then
      let
        appName = item.meta.mainProgram or item.pname or item.name;
      in
      {
        name = appName;
        guestPath = "/usr/bin/${appName}";
        path = "${lib.getBin item}/bin/${appName}";
      }
    else if item ? pkg then
      let
        binName = item.bin or item.name or item.pkg.meta.mainProgram or item.pkg.pname or item.pkg.name;
        appName = item.name or binName;
      in
      {
        name = appName;
        guestPath = item.guestPath or "/usr/bin/${appName}";
        path = "${lib.getBin item.pkg}/bin/${binName}";
      }
    else
      {
        name = item.name or null;
        guestPath = item.guestPath or (if item ? name then "/usr/bin/${item.name}" else null);
        path = "${item.path}";
      };
in
{
  name,
  kitDir ? null,
  kernelWasm ? null,
  baseInitrd ? null,
  apps ? [ ],
  assets ? { },
  env ? { },
  ports ? [ ],
  entrypoint ? [ ],
  cmd ? [ ],
  cmdline ? "console=hvc0 quiet",
  memoryMiB ? 128,
  opt ? "O3",
  shards ? null,
  lto ? false,
  strip ? false,
  snapshot ? false,
  snapshotDaxMiB ? 0,
  pgoProfile ? null,
  pgoWorkload ? null,
  pgoNativeBuildInputs ? [ ],
  emitWasmOnly ? false,
  emitLib ? false,
  wasmLd ? null,
  wasmClang ? null,
  hostCc ? null,
  extraSealFlags ? [ ],
}:
let
  normalizedApps = map normalizeApp apps;
  assetList = lib.mapAttrsToList (dest: src: {
    src = "${src}";
    inherit dest;
  }) assets;
  envList = lib.mapAttrsToList (key: value: {
    inherit key;
    value = toString value;
  }) env;

  kitDirStr = if kitDir != null then "${kitDir}" else null;
  kernelWasmStr = if kernelWasm != null then "${kernelWasm}" else null;
  baseInitrdStr = if baseInitrd != null then "${baseInitrd}" else null;

  specData =
    {
      inherit name memoryMiB entrypoint cmd cmdline snapshot snapshotDaxMiB;
      apps = normalizedApps;
      assets = assetList;
      env = envList;
      ports = map toString ports;
    }
    // lib.optionalAttrs (kitDirStr != null) { kitDir = kitDirStr; }
    // lib.optionalAttrs (kernelWasmStr != null) { kernelWasm = kernelWasmStr; }
    // lib.optionalAttrs (baseInitrdStr != null) { baseInitrd = baseInitrdStr; };

  specFile = pkgs.writeText "${name}-rekernel-spec.json" (builtins.toJSON specData);

  wasmClangBin = if wasmClang != null then "${wasmClang}" else "${llvmPkgs.clang-unwrapped}/bin/clang";
  wasmLdBin =
    if wasmLd != null then "${wasmLd}"
    else if kitDirStr != null && builtins.pathExists "${kitDir}/bin/wasm-ld" then "${kitDirStr}/bin/wasm-ld"
    else "${llvmPkgs.lld}/bin/wasm-ld";
  hostCcBin = if hostCc != null then "${hostCc}" else "${llvmPkgs.clang}/bin/clang";

  outTarget =
    if emitWasmOnly then "$out/bin/${name}.wasm"
    else if emitLib then "$out/lib/lib${name}.a"
    else "$out/bin/${name}";

  sealCommonFlags =
    [
      "--spec" specFile
      "--opt" opt
      "--wasm2c" "${wasm2c}/bin/wasm2c"
      "--wasm-clang" wasmClangBin
      "--wasm-ld" wasmLdBin
      "--cc" hostCcBin
    ]
    ++ lib.optionals (shards != null) [ "--shards" (toString shards) ]
    ++ lib.optional lto "--lto"
    ++ lib.optional strip "--strip"
    ++ lib.optional snapshot "--snapshot"
    ++ lib.optionals (snapshotDaxMiB > 0) [ "--snapshot-dax-mib" (toString snapshotDaxMiB) ]
    ++ lib.optional emitLib "--lib"
    ++ extraSealFlags;

  sealCommonStr = lib.concatMapStringsSep " " (x: lib.escapeShellArg (toString x)) sealCommonFlags;
  hasPgoWorkload = pgoWorkload != null && !emitWasmOnly;
in
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "0.1.0";
  dontUnpack = true;
  dontPatchELF = true;
  dontStrip = !strip;

  nativeBuildInputs =
    [ rekernel wasm2c zig llvmPkgs.clang-unwrapped llvmPkgs.lld ]
    ++ lib.optional hasPgoWorkload llvmPkgs.llvm
    ++ pgoNativeBuildInputs;

  buildPhase = ''
    runHook preBuild
    mkdir -p "$out/bin" "$TMPDIR/zig-cache" "$TMPDIR/zig-local"
    ${lib.optionalString emitLib ''mkdir -p "$out/lib" "$out/include"''}
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
    export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
    export REKERNEL_ZIG="${zig}/bin/zig"
    export REKERNEL_SHARE_DIR="${rekernel}/share/rekernel"

    ${if hasPgoWorkload then ''
      mkdir -p "$TMPDIR/pgo-raw"
      rekernel seal ${sealCommonStr} --pgo-gen "$TMPDIR/pgo-raw" -o "$TMPDIR/pgo-gen-bin"
      export REKERNEL_PGO_BIN="$TMPDIR/pgo-gen-bin"
      export REKERNEL_PGO_DIR="$TMPDIR/pgo-raw"
      (
        ${pgoWorkload}
      )
      PGO_VALID=()
      for f in "$TMPDIR/pgo-raw"/*.profraw; do
        [ -s "$f" ] || continue
        if llvm-profdata show "$f" >/dev/null 2>&1; then
          PGO_VALID+=("$f")
        fi
      done
      llvm-profdata merge -o "$TMPDIR/pgo.profdata" "''${PGO_VALID[@]}"
      rekernel seal ${sealCommonStr} --pgo-use "$TMPDIR/pgo.profdata" -o "${outTarget}"
    '' else ''
      rekernel seal ${sealCommonStr} ${lib.optionalString (pgoProfile != null) "--pgo-use ${lib.escapeShellArg (toString pgoProfile)}"} -o "${outTarget}"
    ''}
    ${lib.optionalString emitLib ''
      if [ -f "$out/lib/unkernel_w2c.h" ]; then
        mv "$out/lib/unkernel_w2c.h" "$out/include/unkernel_w2c.h"
      fi
    ''}
    runHook postBuild
  '';

  installPhase = "true";
}
