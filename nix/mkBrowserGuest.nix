# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for a browser-hosted pure-Wasm64 Linux 7.4 guest.
#
# Produces a combined output directory with:
#   - `$out/kernel.wasm`       — `--target web` Linux 7.4 SMP browser kernel with `init` fused in
#                                (uses rekernel's standard Linux 7.4 kernelKit by default when
#                                neither `kitDir` nor `linuxSrc` is given; omit with `buildKernel = false`)
#   - `$out/tools.kwsparse.gz` — gzipped KWSPARS1 sparse ext4 tools disk for OPFS caching
#   - `$out/tools.img`         — raw sparse ext4 tools disk (for local Node tests / debugfs)
#
# Also exposes `.kernel`, `.kernelKit`, and `.toolsDisk` via `passthru` so either artifact can be built standalone.
#
# Example (from a downstream flake with `rekernel` as an input):
#
#   guest = rekernel.lib.${system}.mkBrowserGuest {
#     name = "my-browser-guest";
#     init = ./guest/init.c;
#     programs = p: [
#       p.gnuBash
#       p.coreutils
#       p.gnugrep
#       p.gnused
#       p.git
#       p.python
#       p.codex
#       p.guestTools
#     ];
#     setuidPrograms = {
#       sudo = ./guest/sudo.c;
#     };
#     extraFiles = {
#       "/etc/ssl/certs/ca-certificates.crt" = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
#     };
#   };
{
  pkgs,
  distroPackages,
  sysroot,
  defaultKernelKit,
  mkKernelKit,
  mkUnikernel,
  mkBrowserToolsDisk,
  guestSrc,
}:
let
  lib = pkgs.lib;

  compileGuestC = progName: src:
    if lib.isDerivation src then
      src
    else if lib.hasSuffix ".c" (toString src) then
      distroPackages.stdenv.mkDerivation {
        pname = "rekernel-guest-${progName}";
        version = "1.0.0";
        dontUnpack = true;
        buildPhase = ''
          runHook preBuild
          $CC -O2 -Wall -Werror -D_GNU_SOURCE ${lib.escapeShellArg "${src}"} -o ${lib.escapeShellArg progName}
          runHook postBuild
        '';
        installPhase = ''
          runHook preInstall
          mkdir -p "$out/bin"
          cp ${lib.escapeShellArg progName} "$out/bin/"
          runHook postInstall
        '';
      }
    else
      pkgs.runCommand "rekernel-guest-${progName}" { } ''
        mkdir -p "$out/bin"
        cp -L ${lib.escapeShellArg "${src}"} "$out/bin/${progName}"
        chmod 0755 "$out/bin/${progName}"
      '';
