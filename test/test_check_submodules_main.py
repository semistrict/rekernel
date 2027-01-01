#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Unit tests for scripts/check-submodules-main.py."""

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "check-submodules-main.py"

spec = importlib.util.spec_from_file_location("check_submodules_main", SCRIPT_PATH)
assert spec is not None and spec.loader is not None
csm = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = csm
spec.loader.exec_module(csm)


def git(cwd: Path, *args: str) -> str:
    env = os.environ.copy()
    env.setdefault("GIT_AUTHOR_NAME", "Test")
    env.setdefault("GIT_AUTHOR_EMAIL", "test@example.com")
    env.setdefault("GIT_COMMITTER_NAME", "Test")
    env.setdefault("GIT_COMMITTER_EMAIL", "test@example.com")
    env["GIT_ALLOW_PROTOCOL"] = "file"
    res = subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def make_commit(repo: Path, filename: str, content: str, msg: str) -> str:
    (repo / filename).write_text(content, encoding="utf-8")
    git(repo, "add", filename)
    git(repo, "commit", "-m", msg)
    return git(repo, "rev-parse", "HEAD")


class CheckSubmodulesMainTest(unittest.TestCase):
    def test_gitmodules_requires_explicit_main_branch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            gm = root / ".gitmodules"
            gm.write_text(
                '[submodule "unkernel"]\n'
                "\tpath = unkernel\n"
                "\turl = https://github.com/semistrict/unkernel.git\n"
                "\tbranch = t3/build-wasm-unikernels\n"
                '[submodule "wabt"]\n'
                "\tpath = wabt\n"
                "\turl = https://github.com/semistrict/wabt.git\n",
                encoding="utf-8",
            )
            subs = csm.parse_gitmodules(gm)
            errors = csm.check_gitmodules(subs, {"unkernel": "a" * 40, "wabt": "b" * 40})
            self.assertEqual(len(errors), 2)
            self.assertTrue(any("t3/build-wasm-unikernels" in e for e in errors))
            self.assertTrue(any("<unset>" in e for e in errors))

    def test_flake_nix_allows_main_and_rejects_feature_branches(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            good = root / "good.nix"
            good.write_text(
                "{\n"
                "  inputs = {\n"
                '    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";\n'
                '    wabt.url = "github:semistrict/wabt";\n'
                '    unkernel.url = "github:semistrict/unkernel/main";\n'
                '    # comment: github:semistrict/unkernel/t3/ignored-in-comment\n'
                "  };\n"
                "}\n",
                encoding="utf-8",
            )
            self.assertEqual(csm.check_flake_nix(good), [])

            bad = root / "bad.nix"
            bad.write_text(
                "{\n"
                "  inputs = {\n"
                '    unkernel.url = "github:semistrict/unkernel/t3/build-wasm-unikernels";\n'
                '    wabt.url = "github:semistrict/wabt?ref=feat/foo";\n'
                '    pinned.url = "github:semistrict/other?rev=0123456789abcdef0123456789abcdef01234567";\n'
                "  };\n"
                "}\n",
                encoding="utf-8",
            )
            errors = csm.check_flake_nix(bad)
            self.assertEqual(len(errors), 3)

    def test_flake_lock_rejects_non_main_ref_and_submodule_mismatch(self) -> None:
        sha1 = "1" * 40
        sha2 = "2" * 40
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            lock = root / "flake.lock"
            lock.write_text(
                json.dumps(
                    {
                        "nodes": {
                            "nixpkgs": {
                                "original": {"owner": "NixOS", "repo": "nixpkgs", "ref": "nixos-unstable"},
                                "locked": {"owner": "NixOS", "repo": "nixpkgs", "rev": sha1},
                            },
                            "unkernel": {
                                "original": {"owner": "semistrict", "repo": "unkernel", "ref": "t3/foo"},
                                "locked": {"owner": "semistrict", "repo": "unkernel", "rev": sha2},
                            },
                            "wabt": {
                                "original": {"owner": "semistrict", "repo": "wabt"},
                                "locked": {"owner": "semistrict", "repo": "wabt", "rev": sha1},
                            },
                        },
                        "root": "root",
                        "version": 7,
                    }
                ),
                encoding="utf-8",
            )
            subs = [
                csm.SubmoduleEntry("unkernel", "unkernel", "https://github.com/semistrict/unkernel.git", "main"),
                csm.SubmoduleEntry("wabt", "wabt", "https://github.com/semistrict/wabt.git", "main"),
            ]
            errors, extra = csm.check_flake_lock(lock, subs, {"unkernel": sha1, "wabt": sha1})
            self.assertEqual(extra, [])
            self.assertEqual(len(errors), 2)
            self.assertTrue(any("non-main original.ref" in e for e in errors))
            self.assertTrue(any("does not match submodule" in e for e in errors))

    def test_remote_main_ancestry_passes_tip_and_ancestor_and_rejects_feature_branch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            remote = root / "remote.git"
            work = root / "work"
            remote.mkdir()
            work.mkdir()
            git(remote, "init", "--bare", "-b", "main")
            git(work, "init", "-b", "main")
            git(work, "remote", "add", "origin", str(remote))

            c1 = make_commit(work, "a.txt", "1\n", "c1")
            c2 = make_commit(work, "a.txt", "2\n", "c2")
            git(work, "push", "origin", "main")

            git(work, "checkout", "-b", "t3/feature", c1)
            c_feat = make_commit(work, "feat.txt", "f\n", "feature commit")
            git(work, "push", "origin", "t3/feature")

            url = remote.as_uri()
            # Tip of main passes via fast path.
            self.assertIsNone(csm.verify_commit_on_remote_main("sub", url, c2))
            # Earlier ancestor on main passes via bare fetch fallback (even with no local checkout).
            self.assertIsNone(csm.verify_commit_on_remote_main("sub", url, c1))
            # Feature-branch commit not on main is rejected.
            err = csm.verify_commit_on_remote_main("sub", url, c_feat)
            self.assertIsNotNone(err)
            assert err is not None
            self.assertIn("NOT on", err)

            # As CI has its submodules: the tip of main and the pinned commit, without what is between them.
            for pinned, is_on_main in ((c1, True), (c_feat, False)):
                shallow = root / f"shallow-{pinned}"
                git(root, "clone", "--quiet", "--depth=1", url, str(shallow))
                git(shallow, "fetch", "--quiet", "--depth=1", "origin", pinned)
                err = csm.verify_commit_on_remote_main("sub", url, pinned, local_checkout=shallow)
                self.assertEqual(err is None, is_on_main, err)


if __name__ == "__main__":
    unittest.main()
