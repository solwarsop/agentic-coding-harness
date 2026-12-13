#!/usr/bin/env bash
# Behavioural before/after regression test for the agent and skill prompts.
#
# Runs each case in tests/prompt-ab/cases/ against two prompt sets (variants) on the same
# fixture project, several times each, scores the sessions with fixed checks (each case's
# check.sh) and reports pass-rates per check. Supports OpenCode (Gemini / multi-provider),
# Antigravity (agy + Gemini), and Claude Code runners, including cross-runner comparison.
# Results are resumable: a run with a score.json is never repeated, so rerunning the same
# command after a usage-limit pause tops up.
#
# Usage:
#   scripts/prompt-ab-test.sh list
#   scripts/prompt-ab-test.sh run [--before <ref>] [--after <ref>] [--runs N] [--cases a,b]
#                                 [--runner opencode|antigravity|claude]
#                                 [--before-runner opencode|antigravity|claude]
#                                 [--after-runner opencode|antigravity|claude]
#                                 [--profile <name>] [--antigravity-profile <name>]
#                                 [--model <provider/model[#variant]>]
#                                 [--out DIR] [--dry-run]
#   scripts/prompt-ab-test.sh report [--before <ref>] [--after <ref>] [--cases a,b]
#                                    [--runner opencode|antigravity|claude]
#                                    [--before-runner opencode|antigravity|claude]
#                                    [--after-runner opencode|antigravity|claude]
#                                    [--profile <name>] [--antigravity-profile <name>]
#                                    [--model <provider/model[#variant]>]
#                                    [--out DIR]
#   scripts/prompt-ab-test.sh --help
#   (use `--before origin/main` when local main may lag or differ from the remote)
#
# Defaults: --before main, --after HEAD, --runner claude, --profile gemini-api, --runs 3,
#           --out tests/prompt-ab/results.
# <ref> is a git ref, or the literal WORKTREE for the current working-tree files.
# If <ref> contains canonical src/harness.json, scripts/build-harness.py compiles it for the
# selected runner; otherwise legacy pre-migration .claude trees are materialised directly.
#
# Layout: <out>/<case>/<hash>/run-<k>/{score.json,meta.json,status,raw/}; <out>/variants/<hash>.json.
# Normalized per-run artifacts: raw/result.txt, raw/tool-calls.jsonl, raw/session.json, raw/transcript.jsonl.
# Exit codes: 0 ok, 2 usage, 3 paused (usage/rate/quota limit, or runner died without a result and
# not by timeout) - rerun later to resume.
#
# Env: PROMPT_AB_TIMEOUT (seconds per session, default 1200), PROMPT_AB_KEEP=1 keeps scratch dirs.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
ab="$root/tests/prompt-ab"
legacy_variant_paths=(agents skills scripts hooks settings.json)
canonical_src_paths=(src scripts)

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { printf 'error: %s\n' "$*" >&2; exit 2; }

sha256_12() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -c1-12
  else
    shasum -a 256 | cut -c1-12
  fi
}

tmp=""
cleanup() { [[ -z "$tmp" || "${PROMPT_AB_KEEP:-}" == 1 ]] || rm -rf "$tmp"; }
trap cleanup EXIT

# --- cases ---------------------------------------------------------------------------------

all_cases() { find "$ab/cases" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | LC_ALL=C sort; }

select_cases() {
  local want="$1" c
  if [[ -z "$want" ]]; then all_cases; return; fi
  for c in ${want//,/ }; do
    [[ -f "$ab/cases/$c/case.conf" ]] || die "unknown case: $c"
    echo "$c"
  done
}

# case_hash <case>: 12 hex of sha256 over the case dir, the fixture, lib.sh and the gh stub.
case_hash() {
  local c="$1" cache_file="${tmp:-}/case_hash_${c}"
  if [[ -n "${tmp:-}" && -f "$cache_file" ]]; then
    cat "$cache_file"
    return
  fi
  local h
  h="$(
    cd "$ab"
    { find "cases/$c" fixture gh-stub -type f; echo lib.sh; } | LC_ALL=C sort | while IFS= read -r p; do
      printf '%s\0' "$p"
      cat "$p"
    done | sha256_12
  )"
  if [[ -n "${tmp:-}" && -d "${tmp:-}" ]]; then
    printf '%s' "$h" >"$cache_file"
  fi
  printf '%s' "$h"
}

cmd_list() {
  local c
  for c in $(all_cases); do
    # shellcheck disable=SC1090
    (AGENT=""; source "$ab/cases/$c/case.conf"; printf '%-22s %s\n' "$c" "$AGENT")
  done
}

# --- variants ------------------------------------------------------------------------------

ref_has_canonical_src() {
  local ref="$1"
  if [[ "$ref" == WORKTREE ]]; then
    [[ -f "$root/src/harness.json" ]]
  else
    git -C "$root" cat-file -e "$ref:src/harness.json" 2>/dev/null
  fi
}

extract_paths_from_ref() {
  local ref="$1" dest="$2"
  shift 2
  local paths=("$@") mode path
  mkdir -p "$dest"
  if [[ "$ref" == WORKTREE ]]; then
    while IFS= read -r path; do
      [[ -e "$root/$path" ]] || continue
      mkdir -p "$dest/$(dirname "$path")"
      cp -p "$root/$path" "$dest/$path"
    done < <(cd "$root" && git ls-files -co --exclude-standard -- "${paths[@]}")
  else
    while IFS=$'\t' read -r mode path; do
      mkdir -p "$dest/$(dirname "$path")"
      git -C "$root" show "$ref:$path" >"$dest/$path"
      if [[ "$mode" == 100755 ]]; then chmod +x "$dest/$path"; fi
    done < <(git -C "$root" ls-tree -r "$ref" -- "${paths[@]}" | awk '{m=$1; sub(/^[^\t]*\t/, ""); print m "\t" $0}')
  fi
}

