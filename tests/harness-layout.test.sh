#!/usr/bin/env bash
# Checks the .claude/ and .opencode/ layouts: real directories of relative per-entry symlinks into dist/<target> (Claude Code refuses worktrees under a symlinked .claude; .opencode mirrors it).
set -euo pipefail
cd "$(cd -P "$(dirname "$0")/.." && pwd -P)"
fail() { echo "FAIL: $*" >&2; exit 1; }

check_layout() {
  local dir=$1 target=$2 e mode p
  shift 2
  [ -z "$(git ls-files -s -- "$dir" | awk -v d="$dir" '$4 == d')" ] || fail "$dir is tracked as a single entry"
  [ -z "$(git ls-files -- "$dir/worktrees")" ] || fail "files tracked under $dir/worktrees/"

  for e in "$@"; do
    mode=$(git ls-files -s -- "$dir/$e" | awk '{print $1}')
    [ "$mode" = 120000 ] || fail "$dir/$e is not a tracked symlink (mode '$mode')"
    [ "$(git cat-file blob ":$dir/$e")" = "../dist/$target/$e" ] || fail "$dir/$e does not point at ../dist/$target/$e"
  done

  [ -d "dist/$target" ] || fail "dist/$target missing; run python3 scripts/build-harness.py first"
  for p in dist/"$target"/*; do
    [ -L "$dir/$(basename "$p")" ] || fail "$p has no $dir/ symlink"
  done

  [ -d "$dir" ] && [ ! -L "$dir" ] || fail "$dir is not a real directory"
  [ ! -L "$dir/worktrees" ] || fail "$dir/worktrees is a symlink"
}

check_layout .claude claude agents skills hooks scripts settings.json
check_layout .opencode opencode agents plugins scripts skills opencode.jsonc
echo "harness-layout: ok"
