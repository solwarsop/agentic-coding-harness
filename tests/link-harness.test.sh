#!/usr/bin/env bash
# Tests scripts/link-harness.py and the live-worktree guard in scripts/build-harness.py.
set -euo pipefail
REPO_ROOT="$(cd -P "$(dirname "$0")/.." && pwd -P)"
TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/link-harness-test.XXXXXX")"
trap 'rm -rf "$TMP_BASE"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_link() {
  local path=$1 want=$2
  [ -L "$path" ] || fail "$path is not a symlink"
  local got
  got="$(readlink "$path")"
  [ "$got" = "$want" ] || fail "$path -> '$got', want '$want'"
}

LINK="$REPO_ROOT/scripts/link-harness.py"
BUILD="$REPO_ROOT/scripts/build-harness.py"

# 1. Fresh host-repo linking (relative symlinks, skipping .gitignore).
HOST1="$TMP_BASE/host1"
OUT1="$HOST1/agentic-coding-harness/dist"
mkdir -p "$HOST1"
python3 "$LINK" --project-dir "$HOST1" --out-dir "$OUT1" >/dev/null
[ -d "$HOST1/.claude" ] && [ ! -L "$HOST1/.claude" ] || fail ".claude not a real dir"
[ -d "$HOST1/.opencode" ] && [ ! -L "$HOST1/.opencode" ] || fail ".opencode not a real dir"
assert_link "$HOST1/.claude/settings.json" "../agentic-coding-harness/dist/claude/settings.json"
assert_link "$HOST1/.claude/agents" "../agentic-coding-harness/dist/claude/agents"
assert_link "$HOST1/.opencode/opencode.jsonc" "../agentic-coding-harness/dist/opencode/opencode.jsonc"
assert_link "$HOST1/.opencode/plugins" "../agentic-coding-harness/dist/opencode/plugins"
[ ! -e "$HOST1/.claude/.gitignore" ] && [ ! -L "$HOST1/.claude/.gitignore" ] || fail ".claude/.gitignore should be skipped"
[ ! -e "$HOST1/.opencode/.gitignore" ] && [ ! -L "$HOST1/.opencode/.gitignore" ] || fail ".opencode/.gitignore should be skipped"
[ -f "$OUT1/claude/.gitignore" ] || fail "dist/claude/.gitignore missing"
[ -f "$OUT1/opencode/.gitignore" ] || fail "dist/opencode/.gitignore missing"

# 2. Idempotent re-run preserves worktrees/ and settings.local.json.
mkdir -p "$HOST1/.claude/worktrees/feat-x"
echo '{"local":true}' > "$HOST1/.claude/settings.local.json"
python3 "$LINK" --project-dir "$HOST1" --out-dir "$OUT1" --no-build >/dev/null
[ -d "$HOST1/.claude/worktrees/feat-x" ] || fail "worktrees/ was not preserved"
[ -f "$HOST1/.claude/settings.local.json" ] || fail "settings.local.json was not preserved"

# 3. Migration from legacy single symlinks.
HOST2="$TMP_BASE/host2"
OUT2="$HOST2/agentic-coding-harness/dist"
mkdir -p "$HOST2"
ln -s "agentic-coding-harness/dist/claude" "$HOST2/.claude"
ln -s "agentic-coding-harness/dist/opencode" "$HOST2/.opencode"
python3 "$LINK" --project-dir "$HOST2" --out-dir "$OUT2" >/dev/null
[ -d "$HOST2/.claude" ] && [ ! -L "$HOST2/.claude" ] || fail "legacy .claude symlink not migrated"
[ -d "$HOST2/.opencode" ] && [ ! -L "$HOST2/.opencode" ] || fail "legacy .opencode symlink not migrated"
assert_link "$HOST2/.claude/agents" "../agentic-coding-harness/dist/claude/agents"
assert_link "$HOST2/.opencode/agents" "../agentic-coding-harness/dist/opencode/agents"

# 4. Fail-closed refusal when dist/<target>/worktrees is non-empty or a symlink (link & build).
mkdir -p "$OUT2/claude/worktrees/active-wt"
if python3 "$LINK" --project-dir "$HOST2" --out-dir "$OUT2" 2>/dev/null; then
  fail "link-harness.py should fail when dist/claude/worktrees is non-empty"
fi
if python3 "$BUILD" --out-dir "$OUT2" --target claude 2>/dev/null; then
  fail "build-harness.py should fail when dist/claude/worktrees is non-empty"
fi
[ -d "$OUT2/claude/worktrees/active-wt" ] || fail "worktree dir was deleted despite guard"
rm -rf "$OUT2/claude/worktrees"