# materialise <ref> <dest> <target_runner> <opencode_profile> <antigravity_profile>
materialise() {
  local ref="$1" dest="$2" target_runner="$3" oc_profile="$4" agy_profile="${5:-antigravity-gemini}"
  local stage="$tmp/stage-$(date +%s)-$RANDOM"
  mkdir -p "$stage" "$dest"

  if ref_has_canonical_src "$ref"; then
    extract_paths_from_ref "$ref" "$stage/src_repo" "${canonical_src_paths[@]}"
    local builder="$stage/src_repo/scripts/build-harness.py"
    [[ -f "$builder" ]] || builder="$root/scripts/build-harness.py"
    python3 "$builder" \
      --source-dir "$stage/src_repo" \
      --out-dir "$stage/dist" \
      --target "$target_runner" \
      --opencode-profile "$oc_profile" \
      --antigravity-profile "$agy_profile" >/dev/null
    cp -a "$stage/dist/$target_runner/." "$dest/"
  else
    extract_paths_from_ref "$ref" "$stage/legacy" "${legacy_variant_paths[@]}"
    if [[ "$target_runner" == "claude" ]]; then
      cp -a "$stage/legacy/." "$dest/"
    elif [[ "$target_runner" == "antigravity" ]]; then
      python3 "$root/scripts/build-harness.py" \
        --source-dir "$root" \
        --out-dir "$stage/base_dist" \
        --target antigravity \
        --antigravity-profile "$agy_profile" >/dev/null
      cp -a "$stage/base_dist/antigravity/." "$dest/"
      rm -rf "$dest/agents" "$dest/skills"
      mkdir -p "$dest/agents"
      [[ ! -d "$stage/legacy/skills" ]] || cp -a "$stage/legacy/skills" "$dest/skills"
      [[ ! -d "$stage/legacy/scripts" ]] || cp -a "$stage/legacy/scripts/." "$dest/scripts/"
      python3 - "$stage/legacy/agents" "$dest/agents" <<'PY'
import pathlib, re, sys
src, dst = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
for f in sorted(src.glob("*.md")):
    txt = f.read_text(encoding="utf-8")
    m = re.match(r"^---\n(.*?)\n---\n(.*)$", txt, re.S)
    if not m:
        continue
    fm_lines, body = m.group(1).splitlines(), m.group(2)
    kept = [ln for ln in fm_lines if ln.startswith(("name:", "description:"))]
    kept.extend(["subagent: true", "mainAgent: true"])
    (dst / f.name).write_text("---\n" + "\n".join(kept) + "\n---\n" + body, encoding="utf-8")
PY
    else
      # Adapt a legacy pre-migration .claude ref onto OpenCode runtime scaffolding so
      # historical refs can even be evaluated under --runner opencode if requested.
      python3 "$root/scripts/build-harness.py" \
        --source-dir "$root" \
        --out-dir "$stage/base_dist" \
        --target opencode \
        --opencode-profile "$oc_profile" >/dev/null
      cp -a "$stage/base_dist/opencode/." "$dest/"
      rm -rf "$dest/agents" "$dest/skills"
      mkdir -p "$dest/agents"
      [[ ! -d "$stage/legacy/skills" ]] || cp -a "$stage/legacy/skills" "$dest/skills"
      [[ ! -d "$stage/legacy/scripts" ]] || cp -a "$stage/legacy/scripts/." "$dest/scripts/"
      python3 - "$stage/legacy/agents" "$dest/agents" <<'PY'
import pathlib, re, sys
src, dst = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
for f in sorted(src.glob("*.md")):
    txt = f.read_text(encoding="utf-8")
    m = re.match(r"^---\n(.*?)\n---\n(.*)$", txt, re.S)
    if not m:
        continue
    fm_lines, body = m.group(1).splitlines(), m.group(2)
    kept = [ln for ln in fm_lines if ln.startswith(("name:", "description:"))]
    kept.append("mode: subagent")
    (dst / f.name).write_text("---\n" + "\n".join(kept) + "\n---\n" + body, encoding="utf-8")
PY
    fi
  fi
  rm -rf "$stage"
}

# variant_hash <dir> <target_runner> <opencode_profile> <cli_model>
variant_hash() {
  local dir="$1" target_runner="$2" oc_profile="$3" cli_model="$4"
  (
    cd "$dir"
    if [[ "$target_runner" != "claude" || -n "$cli_model" ]]; then
      printf 'runner=%s\0profile=%s\0model=%s\0' "$target_runner" "$oc_profile" "$cli_model"
    fi
    {
      find agents -maxdepth 1 -type f -name '*.md' 2>/dev/null
      find skills -type f 2>/dev/null
    } | LC_ALL=C sort | while IFS= read -r p; do
      printf '%s\0' "$p"
      cat "$p"
    done
  ) | sha256_12
}

ref_commit() {
  if [[ "$1" == WORKTREE ]]; then echo "$(git -C "$root" rev-parse HEAD)+worktree"
  else git -C "$root" rev-parse --verify --quiet "$1^{commit}" || die "unknown ref: $1"; fi
}

# prepare_variant <label> <ref> <target_runner> <oc_profile> <cli_model> <out> [agy_profile]
prepare_variant() {
  local label="$1" ref="$2" target_runner="$3" oc_profile="$4" cli_model="$5" out="$6" agy_profile="${7:-antigravity-gemini}" file hashed
  local eff_profile="$oc_profile"
  [[ "$target_runner" == "antigravity" ]] && eff_profile="$agy_profile"
  v_commit="$(ref_commit "$ref")"
  v_dir="$tmp/variant-$label"
  materialise "$ref" "$v_dir" "$target_runner" "$oc_profile" "$agy_profile"
  v_hash="$(variant_hash "$v_dir" "$target_runner" "$eff_profile" "$cli_model")"
  mkdir -p "$out/variants"
  file="$out/variants/$v_hash.json"
  hashed="$(cd "$v_dir" && { find agents -maxdepth 1 -type f -name '*.md'; find skills -type f; } 2>/dev/null | LC_ALL=C sort | jq -R . | jq -s .)"
  [[ -f "$file" ]] || echo '{"hash":"","refs":[],"files":[]}' >"$file"
  jq --arg h "$v_hash" --arg r "$ref" --arg c "$v_commit" --arg l "$label" \
    --arg runner "$target_runner" --arg prof "$eff_profile" --arg mdl "$cli_model" --argjson f "$hashed" \
    '.hash = $h | .runner = $runner | .profile = $prof | .model = $mdl | .files = $f
     | .refs = ((.refs + [{ref: $r, commit: $c, label: $l, runner: $runner}]) | unique)' "$file" >"$file.new"
  mv "$file.new" "$file"
}

