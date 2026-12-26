# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for custom pure-Wasm64 SMP + XFS FS-DAX guest Linux 7.4
# kernel kits (`vmlinux.o` + optional sysroot/uctors copied from `baseKitDir`).
#
# Downstream projects can apply arbitrary guest kernel `.patch` files and Kconfig
# overrides without forking `rekernel`:
#
#   customKit = rekernel.lib.${system}.mkKernelKit {
#     name = "my-custom-kernel-kit";
#     linuxSrc = ./vendor/linux-wasm;        # Linux 7.4 tree with semistrict/unkernel base series applied (through CONFIG_KW_UNIKERNEL)
#     baseKitDir = ./vendor/unikernel-smp;   # optional: reuse sysroot/ and uctors.o
#     extraPatches = [
#       ./kernel-patches/0001-my-block-dev.patch
#       ./kernel-patches/0002-my-dax-driver.patch
#     ];
#     extraConfig = {
#       CONFIG_MY_CUSTOM_DRIVER = "y";
#     };
#     extraConfigFragments = [ ./kernel-patches/my.config ];
#   };
#
#   myApp = rekernel.lib.${system}.mkUnikernel {
#     name = "my-app";
#     kitDir = customKit;
#     apps = [ ... ];
#   };
{
  pkgs,
  # scripts/apply-kernel-patches.py, unkernel's kernel/patches/linux, kernel/tools/fake-llvm,
  # patched host lld (`mkKernelLld`), and default musl sysroot.
  applyPatches,
  kernelPatches,
  kernelLld,
  fakeLlvmSrc,
  defaultSysroot ? null,
}:
let
  lib = pkgs.lib;
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;

  defaultLinuxSrc = pkgs.fetchurl {
    url = "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.4.tar.xz";
    hash = "sha256-WeSkSScQEgwru7QwiiMBN9QOXDrd/aZW70QxU/AsXbY=";
  };

  defaultFakeLlvm = pkgs.runCommand "rekernel-fake-llvm" {
    nativeBuildInputs = [ pkgs.python3 ];
  } ''
    mkdir -p "$out"
    cp -rL ${fakeLlvmSrc}/* "$out/"
    chmod -R u+w "$out"
    chmod +x "$out"/*
    patchShebangs "$out"
  '';
in
{
  name ? "rekernel-kernel-kit",
  # Linux 7.4 source archive or directory. Defaults to upstream kernel.org linux-7.4.tar.xz;
  # apply-kernel-patches.py automatically applies the full unkernel/kernel/patches/linux/series
  # when arch/wasm is absent (or only wasm-unikernel-* + extraPatches on a pre-patched tree).
  linuxSrc ? defaultLinuxSrc,
  # Optional base kit directory providing `sysroot/`, `uapi-headers/`, `uctors.o`, etc. to link into `$out`.
  # Defaults to rekernel's musl 1.2.6 sysroot.
  baseKitDir ? defaultSysroot,
  # List of `.patch` files or directories of patches (supports a `series` file per directory).
  extraPatches ? [ ],
  # Attrset of Kconfig overrides, e.g. { CONFIG_FOO = "y"; CONFIG_BAR = "n"; }.
  extraConfig ? { },
  # List of Kconfig fragment files to merge on top of `kw_unikernel_smp_defconfig`.
  extraConfigFragments ? [ ],
  # Optional custom LLVM toolchain prefix (directory containing clang, wasm-ld, llvm-ar, ...).
  # Defaults to LLVM 22 clang/tools + rekernel's patched `kernelLld` (with linker-script support).
  llvmBinDir ? null,
  # Optional path to unkernel's `kernel/tools/fake-llvm` Kbuild wrapper directory.
  # Defaults to rekernel's shebang-patched copy of `unkernel/kernel/tools/fake-llvm`.
  fakeLlvmDir ? defaultFakeLlvm,
  # Optional shell snippet run in the patched Linux source tree right before `olddefconfig`.
  postPatch ? "",
}:
let
  defaultLlvm = pkgs.symlinkJoin {
    name = "rekernel-kernel-llvm";
    paths = [
      llvmPkgs.clang-unwrapped
      kernelLld
      llvmPkgs.llvm
    ];
  };
  realLlvmPrefix = if llvmBinDir != null then "${llvmBinDir}/" else "${defaultLlvm}/bin/";

  kbuildLlvmFlags =
    if fakeLlvmDir != null then
      [
        "LLVM=${fakeLlvmDir}/"
        "REAL_LLVM=${realLlvmPrefix}"
        "CROSS_COMPILE=wasm64-unknown-unknown-"
        "HOSTCC=${pkgs.stdenv.cc}/bin/cc"
      ]
    else
      [
        "LLVM=${realLlvmPrefix}"
        "CROSS_COMPILE=wasm64-unknown-unknown-"
        "HOSTCC=${pkgs.stdenv.cc}/bin/cc"
      ];

  extraConfigArgs =
    (lib.mapAttrsToList (k: v: "${k}=${toString v}") extraConfig)
    ++ (map toString extraConfigFragments);

  patchFlags =
    (lib.concatMap (p: [ "--extra-patch" "${p}" ]) extraPatches)
    ++ (lib.concatMap (c: [ "--extra-config" c ]) extraConfigArgs);
in
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "7.4-wasm64-smp";
  src = linuxSrc;

  nativeBuildInputs = [
    pkgs.bc
    pkgs.bison
    pkgs.flex
    pkgs.gnumake
    pkgs.patch
    pkgs.perl
    pkgs.python3
    llvmPkgs.clang-unwrapped
    kernelLld
    llvmPkgs.llvm
  ];

  # For builds of the same kernel outside Nix (scripts/kernel-kit-dev.sh).
  passthru.llvm = defaultLlvm;

  dontConfigure = true;
  dontPatchELF = true;
  dontStrip = true;

  buildPhase = ''
    runHook preBuild

    # Make source tree writable so our + extra patches apply cleanly.
    chmod -R u+w .

    python3 ${applyPatches} "$PWD" --unkernel-patches ${kernelPatches} \
      ${lib.escapeShellArgs patchFlags}

    ${postPatch}

    mkdir -p "$TMPDIR/kbuild"
    cp arch/wasm/configs/kw_unikernel_smp_defconfig "$TMPDIR/kbuild/.config"

    make O="$TMPDIR/kbuild" ARCH=wasm ${lib.escapeShellArgs kbuildLlvmFlags} olddefconfig
    make O="$TMPDIR/kbuild" ARCH=wasm ${lib.escapeShellArgs kbuildLlvmFlags} -j"$NIX_BUILD_CORES" vmlinux

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/kernel"
    cp "$TMPDIR/kbuild/vmlinux.o" "$out/kernel/vmlinux.o"
    cp "$TMPDIR/kbuild/.config" "$out/kernel/vmlinux.config"
    if [ -f "$TMPDIR/kbuild/.vmlinux.export.o" ]; then
      cp "$TMPDIR/kbuild/.vmlinux.export.o" "$out/kernel/vmlinux.export.o"
    fi
    if [ -f "$TMPDIR/kbuild/init/version-timestamp.o" ]; then
      cp "$TMPDIR/kbuild/init/version-timestamp.o" "$out/kernel/version-timestamp.o"
    fi
    if [ -f "$TMPDIR/kbuild/arch/wasm/kernel/vmlinux.lds" ]; then
      cp "$TMPDIR/kbuild/arch/wasm/kernel/vmlinux.lds" "$out/kernel/vmlinux.lds"
    fi
    if [ -f "$TMPDIR/kbuild/arch/wasm/kernel/uk_dyn_syscall.o" ] && [ -f "$TMPDIR/kbuild/arch/wasm/kernel/syscall_table.o" ]; then
      "${realLlvmPrefix}llvm-ar" rcs "$out/kernel/libuk_dynsys.a" \
        "$TMPDIR/kbuild/arch/wasm/kernel/uk_dyn_syscall.o" \
        "$TMPDIR/kbuild/arch/wasm/kernel/syscall_table.o"
    fi

    python3 - "$out/kernel" <<'KIT_JSON_PY'
import json, os, sys
kdir = sys.argv[1]
inputs = [n for n in ("vmlinux.o", "vmlinux.export.o", "version-timestamp.o", "libuk_dynsys.a") if os.path.exists(os.path.join(kdir, n))]
kit = {
    "version": 1,
    "lds": "vmlinux.lds",
    "cow_fork": True,
    "flags": [
        "-no-gc-sections",
        "--no-merge-data-segments",
        "--no-entry",
        "--import-memory",
        "--shared-memory",
        "--max-memory=17179869184",
        "--import-undefined",
        "--export-table",
        "--export=_start",
        "--export=ret_from_fork",
        "--export=kw_resume",
        "--export=wasm_host_irqs",
        "--export=linux_banner",
        "--export=_end",
        "--export=kw_prof",
        "--export-if-defined=kw_secondary_entry",
        "--export-if-defined=kw_secondary_resume",
        "--export-if-defined=__wasm_init_memory_flag",
        "--export-if-defined=kw_abi_version",
    ],
    "inputs": inputs,
}
with open(os.path.join(kdir, "link-kit.json"), "w") as f:
    json.dump(kit, f, indent=2)
    f.write("\n")
KIT_JSON_PY

    ${lib.optionalString (baseKitDir != null) ''
      for entry in sysroot uctors.o uapi-headers bin; do
        if [ -e "${baseKitDir}/$entry" ]; then
          ln -s "${baseKitDir}/$entry" "$out/$entry"
        fi
      done
    ''}
    if [ ! -e "$out/bin/wasm-ld" ]; then
      mkdir -p "$out/bin"
      ln -s "${kernelLld}/bin/wasm-ld" "$out/bin/wasm-ld"
    fi

    runHook postInstall
  '';
}
