#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# 4-CPU SMP pic-mmu verification of fork-avoidance cleanup:
# git (with real mmap() and POSIX goodies / fork()) and GNU make -j4.
set -euo pipefail

echo "=== git (mmap + fork) & gnumake -j4 4-CPU pic-mmu test ==="
WORK=/tmp/git-make-test
rm -rf "$WORK"
mkdir -p "$WORK/repo"

cd "$WORK/repo"
git init -q -b main
git config user.name "Rekernel Test"
git config user.email "test@rekernel.local"

for i in $(seq 1 20); do
  printf 'file %02d payload line %d\n' "$i" "$i" > "file_${i}.txt"
done
git add .
git commit -q -m "initial commit"

git checkout -q -b feature
echo "feature change" >> file_1.txt
git commit -q -am "feature commit"

git checkout -q main
echo "main change" >> file_2.txt
git commit -q -am "main commit"
git merge -q --no-edit feature

# Repack + GC exercises real file mmap() on packfiles and .idx files.
git gc -q --aggressive
git repack -q -a -d
git fsck --full --strict
echo "ok git_mmap_pack_fsck"

# Local clone forks git-upload-pack / git-receive-pack.
git clone -q --no-local "$WORK/repo" "$WORK/clone"
LOG_COUNT=$(git -C "$WORK/clone" log --oneline | wc -l | tr -d ' ')
if [ "$LOG_COUNT" -lt 4 ]; then
  echo "not ok git_clone_fork: expected >=4 commits in clone, got $LOG_COUNT"
  exit 1
fi
echo "ok git_clone_fork ($LOG_COUNT commits)"

# GNU make -j4 parallel build across 4 CPUs.
mkdir -p "$WORK/make"
cd "$WORK/make"
cat > Makefile <<'MK'
TARGETS := $(shell seq -f 'out_%02g.txt' 1 16)
all: $(TARGETS)
	@cat $(TARGETS) > combined.txt
out_%.txt:
	@echo "built $*" > $@
MK
make -j4 all
LINES=$(wc -l < combined.txt | tr -d ' ')
if [ "$LINES" != "16" ]; then
  echo "not ok gnumake_parallel: expected 16 lines, got $LINES"
  exit 1
fi
echo "ok gnumake_parallel"
echo "ok git_make_all"
