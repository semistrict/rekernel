# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for pure-Wasm64 SMP sandboxed Linux 7.4 unikernels.
#
# Example:
#   rekernel.lib.${system}.mkUnikernel {
#     name = "my-postgres";
#     kitDir = /path/to/unikernel-smp;
#     mode = "separate";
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
  kernelLld ? null,
  zig ? pkgs.zig,
}:
let
  lib = pkgs.lib;
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  lldPkg = if kernelLld != null then kernelLld else llvmPkgs.lld;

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
  deterministicFuel ? false,
  pgoProfile ? null,
  pgoWorkload ? null,
  pgoNativeBuildInputs ? [ ],
  # How the image has its programs: "fused" (as a part of the kernel) or "separate" (each with an address
  # space of its own, in which it can `fork()`).
  mode,
  # For "separate": the source or object of PID 1, in place of guest/init.c.
  init ? null,
  # Output target: "native" (wasm2c AOT executable/lib) or "web" (browser .wasm bundle, omits __uk_cow_start for browser SMP).
  target ? "native",
  emitWasmOnly ? false,
  emitLib ? false,
  wasmLd ? null,
  wasmClang ? null,
  hostCc ? null,
  extraSealFlags ? [ ],
}:
let
  isWeb = target == "web";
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
      inherit name memoryMiB entrypoint cmd cmdline snapshot snapshotDaxMiB mode;
      apps = normalizedApps;
      assets = assetList;
      env = envList;
      ports = map toString ports;
    }
    // lib.optionalAttrs (init != null) { init = "${init}"; }
    // lib.optionalAttrs (kitDirStr != null) { kitDir = kitDirStr; }
    // lib.optionalAttrs (kernelWasmStr != null) { kernelWasm = kernelWasmStr; }
    // lib.optionalAttrs (baseInitrdStr != null) { baseInitrd = baseInitrdStr; };

  specFile = pkgs.writeText "${name}-rekernel-spec.json" (builtins.toJSON specData);

  wasmClangBin = if wasmClang != null then "${wasmClang}" else "${llvmPkgs.clang-unwrapped}/bin/clang";
  wasmLdExplicit = if wasmLd != null then "${wasmLd}" else "";
  wasmLdFallback = "${lldPkg}/bin/wasm-ld";
  hostCcBin = if hostCc != null then "${hostCc}" else "${llvmPkgs.clang}/bin/clang";

  outTarget =
    if isWeb || emitWasmOnly then "$out/bin/${name}.wasm"
    else if emitLib then "$out/lib/lib${name}.a"
    else "$out/bin/${name}";

  sealCommonFlags =
    [
      "--spec" specFile
      "--opt" opt
      "--wasm-clang" wasmClangBin
    ]
    ++ lib.optionals isWeb [ "--target" "web" ]
    ++ lib.optionals (!isWeb) [
      "--wasm2c" "${wasm2c}/bin/wasm2c"
      "--cc" hostCcBin
    ]
    ++ lib.optionals (shards != null) [ "--shards" (toString shards) ]
    ++ lib.optional lto "--lto"
    ++ lib.optional strip "--strip"
    ++ lib.optional snapshot "--snapshot"
    ++ lib.optionals (snapshotDaxMiB > 0) [ "--snapshot-dax-mib" (toString snapshotDaxMiB) ]
    ++ lib.optional deterministicFuel "--deterministic-fuel"
    ++ lib.optional emitLib "--lib"
    ++ extraSealFlags;

  sealCommonStr = lib.concatMapStringsSep " " (x: lib.escapeShellArg (toString x)) sealCommonFlags;
  hasPgoWorkload = pgoWorkload != null && !emitWasmOnly && !isWeb;
in
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "0.1.0";
  dontUnpack = true;
  dontPatchELF = true;
  dontStrip = !strip;

  nativeBuildInputs =
    [ rekernel llvmPkgs.clang-unwrapped lldPkg ]
    ++ lib.optionals (!isWeb) [ wasm2c zig ]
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

    WASM_LD=${lib.escapeShellArg wasmLdExplicit}
    if [ -z "$WASM_LD" ]; then
      if [ -n ${lib.escapeShellArg (if kitDirStr != null then kitDirStr else "")} ] && [ -x ${lib.escapeShellArg (if kitDirStr != null then "${kitDirStr}/bin/wasm-ld" else "")} ]; then
        WASM_LD=${lib.escapeShellArg (if kitDirStr != null then "${kitDirStr}/bin/wasm-ld" else "")}
      else
        WASM_LD=${lib.escapeShellArg wasmLdFallback}
      fi
    fi

    ${if hasPgoWorkload then ''
      cat > "$TMPDIR/pgo-workload.sh" <<'REKERNEL_PGO_EOF'
      set -euo pipefail
      ${pgoWorkload}
      REKERNEL_PGO_EOF
      chmod +x "$TMPDIR/pgo-workload.sh"
      rekernel seal ${sealCommonStr} --wasm-ld "$WASM_LD" --pgo-cmd "$TMPDIR/pgo-workload.sh" -o "${outTarget}"
    '' else ''
      rekernel seal ${sealCommonStr} --wasm-ld "$WASM_LD" ${lib.optionalString (pgoProfile != null) "--pgo-use ${lib.escapeShellArg (toString pgoProfile)}"} -o "${outTarget}"
    ''}
    ${lib.optionalString emitLib ''mv "$out/lib/unkernel_w2c.h" "$out/include/unkernel_w2c.h"''}
    runHook postBuild
  '';

  installPhase = "true";
}
