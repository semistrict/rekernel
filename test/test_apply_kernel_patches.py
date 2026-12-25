#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Unit and smoke tests for scripts/apply-kernel-patches.py."""

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "apply-kernel-patches.py"

spec = importlib.util.spec_from_file_location("apply_kernel_patches", SCRIPT_PATH)
assert spec is not None and spec.loader is not None
akp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(akp)


def write_text(path: Path, content: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    return path


class ApplyKernelPatchesTest(unittest.TestCase):
    def test_series_order_overrides_alphabetical_and_ignores_unlisted(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pdir = root / "patches"
            p_z = write_text(
                pdir / "z-first.patch",
                "--- a/foo.txt\n+++ b/foo.txt\n@@ -1 +1,2 @@\n line1\n+line2\n",
            )
            p_a = write_text(
                pdir / "sub" / "a-second.patch",
                "--- a/foo.txt\n+++ b/foo.txt\n@@ -1,2 +1,3 @@\n line1\n line2\n+line3\n",
            )
            write_text(
                pdir / "0000-unlisted.patch",
                "--- a/foo.txt\n+++ b/foo.txt\n@@ -1 +1 @@\n-bad\n+worse\n",
            )
            write_text(
                pdir / "series",
                "# comment line\r\n\r\nz-first.patch  # inline comment\r\nsub/a-second.patch -p1\r\n",
            )

            expanded = akp.expand_patch_paths([str(pdir)])
            self.assertEqual(expanded, [str(p_z), str(p_a)])

            tree = root / "linux"
            write_text(tree / "foo.txt", "line1\n")
            akp.apply_series(str(tree), expanded)
            self.assertEqual((tree / "foo.txt").read_text(encoding="utf-8"), "line1\nline2\nline3\n")

            # Re-applying the series is idempotent even when patch 2 modifies lines added by patch 1.
            akp.apply_series(str(tree), expanded)
            self.assertEqual((tree / "foo.txt").read_text(encoding="utf-8"), "line1\nline2\nline3\n")

    def test_empty_series_does_not_fallback_to_alphabetical(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp) / "patches"
            write_text(
                pdir / "01-should-not-load.patch",
                "--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n",
            )
            write_text(pdir / "series", "# intentionally empty\n\n")
            self.assertEqual(akp.expand_patch_paths([str(pdir)]), [])

    def test_series_errors_on_missing_duplicate_or_bad_options(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp) / "patches"
            write_text(pdir / "a.patch", "--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n")

            write_text(pdir / "series", "missing.patch\n")
            with self.assertRaises(SystemExit) as cm:
                akp.expand_patch_paths([str(pdir)])
            self.assertIn("not found", str(cm.exception))

            write_text(pdir / "series", "a.patch\na.patch\n")
            with self.assertRaises(SystemExit) as cm:
                akp.expand_patch_paths([str(pdir)])
            self.assertIn("duplicate entry", str(cm.exception))

            write_text(pdir / "series", "a.patch -p0\n")
            with self.assertRaises(SystemExit) as cm:
                akp.expand_patch_paths([str(pdir)])
            self.assertIn("unsupported series options", str(cm.exception))

    def test_unikernel_patches_requires_series_and_filters_in_order(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp) / "linux"
            p1 = write_text(pdir / "wasm-unikernel-z.patch", "--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n")
            p2 = write_text(pdir / "wasm-unikernel-a.patch", "--- a/f\n+++ b/f\n@@ -1 +1 @@\n-b\n+c\n")
            write_text(pdir / "other.patch", "--- a/f\n+++ b/f\n@@ -1 +1 @@\n-c\n+d\n")

            with self.assertRaises(SystemExit) as cm:
                akp.unikernel_patches(str(pdir))
            self.assertIn("missing series file", str(cm.exception))

            write_text(pdir / "series", "other.patch\nwasm-unikernel-z.patch\nwasm-unikernel-a.patch\n")
            self.assertEqual(akp.unikernel_patches(str(pdir)), [str(p1), str(p2)])

    def test_extra_patch_dir_without_series_uses_sorted_glob(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp) / "extra"
            p2 = write_text(pdir / "0002-second.patch", "--- a/f\n+++ b/f\n@@ -1 +1 @@\n-b\n+c\n")
            p1 = write_text(pdir / "0001-first.patch", "--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n")
            self.assertEqual(akp.expand_patch_paths([str(pdir)]), [str(p1), str(p2)])

    def test_validate_patch_hunks_allows_deleted_dashes_and_catches_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            valid = write_text(
                root / "deleted-dashes.patch",
                (
                    "From deadbeef Mon Sep 17 00:00:00 2001\n"
                    "Subject: test\n\n"
                    "diff --git a/doc.md b/doc.md\n"
                    "--- a/doc.md\n"
                    "+++ b/doc.md\n"
                    "@@ -1,4 +1,2 @@\n"
                    " header\n"
                    "-- old bullet\n"
                    "--- old separator\n"
                    " footer\n"
                    "-- \n"
                    "2.47.0\n"
                ),
            )
            akp.validate_patch_hunks(str(valid))

            undercount = write_text(
                root / "undercount.patch",
                (
                    "--- a/f\n+++ b/f\n"
                    "@@ -1,1 +1,1 @@\n"
                    "-a\n"
                    "+b\n"
                    "+extra\n"
                ),
            )
            with self.assertRaises(SystemExit) as cm:
                akp.validate_patch_hunks(str(undercount))
            self.assertIn("line count mismatch", str(cm.exception))

    def test_cli_smoke_with_unkernel_and_extra_series_and_kconfig(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            linux = root / "linux"
            write_text(linux / "file.txt", "base\n")
            write_text(
                linux / "arch/wasm/configs/kw_unikernel_smp_defconfig",
                "CONFIG_FOO=y\n# CONFIG_BAR is not set\n",
            )

            uk_dir = root / "uk-patches"
            write_text(
                uk_dir / "wasm-unikernel-z.patch",
                "--- a/file.txt\n+++ b/file.txt\n@@ -1 +1,2 @@\n base\n+uk1\n",
            )
            write_text(
                uk_dir / "wasm-unikernel-a.patch",
                "--- a/file.txt\n+++ b/file.txt\n@@ -1,2 +1,3 @@\n base\n uk1\n+uk2\n",
            )
            write_text(uk_dir / "series", "wasm-unikernel-z.patch\nwasm-unikernel-a.patch\n")

            extra_dir = root / "extra-patches"
            write_text(
                extra_dir / "z-extra.patch",
                "--- a/file.txt\n+++ b/file.txt\n@@ -1,3 +1,4 @@\n base\n uk1\n uk2\n+ex1\n",
            )
            write_text(
                extra_dir / "a-extra.patch",
                "--- a/file.txt\n+++ b/file.txt\n@@ -1,4 +1,5 @@\n base\n uk1\n uk2\n ex1\n+ex2\n",
            )
            write_text(extra_dir / "series", "z-extra.patch\na-extra.patch\n")

            cmd = [
                sys.executable,
                str(SCRIPT_PATH),
                str(linux),
                "--unkernel-patches",
                str(uk_dir),
                "--extra-patch",
                str(extra_dir),
                "--extra-config",
                "CONFIG_FOO=n",
                "--extra-config",
                "BAR=y",
                "--extra-config",
                "CONFIG_NEW=y",
            ]
            res1 = subprocess.run(cmd, capture_output=True, text=True, check=True)
            self.assertIn("ALL_PATCHES_OK", res1.stdout)
            self.assertEqual(
                (linux / "file.txt").read_text(encoding="utf-8"),
                "base\nuk1\nuk2\nex1\nex2\n",
            )
            self.assertEqual(
                (linux / "arch/wasm/configs/kw_unikernel_smp_defconfig").read_text(encoding="utf-8"),
                "# CONFIG_FOO is not set\nCONFIG_BAR=y\nCONFIG_NEW=y\n",
            )

            # Second run must succeed idempotently.
            res2 = subprocess.run(cmd, capture_output=True, text=True, check=True)
            self.assertIn("already applied: wasm-unikernel-z.patch", res2.stdout)
            self.assertIn("already applied: a-extra.patch", res2.stdout)

    def test_applied_independent_extra_does_not_suppress_missing_kernel_patch(self) -> None:
        """An already-applied independent extra patch must not skip missing earlier kernel patches."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            linux = root / "linux"
            linux.mkdir()
            (linux / "kernel.txt").write_text("orig-kernel\n", encoding="utf-8")
            (linux / "extra.txt").write_text("already-extra\n", encoding="utf-8")

            p_kern = root / "wasm-unikernel-a.patch"
            p_extra = root / "extra-b.patch"
            p_kern.write_text(
                "--- a/kernel.txt\n+++ b/kernel.txt\n@@ -1 +1 @@\n-orig-kernel\n+patched-kernel\n",
                encoding="utf-8",
            )
            p_extra.write_text(
                "--- a/extra.txt\n+++ b/extra.txt\n@@ -1 +1 @@\n-orig-extra\n+already-extra\n",
                encoding="utf-8",
            )

            akp.apply_series(str(linux), [str(p_kern), str(p_extra)])
            self.assertEqual((linux / "kernel.txt").read_text(encoding="utf-8"), "patched-kernel\n")
            self.assertEqual((linux / "extra.txt").read_text(encoding="utf-8"), "already-extra\n")

    def test_validate_patch_hunks_catches_extra_deleted_dashes_without_file_header(self) -> None:
        """An extra deletion line starting with '--- ' without a following '+++ ' is a count mismatch."""
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "undercount-dashes.patch"
            bad.write_text(
                "--- a/doc.txt\n+++ b/doc.txt\n@@ -1 +1 @@\n-a\n+b\n--- stray deleted separator\n",
                encoding="utf-8",
            )
            with self.assertRaises(SystemExit) as ctx:
                akp.validate_patch_hunks(str(bad))
            self.assertIn("line count mismatch", str(ctx.exception))

    def test_real_unkernel_series_is_non_alphabetical_and_valid(self) -> None:
        uk_dir = REPO_ROOT / "unkernel" / "kernel" / "patches" / "linux"
        if not (uk_dir / "series").is_file():
            self.skipTest("unkernel submodule not checked out")
        patches = akp.unikernel_patches(str(uk_dir))
        self.assertGreater(len(patches), 1)
        basenames = [os.path.basename(p) for p in patches]
        self.assertNotEqual(
            basenames,
            sorted(basenames),
            "unkernel wasm-unikernel-* series order should differ from alphabetical order",
        )
        for p in akp.expand_patch_paths([str(uk_dir)], require_series=True):
            akp.validate_patch_hunks(p)

    def test_vanilla_tree_without_arch_wasm_applies_full_series(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            linux = root / "linux"
            write_text(linux / "base.txt", "v0\n")

            pdir = root / "patches"
            write_text(pdir / "01-base.patch", "--- a/base.txt\n+++ b/base.txt\n@@ -1 +1,2 @@\n v0\n+base-wasm\n")
            write_text(
                pdir / "wasm-unikernel-02.patch",
                "--- a/base.txt\n+++ b/base.txt\n@@ -1,2 +1,3 @@\n v0\n base-wasm\n+unikernel\n",
            )
            write_text(pdir / "series", "01-base.patch\nwasm-unikernel-02.patch\n")

            subprocess.run(
                [sys.executable, str(SCRIPT_PATH), str(linux), "--unkernel-patches", str(pdir)],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual((linux / "base.txt").read_text(encoding="utf-8"), "v0\nbase-wasm\nunikernel\n")


if __name__ == "__main__":
    unittest.main()