# --- transcript normalization --------------------------------------------------------------

normalize_claude_transcript() {
  local transcript="$1" out_tools="$2" out_session="$3" out_result="$4" result_json="$5"
  jq -cR '
    fromjson?
    | select(.type == "assistant")
    | ((.parent_tool_use_id // null) != null) as $sub
    | .message.content[]?
    | select(.type == "tool_use")
    | (.name |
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
        else ascii_downcase end
      ) as $cname
    | (.input // {}) as $in
    | {
        name: $cname,
        input: (
          $in
          + (if ($in.file_path // null) != null and ($in.path // null) == null then {path: $in.file_path} else {} end)
          + (if ($in.notebook_path // null) != null and ($in.path // null) == null then {path: $in.notebook_path} else {} end)
          + (if ($in.subagent_type // null) != null and ($in.agent // null) == null then {agent: $in.subagent_type} else {} end)
        ),
        is_subagent: $sub
      }
  ' "$transcript" >"$out_tools"

  jq -r '.result // ""' <<<"$result_json" >"$out_result"
  jq -c '{
    runner: "claude",
    is_error: (.is_error // false),
    subtype: (.subtype // ""),
    total_cost_usd: (.total_cost_usd // 0),
    duration_ms: (.duration_ms // 0),
    models: ((.modelUsage // {}) | keys),
    denials: ((.permission_denials // []) | length)
  }' <<<"$result_json" >"$out_session"
}

normalize_opencode_transcript() {
  local transcript="$1" rundir="$2" elapsed_ms="$3" is_err="$4" subtype="$5"
  python3 - "$transcript" "$rundir" "$elapsed_ms" "$is_err" "$subtype" <<'PY'
import json, pathlib, subprocess, sys

transcript_path = pathlib.Path(sys.argv[1])
rundir = pathlib.Path(sys.argv[2])
elapsed_ms = int(sys.argv[3])
is_err = sys.argv[4] == "true"
subtype = sys.argv[5]
raw = rundir / "raw"

events = []
for line in transcript_path.read_text(encoding="utf-8", errors="replace").splitlines():
    line = line.strip()
    if not line:
        continue
    try:
        events.append(json.loads(line))
    except json.JSONDecodeError:
        continue

parent_sid = ""
child_sids = []
seen_sids = set()

def record_child(sid: str) -> None:
    if sid and sid != parent_sid and sid not in seen_sids:
        seen_sids.add(sid)
        child_sids.append(sid)

for ev in events:
    if not parent_sid and isinstance(ev.get("sessionID"), str):
        parent_sid = ev["sessionID"]
    if ev.get("type") == "background_wait":
        for job in ev.get("jobs") or []:
            if job.get("kind") == "subagent" and isinstance(job.get("id"), str):
                record_child(job["id"])
    elif ev.get("type") == "tool_use":
        part = ev.get("part") or {}
        state = part.get("state") or {}
        meta = ((state.get("metadata") or {}).get("metadata") or {})
        if part.get("tool") == "subagent" and isinstance(meta.get("sessionID"), str):
            record_child(meta["sessionID"])

# Recursively export child subagent sessions before deleting the archived session tree.
exported_children = []
idx = 0
while idx < len(child_sids):
    cid = child_sids[idx]
    idx += 1
    proc = subprocess.run(
        ["opencode", "session", "export", cid],
        capture_output=True,
        text=True,
    )
    if proc.returncode == 0 and proc.stdout.strip():
        try:
            cdata = json.loads(proc.stdout)
            exported_children.append(cdata)
            for msg in cdata.get("messages") or []:
                for part in msg.get("parts") or []:
                    if part.get("type") == "tool" and part.get("tool") == "subagent":
                        sub_meta = (((part.get("state") or {}).get("metadata") or {}).get("metadata") or {})
                        if isinstance(sub_meta.get("sessionID"), str):
                            record_child(sub_meta["sessionID"])
        except json.JSONDecodeError:
            pass

parent_export = None
if parent_sid:
    pproc = subprocess.run(
        ["opencode", "session", "export", parent_sid],
        capture_output=True,
        text=True,
    )
    if pproc.returncode == 0 and pproc.stdout.strip():
        try:
            parent_export = json.loads(pproc.stdout)
        except json.JSONDecodeError:
            pass
    subprocess.run(["opencode", "session", "delete", parent_sid], capture_output=True)

if exported_children:
    (raw / "subagents.json").write_text(json.dumps(exported_children, indent=2), encoding="utf-8")

def norm_tool(name: str, inp: dict, is_sub: bool) -> dict:
    lname = (name or "").lower()
    mapping = {
        "apply_patch": "patch",
        "bash": "shell",
        "task": "subagent",
    }
    cname = mapping.get(lname, lname)
    out_in = dict(inp or {})
    if "filePath" in out_in and "path" not in out_in:
        out_in["path"] = out_in["filePath"]
    if "file_path" in out_in and "path" not in out_in:
        out_in["path"] = out_in["file_path"]
    if "subagent_type" in out_in and "agent" not in out_in:
        out_in["agent"] = out_in["subagent_type"]
    return {"name": cname, "input": out_in, "is_subagent": is_sub}

tool_calls = []
denials = 0
total_cost = 0.0
models_used = set()

# Extract models from exported sessions if available
for exp in ([parent_export] if parent_export else []) + exported_children:
    for msg in (exp or {}).get("messages") or []:
        info = msg.get("info") or {}
        prov = info.get("providerID")
        mid = info.get("modelID")
        if prov and mid:
            models_used.add(f"{prov}/{mid}")

for ev in events:
    etype = ev.get("type")
    part = ev.get("part") or {}
    if etype == "tool_use":
        state = part.get("state") or {}
        if state.get("status") == "error" and "permission" in str(state.get("error", "")).lower():
            denials += 1
        tool_calls.append(norm_tool(part.get("tool", ""), state.get("input") or {}, False))
        nested = (((state.get("metadata") or {}).get("metadata") or {}).get("toolCalls") or [])
        for nt in nested:
            if isinstance(nt, dict) and nt.get("tool"):
                tool_calls.append(norm_tool(nt["tool"], nt.get("input") or {}, False))
    elif etype == "step_finish":
        total_cost += float(part.get("cost") or 0.0)
        if not subtype and part.get("reason"):
            subtype = str(part["reason"])

for cdata in exported_children:
    for msg in cdata.get("messages") or []:
        info = msg.get("info") or {}
        if isinstance(info.get("cost"), (int, float)):
            total_cost += float(info["cost"])
        for part in msg.get("parts") or []:
            if part.get("type") == "tool":
                state = part.get("state") or {}
                if state.get("status") == "error" and "permission" in str(state.get("error", "")).lower():
                    denials += 1
                tool_calls.append(norm_tool(part.get("tool", ""), state.get("input") or {}, True))
            elif part.get("type") == "step-finish" and not isinstance(info.get("cost"), (int, float)):
                total_cost += float(part.get("cost") or 0.0)

with (raw / "tool-calls.jsonl").open("w", encoding="utf-8") as f:
    for tc in tool_calls:
        f.write(json.dumps(tc, ensure_ascii=False) + "\n")

# Final result text: concatenate text parts belonging to the last messageID that emitted text.
msg_order = []
msg_texts = {}
for ev in events:
    if ev.get("type") == "text":
        part = ev.get("part") or {}
        mid = part.get("messageID") or "_default"
        txt = part.get("text") or ""
        if txt:
            if mid not in msg_texts:
                msg_order.append(mid)
                msg_texts[mid] = []
            msg_texts[mid].append(txt)

final_text = "".join(msg_texts[msg_order[-1]]) if msg_order else ""
(raw / "result.txt").write_text(final_text, encoding="utf-8")

session_summary = {
    "runner": "opencode",
    "is_error": is_err,
    "subtype": subtype or ("error" if is_err else "stop"),
    "total_cost_usd": round(total_cost, 6),
    "duration_ms": elapsed_ms,
    "models": sorted(models_used),
    "denials": denials,
}
(raw / "session.json").write_text(json.dumps(session_summary) + "\n", encoding="utf-8")
PY
}

# --- single run ----------------------------------------------------------------------------

# Reasons that mean "stop and resume later" rather than "this run failed".
pause_re='usage limit|rate limit|rate_limit|rateLimitExceeded|RESOURCE_EXHAUSTED|overloaded|quota exceeded|\b429\b|status[ :]+429'

pause() {
  local rundir="$1" msg="$2" reason="$3"
  printf 'paused: %s\n' "$reason" >"$rundir/status"
  printf 'PAUSED: %s: %s - rerun the same command later to resume\n' "$msg" "$reason"
  exit 3
}

# promote_opencode_agent_primary <opencode-dir> <agent-id>
promote_opencode_agent_primary() {
  python3 - "$1" "$2" <<'PY'
import json, pathlib, re, sys
oc_dir = pathlib.Path(sys.argv[1])
agent_id = sys.argv[2]

md_file = oc_dir / "agents" / f"{agent_id}.md"
if md_file.is_file():
    txt = md_file.read_text(encoding="utf-8")
    txt = re.sub(r"(?m)^mode:\s*subagent\s*$", "mode: all", txt, count=1)
    md_file.write_text(txt, encoding="utf-8")

cfg_file = oc_dir / "opencode.jsonc"
if cfg_file.is_file():
    cfg = json.loads(cfg_file.read_text(encoding="utf-8"))
    if "agents" in cfg and agent_id in cfg["agents"]:
        cfg["agents"][agent_id]["mode"] = "all"
        cfg_file.write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
PY
}

# promote_antigravity_agent_primary <agents-dir> <agent-id>
promote_antigravity_agent_primary() {
  python3 - "$1" "$2" <<'PY'
import pathlib, re, sys
md_file = pathlib.Path(sys.argv[1]) / "agents" / f"{sys.argv[2]}.md"
if md_file.is_file():
    txt = md_file.read_text(encoding="utf-8")
    txt = re.sub(r"(?m)^mainAgent:\s*false\s*$", "mainAgent: true", txt, count=1)
    md_file.write_text(txt, encoding="utf-8")
PY
}

# run_one <case> <label> <hash> <variant-dir> <ref> <commit> <target_runner> <cli_model> <k> <out>
run_one() {
  local case="$1" label="$2" hash="$3" vdir="$4" ref="$5" commit="$6" target_runner="$7" cli_model="$8" k="$9" out="${10}"
  local casedir="$ab/cases/$case" rundir="$out/$case/$hash/run-$k"
  local msg="$case $label ($target_runner) run $k" scratch rc=0 started elapsed_ms chash
  chash="$(case_hash "$case")"

  if [[ -f "$rundir/score.json" ]]; then
    if [[ "$(jq -r '.case_hash // ""' "$rundir/score.json")" == "$chash" ]]; then
      printf 'skip (done): %s\n' "$msg"
      return 0
    fi
    local stale="$rundir/stale-$(date -u +%Y%m%dT%H%M%SZ)"
    mkdir -p "$stale"
    find "$rundir" -mindepth 1 -maxdepth 1 ! -name 'stale-*' -exec mv {} "$stale"/ \;
    printf 'warning: %s: score from a different test definition moved to %s\n' "$msg" "$stale"
  fi
  mkdir -p "$rundir"
  find "$rundir" -mindepth 1 -maxdepth 1 ! -name 'stale-*' -exec rm -rf {} +
  mkdir -p "$rundir/raw"
  rundir="$(cd "$rundir" && pwd)"

  local AGENT="" MODEL="" MAX_BUDGET_USD="" ALLOWED_TOOLS=()
  # shellcheck disable=SC1090,SC1091
  source "$casedir/case.conf"

  local harness_subdir=".claude"
  [[ "$target_runner" == "opencode" ]] && harness_subdir=".opencode"
  [[ "$target_runner" == "antigravity" ]] && harness_subdir=".agents"

  scratch="$(mktemp -d "${TMPDIR:-/tmp}/prompt-ab.XXXXXX")"
  export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
  export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
  export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
  (
    cd "$scratch"
    cp -a "$ab/fixture/." .
    mv README.md.in README.md
    git init -q -b main
    git config user.name fixture
    git config user.email fixture@example.invalid
    git add -A
    git commit -qm "base"
    mkdir -p "$harness_subdir"
    cp -a "$vdir/." "$harness_subdir/"
    if [[ "$target_runner" == "opencode" && "$AGENT" != "skill" ]]; then
      promote_opencode_agent_primary "$harness_subdir" "$AGENT"
    elif [[ "$target_runner" == "antigravity" && "$AGENT" != "skill" ]]; then
      promote_antigravity_agent_primary "$harness_subdir" "$AGENT"
    fi
    git add -A
    git commit -qm "add $harness_subdir"
    if [[ -f "$casedir/setup.sh" ]]; then
      CASE_DIR="$casedir" RUN_DIR="$rundir" bash "$casedir/setup.sh"
    fi
    git status --porcelain >"$rundir/raw/status-before.txt"
  ) >"$rundir/raw/setup.log" 2>&1 || {
    printf 'setup failed: %s\n' "$(tail -3 "$rundir/raw/setup.log" | tr '\n' ' ')" >"$rundir/status"
    printf 'ERROR: %s: setup failed (see %s/raw/setup.log)\n' "$msg" "$rundir"
    errors=$((errors + 1))
    cleanup_scratch "$scratch"
    return 0
  }

  printf 'running: %s\n' "$msg"
  started=$(date +%s)
  local ghcfg err="" subtype="" limit=0
  ghcfg="$(mktemp -d "$tmp/ghcfg.XXXXXX")"

  if [[ "$target_runner" == "claude" ]]; then
    local eff_model="${cli_model:-$MODEL}"
    local args=(-p --strict-mcp-config --no-session-persistence --output-format stream-json --verbose)
    [[ "$AGENT" == skill ]] || args+=(--agent "$AGENT")
    [[ -z "$eff_model" ]] || args+=(--model "$eff_model")
    [[ -z "$MAX_BUDGET_USD" ]] || args+=(--max-budget-usd "$MAX_BUDGET_USD")
    args+=(--allowedTools "${ALLOWED_TOOLS[@]}")

    (
      cd "$scratch"
      env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN \
        GH_CONFIG_DIR="$ghcfg" RUN_DIR="$rundir" PATH="$ab/gh-stub:$PATH" \
        timeout "${PROMPT_AB_TIMEOUT:-1200}" claude "${args[@]}" <"$casedir/prompt.md"
    ) >"$rundir/raw/transcript.jsonl" 2>"$rundir/raw/stderr.txt" || rc=$?

    local result is_error cost turns
    result="$(jq -cR 'fromjson? | select(.type == "result")' "$rundir/raw/transcript.jsonl" | tail -1)"
    if {
      cat "$rundir/raw/stderr.txt"
      [[ -z "$result" ]] || jq -r '.result // ""' <<<"$result"
    } | grep -Eiq "$pause_re"; then limit=1; fi
    if [[ -z "$result" ]]; then
      if ((limit)); then
        cleanup_scratch "$scratch"
        pause "$rundir" "$msg" "no result event (claude exit $rc); usage/rate limit wording"
      elif [[ "$rc" -eq 124 || "$rc" -eq 137 ]]; then
        err=timeout
      else
        cleanup_scratch "$scratch"
        pause "$rundir" "$msg" "no result event (claude exit $rc)"
      fi
      result='{}'
    else
      is_error="$(jq -r '.is_error' <<<"$result")"
      subtype="$(jq -r '.subtype // ""' <<<"$result")"
      cost="$(jq -r '.total_cost_usd // 0' <<<"$result")"
      turns="$(jq -r '.num_turns // 0' <<<"$result")"
      if [[ "$is_error" == true && "$subtype" != error_max_* ]]; then
        if ((limit)); then
          cleanup_scratch "$scratch"
          pause "$rundir" "$msg" "result is_error ($subtype); usage/rate limit wording"
        fi
        err="${subtype:-error}"
      elif [[ "$is_error" != true ]] && ((limit)) &&
        { awk -v c="$cost" 'BEGIN{exit !(c+0 == 0)}' || ((turns <= 1)); }; then
        cleanup_scratch "$scratch"
        pause "$rundir" "$msg" "empty result with usage/rate limit wording"
      fi
    fi
    normalize_claude_transcript \
      "$rundir/raw/transcript.jsonl" \
      "$rundir/raw/tool-calls.jsonl" \
      "$rundir/raw/session.json" \
      "$rundir/raw/result.txt" \
      "$result"
  elif [[ "$target_runner" == "antigravity" ]]; then
    local agy_meta
    agy_meta="$(
      env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN \
        GH_CONFIG_DIR="$ghcfg" RUN_DIR="$rundir" PATH="$ab/gh-stub:$PATH" \
        python3 "$root/scripts/prompt-ab-antigravity.py" \
          --scratch "$scratch" \
          --rundir "$rundir" \
          --prompt-file "$casedir/prompt.md" \
          --agent "$AGENT" \
          --model "$cli_model" \
          --timeout "${PROMPT_AB_TIMEOUT:-1200}"
    )" || rc=$?
    if { cat "$rundir/raw/stderr.txt"; cat "$rundir/raw/transcript.jsonl"; } 2>/dev/null | grep -Eiq "$pause_re"; then
      limit=1
    fi
    local timed_out agy_is_err agy_sub
    timed_out="$(jq -r '.timed_out // false' <<<"$agy_meta" 2>/dev/null || echo false)"
    agy_is_err="$(jq -r '.is_error // false' <<<"$agy_meta" 2>/dev/null || echo false)"
    agy_sub="$(jq -r '.subtype // ""' <<<"$agy_meta" 2>/dev/null || echo "")"
    if [[ "$timed_out" == "true" ]]; then
      err=timeout
    elif [[ "$agy_sub" == no_result_exit_* ]]; then
      cleanup_scratch "$scratch"
      if ((limit)); then
        pause "$rundir" "$msg" "no result event (agy); rate/quota limit wording"
      else
        pause "$rundir" "$msg" "no result event ($agy_sub)"
      fi
    elif [[ "$agy_is_err" == "true" ]]; then
      if ((limit)); then
        cleanup_scratch "$scratch"
        pause "$rundir" "$msg" "agy error ($agy_sub); rate/quota limit wording"
      fi
      err="${agy_sub:-error}"
    elif [[ ! -s "$rundir/raw/result.txt" ]] && ((limit)); then
      cleanup_scratch "$scratch"
      pause "$rundir" "$msg" "empty result with rate/quota limit wording"
    fi
  else
    local prompt_text
    prompt_text="$(cat "$casedir/prompt.md")"
    if [[ "$AGENT" == "skill" && "$prompt_text" == /* ]]; then
      prompt_text="@${prompt_text#/}"
    fi
    local oc_args=(run --standalone --auto --archived --format json)
    [[ "$AGENT" == skill ]] || oc_args+=(--agent "$AGENT")
    [[ -z "$cli_model" ]] || oc_args+=(--model "$cli_model")

    (
      cd "$scratch"
      env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN \
        GH_CONFIG_DIR="$ghcfg" RUN_DIR="$rundir" PATH="$ab/gh-stub:$PATH" \
        timeout "${PROMPT_AB_TIMEOUT:-1200}" opencode "${oc_args[@]}" "$prompt_text"
    ) >"$rundir/raw/transcript.jsonl" 2>"$rundir/raw/stderr.txt" || rc=$?

    elapsed_ms=$(( ($(date +%s) - started) * 1000 ))
    local step_finishes oc_errors
    step_finishes="$(jq -cR 'fromjson? | select(.type == "step_finish")' "$rundir/raw/transcript.jsonl" | wc -l | tr -d ' ')"
    oc_errors="$(jq -cR 'fromjson? | select(.type == "error")' "$rundir/raw/transcript.jsonl")"

    if {
      cat "$rundir/raw/stderr.txt"
      cat "$rundir/raw/transcript.jsonl"
    } | grep -Eiq "$pause_re"; then limit=1; fi

    local oc_is_error="false"
    if [[ "$rc" -eq 124 || "$rc" -eq 137 ]]; then
      err=timeout
      oc_is_error="true"
      subtype="timeout"
    elif [[ "$step_finishes" -eq 0 ]]; then
      normalize_opencode_transcript "$rundir/raw/transcript.jsonl" "$rundir" "$elapsed_ms" "true" "no_finish" || true
      cleanup_scratch "$scratch"
      if ((limit)); then
        pause "$rundir" "$msg" "no step_finish event (opencode exit $rc); rate/quota limit wording"
      else
        pause "$rundir" "$msg" "no step_finish event (opencode exit $rc)"
      fi
    elif [[ -n "$oc_errors" || "$rc" -ne 0 ]]; then
      if ((limit)); then
        normalize_opencode_transcript "$rundir/raw/transcript.jsonl" "$rundir" "$elapsed_ms" "true" "rate_limit" || true
        cleanup_scratch "$scratch"
        pause "$rundir" "$msg" "opencode error (exit $rc); rate/quota limit wording"
      fi
      err="error_exit_${rc}"
      oc_is_error="true"
      subtype="$err"
    fi

    normalize_opencode_transcript "$rundir/raw/transcript.jsonl" "$rundir" "$elapsed_ms" "$oc_is_error" "$subtype"
    if [[ "$oc_is_error" == "false" && ! -s "$rundir/raw/result.txt" ]] && ((limit)); then
      cleanup_scratch "$scratch"
      pause "$rundir" "$msg" "empty result with rate/quota limit wording"
    fi
  fi

  local checks
  if ! checks="$(cd "$scratch" && \
    TRANSCRIPT="$rundir/raw/transcript.jsonl" \
    TOOL_CALLS="$rundir/raw/tool-calls.jsonl" \
    RESULT_TEXT="$rundir/raw/result.txt" \
    RUN_DIR="$rundir" CASE_DIR="$casedir" \
    bash "$casedir/check.sh" 2>"$rundir/raw/check.stderr")"; then
    if [[ -z "$err" ]]; then
      printf 'checker failed (exit non-zero)\n' >"$rundir/status"
      printf 'ERROR: %s: check.sh failed (see %s/raw/check.stderr)\n' "$msg" "$rundir"
      errors=$((errors + 1))
      cleanup_scratch "$scratch"
      return 0
    fi
    checks="$(grep -ohE '\b(pass|fail|check) [a-z][a-z0-9-]+' "$casedir/check.sh" | awk '{print $2}' | LC_ALL=C sort -u |
      sed 's/$/ checker could not run/; s/^/FAIL /')"
  fi

  local session_json
  session_json="$(cat "$rundir/raw/session.json")"
  jq -Rn --arg case "$case" --arg hash "$hash" --arg runner "$target_runner" --argjson run "$k" \
    --argjson ses "$session_json" --arg now "$(date -u +%FT%TZ)" --arg err "$err" --arg chash "$chash" '
    [inputs | capture("^(?<s>PASS|FAIL) (?<id>[^ ]+) ?(?<d>.*)$")?] as $rows
    | {case: $case, variant_hash: $hash, case_hash: $chash, runner: $runner, run: $run,
       error: (if $err == "" then null else $err end),
       checks: ($rows | map({(.id): (.s == "PASS")}) | add // {}),
       details: ($rows | map(select(.s == "FAIL" and .d != "") | {(.id): .d}) | add // {}),
       cost_usd: ($ses.total_cost_usd // 0),
       models: ($ses.models // []),
       denials: ($ses.denials // 0),
       duration_ms: ($ses.duration_ms // 0),
       stop: ($ses.subtype // ""),
       finished_at: $now}' <<<"$checks" >"$rundir/score.json"
  jq -n --arg ref "$ref" --arg commit "$commit" --arg label "$label" --arg runner "$target_runner" --arg chash "$chash" \
    '{ref: $ref, commit: $commit, label: $label, runner: $runner, case_hash: $chash}' >"$rundir/meta.json"
  rm -f "$rundir/status"
  printf 'done: %s (%s passed, cost $%s, %ss%s)\n' "$msg" \
    "$(jq -r '.checks as $c | "\([$c[] | select(.)] | length)/\($c | length)"' "$rundir/score.json")" \
    "$(jq -r '.cost_usd' "$rundir/score.json")" "$(($(date +%s) - started))" "${err:+, error: $err}"
  cleanup_scratch "$scratch"
}

cleanup_scratch() { [[ "${PROMPT_AB_KEEP:-}" == 1 ]] || rm -rf "$1"; }

# --- commands ------------------------------------------------------------------------------

parse_opts() {
  before=main after=HEAD runs=3 out="$ab/results" cases="" dry=0
  runner=claude before_runner="" after_runner="" profile="gemini-api" agy_profile="antigravity-gemini" cli_model=""
  while (($#)); do
    case "$1" in
      --before) before="${2:?--before needs a ref}"; shift 2 ;;
      --after) after="${2:?--after needs a ref}"; shift 2 ;;
      --runner) runner="${2:?--runner needs opencode|antigravity|claude}"; shift 2 ;;
      --before-runner) before_runner="${2:?--before-runner needs opencode|antigravity|claude}"; shift 2 ;;
      --after-runner) after_runner="${2:?--after-runner needs opencode|antigravity|claude}"; shift 2 ;;
      --profile) profile="${2:?--profile needs a profile name}"; shift 2 ;;
      --antigravity-profile) agy_profile="${2:?--antigravity-profile needs a profile name}"; shift 2 ;;
      --model) cli_model="${2:?--model needs a model ID}"; shift 2 ;;
      --runs) runs="${2:?--runs needs a number}"; shift 2 ;;
      --cases) cases="${2:?--cases needs a list}"; shift 2 ;;
      --out) out="${2:?--out needs a directory}"; shift 2 ;;
      --dry-run) dry=1; shift ;;
      -h | --help) usage; exit 0 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  before_runner="${before_runner:-$runner}"
  after_runner="${after_runner:-$runner}"
  for r in "$before_runner" "$after_runner"; do
    [[ "$r" == "claude" || "$r" == "opencode" || "$r" == "antigravity" ]] || die "invalid runner '$r' (expected opencode, antigravity, or claude)"
  done
  [[ "$runs" =~ ^[1-9][0-9]*$ ]] || die "--runs must be a positive integer"
  mkdir -p "$out"
  out="$(cd "$out" && pwd)"
  warn_main_drift
}

warn_main_drift() {
  local l r
  [[ "$before" == main ]] || return 0
  l="$(git -C "$root" rev-parse --verify --quiet refs/heads/main || true)"
  r="$(git -C "$root" rev-parse --verify --quiet refs/remotes/origin/main || true)"
  if [[ -n "$l" && -n "$r" && "$l" != "$r" ]]; then
    printf 'warning: local main (%s) differs from origin/main (%s); consider --before origin/main\n' "${l:0:12}" "${r:0:12}" >&2
  fi
}

cmd_run() {
  parse_opts "$@"
  command -v jq >/dev/null || die "jq is required"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/prompt-ab-variants.XXXXXX")"
  errors=0
  local case_list=() c
  while IFS= read -r c; do
    [[ -n "$c" ]] && case_list+=("$c")
  done < <(select_cases "$cases")

  local labels=(before after) refs=("$before" "$after") runners=("$before_runner" "$after_runner")
  local hashes=() dirs=() commits=() i k
  for i in 0 1; do
    prepare_variant "${labels[i]}" "${refs[i]}" "${runners[i]}" "$profile" "$cli_model" "$out" "$agy_profile"
    hashes+=("$v_hash"); dirs+=("$v_dir"); commits+=("$v_commit")
    printf 'variant %s: %s (%s) runner=%s hash=%s\n' "${labels[i]}" "${refs[i]}" "${v_commit:0:12}" "${runners[i]}" "$v_hash"
  done
  [[ "${hashes[0]}" != "${hashes[1]}" ]] || printf 'warning: before and after variants are identical (same hash); runs are shared\n'

  for ((k = 1; k <= runs; k++)); do
    for c in "${case_list[@]}"; do
      for i in 0 1; do
        if ((i == 1)) && [[ "${hashes[0]}" == "${hashes[1]}" ]]; then continue; fi
        if ((dry)); then
          if [[ "$(jq -r '.case_hash // ""' "$out/$c/${hashes[i]}/run-$k/score.json" 2>/dev/null)" == "$(case_hash "$c")" ]]; then
            printf 'done: %s %s (%s) run %s\n' "$c" "${labels[i]}" "${runners[i]}" "$k"
          else
            printf 'todo: %s %s (%s) run %s\n' "$c" "${labels[i]}" "${runners[i]}" "$k"
          fi
        else
          run_one "$c" "${labels[i]}" "${hashes[i]}" "${dirs[i]}" "${refs[i]}" "${commits[i]}" "${runners[i]}" "$cli_model" "$k" "$out"
        fi
      done
    done
  done
  if ((dry)); then return 0; fi
  ((errors == 0)) || printf 'warning: %s run(s) errored and were not scored\n' "$errors"
  echo
  report_for "${hashes[0]}" "${hashes[1]}" "$before" "$after" "$before_runner" "$after_runner" "$out" "$cases"
}

report_for() {
  local bh="$1" ah="$2" bref="$3" aref="$4" brunner="$5" arunner="$6" out="$7" cases="$8"
  local case_list=() c
  while IFS= read -r c; do
    [[ -n "$c" ]] && case_list+=("$c")
  done < <(select_cases "$cases")

  local case_hashes_json="{}"
  for c in "${case_list[@]}"; do
    case_hashes_json="$(jq -c --arg c "$c" --arg h "$(case_hash "$c")" '. + {($c): $h}' <<<"$case_hashes_json")"
  done

  python3 - "$bh" "$ah" "$bref" "$aref" "$brunner" "$arunner" "$out" "$case_hashes_json" "${case_list[@]}" <<'PY'
import json, pathlib, sys

bh, ah, bref, aref, brunner, arunner = sys.argv[1:7]
out = pathlib.Path(sys.argv[7])
case_hashes = json.loads(sys.argv[8])
cases = sys.argv[9:]

def load_runs(c: str, h: str):
    ch = case_hashes[c]
    cur, stale = [], 0
    base = out / c / h
    if base.is_dir():
        for run_dir in sorted(base.glob("run-*")):
            sf = run_dir / "score.json"
            if not sf.is_file():
                continue
            try:
                data = json.loads(sf.read_text(encoding="utf-8"))
            except json.JSONDecodeError:
                continue
            if data.get("case_hash") == ch:
                cur.append(data)
            else:
                stale += 1
    return cur, stale

print("## Prompt A/B report\n")
print(f"- Before: `{bref}` (runner `{brunner}`, variant {bh})")
print(f"- After: `{aref}` (runner `{arunner}`, variant {ah})\n")
print("| Case | Check | Before (pass/runs) | After (pass/runs) | Flag |")
print("|---|---|---|---|---|")

tb = ta = 0
cb = ca = 0.0
stale_lines = []
err_lines = []
inc_lines = []

for c in cases:
    bruns, sb = load_runs(c, bh)
    aruns, sa = load_runs(c, ah)
    check_ids = sorted(
        {k for r in bruns for k in (r.get("checks") or {})}
        | {k for r in aruns for k in (r.get("checks") or {})}
    )
    for cid in check_ids:
        bt = sum(1 for r in bruns if cid in (r.get("checks") or {}))
        bp = sum(1 for r in bruns if (r.get("checks") or {}).get(cid) is True)
        at = sum(1 for r in aruns if cid in (r.get("checks") or {}))
        ap = sum(1 for r in aruns if (r.get("checks") or {}).get(cid) is True)
        flag = ""
        if bt > 0 and at > 0:
            if bp * 3 >= 2 * bt and (at - ap) * 3 >= 2 * at:
                flag = "REGRESSION"
            elif (bt - bp) * 3 >= 2 * bt and ap * 3 >= 2 * at:
                flag = "IMPROVEMENT"
        print(f"| {c} | {cid} | {bp}/{bt} | {ap}/{at} | {flag} |")

    nb, na = len(bruns), len(aruns)
    eb = sum(1 for r in bruns if r.get("error") is not None)
    ea = sum(1 for r in aruns if r.get("error") is not None)
    rb = sum(float(r.get("cost_usd") or 0.0) for r in bruns)
    ra = sum(float(r.get("cost_usd") or 0.0) for r in aruns)
    if sb + sa > 0:
        stale_lines.append(f"- {c}: ignored stale run(s) (different test definition): before {sb}, after {sa}")
    if eb + ea > 0:
        err_lines.append(f"- {c}: before {eb}, after {ea}")
    if nb != na:
        inc_lines.append(f"- {c}: before {nb} run(s), after {na} run(s)")
    tb += nb
    ta += na
    cb += rb
    ca += ra

print(f"\n**Totals**: before {tb} run(s), ${cb:.4f}; after {ta} run(s), ${ca:.4f}")
if err_lines:
    print("\nErrors (timeout/error result, scored with checks as reported):\n" + "\n".join(err_lines))
if stale_lines:
    print("\nwarning: stale runs ignored:\n" + "\n".join(stale_lines))
if inc_lines:
    print("\nIncomplete (run counts differ):\n" + "\n".join(inc_lines))
PY
}

cmd_report() {
  parse_opts "$@"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/prompt-ab-variants.XXXXXX")"
  prepare_variant before "$before" "$before_runner" "$profile" "$cli_model" "$out" "$agy_profile"; local bh="$v_hash"
  prepare_variant after "$after" "$after_runner" "$profile" "$cli_model" "$out" "$agy_profile"; local ah="$v_hash"
  report_for "$bh" "$ah" "$before" "$after" "$before_runner" "$after_runner" "$out" "$cases"
}

case "${1:-}" in
  list) cmd_list ;;
  run) shift; cmd_run "$@" ;;
  report) shift; cmd_report "$@" ;;
  -h | --help | help | "") usage; [[ -n "${1:-}" ]] || exit 2 ;;
  *) die "unknown subcommand: $1 (try --help)" ;;
esac
