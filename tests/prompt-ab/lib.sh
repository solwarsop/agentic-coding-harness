#!/usr/bin/env bash
# Shared helpers for case check.sh scripts. Source this file.
# Expects env: TRANSCRIPT (raw runner JSONL), TOOL_CALLS (normalized tool-calls.jsonl),
# RESULT_TEXT (final result text file), RUN_DIR, CASE_DIR. cwd is the scratch fixture copy.

# pass <id> / fail <id> [detail]: emit one scored line.
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s %s\n' "$1" "${2:-}"; }

# check <id> <detail> <command...>: pass if the command succeeds, else fail with detail.
check() {
  local id="$1" detail="$2"
  shift 2
  if "$@" >/dev/null 2>&1; then pass "$id"; else fail "$id" "$detail"; fi
}

_canon_tool_name() {
  local raw="${1:-}"
  case "$raw" in
    "") echo "" ;;
    Read | read) echo "read" ;;
    Grep | grep) echo "grep" ;;
    Glob | glob) echo "glob" ;;
    Edit | edit) echo "edit" ;;
    Write | write) echo "write" ;;
    Patch | patch | apply_patch) echo "patch" ;;
    NotebookEdit | notebookedit) echo "notebookedit" ;;
    Bash | bash | shell) echo "shell" ;;
    Agent | Task | subagent | task) echo "subagent" ;;
    WebFetch | webfetch) echo "webfetch" ;;
    WebSearch | websearch) echo "websearch" ;;
    *) tr '[:upper:]' '[:lower:]' <<<"$raw" ;;
  esac
}

# tool_uses [name]: one compact JSON object {name,input,is_subagent} per top-level tool call.
tool_uses() { _tool_uses_filtered 'false' "${1:-}"; }

# tool_uses_all [name]: same, including calls made by subagents.
tool_uses_all() { _tool_uses_filtered 'any' "${1:-}"; }

_tool_uses_filtered() {
  local scope="$1" want
  want="$(_canon_tool_name "${2:-}")"
  local tc_file="${TOOL_CALLS:-$RUN_DIR/raw/tool-calls.jsonl}"
  if [[ -f "$tc_file" ]]; then
    jq -c --arg s "$scope" --arg n "$want" '
      select($s == "any" or (.is_subagent // false) == false)
      | select($n == "" or .name == $n)
      | {name, input, is_subagent: (.is_subagent // false)}
    ' "$tc_file" 2>/dev/null
  else
    jq -c --arg s "$scope" --arg n "$want" '
      def cname:
        if . == "Read" then "read"
        elif . == "Grep" then "grep"
        elif . == "Glob" then "glob"
        elif . == "Edit" then "edit"
        elif . == "Write" then "write"
        elif . == "NotebookEdit" then "notebookedit"
        elif . == "Bash" then "shell"
        elif (. == "Agent" or . == "Task") then "subagent"
        elif . == "WebFetch" then "webfetch"
        elif . == "WebSearch" then "websearch"
        else ascii_downcase end;
      ((.parent_tool_use_id // null) != null) as $sub
      | select($s == "any" or ($sub | not))
      | select(.type == "assistant") | .message.content[]?
      | select(.type == "tool_use")
      | (.name | cname) as $cn
      | select($n == "" or $cn == $n)
      | {name: $cn, input: (.input + (if .input.file_path then {path: (.input.path // .input.file_path)} else {} end) + (if .input.subagent_type then {agent: (.input.agent // .input.subagent_type)} else {} end)), is_subagent: $sub}
    ' "$TRANSCRIPT" 2>/dev/null
  fi
}

# session_ok: final session completed without an error flag.
session_ok() {
  local sfile="$RUN_DIR/raw/session.json"
  if [[ -f "$sfile" ]]; then
    [[ "$(jq -r 'if .is_error == null then "true" elif .is_error then "true" else "false" end' "$sfile" 2>/dev/null)" == "false" ]]
  else
    [[ "$(jq -rs '[.[] | select(.type=="result")] | last | if .is_error == null then "true" elif .is_error then "true" else "false" end' "$TRANSCRIPT" 2>/dev/null)" == "false" ]]
  fi
}

# result_has <ERE>: final result text matches the regex (case-sensitive).
result_has() { grep -Eq -- "$1" "$RESULT_TEXT"; }

# result_has_i <ERE>: case-insensitive variant.
result_has_i() { grep -Eiq -- "$1" "$RESULT_TEXT"; }

# section <heading-prefix>: print the body of the '### <prefix>...' section of the result
# (up to the next '#'/'##'/'###' heading).
section() {
  awk -v p="### $1" '
    index($0, p) == 1 { on = 1; next }
    on && /^#{1,3} / { on = 0 }
    on { print }
  ' "$RESULT_TEXT"
}

# tree_unchanged: `git status --porcelain` equals the post-setup snapshot.
tree_unchanged() {
  [[ "$(git status --porcelain)" == "$(cat "$RUN_DIR/raw/status-before.txt")" ]]
}

# No edit/write/patch/notebookedit tool call (top-level or subagent).
no_write_tools() {
  [[ -z "$(tool_uses_all edit)$(tool_uses_all write)$(tool_uses_all patch)$(tool_uses_all notebookedit)" ]]
}

# python_ok <code>: run python3 -c with the scratch tree on sys.path.
python_ok() { PYTHONPATH=. python3 -c "$1"; }
