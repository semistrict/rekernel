#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Apply unkernel SMP/FS-DAX kernel patches + downstream --extra-patch / --extra-config.

All base guest Linux 7.3 patches live directly in the `unkernel` submodule
(`unkernel/kernel/patches/linux/`). This helper applies any missing SMP/DAX
patches idempotently and layers downstream `--extra-patch` and `--extra-config`
overrides onto `arch/wasm/configs/kw_unikernel_smp_defconfig`.
"""

import argparse
import glob
import os
import re
import subprocess
import sys

BASE_UNIKERNEL_PATCHES = [
    "wasm-unikernel-SMP-COW-fork-HOTPLUG_CPU-hnet-FS-DAX-.patch",
    "wasm-unikernel-a-program-s-threads-on-every-CPU-each.patch",
    "wasm-unikernel-place-.uk.user.bss-in-the-image.patch",
    "wasm-unikernel-run-the-task-s-work-as-its-system-cal.patch",
    "wasm-unikernel-a-writable-shared-DAX-mapping-unshare.patch",
    "wasm-unikernel-fix-MAP_SHARED-writeback-MAP_FIXED-fi.patch",
    "wasm-unikernel-fix-futex-hash-bucket-collision-deadl.patch",
    "wasm-unikernel-harden-syscall-pointer-length-bounds-.patch",
    "wasm-unikernel-publish-clone-tid-before-wake-and-unm.patch",
    "wasm-unikernel-pin-threads-under-cow-fork.patch",
    "wasm-unikernel-direct-per-syscall-abi.patch",
    "wasm-unikernel-smp-cow-fork-hnet-dax.patch",
]


def discover_base_unikernel_patches(patches_dir: str) -> list[str]:
    series_path = os.path.join(patches_dir, "series")
    if os.path.isfile(series_path):
        found: list[str] = []
        for raw in open(series_path, encoding="utf-8").read().splitlines():
            name = raw.split("#", 1)[0].strip()
            if name and name.startswith("wasm-unikernel-") and name.endswith(".patch"):
                p = os.path.join(patches_dir, name)
                if os.path.isfile(p):
                    found.append(p)
        if found:
            return found
    return [
        os.path.join(patches_dir, name)
        for name in BASE_UNIKERNEL_PATCHES
        if os.path.isfile(os.path.join(patches_dir, name))
    ]


def validate_patch_hunks(patch_file: str) -> None:
    """Validate unified-diff hunk line counts before invoking GNU patch.

    GNU patch silently stops reading a patch file without returning an error if
    a hunk header undercounts its lines, which would drop subsequent hunks.
    """
    lines = open(patch_file, "r", encoding="utf-8", errors="replace").read().splitlines()
    i = 0
    hunks = 0
    while i < len(lines):
        m = re.match(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", lines[i])
        if not m:
            i += 1
            continue
        hunks += 1
        want_old = int(m.group(2)) if m.group(2) is not None else 1
        want_new = int(m.group(4)) if m.group(4) is not None else 1
        got_old = 0
        got_new = 0
        i += 1
        while i < len(lines) and not lines[i].startswith(("@@ ", "diff --git ", "--- ", "-- ")):
            line = lines[i]
            if line.startswith("+"):
                got_new += 1
            elif line.startswith("-"):
                got_old += 1
            elif line.startswith(" ") or line == "":
                got_old += 1
                got_new += 1
            elif line.startswith("\\ No newline"):
                pass
            else:
                raise SystemExit(
                    f"apply-kernel-patches: {patch_file}:{i + 1}: unexpected hunk line: {line!r}"
                )
            i += 1
        if (got_old, got_new) != (want_old, want_new):
            raise SystemExit(
                f"apply-kernel-patches: {patch_file}: hunk #{hunks} line count mismatch: "
                f"header (-{want_old}, +{want_new}) != body (-{got_old}, +{got_new})"
            )
    if hunks == 0:
        raise SystemExit(f"apply-kernel-patches: {patch_file}: no unified diff hunks found")


def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        description="Apply unkernel SMP/DAX Linux 7.3 patches + optional custom patches/Kconfig."
    )
    ap.add_argument("linux_dir", help="Path to Linux 7.3 arch/wasm source tree")
    ap.add_argument(
        "--unkernel-patches",
        default=None,
        help="Path to unkernel/kernel/patches/linux directory (auto-detected if omitted)",
    )
    ap.add_argument(
        "--extra-patch",
        action="append",
        default=[],
        help="Extra unified diff .patch file or directory (with optional series file); repeatable",
    )
    ap.add_argument(
        "--extra-config",
        action="append",
        default=[],
        help="Extra Kconfig override (CONFIG_FOO=y|m|n|val or path to fragment file); repeatable",
    )
    return ap.parse_args()


def find_unkernel_patches_dir(override: str | None) -> str:
    if override:
        if os.path.isdir(override):
            return override
        raise SystemExit(f"apply-kernel-patches: --unkernel-patches not found: {override}")
    script_dir = os.path.dirname(os.path.abspath(__file__))
    repo_root = os.path.dirname(script_dir)
    candidates = [
        os.path.join(repo_root, "unkernel", "kernel", "patches", "linux"),
        os.path.join(os.getcwd(), "unkernel", "kernel", "patches", "linux"),
    ]
    for cand in candidates:
        if os.path.isdir(cand):
            return cand
    raise SystemExit(
        "apply-kernel-patches: could not locate unkernel/kernel/patches/linux "
        "(pass --unkernel-patches DIR or init the unkernel submodule)"
    )


def expand_patch_paths(specs: list[str]) -> list[str]:
    result: list[str] = []
    for spec in specs:
        if os.path.isdir(spec):
            series = os.path.join(spec, "series")
            if os.path.isfile(series):
                for raw in open(series).read().splitlines():
                    name = raw.split("#", 1)[0].strip()
                    if name:
                        result.append(os.path.join(spec, name))
            else:
                result.extend(sorted(glob.glob(os.path.join(spec, "*.patch"))))
        elif os.path.isfile(spec):
            result.append(spec)
        else:
            raise SystemExit(f"apply-kernel-patches: patch not found: {spec}")
    return result


def apply_patch_idempotent(linux_dir: str, patch_file: str, strict_fuzz: bool = True) -> None:
    validate_patch_hunks(patch_file)
    base = os.path.basename(patch_file)
    fuzz_args = ["--fuzz=0"] if strict_fuzz else []
    rev = subprocess.run(
        ["patch", "-p1", "--dry-run", "-R", "--batch", "--silent", "--no-backup-if-mismatch", *fuzz_args, "-i", patch_file],
        cwd=linux_dir,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if rev.returncode == 0:
        print(f"apply-kernel-patches: already applied: {base}")
        return
    res = subprocess.run(
        ["patch", "-p1", "--forward", "--batch", "--no-backup-if-mismatch", *fuzz_args, "-i", patch_file],
        cwd=linux_dir,
    )
    if res.returncode != 0:
        raise SystemExit(f"apply-kernel-patches: failed to apply {patch_file}")
    print(f"apply-kernel-patches: applied: {base}")


def merge_kconfig_lines(base_text: str, extra_specs: list[str]) -> str:
    entries: list[str] = []
    for spec in extra_specs:
        if os.path.isfile(spec):
            entries.extend(open(spec).read().splitlines())
        else:
            entries.append(spec)
    lines = base_text.splitlines()
    for raw in entries:
        line = raw.strip()
        if not line:
            continue
        if line.startswith("# CONFIG_") and line.endswith(" is not set"):
            sym = line[2 : -len(" is not set")]
            rendered = f"# {sym} is not set"
        elif line.startswith("#"):
            continue
        elif "=" in line:
            sym, val = line.split("=", 1)
            sym = sym.strip()
            val = val.strip()
            if not sym.startswith("CONFIG_"):
                sym = "CONFIG_" + sym
            rendered = f"# {sym} is not set" if val == "n" else f"{sym}={val}"
        else:
            raise SystemExit(f"apply-kernel-patches: invalid --extra-config entry: {raw!r}")
        replaced = False
        for i, existing in enumerate(lines):
            if existing.startswith(sym + "=") or existing == f"# {sym} is not set":
                lines[i] = rendered
                replaced = True
                break
        if not replaced:
            lines.append(rendered)
    return "\n".join(lines) + "\n"


def main() -> None:
    args = parse_args()
    linux_dir = os.path.abspath(args.linux_dir)
    if not os.path.isdir(linux_dir):
        raise SystemExit(f"apply-kernel-patches: linux_dir not found: {linux_dir}")

    patches_dir = find_unkernel_patches_dir(args.unkernel_patches)
    for p in discover_base_unikernel_patches(patches_dir):
        apply_patch_idempotent(linux_dir, p)

    for extra in expand_patch_paths(args.extra_patch):
        apply_patch_idempotent(linux_dir, extra)

    if args.extra_config:
        defcfg_path = os.path.join(linux_dir, "arch/wasm/configs/kw_unikernel_smp_defconfig")
        if not os.path.isfile(defcfg_path):
            raise SystemExit(f"apply-kernel-patches: missing {defcfg_path}")
        merged = merge_kconfig_lines(open(defcfg_path).read(), args.extra_config)
        with open(defcfg_path, "w") as f:
            f.write(merged)

    print("apply-kernel-patches: ALL_PATCHES_OK")


if __name__ == "__main__":
    main()
