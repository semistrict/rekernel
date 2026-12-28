#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Enforce that all submodules and semistrict/* flake inputs track fork main.

Checks:
1. Every entry in .gitmodules explicitly sets ``branch = main`` and matches
   the gitlinks tracked in the repository index.
2. Every ``semistrict/*`` input in ``flake.nix`` tracks ``main`` (no feature,
   ``t3/*``, or pinned-rev URLs).
3. Every ``semistrict/*`` node in ``flake.lock`` has no non-``main`` ref,
   matches the pinned gitlink SHA of any corresponding submodule, and pins a
   commit on ``refs/heads/main`` of its fork.
4. Every submodule's pinned commit is an ancestor of ``refs/heads/main`` on its
   configured remote URL.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile
import urllib.parse
from dataclasses import dataclass
from pathlib import Path

FORK_OWNER = "semistrict"
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
GITHUB_REPO_RE = re.compile(
    r"^(?:https?://github\.com/|ssh://git@github\.com/|git@github\.com:)([^/]+)/([^/]+?)(?:\.git)?/?$",
    re.IGNORECASE,
)


@dataclass(frozen=True)
class SubmoduleEntry:
    name: str
    path: str
    url: str
    branch: str | None


def run_git(args: list[str], cwd: Path | None = None, check: bool = False) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd) if cwd is not None else None,
        capture_output=True,
        text=True,
        check=check,
    )


def parse_github_owner_repo(url: str) -> tuple[str, str] | None:
    m = GITHUB_REPO_RE.match(url.strip())
    if not m:
        return None
    return m.group(1).lower(), m.group(2).lower()


def parse_gitmodules(gitmodules_path: Path) -> list[SubmoduleEntry]:
    if not gitmodules_path.is_file():
        return []
    res = run_git(["config", "--file", str(gitmodules_path), "--null", "--list"])
    if res.returncode != 0:
        raise RuntimeError(f"failed to parse {gitmodules_path}: {res.stderr.strip()}")
    entries: dict[str, dict[str, str]] = {}
    for record in res.stdout.split("\0"):
        if not record:
            continue
        if "\n" in record:
            key, val = record.split("\n", 1)
        else:
            key, val = record, ""
        if not key.startswith("submodule."):
            continue
        rest = key[len("submodule."):]
        if "." not in rest:
            continue
        name, field = rest.rsplit(".", 1)
        entries.setdefault(name, {})[field] = val
    result: list[SubmoduleEntry] = []
    for name in sorted(entries):
        fields = entries[name]
        result.append(
            SubmoduleEntry(
                name=name,
                path=fields.get("path", ""),
                url=fields.get("url", ""),
                branch=fields.get("branch"),
            )
        )
    return result


def get_gitlinks(repo_root: Path) -> dict[str, str]:
    res = run_git(["ls-files", "--stage"], cwd=repo_root)
    if res.returncode != 0:
        raise RuntimeError(f"git ls-files --stage failed: {res.stderr.strip()}")
    gitlinks: dict[str, str] = {}
    for line in res.stdout.splitlines():
        if not line.startswith("160000 "):
            continue
        meta, path = line.split("\t", 1)
        parts = meta.split()
        if len(parts) >= 2:
            gitlinks[path] = parts[1]
    return gitlinks


def strip_nix_line_comments(text: str) -> str:
    """Remove '#' line comments from Nix source while preserving string literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_str = False
    in_indented = False
    while i < n:
        if in_indented:
            if text[i : i + 2] == "''":
                out.append("''")
                i += 2
                if i < n and text[i] in ("'", "$"):
                    out.append(text[i])
                    i += 1
                else:
                    in_indented = False
            else:
                out.append(text[i])
                i += 1
        elif in_str:
            if text[i] == "\\" and i + 1 < n:
                out.append(text[i : i + 2])
                i += 2
            elif text[i] == '"':
                out.append('"')
                in_str = False
                i += 1
            else:
                out.append(text[i])
                i += 1
        else:
            if text[i : i + 2] == "''":
                out.append("''")
                in_indented = True
                i += 2
            elif text[i] == '"':
                out.append('"')
                in_str = True
                i += 1
            elif text[i] == "#":
                while i < n and text[i] != "\n":
                    i += 1
            else:
                out.append(text[i])
                i += 1
    return "".join(out)


def check_gitmodules(
    submodules: list[SubmoduleEntry],
    gitlinks: dict[str, str],
) -> list[str]:
    errors: list[str] = []
    seen_paths: set[str] = set()
    for sub in submodules:
        if not sub.path:
            errors.append(f".gitmodules: submodule {sub.name!r} is missing 'path'")
            continue
        seen_paths.add(sub.path)
        if not sub.url:
            errors.append(f".gitmodules: submodule {sub.name!r} ({sub.path}) is missing 'url'")
        if sub.branch != "main":
            got = repr(sub.branch) if sub.branch is not None else "<unset>"
            errors.append(
                f".gitmodules: submodule {sub.name!r} ({sub.path}) must set 'branch = main' (got {got})"
            )
        if sub.path not in gitlinks:
            errors.append(f".gitmodules: submodule {sub.name!r} ({sub.path}) has no gitlink in index")
    for path in sorted(gitlinks):
        if path not in seen_paths:
            errors.append(f"git index: gitlink {path!r} is missing from .gitmodules")
    return errors


def check_flake_nix(flake_nix_path: Path, fork_owner: str = FORK_OWNER) -> list[str]:
    if not flake_nix_path.is_file():
        return []
    errors: list[str] = []
    raw = strip_nix_line_comments(flake_nix_path.read_text(encoding="utf-8"))
    # Match quoted Nix strings referencing github:<owner>/... or git+https://github.com/<owner>/...
    string_literals = re.findall(r'"((?:[^"\\]|\\.)*)"', raw)
    gh_prefix = f"github:{fork_owner}/"
    git_https_re = re.compile(
        rf"^(?:git\+)?https?://github\.com/{re.escape(fork_owner)}/([^/?#]+)(?:\.git)?(?:\?([^#]*))?$",
        re.IGNORECASE,
    )
    for s in string_literals:
        s_low = s.lower()
        if s_low.startswith(gh_prefix.lower()):
            tail = s[len(gh_prefix) :]
            path_part, _, query = tail.partition("?")
            parts = [p for p in path_part.split("/") if p]
            if len(parts) == 0:
                errors.append(f"flake.nix: malformed {fork_owner} flake URL {s!r}")
                continue
            if len(parts) > 2 or (len(parts) == 2 and parts[1] != "main"):
                errors.append(
                    f"flake.nix: {fork_owner} input URL {s!r} must track 'main' "
                    f"(use 'github:{fork_owner}/{parts[0]}' or 'github:{fork_owner}/{parts[0]}/main')"
                )
            if query:
                params = urllib.parse.parse_qs(query, keep_blank_values=True)
                if "rev" in params:
                    errors.append(f"flake.nix: {fork_owner} input URL {s!r} must track 'main', not a pinned rev")
                for ref_val in params.get("ref", []):
                    if ref_val != "main":
                        errors.append(
                            f"flake.nix: {fork_owner} input URL {s!r} has non-main ref={ref_val!r}"
                        )
        else:
            m = git_https_re.match(s)
            if m:
                query = m.group(2) or ""
                if query:
                    params = urllib.parse.parse_qs(query, keep_blank_values=True)
                    if "rev" in params:
                        errors.append(f"flake.nix: {fork_owner} input URL {s!r} must track 'main', not a pinned rev")
                    for ref_val in params.get("ref", []):
                        if ref_val not in ("main", "refs/heads/main"):
                            errors.append(
                                f"flake.nix: {fork_owner} input URL {s!r} has non-main ref={ref_val!r}"
                            )
    return errors


def check_flake_lock(
    flake_lock_path: Path,
    submodules: list[SubmoduleEntry],
    gitlinks: dict[str, str],
    fork_owner: str = FORK_OWNER,
) -> tuple[list[str], list[tuple[str, str, str]]]:
    """Validate flake.lock and return (errors, [(label, remote_url, locked_rev), ...])."""
    if not flake_lock_path.is_file():
        return [], []
    errors: list[str] = []
    remote_checks: list[tuple[str, str, str]] = []
    data = json.loads(flake_lock_path.read_text(encoding="utf-8"))
    nodes = data.get("nodes", {})

    # Map (owner, repo) -> (submodule_path, pinned_sha)
    sub_by_repo: dict[tuple[str, str], tuple[str, str]] = {}
    for sub in submodules:
        gh = parse_github_owner_repo(sub.url)
        if gh and sub.path in gitlinks:
            sub_by_repo[gh] = (sub.path, gitlinks[sub.path])

    for node_name, node in sorted(nodes.items()):
        if not isinstance(node, dict):
            continue
        original = node.get("original") or {}
        locked = node.get("locked") or {}
        owner = str(original.get("owner") or locked.get("owner") or "").lower()
        repo = str(original.get("repo") or locked.get("repo") or "").lower()
        orig_url = str(original.get("url") or "")
        locked_url = str(locked.get("url") or "")
        if not owner and (orig_url or locked_url):
            gh = parse_github_owner_repo(orig_url or locked_url)
            if gh:
                owner, repo = gh

        if owner != fork_owner.lower():
            continue

        orig_ref = original.get("ref")
        if orig_ref is not None and orig_ref not in ("main", "refs/heads/main"):
            errors.append(
                f"flake.lock: node {node_name!r} ({owner}/{repo}) has non-main original.ref={orig_ref!r}"
            )
        if "rev" in original:
            errors.append(
                f"flake.lock: node {node_name!r} ({owner}/{repo}) must track 'main', not pin original.rev"
            )

        locked_rev = str(locked.get("rev") or "")
        if not SHA_RE.match(locked_rev):
            errors.append(
                f"flake.lock: node {node_name!r} ({owner}/{repo}) has invalid locked.rev={locked_rev!r}"
            )
            continue

        sub_match = sub_by_repo.get((owner, repo))
        if sub_match is not None:
            sub_path, sub_sha = sub_match
            if locked_rev != sub_sha:
                errors.append(
                    f"flake.lock: node {node_name!r} locked.rev ({locked_rev[:12]}) does not match "
                    f"submodule {sub_path!r} pinned commit ({sub_sha[:12]})"
                )
        else:
            remote_url = orig_url or locked_url or f"https://github.com/{owner}/{repo}.git"
            remote_checks.append((f"flake.lock node {node_name!r}", remote_url, locked_rev))

    return errors, remote_checks


def verify_commit_on_remote_main(
    label: str,
    url: str,
    pinned_sha: str,
    local_checkout: Path | None = None,
) -> str | None:
    """Return an error string if pinned_sha is not an ancestor of refs/heads/main on url."""
    if not SHA_RE.match(pinned_sha):
        return f"{label}: invalid pinned commit SHA {pinned_sha!r}"

    ls_res = run_git(["ls-remote", url, "refs/heads/main"])
    if ls_res.returncode != 0:
        return f"{label}: git ls-remote {url} refs/heads/main failed: {ls_res.stderr.strip()}"
    lines = [ln for ln in ls_res.stdout.splitlines() if ln.strip()]
    if not lines:
        return f"{label}: remote {url} has no refs/heads/main branch"
    remote_main_sha = lines[0].split()[0]
    if not SHA_RE.match(remote_main_sha):
        return f"{label}: unexpected ls-remote output from {url}: {lines[0]!r}"

    # Fast path: pinned commit is the exact tip of remote main.
    if pinned_sha == remote_main_sha:
        return None

    # Local fast path: check if the local submodule checkout already has both commits.
    if local_checkout is not None and local_checkout.exists():
        has_main = run_git(["cat-file", "-e", f"{remote_main_sha}^{{commit}}"], cwd=local_checkout)
        if has_main.returncode == 0:
            anc = run_git(["merge-base", "--is-ancestor", pinned_sha, remote_main_sha], cwd=local_checkout)
            if anc.returncode == 0:
                return None
            if anc.returncode == 1:
                return (
                    f"{label}: pinned commit {pinned_sha[:12]} is NOT on {url} main "
                    f"(remote main is {remote_main_sha[:12]})"
                )

    # Fallback (e.g. shallow CI checkout where remote main moved ahead):
    # Fetch commit history of remote main into a temporary bare repo without mutating the workspace.
    with tempfile.TemporaryDirectory(prefix="rekernel-check-main-") as tmp:
        tmp_repo = Path(tmp)
        run_git(["init", "--bare", "--quiet"], cwd=tmp_repo, check=True)
        fetch = run_git(
            ["fetch", "--quiet", "--no-tags", "--filter=blob:none", url, "refs/heads/main"],
            cwd=tmp_repo,
        )
        if fetch.returncode != 0:
            # Local file:// remotes in tests or servers without partial-clone support.
            fetch = run_git(["fetch", "--quiet", "--no-tags", url, "refs/heads/main"], cwd=tmp_repo)
        if fetch.returncode != 0:
            return f"{label}: failed to fetch refs/heads/main from {url}: {fetch.stderr.strip()}"

        anc = run_git(["merge-base", "--is-ancestor", pinned_sha, "FETCH_HEAD"], cwd=tmp_repo)
        if anc.returncode == 0:
            return None
        return (
            f"{label}: pinned commit {pinned_sha[:12]} is NOT on {url} main "
            f"(remote main is {remote_main_sha[:12]})"
        )


def check_repo(repo_root: Path, skip_remote: bool = False) -> list[str]:
    errors: list[str] = []
    submodules = parse_gitmodules(repo_root / ".gitmodules")
    gitlinks = get_gitlinks(repo_root)

    errors.extend(check_gitmodules(submodules, gitlinks))
    errors.extend(check_flake_nix(repo_root / "flake.nix"))
    lock_errors, extra_remote_checks = check_flake_lock(repo_root / "flake.lock", submodules, gitlinks)
    errors.extend(lock_errors)

    if not skip_remote:
        for sub in submodules:
            if sub.path in gitlinks and sub.url:
                err = verify_commit_on_remote_main(
                    f"submodule {sub.name!r} ({sub.path})",
                    sub.url,
                    gitlinks[sub.path],
                    local_checkout=repo_root / sub.path,
                )
                if err:
                    errors.append(err)
        for label, remote_url, locked_rev in extra_remote_checks:
            err = verify_commit_on_remote_main(label, remote_url, locked_rev)
            if err:
                errors.append(err)

    return errors


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Path to the git repository root (default: parent of scripts/)",
    )
    ap.add_argument(
        "--skip-remote",
        action="store_true",
        help="Skip remote origin/main ancestry verification (static config checks only)",
    )
    args = ap.parse_args(argv)

    errors = check_repo(args.repo_root.resolve(), skip_remote=args.skip_remote)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1
    print("OK: all submodules and semistrict/* flake inputs track main.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
