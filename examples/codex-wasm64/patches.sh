#!/usr/bin/env bash
# Git-native patch queue manager for codex-wasm64.
#
# Never hand-edit .patch files: make normal git commits in a checkout and use
# `patches.sh export` (git format-patch) and `patches.sh apply` (git am).
#
# Usage:
#   patches.sh init <dir>                          Init git repo + `upstream` tag on unpacked source
#   patches.sh apply <queue> <dir>                 Apply patches/<queue>/series onto <dir> via git am
#   patches.sh export <queue> <dir> [base-ref]     Export <base-ref>..HEAD via git format-patch
#   patches.sh verify <queue> <upstream-dir>       Test-apply patches/<queue>/series on a clean copy
#   patches.sh status                              List all patch queues and commit subjects

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCHES_ROOT="$SCRIPT_DIR/patches"

git_ident=(
    -c user.name="rekernel"
    -c user.email="rekernel@users.noreply.github.com"
    -c commit.gpgsign=false
    -c gc.auto=0
)

usage() {
    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
}

cmd_init() {
    local dir="${1:?missing <dir>}"
    if [[ ! -d "$dir" ]]; then
        echo "patches.sh: directory not found: $dir" >&2
        exit 1
    fi
    if [[ ! -d "$dir/.git" ]]; then
        git "${git_ident[@]}" -C "$dir" init -q
        git "${git_ident[@]}" -C "$dir" add -A
        git "${git_ident[@]}" -C "$dir" commit -q -m "Import upstream source"
    fi
    if ! git -C "$dir" rev-parse -q --verify refs/tags/upstream >/dev/null 2>&1; then
        git -C "$dir" tag -f upstream HEAD
    fi
}

cmd_apply() {
    local queue="${1:?missing <queue>}"
    local dir="${2:?missing <dir>}"
    local qdir="$PATCHES_ROOT/$queue"
    local series="$qdir/series"

    if [[ ! -f "$series" ]]; then
        echo "patches.sh: series file not found: $series" >&2
        exit 1
    fi

    cmd_init "$dir"

    local count=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="$(printf '%s' "$line" | xargs)"
        [[ -z "$line" ]] && continue
        local patch="$qdir/$line"
        if [[ ! -f "$patch" ]]; then
            echo "patches.sh: missing patch listed in series: $patch" >&2
            exit 1
        fi
        echo "  [apply:$queue] $line"
        git "${git_ident[@]}" -C "$dir" am --3way --keep-cr -q "$patch"
        count=$((count + 1))
    done < "$series"
    echo "patches.sh: applied $count patch(es) from '$queue' to $dir"
}

cmd_export() {
    local queue="${1:?missing <queue>}"
    local dir="${2:?missing <dir>}"
    local base="${3:-}"
    local qdir="$PATCHES_ROOT/$queue"

    if [[ ! -d "$dir/.git" ]]; then
        echo "patches.sh: not a git repository: $dir" >&2
        exit 1
    fi

    if [[ -z "$base" ]]; then
        if git -C "$dir" rev-parse -q --verify refs/tags/upstream >/dev/null 2>&1; then
            base="upstream"
        elif git -C "$dir" rev-parse -q --verify refs/remotes/origin/HEAD >/dev/null 2>&1; then
            base="origin/HEAD"
        else
            echo "patches.sh: cannot determine base ref (pass [base-ref] or tag 'upstream')" >&2
            exit 1
        fi
    fi

    mkdir -p "$qdir"
    rm -f "$qdir"/*.patch "$qdir/series"

    local out
    out="$(git -C "$dir" format-patch \
        --no-signature \
        --zero-commit \
        --no-stat \
        --no-numbered \
        -o "$qdir" \
        "$base..HEAD")"

    local series="$qdir/series"
    : > "$series"
    local count=0
    while IFS= read -r p; do
        [[ -z "$p" ]] && continue
        basename "$p" >> "$series"
        count=$((count + 1))
    done <<< "$out"

    echo "patches.sh: exported $count patch(es) to $qdir"
}

cmd_verify() {
    local queue="${1:?missing <queue>}"
    local src="${2:?missing <upstream-dir>}"
    local tmp
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/patches-verify.XXXXXX")"
    trap 'rm -rf "$tmp" 2>/dev/null || true' RETURN

    if [[ -d "$src/.git" ]]; then
        git clone -q --no-hardlinks "$src" "$tmp/repo"
        if git -C "$tmp/repo" rev-parse -q --verify refs/tags/upstream >/dev/null 2>&1; then
            git -C "$tmp/repo" checkout -q upstream
        fi
    else
        cp -R "$src" "$tmp/repo"
    fi
    cmd_apply "$queue" "$tmp/repo"
}

cmd_status() {
    if [[ ! -d "$PATCHES_ROOT" ]]; then
        echo "patches.sh: no patches directory at $PATCHES_ROOT"
        exit 0
    fi
    local qdir
    for qdir in "$PATCHES_ROOT"/*; do
        [[ -d "$qdir" ]] || continue
        local queue
        queue="$(basename "$qdir")"
        local series="$qdir/series"
        if [[ ! -f "$series" ]]; then
            echo "$queue: (no series file)"
            continue
        fi
        local n=0
        echo "=== $queue ==="
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%%#*}"
            line="$(printf '%s' "$line" | xargs)"
            [[ -z "$line" ]] && continue
            local subj
            subj="$(grep -m1 '^Subject:' "$qdir/$line" | sed 's/^Subject: //')"
            printf "  %s  %s\n" "$line" "$subj"
            n=$((n + 1))
        done < "$series"
        echo "  ($n patch(es))"
    done
}

case "${1:-}" in
    init)          shift; cmd_init "$@" ;;
    apply)         shift; cmd_apply "$@" ;;
    export)        shift; cmd_export "$@" ;;
    verify)        shift; cmd_verify "$@" ;;
    status)        shift; cmd_status "$@" ;;
    *)             usage ;;
esac