in
{
  name ? "rekernel-browser-guest",

  # Kernel inputs:
  # By default (`buildKernel = true`, `kitDir = null`, `linuxSrc = null`), rekernel builds and
  # reuses its standard Linux 7.4 kernelKit (with patched lld + fake-llvm + musl 1.2.6 sysroot).
  # Pass `kitDir` to reuse a prebuilt kit, `linuxSrc` / `extraKernel*` to customize the kernel,
  # or `buildKernel = false` to build only the tools disk.
  buildKernel ? true,
  kitDir ? null,
  linuxSrc ? null,
  extraKernelPatches ? [ ],
  extraKernelConfig ? { },
  extraKernelConfigFragments ? [ ],
  kernelLlvmBinDir ? null,
  kernelFakeLlvmDir ? null,
  kernelPostPatch ? "",

  # PID 1 init source (`.c`, `.zig`, `.o`, or derivation) linked into the `--target web` kernel.
  # Defaults to unkernel's `guest/src/rk_browser_init.c`.
  init ? "${guestSrc}/rk_browser_init.c",
  # Optional additional fused apps linked into the kernel alongside `init`.
  initApps ? [ ],
  # Optional files embedded into the kernel's CPIO initramfs.
  initAssets ? { },
  cmdline ? "console=hvc0 quiet",
  memoryMiB ? 128,
  opt ? "O3",
  extraSealFlags ? [ ],

  # Tools disk inputs:
  # List of wasm64 packages OR function `p: [ p.gnuBash p.python p.codex p.guestTools ... ]`
  # receiving `rekernel.legacyPackages.${system}` (every distroPkg + `python`, `codex`, `guestTools`).
  programs ? (p: p.gnuUserlandPackages ++ [ p.codex p.guestTools ]),
  # Attrset of setuid-root programs (`{ sudo = ./sudo.c; }`). Compiled with `mkDistroPkgs` (`pic-mmu`)
  # when given a `.c` file, installed to `/bin/<name>`, and stamped uid=0, gid=0, mode=04755 via debugfs.
  setuidPrograms ? { },
  # Attrset of regular (non-setuid) custom C/binary programs installed to `/bin/<name>`.
  customPrograms ? { },
  # Additional paths inside the ext4 image to stamp as setuid-root (uid 0, gid 0, mode 04755).
  setuidPaths ? [ ],
  sizeMiB ? 896,
  label ? "rktools",
  mountPoint ? "/opt/w64",
  wasiPrograms ? { },
  jsTools ? { },
  extraFiles ? {
    "/etc/ssl/certs/ca-certificates.crt" = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  },
  extraCommands ? "",
}:
let
  resolvedPrograms =
    if builtins.isFunction programs then programs distroPackages else programs;

  compiledSetuid = lib.mapAttrsToList compileGuestC setuidPrograms;
  compiledCustom = lib.mapAttrsToList compileGuestC customPrograms;
  allSetuidPaths =
    (map (n: "/bin/${n}") (builtins.attrNames setuidPrograms))
    ++ setuidPaths;

  toolsDisk = mkBrowserToolsDisk {
    name = "${name}-tools";
    inherit sizeMiB label mountPoint wasiPrograms jsTools extraFiles extraCommands;
    wasm64Packages = resolvedPrograms ++ compiledCustom ++ compiledSetuid;
    setuidPaths = allSetuidPaths;
  };

  hasKernel = buildKernel;

  hasCustomKernelKit =
    linuxSrc != null
    || extraKernelPatches != [ ]
    || extraKernelConfig != { }
    || extraKernelConfigFragments != [ ]
    || kernelLlvmBinDir != null
    || kernelFakeLlvmDir != null
    || kernelPostPatch != "";

  effectiveKitDir =
    if !hasKernel then
      null
    else if kitDir != null then
      kitDir
    else if !hasCustomKernelKit then
      defaultKernelKit
    else
      mkKernelKit (
        {
          name = "${name}-kernel-kit";
          baseKitDir = sysroot;
          extraPatches = extraKernelPatches;
          extraConfig = extraKernelConfig;
          extraConfigFragments = extraKernelConfigFragments;
          llvmBinDir = kernelLlvmBinDir;
          postPatch = kernelPostPatch;
          pageSizes = [ 4 ];
        }
        // lib.optionalAttrs (linuxSrc != null) { inherit linuxSrc; }
        // lib.optionalAttrs (kernelFakeLlvmDir != null) { fakeLlvmDir = kernelFakeLlvmDir; }
      );

  kernel =
    if hasKernel then
      mkUnikernel {
        name = "${name}-kernel";
        target = "web";
        # The init is PID 1.
        fuse = "always";
        kitDir = effectiveKitDir;
        apps = [ { name = "init"; path = init; } ] ++ initApps;
        assets = initAssets;
        cmd = [ "init" ];
        inherit cmdline memoryMiB opt extraSealFlags;
      }
    else
      null;
in
pkgs.runCommand name
  {
    passthru =
      {
        inherit toolsDisk;
      }
      // lib.optionalAttrs hasKernel {
        inherit kernel;
        kernelKit = effectiveKitDir;
      };
  }
  ''
    mkdir -p "$out"
    ${lib.optionalString hasKernel ''
      ln -s "${kernel}/bin/${name}-kernel.wasm" "$out/kernel.wasm"
    ''}
    ln -s "${toolsDisk}/tools.kwsparse.gz" "$out/tools.kwsparse.gz"
    ln -s "${toolsDisk}/tools.img" "$out/tools.img"
  ''
