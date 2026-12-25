#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Apply unkernel SMP/FS-DAX kernel patches + downstream --extra-patch / --extra-config.

All base guest Linux 7.4 patches live directly in the `unkernel` submodule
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

HUNK_HEADER_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
POST_HUNK_PREFIXES = (
    "diff --git ",
    "index ",
    "old mode ",
    "new mode ",
    "deleted file ",
    "new file ",
    "rename ",
    "copy ",
    "similarity ",
    "GIT binary patch",
    "Binary files ",
)


def _is_post_hunk_boundary(lines: list[str], idx: int) -> bool:
    line = lines[idx]
    if line == "-- " or line.startswith(POST_HUNK_PREFIXES):
        return True
    if line.startswith("--- ") and idx + 1 < len(lines) and lines[idx + 1].startswith("+++ "):
        return True
    return False


def unikernel_patches(patches_dir: str) -> list[str]:
    """The series' wasm-unikernel-* patches, in the order they apply."""
    return [
        p
        for p in expand_patch_paths([patches_dir], require_series=True)
        if os.path.basename(p).startswith("wasm-unikernel-")
    ]


def validate_patch_hunks(patch_file: str) -> None:
    """Validate unified-diff hunk line counts before invoking GNU patch.

    GNU patch silently stops reading a patch file without returning an error if
    a hunk header undercounts its lines, which would drop subsequent hunks.
    """
    with open(patch_file, "r", encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()
    i = 0
    hunks = 0
    while i < len(lines):
        m = HUNK_HEADER_RE.match(lines[i])
        if not m:
            i += 1
            continue
        hunks += 1
        want_old = int(m.group(2)) if m.group(2) is not None else 1
        want_new = int(m.group(4)) if m.group(4) is not None else 1
        got_old = 0
        got_new = 0
        i += 1
        while i < len(lines):
            line = lines[i]
            if HUNK_HEADER_RE.match(line) or line.startswith("diff --git "):
                break
            if got_old >= want_old and got_new >= want_new:
                if _is_post_hunk_boundary(lines, i):
                    break
                if line == "" and (
                    i + 1 >= len(lines)
                    or _is_post_hunk_boundary(lines, i + 1)
                    or HUNK_HEADER_RE.match(lines[i + 1])
                ):
                    break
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
        description="Apply unkernel SMP/DAX Linux 7.4 patches + optional custom patches/Kconfig."
    )
    ap.add_argument("linux_dir", help="Path to Linux 7.4 source tree with semistrict/unkernel base series applied")
    ap.add_argument(
        "--unkernel-patches",
        default=None,
        help="Path to unkernel/kernel/patches/linux directory (auto-detected if omitted)",
    )
    ap.add_argument(
        "--all-series",
        action="store_true",
        help="Apply the full unkernel/kernel/patches/linux/series (auto-enabled when arch/wasm is absent)",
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


def expand_patch_paths(specs: list[str], *, require_series: bool = False) -> list[str]:
    result: list[str] = []
    for spec in specs:
        if os.path.isdir(spec):
            series = os.path.join(spec, "series")
            if os.path.isfile(series):
                seen: set[str] = set()
                with open(series, encoding="utf-8") as f:
                    raw_lines = f.read().splitlines()
                for lineno, raw in enumerate(raw_lines, 1):
                    entry = raw.split("#", 1)[0].strip()
                    if not entry:
                        continue
                    candidate = os.path.join(spec, entry)
                    if not os.path.isfile(candidate) and any(ch.isspace() for ch in entry):
                        parts = entry.split()
                        if parts[1:] == ["-p1"]:
                            entry = parts[0]
                            candidate = os.path.join(spec, entry)
                        else:
                            raise SystemExit(
                                f"apply-kernel-patches: {series}:{lineno}: unsupported series options: {entry!r}"
                            )
                    if not os.path.isfile(candidate):
                        raise SystemExit(
                            f"apply-kernel-patches: patch listed in {series}:{lineno} not found: {candidate}"
                        )
                    norm = os.path.normpath(candidate)
                    if norm in seen:
                        raise SystemExit(
                            f"apply-kernel-patches: duplicate entry in {series}:{lineno}: {entry}"
                        )
                    seen.add(norm)
                    result.append(candidate)
            elif require_series:
                raise SystemExit(f"apply-kernel-patches: missing series file in {spec}")
            else:
                result.extend(sorted(glob.glob(os.path.join(spec, "*.patch"))))
        elif os.path.isfile(spec):
            result.append(spec)
        else:
            raise SystemExit(f"apply-kernel-patches: patch not found: {spec}")
    return result


def run_patch(linux_dir: str, patch_file: str, *options: str, **kwargs) -> bool:
    # --force, not --batch, which takes a patch the other way round if that is how it fits.
    cmd = ["patch", "-p1", "--force", "--no-backup-if-mismatch", "--fuzz=0", *options, "-i", patch_file]
    return subprocess.run(cmd, cwd=linux_dir, **kwargs).returncode == 0


def is_applied(linux_dir: str, patch_file: str) -> bool:
    quiet = {"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL}
    return run_patch(linux_dir, patch_file, "--dry-run", "-R", **quiet)


def can_apply_forward(linux_dir: str, patch_file: str) -> bool:
    quiet = {"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL}
    return run_patch(linux_dir, patch_file, "--dry-run", **quiet)


def apply_series(linux_dir: str, patches: list[str]) -> None:
    """Apply the patches that the tree does not have yet.

    A later patch may change what an earlier one added, so the earlier one no
    longer reverse-applies cleanly. Only treat an earlier patch as superseded
    by a later already-applied patch when it also cannot apply forward cleanly,
    so an independent downstream extra patch already in the base tree never
    suppresses missing earlier kernel patches.
    """
    for p in patches:
        validate_patch_hunks(p)
    done = next((i for i in range(len(patches), 0, -1) if is_applied(linux_dir, patches[i - 1])), 0)
    for i, p in enumerate(patches):
        base = os.path.basename(p)
        if i < done and (is_applied(linux_dir, p) or not can_apply_forward(linux_dir, p)):
            print(f"apply-kernel-patches: already applied: {base}")
        elif run_patch(linux_dir, p):
            print(f"apply-kernel-patches: applied: {base}")
        else:
            raise SystemExit(f"apply-kernel-patches: failed to apply {p}")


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
    use_full_series = args.all_series or not os.path.isdir(os.path.join(linux_dir, "arch", "wasm"))
    base_patches = (
        expand_patch_paths([patches_dir], require_series=True)
        if use_full_series
        else unikernel_patches(patches_dir)
    )
    all_patches = base_patches + expand_patch_paths(args.extra_patch)
    apply_series(linux_dir, all_patches)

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
