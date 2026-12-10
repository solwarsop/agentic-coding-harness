#!/usr/bin/env bash
# Read, replace or tick plan sub-steps ("  - [ ] <N>. ..." under Implement) in a Progress PR comment; GET-then-PATCH is last-writer-wins.
# Usage: ../../scripts/tick-progress.sh <owner/repo> <comment-id> <step-number>
#        ../../scripts/tick-progress.sh --body <owner/repo> <comment-id>   (print the current comment body)
#        ../../scripts/tick-progress.sh --set-body <owner/repo> <comment-id> <file>   (replace the comment body with the file's content)
#        ../../scripts/tick-progress.sh --transform-only <step-number>   (body on stdin, result on stdout; no network)
# Exit 1 missing step, 2 usage or bad body file, 3 transform-only missing step; on gh failure gh's exit code passes through, except 4 → 1.
# The path above is from the task worktree root (<project>/.claude/worktrees/<name>); from the project root use .claude/scripts/tick-progress.sh.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib-gh-helpers.sh"

# Prints the body with step $1 ticked: the first matching sub-step line between
# the top-level Implement line and the next top-level box. Exit 3 if missing.
transform() {
  awk -v n="$1" '
    BEGIN { pat = "^[ \t]+- \\[[ x]\\] " n "\\.( |$)" }
    /^- \[[ x]\] Implement/ { sec = 1 }
    !/^- \[[ x]\] Implement/ && /^- \[/ { sec = 0 }
    sec && !found && $0 ~ pat { found = 1; if (match($0, /^[ \t]+- \[ \]/)) $0 = substr($0, 1, RLENGTH - 2) "x]" substr($0, RLENGTH + 1) }
    { print }
    END { if (!found) exit 3 }
  '
}

validate_no_heading_checkboxes() {
  if grep -qE '^#{1,6}[[:space:]]+\[[ xX]\]' "$1"; then
    echo "error: checkboxes must be list items (- [ ]), not headings (### [ ])" >&2
    exit 2
  fi
}

usage() { echo "usage: $0 <owner/repo> <comment-id> <step-number> | --body <owner/repo> <comment-id> | --set-body <owner/repo> <comment-id> <file> | --upsert <owner/repo> <pr> <file> | --transform-only <step-number>" >&2; exit 2; }

if [ "${1:-}" = "--upsert" ]; then
  [ "$#" -eq 4 ] && valid_repo "$2" && valid_num "$3" || usage
  payload_copy=""
  trap '[ -z "$payload_copy" ] || rm -f "$payload_copy"' EXIT
  check_payload_file "body file" "$4"
  validate_no_heading_checkboxes "$payload_copy"
  
  sig=$(awk '{ sub(/^[ \t\r]+/, ""); sub(/[ \t\r]+$/, "") } length($0) > 0 { print; exit }' "$payload_copy")
  if [ -z "$sig" ]; then
    echo "error: body file has no non-empty lines" >&2
    exit 2
  fi
  if [[ "$sig" != "**🤖 Agent — Progress"* && "$sig" != "**🤖 Claude — Progress"* ]]; then
    echo "error: body file signature must start with **🤖 Agent — Progress or **🤖 Claude — Progress" >&2
    exit 2
  fi
  
  rc=0
  set -o pipefail
  existing_id=$(gh api --paginate "repos/$2/issues/$3/comments" | jq -rs '
    add // [] | map({ id: .id, body: .body } | select(.body != null and .body != "") |
      .body = (.body | split("\n") | map(sub("^[ \t\r]+"; "") | sub("[ \t\r]+$"; "")) | map(select(length > 0)) | .[0]) |
      select(.body == $sig)) | last | .id // empty
  ' --arg sig "$sig") || rc=$?
  set +o pipefail
  [ "$rc" -eq 4 ] && rc=1
  [ "$rc" -eq 0 ] || exit "$rc"
  
  if [ -n "$existing_id" ]; then
    rc=0
    gh api --method PATCH "repos/$2/issues/comments/$existing_id" -F body=@"$payload_copy" > /dev/null || rc=$?
    [ "$rc" -eq 4 ] && rc=1
    [ "$rc" -eq 0 ] || exit "$rc"
    echo "$existing_id"
  else
    rc=0
    new_id=$(gh api --method POST "repos/$2/issues/$3/comments" -F body=@"$payload_copy" --jq .id) || rc=$?
    [ "$rc" -eq 4 ] && rc=1
    [ "$rc" -eq 0 ] || exit "$rc"
    echo "$new_id"
  fi
  exit 0
fi

if [ "${1:-}" = "--transform-only" ]; then
  [ "$#" -eq 2 ] && valid_num "$2" || usage
  transform "$2"
  exit
fi

if [ "${1:-}" = "--body" ]; then
  [ "$#" -eq 3 ] && valid_repo "$2" && valid_num "$3" || usage
  rc=0
  gh api "repos/$2/issues/comments/$3" --jq .body || rc=$?
  [ "$rc" -eq 4 ] && rc=1 # gh's own exit 4 (auth) must not escape
  [ "$rc" -eq 0 ] || exit "$rc"
  exit
fi

if [ "${1:-}" = "--set-body" ]; then
  [ "$#" -eq 4 ] && valid_repo "$2" && valid_num "$3" || usage
  payload_copy=""
  trap '[ -z "$payload_copy" ] || rm -f "$payload_copy"' EXIT
  check_payload_file "body file" "$4"
  validate_no_heading_checkboxes "$payload_copy"
  rc=0
  gh api --method PATCH "repos/$2/issues/comments/$3" -F body=@"$payload_copy" > /dev/null || rc=$?
  [ "$rc" -eq 4 ] && rc=1 # gh's own exit 4 (auth) must not escape
  [ "$rc" -eq 0 ] || exit "$rc"
  echo "updated comment $3"
  exit
fi

[ "$#" -eq 3 ] && valid_repo "$1" && valid_num "$2" && valid_num "$3" || usage
repo=$1
id=$2
step=$3

old=$(mktemp)
new=$(mktemp)
trap 'rm -f "$old" "$new"' EXIT

rc=0
gh api "repos/$repo/issues/comments/$id" --jq .body > "$old" || rc=$?
[ "$rc" -eq 4 ] && rc=1 # gh's own exit 4 (auth) must not escape
[ "$rc" -eq 0 ] || exit "$rc"
rc=0
transform "$step" < "$old" > "$new" || rc=$?
if [ "$rc" -eq 3 ]; then
  echo "error: no sub-step line '  - [ ] $step. ...' in comment $id" >&2
  exit 1
elif [ "$rc" -ne 0 ]; then
  exit "$rc"
fi
if cmp -s "$old" "$new"; then
  echo "step $step already ticked"
  exit 0
fi
rc=0
gh api --method PATCH "repos/$repo/issues/comments/$id" -F body=@"$new" > /dev/null || rc=$?
[ "$rc" -eq 4 ] && rc=1 # gh's own exit 4 (auth) must not escape
[ "$rc" -eq 0 ] || exit "$rc"
echo "ticked step $step"
