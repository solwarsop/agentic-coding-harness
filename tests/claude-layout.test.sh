#!/usr/bin/env bash
# Checks the .claude/ layout: a real directory of relative per-entry symlinks into dist/claude (Claude Code refuses worktrees under a symlinked .claude).
set -euo pipefail
cd "$(cd -P "$(dirname "$0")/.." && pwd -P)"
fail() { echo "FAIL: $*" >&2; exit 1; }

[ -z "$(git ls-files -s -- .claude | awk '$4 == ".claude"')" ] || fail ".claude is tracked as a single entry"
[ -z "$(git ls-files -- .claude/worktrees)" ] || fail "files tracked under .claude/worktrees/"

for e in agents skills hooks scripts settings.json; do
  mode=$(git ls-files -s -- ".claude/$e" | awk '{print $1}')
  [ "$mode" = 120000 ] || fail ".claude/$e is not a tracked symlink (mode '$mode')"
  [ "$(git cat-file blob ":.claude/$e")" = "../dist/claude/$e" ] || fail ".claude/$e does not point at ../dist/claude/$e"
done

[ -d dist/claude ] || fail "dist/claude missing; run python3 scripts/build-harness.py first"
for p in dist/claude/*; do
  [ -L ".claude/$(basename "$p")" ] || fail "$p has no .claude/ symlink"
done

[ -d .claude ] && [ ! -L .claude ] || fail ".claude is not a real directory"
[ ! -L .claude/worktrees ] || fail ".claude/worktrees is a symlink"
echo "claude-layout: ok"