ln -s "/tmp/some-dist-wt" "$OUT2/claude/worktrees"
if python3 "$LINK" --project-dir "$HOST2" --out-dir "$OUT2" --target claude 2>/dev/null; then
  fail "link-harness.py should fail when dist/claude/worktrees is a symlink"
fi
if python3 "$BUILD" --out-dir "$OUT2" --target claude 2>/dev/null; then
  fail "build-harness.py should fail when dist/claude/worktrees is a symlink"
fi
rm -f "$OUT2/claude/worktrees"

# 5. Fail-closed refusal on real file/dir collision, symlinked worktrees,
#    non-dir <host-dir>, invalid --project-dir, or legacy symlink with live worktrees.
HOST3="$TMP_BASE/host3"
mkdir -p "$HOST3/.claude/agents"
if python3 "$LINK" --project-dir "$HOST3" --out-dir "$OUT1" --no-build --target claude 2>/dev/null; then
  fail "link-harness.py should fail when .claude/agents is a real dir"
fi
[ -d "$HOST3/.claude/agents" ] && [ ! -L "$HOST3/.claude/agents" ] || fail "real .claude/agents was modified"

HOST4="$TMP_BASE/host4"
mkdir -p "$HOST4/.claude"
ln -s "/tmp/some-wt" "$HOST4/.claude/worktrees"
if python3 "$LINK" --project-dir "$HOST4" --out-dir "$OUT1" --no-build --target claude 2>/dev/null; then
  fail "link-harness.py should fail when .claude/worktrees is a symlink"
fi

HOST_FILE="$TMP_BASE/host-file"
mkdir -p "$HOST_FILE"
echo "not-a-dir" > "$HOST_FILE/.claude"
if python3 "$LINK" --project-dir "$HOST_FILE" --out-dir "$OUT1" --no-build --target claude 2>/dev/null; then
  fail "link-harness.py should fail when .claude is a regular file"
fi
[ -f "$HOST_FILE/.claude" ] && [ ! -L "$HOST_FILE/.claude" ] || fail "regular file .claude was modified"

if python3 "$LINK" --project-dir "$TMP_BASE/does-not-exist" --out-dir "$OUT1" --no-build 2>/dev/null; then
  fail "link-harness.py should fail when --project-dir does not exist"
fi
[ ! -e "$TMP_BASE/does-not-exist" ] || fail "nonexistent --project-dir should not be created"

PROJ_FILE="$TMP_BASE/project-as-file"
echo "file" > "$PROJ_FILE"
if python3 "$LINK" --project-dir "$PROJ_FILE" --out-dir "$OUT1" --no-build 2>/dev/null; then
  fail "link-harness.py should fail when --project-dir is a regular file"
fi

HOST_EXT="$TMP_BASE/host-ext-legacy"
EXT_DIST="$TMP_BASE/external-dist/claude"
mkdir -p "$HOST_EXT" "$EXT_DIST/worktrees/live-wt"
ln -s "$EXT_DIST" "$HOST_EXT/.claude"
if python3 "$LINK" --project-dir "$HOST_EXT" --out-dir "$OUT1" --no-build --target claude 2>/dev/null; then
  fail "link-harness.py should fail when legacy .claude symlink has non-empty worktrees/"
fi
[ -L "$HOST_EXT/.claude" ] || fail "legacy .claude symlink with live worktrees was unlinked"

# 6. Stale-link pruning when an entry previously pointing into dist/<target>/ is removed.
ln -s "../agentic-coding-harness/dist/claude/obsolete-entry" "$HOST1/.claude/obsolete-entry"
ln -s "/tmp/external-user-link" "$HOST1/.claude/user-custom-link"
python3 "$LINK" --project-dir "$HOST1" --out-dir "$OUT1" --no-build --target claude >/dev/null
[ ! -L "$HOST1/.claude/obsolete-entry" ] || fail "stale dist symlink was not pruned"
[ -L "$HOST1/.claude/user-custom-link" ] || fail "unrelated user symlink was pruned"

# 7. --target and --opencode-profile forwarding.
HOST5="$TMP_BASE/host5"
OUT5="$HOST5/dist"
mkdir -p "$HOST5"
python3 "$LINK" --project-dir "$HOST5" --out-dir "$OUT5" --target opencode --opencode-profile model-agnostic >/dev/null
[ ! -e "$HOST5/.claude" ] || fail "--target opencode should not create .claude"
[ -d "$HOST5/.opencode" ] || fail "--target opencode did not create .opencode"
if grep -q '"model"' "$OUT5/opencode/opencode.jsonc"; then
  fail "--opencode-profile model-agnostic was not forwarded"
fi

echo "link-harness: ok"
